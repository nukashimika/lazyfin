/* Subtitles, embedded and external alike, one slot each. Text is decoded to ASS
 * events and drawn by libass; picture subtitles (PGS, DVD, DVB) are kept as
 * run-length coded cues and scaled onto the picture. */
#include "video_priv.h"
#include "lf_net.h"

#include <ass/ass.h>
#include <libavcodec/codec_desc.h>
#include <libavutil/mem.h>
#include <limits.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

/* Run-length coded picture cues. An embedded track keeps a window around what
 * is being read (there may be dozens of tracks); an external file is read once,
 * front to back, so it keeps everything up to a much larger bound. */
#define WINDOW_BYTES (8 << 20)
#define FILE_BYTES (256 << 20)

typedef struct patch {
  int x, y, w, h;
  uint32_t palette[256]; /* 0xAARRGGBB */
  uint8_t *runs;         /* (length, index) pairs, row after row */
  size_t size;
} patch;

/* What the canvas shows from start on: nothing, if there are no patches. */
typedef struct cue {
  long long start, end; /* ms; the next cue ends it too */
  int canvas_width, canvas_height, count;
  patch *patches;
} cue;

/* About the text event of the same index. */
typedef struct note {
  char *original; /* what was read, once the event's text is another */
  int asked;      /* handed out to be rewritten */
} note;

typedef struct slot {
  ASS_Track *track; /* text; NULL for pictures */
  note *notes;
  int note_room;
  long long drawn_at; /* ms of the latest picture drawn with this track */
  AVCodecContext *codec;
  cue *cues; /* sorted by start */
  int cue_count, cue_room;
  size_t bytes;
  int whole; /* an external file */
} slot;

struct lf_subs {
  pthread_mutex_t lock; /* libass objects are not thread safe */
  ASS_Library *library;
  ASS_Renderer *renderer; /* made at first use, after the fonts are in */
  int count;
  slot **slots; /* each stays put; the array of them grows, under the lock */
};

static size_t cue_bytes(const cue *c) {
  size_t bytes = sizeof *c;
  for (int i = 0; i < c->count; i++)
    bytes += sizeof c->patches[i] + c->patches[i].size;
  return bytes;
}

static void cue_free(cue *c) {
  for (int i = 0; i < c->count; i++)
    free(c->patches[i].runs);
  free(c->patches);
}

static void quiet(int level, const char *format, va_list args, void *data) {
  (void)level, (void)format, (void)args, (void)data;
}

int lf_subs_reserve(lf_subs *s, int count) {
  int enough = 1;
  pthread_mutex_lock(&s->lock);
  if (count > s->count) {
    slot **grown = realloc(s->slots, (size_t)count * sizeof *grown);
    if (grown)
      s->slots = grown;
    while (grown && s->count < count && (grown[s->count] = calloc(1, sizeof **grown)))
      s->count++;
    enough = s->count >= count;
  }
  pthread_mutex_unlock(&s->lock);
  return enough;
}

/* For callers that do not hold the lock. */
static slot *slot_at(lf_subs *s, int i) {
  pthread_mutex_lock(&s->lock);
  slot *found = s->slots[i];
  pthread_mutex_unlock(&s->lock);
  return found;
}

lf_subs *lf_subs_new(int count) {
  lf_subs *s = calloc(1, sizeof *s);
  if (!s)
    return NULL;
  pthread_mutex_init(&s->lock, NULL);
  if (!lf_subs_reserve(s, count)) {
    lf_subs_free(s);
    return NULL;
  }
  s->library = ass_library_init();
  if (!s->library) {
    lf_subs_free(s);
    return NULL;
  }
  ass_set_message_cb(s->library, quiet, NULL); /* the terminal is the UI's */
  return s;
}

void lf_subs_free(lf_subs *s) {
  if (!s)
    return;
  for (int i = 0; i < s->count; i++) {
    if (s->slots[i]->track)
      ass_free_track(s->slots[i]->track);
    for (int n = 0; n < s->slots[i]->note_room; n++)
      free(s->slots[i]->notes[n].original);
    free(s->slots[i]->notes);
    for (int c = 0; c < s->slots[i]->cue_count; c++)
      cue_free(&s->slots[i]->cues[c]);
    free(s->slots[i]->cues);
    avcodec_free_context(&s->slots[i]->codec);
    free(s->slots[i]);
  }
  free(s->slots);
  if (s->renderer)
    ass_renderer_done(s->renderer);
  if (s->library)
    ass_library_done(s->library);
  pthread_mutex_destroy(&s->lock);
  free(s);
}

void lf_subs_font(lf_subs *s, const char *name, const uint8_t *data, int size) {
  pthread_mutex_lock(&s->lock);
  ass_add_font(s->library, name, (const char *)data, size);
  pthread_mutex_unlock(&s->lock);
}

void lf_subs_open(lf_subs *s, int i, const AVCodecParameters *par, AVRational time_base) {
  const AVCodecDescriptor *kind = avcodec_descriptor_get(par->codec_id);
  if (!kind || !(kind->props & (AV_CODEC_PROP_TEXT_SUB | AV_CODEC_PROP_BITMAP_SUB)))
    return;
  int text = !!(kind->props & AV_CODEC_PROP_TEXT_SUB);
  const AVCodec *codec = avcodec_find_decoder(par->codec_id);
  AVCodecContext *c = codec ? avcodec_alloc_context3(codec) : NULL;
  if (!c || avcodec_parameters_to_context(c, par) < 0) {
    avcodec_free_context(&c);
    return;
  }
  c->pkt_timebase = time_base;
  if (avcodec_open2(c, codec, NULL) < 0) {
    avcodec_free_context(&c);
    return;
  }
  pthread_mutex_lock(&s->lock);
  ASS_Track *track = text ? ass_new_track(s->library) : NULL;
  if (track && c->subtitle_header)
    ass_process_codec_private(track, (const char *)c->subtitle_header, c->subtitle_header_size);
  *s->slots[i] = (slot){.track = track, .codec = c, .drawn_at = -1};
  pthread_mutex_unlock(&s->lock);
}

/* A seek makes the same lines arrive again, under new read orders: libass would
 * stack them. Lines already there are kept, so seeking back still shows them. */
static void drop_repeat(const slot *from) {
  ASS_Track *track = from->track;
  const ASS_Event *last = &track->events[track->n_events - 1];
  for (int i = 0; i < track->n_events - 1; i++) {
    const ASS_Event *old = &track->events[i];
    /* As it was read: a rewritten line is still the same line. */
    const char *text = i < from->note_room && from->notes[i].original ? from->notes[i].original : old->Text;
    if (old->Start == last->Start && old->Duration == last->Duration && old->Layer == last->Layer &&
        old->Style == last->Style && !strcmp(text, last->Text)) {
      ass_free_event(track, --track->n_events);
      return;
    }
  }
}

static int patch_copy(patch *to, const AVSubtitleRect *from) {
  *to = (patch){.x = from->x, .y = from->y, .w = from->w, .h = from->h};
  if (from->w <= 0 || from->h <= 0 || !from->data[0] || !from->data[1])
    return 0;
  int colours = from->nb_colors < 256 ? from->nb_colors : 256;
  memcpy(to->palette, from->data[1], (size_t)colours * 4);
  uint8_t *runs = malloc((size_t)from->w * from->h * 2);
  if (!runs)
    return 0;
  size_t n = 0;
  for (int y = 0; y < from->h; y++) {
    const uint8_t *row = from->data[0] + (size_t)y * from->linesize[0];
    for (int x = 0, length; x < from->w; x += length) {
      for (length = 1; length < 255 && x + length < from->w && row[x + length] == row[x]; length++) {
      }
      runs[n++] = (uint8_t)length;
      runs[n++] = row[x];
    }
  }
  uint8_t *fitted = realloc(runs, n);
  to->runs = fitted ? fitted : runs;
  to->size = n;
  return 1;
}

/* Insert in order; one with the same start replaces, as after a seek. When over
 * budget, those farthest from the new one go. */
static void keep_cue(slot *to, cue fresh) {
  int at = 0;
  while (at < to->cue_count && to->cues[at].start < fresh.start)
    at++;
  if (at < to->cue_count && to->cues[at].start == fresh.start) {
    to->bytes -= cue_bytes(&to->cues[at]);
    cue_free(&to->cues[at]);
  } else {
    if (to->cue_count == to->cue_room) {
      int room = to->cue_room ? to->cue_room * 2 : 64;
      cue *grown = realloc(to->cues, (size_t)room * sizeof *grown);
      if (!grown) {
        cue_free(&fresh);
        return;
      }
      to->cues = grown;
      to->cue_room = room;
    }
    memmove(to->cues + at + 1, to->cues + at, (size_t)(to->cue_count - at) * sizeof *to->cues);
    to->cue_count++;
  }
  to->cues[at] = fresh;
  to->bytes += cue_bytes(&fresh);
  while (!to->whole && to->bytes > WINDOW_BYTES && to->cue_count > 1) {
    int far = fresh.start - to->cues[0].start > to->cues[to->cue_count - 1].start - fresh.start
                  ? 0
                  : to->cue_count - 1;
    to->bytes -= cue_bytes(&to->cues[far]);
    cue_free(&to->cues[far]);
    memmove(to->cues + far, to->cues + far + 1, (size_t)(--to->cue_count - far) * sizeof *to->cues);
  }
}

/* 1 if the new cue is what should be showing at `showing`. */
static int feed_pictures(lf_subs *s, slot *to, const AVSubtitle *sub, long long pts,
                         long long duration, double showing) {
  cue fresh = {.start = pts + sub->start_display_time,
               .end = LLONG_MAX,
               /* DVB without a display definition is in PAL coordinates. */
               .canvas_width = to->codec->width > 0 ? to->codec->width : 720,
               .canvas_height = to->codec->height > 0 ? to->codec->height : 576};
  if (sub->end_display_time != UINT32_MAX && sub->end_display_time > sub->start_display_time)
    fresh.end = pts + sub->end_display_time;
  else if (duration > 0 && sub->num_rects)
    fresh.end = fresh.start + duration;
  fresh.patches = sub->num_rects ? calloc(sub->num_rects, sizeof *fresh.patches) : NULL;
  for (unsigned r = 0; fresh.patches && r < sub->num_rects; r++)
    if (sub->rects[r]->type == SUBTITLE_BITMAP && patch_copy(&fresh.patches[fresh.count], sub->rects[r]))
      fresh.count++;
  int covers = showing * 1000 >= fresh.start && showing * 1000 < fresh.end;
  pthread_mutex_lock(&s->lock);
  if (to->whole && to->bytes + cue_bytes(&fresh) > FILE_BYTES)
    cue_free(&fresh); /* the end is lost, not the beginning */
  else
    keep_cue(to, fresh);
  pthread_mutex_unlock(&s->lock);
  return covers;
}

int lf_subs_feed(lf_subs *s, int i, const AVPacket *pkt, double showing) {
  slot *to = slot_at(s, i);
  if (!to->codec || pkt->pts == AV_NOPTS_VALUE)
    return 0;
  AVSubtitle sub;
  int got = 0, covers = 0;
  /* The decoder is only ever used by the demux thread. */
  if (avcodec_decode_subtitle2(to->codec, &sub, &got, pkt) < 0 || !got)
    return 0;
  double tb = av_q2d(to->codec->pkt_timebase);
  long long pts = llround(pkt->pts * tb * 1000);
  long long start = pts + sub.start_display_time;
  long long duration = llround(pkt->duration * tb * 1000);
  if (!to->track) {
    covers = feed_pictures(s, to, &sub, pts, duration, showing);
    avsubtitle_free(&sub);
    return covers;
  }
  if (duration <= 0)
    duration = sub.end_display_time != UINT32_MAX && sub.end_display_time > sub.start_display_time
                   ? sub.end_display_time - sub.start_display_time
                   : 5000;
  pthread_mutex_lock(&s->lock);
  for (unsigned r = 0; r < sub.num_rects; r++) {
    const char *event = sub.rects[r]->ass;
    if (!event)
      continue;
    int before = to->track->n_events;
    ass_process_chunk(to->track, event, (int)strlen(event), start, duration);
    if (to->track->n_events > before)
      drop_repeat(to);
    covers |= showing * 1000 >= start && showing * 1000 < start + duration;
  }
  pthread_mutex_unlock(&s->lock);
  avsubtitle_free(&sub);
  return covers;
}

/* ponytail: read whole, before playback starts; a slow server delays the first
 * picture. Move to a thread of its own if that is ever felt. */
/* Every line of the file's one subtitle stream. */
static void load_lines(lf_subs *s, int i, AVFormatContext *fmt, AVPacket *pkt) {
  if (fmt->nb_streams && fmt->streams[0]->codecpar->codec_type == AVMEDIA_TYPE_SUBTITLE) {
    lf_subs_open(s, i, fmt->streams[0]->codecpar, fmt->streams[0]->time_base);
    slot_at(s, i)->whole = 1;
    while (av_read_frame(fmt, pkt) >= 0) {
      if (pkt->stream_index == 0)
        lf_subs_feed(s, i, pkt, 0);
      av_packet_unref(pkt);
    }
  }
}

void lf_subs_load(lf_subs *s, int i, struct lf_net *net, const char *url, AVIOInterruptCB interrupt) {
  AVFormatContext *fmt = avformat_alloc_context();
  AVDictionary *options = NULL;
  AVPacket *pkt = av_packet_alloc();
  if (!fmt || !pkt)
    goto done;
  fmt->interrupt_callback = interrupt;
  if (lf_net_attach(net, fmt, &options) != LF_OK)
    goto done;
  if (avformat_open_input(&fmt, url, NULL, &options) < 0) /* frees fmt on failure */
    goto done;
  load_lines(s, i, fmt, pkt);
done:
  av_dict_free(&options);
  av_packet_free(&pkt);
  avformat_close_input(&fmt);
}

typedef struct {
  const uint8_t *data;
  size_t left;
} memory;

static int read_memory(void *opaque, uint8_t *to, int size) {
  memory *from = opaque;
  size_t n = from->left < (size_t)size ? from->left : (size_t)size;
  if (!n)
    return AVERROR_EOF;
  memcpy(to, from->data, n);
  from->data += n;
  from->left -= n;
  return (int)n;
}

int lf_subs_load_text(lf_subs *s, int i, const uint8_t *data, size_t size) {
  memory from = {data, size};
  AVFormatContext *fmt = avformat_alloc_context();
  AVPacket *pkt = av_packet_alloc();
  uint8_t *buffer = av_malloc(4096);
  AVIOContext *io = buffer ? avio_alloc_context(buffer, 4096, 0, &from, read_memory, NULL, NULL) : NULL;
  AVDictionary *options = NULL;
  /* The text comes from outside: no format that could name other files. */
  av_dict_set(&options, "format_whitelist", "srt,ass,webvtt", 0);
  if (fmt && pkt && io) {
    fmt->pb = io;
    if (avformat_open_input(&fmt, NULL, NULL, &options) >= 0) /* frees fmt on failure */
      load_lines(s, i, fmt, pkt);
  }
  av_dict_free(&options);
  av_packet_free(&pkt);
  avformat_close_input(&fmt);
  if (io)
    av_freep(&io->buffer);
  else
    av_free(buffer);
  avio_context_free(&io);
  return slot_at(s, i)->codec != NULL;
}

/* libass gives coverage maps in one colour each, inside the frame. */
static void blend(uint8_t *rgb, int width, const ASS_Image *image) {
  int opacity = 255 - (int)(image->color & 0xff);
  int colour[3] = {(int)(image->color >> 24), (int)(image->color >> 16 & 0xff),
                   (int)(image->color >> 8 & 0xff)};
  for (int y = 0; y < image->h; y++) {
    const uint8_t *cover = image->bitmap + (size_t)y * image->stride;
    uint8_t *to = rgb + 3 * ((size_t)(image->dst_y + y) * width + image->dst_x);
    for (int x = 0; x < image->w; x++, to += 3) {
      int k = cover[x] * opacity / 255;
      for (int c = 0; c < 3; c++)
        to[c] = (uint8_t)((to[c] * (255 - k) + colour[c] * k) / 255);
    }
  }
}

/* One source pixel into a premultiplied sum, by the share of it covered. */
static void take(const uint8_t *pixels, const patch *p, int x, int y, double share, double sum[4]) {
  uint32_t c = p->palette[pixels[(size_t)y * p->w + x]];
  double a = (c >> 24) / 255.0 * share;
  sum[0] += (c >> 16 & 0xff) * a;
  sum[1] += (c >> 8 & 0xff) * a;
  sum[2] += (c & 0xff) * a;
  sum[3] += a;
}

/* Scale by (sx, sy) onto the picture, each target pixel the average of the
 * source area it covers. */
static void draw_patch(const patch *p, double sx, double sy, double ox, double oy, uint8_t *rgb,
                       int width, int height) {
  uint8_t *pixels = malloc((size_t)p->w * p->h);
  if (!pixels)
    return;
  for (size_t i = 0, n = 0; i + 1 < p->size; i += 2) {
    memset(pixels + n, p->runs[i + 1], p->runs[i]);
    n += p->runs[i];
  }
  /* Where the patch lands, pushed back inside if the picture is smaller than
   * the canvas. */
  double px = fmax(0, fmin(ox + p->x * sx, width - p->w * sx));
  double py = fmax(0, fmin(oy + p->y * sy, height - p->h * sy));
  int left = (int)floor(px), right = (int)fmin(width, ceil(px + p->w * sx));
  int top = (int)floor(py), bottom = (int)fmin(height, ceil(py + p->h * sy));
  for (int y = top; y < bottom; y++) {
    double y0 = (y - py) / sy, y1 = (y + 1 - py) / sy;
    for (int x = left; x < right; x++) {
      double x0 = (x - px) / sx, x1 = (x + 1 - px) / sx, sum[4] = {0};
      for (int v = (int)fmax(0, floor(y0)); v < p->h && v < y1; v++)
        for (int u = (int)fmax(0, floor(x0)); u < p->w && u < x1; u++)
          take(pixels, p, u, v,
               (fmin(x1, u + 1) - fmax(x0, u)) * (fmin(y1, v + 1) - fmax(y0, v)), sum);
      double area = (x1 - x0) * (y1 - y0), clear = 1 - sum[3] / area;
      uint8_t *to = rgb + 3 * ((size_t)y * width + x);
      for (int c = 0; c < 3; c++)
        to[c] = (uint8_t)fmin(255, to[c] * clear + sum[c] / area + 0.5);
    }
  }
  free(pixels);
}

static void draw_cues(const slot *from, long long at, uint8_t *rgb, int width, int height) {
  const cue *now = NULL;
  for (int i = 0; i < from->cue_count && from->cues[i].start <= at; i++)
    now = &from->cues[i];
  if (!now || at >= now->end)
    return;
  double sx = (double)width / now->canvas_width, sy = (double)height / now->canvas_height;
  /* PGS pixels are square and its canvas may be the uncropped 16:9 frame: one
   * scale, centred. DVD and DVB stretch with their (anamorphic) picture. */
  if (from->codec->codec_id == AV_CODEC_ID_HDMV_PGS_SUBTITLE)
    sx = sy = fmax(sx, sy);
  double ox = (width - now->canvas_width * sx) / 2, oy = (height - now->canvas_height * sy) / 2;
  for (int i = 0; i < now->count; i++)
    draw_patch(&now->patches[i], sx, sy, ox, oy, rgb, width, height);
}

void lf_subs_draw(lf_subs *s, int i, double seconds, uint8_t *rgb, int width, int height) {
  pthread_mutex_lock(&s->lock);
  ASS_Track *track = s->slots[i]->track;
  /* The half millisecond keeps a line that starts with this picture. */
  long long at = (long long)(seconds * 1000 + 0.5);
  s->slots[i]->drawn_at = at;
  if (!track)
    draw_cues(s->slots[i], at, rgb, width, height);
  if (track && !s->renderer && (s->renderer = ass_renderer_init(s->library)))
    ass_set_fonts(s->renderer, NULL, "sans-serif", ASS_FONTPROVIDER_AUTODETECT, NULL, 1);
  if (track && s->renderer) {
    ass_set_frame_size(s->renderer, width, height);
    ass_set_storage_size(s->renderer, width, height);
    for (ASS_Image *image = ass_render_frame(s->renderer, track, at, NULL);
         image; image = image->next)
      blend(rgb, width, image);
  }
  pthread_mutex_unlock(&s->lock);
}

static int on_screen(const slot *from, const ASS_Event *line) {
  return line->Start <= from->drawn_at && from->drawn_at < line->Start + line->Duration;
}

/* Room for a note on every event there is. */
static int take_notes(slot *of) {
  int events = of->track->n_events;
  if (events <= of->note_room)
    return 1;
  note *grown = realloc(of->notes, (size_t)events * sizeof *grown);
  if (!grown)
    return 0;
  memset(grown + of->note_room, 0, (size_t)(events - of->note_room) * sizeof *grown);
  of->notes = grown;
  of->note_room = events;
  return 1;
}

int lf_subs_next(lf_subs *s, int i, double now, double ahead, lf_line *out) {
  long long from = (long long)(now * 1000), until = (long long)((now + ahead) * 1000);
  int found = -1;
  pthread_mutex_lock(&s->lock);
  slot *of = i < s->count ? s->slots[i] : NULL;
  if (of && of->track && take_notes(of)) {
    const ASS_Event *events = of->track->events;
    for (int n = 0; n < of->track->n_events; n++) {
      const ASS_Event *line = &events[n];
      if (of->notes[n].asked || line->Start > until || line->Start + line->Duration <= from ||
          on_screen(of, line) || !line->Text || strlen(line->Text) >= sizeof out->text)
        continue;
      if (found < 0 || line->Start < events[found].Start)
        found = n;
    }
    if (found >= 0) {
      of->notes[found].asked = 1;
      out->index = found;
      out->start = events[found].Start / 1000.0;
      out->end = (events[found].Start + events[found].Duration) / 1000.0;
      memcpy(out->text, events[found].Text, strlen(events[found].Text) + 1);
    }
  }
  pthread_mutex_unlock(&s->lock);
  return found >= 0;
}

void lf_subs_replace(lf_subs *s, int i, int n, const char *text) {
  pthread_mutex_lock(&s->lock);
  slot *of = i < s->count ? s->slots[i] : NULL;
  if (of && of->track && n < of->note_room && n < of->track->n_events && of->notes[n].asked &&
      !of->notes[n].original && !on_screen(of, &of->track->events[n])) {
    char *copy = strdup(text); /* libass frees it with the event */
    if (copy) {
      of->notes[n].original = of->track->events[n].Text;
      of->track->events[n].Text = copy;
    }
  }
  pthread_mutex_unlock(&s->lock);
}

int lf_subs_current(lf_subs *s, int i, lf_line *out) {
  size_t used = 0;
  pthread_mutex_lock(&s->lock);
  const slot *of = i < s->count ? s->slots[i] : NULL;
  for (int n = 0; of && of->track && n < of->track->n_events; n++) {
    const ASS_Event *line = &of->track->events[n];
    size_t length = line->Text ? strlen(line->Text) : 0;
    if (!length || !on_screen(of, line) || used + length + 2 > sizeof out->text)
      continue;
    double start = line->Start / 1000.0, end = (line->Start + line->Duration) / 1000.0;
    out->start = used && out->start < start ? out->start : start;
    out->end = used && out->end > end ? out->end : end;
    if (used)
      out->text[used++] = '\n';
    memcpy(out->text + used, line->Text, length + 1);
    used += length;
  }
  pthread_mutex_unlock(&s->lock);
  return used > 0;
}
