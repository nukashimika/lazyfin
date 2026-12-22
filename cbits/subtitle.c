/* Text subtitles: decoded to ASS events and drawn by libass, one track each,
 * embedded and external alike. Bitmap subtitles are not drawn yet (N51). */
#include "video_priv.h"
#include "lf_net.h"

#include <ass/ass.h>
#include <libavcodec/codec_desc.h>
#include <libavutil/mem.h>
#include <stdlib.h>
#include <string.h>

typedef struct slot {
  ASS_Track *track; /* NULL: nothing to draw */
  AVCodecContext *codec;
} slot;

struct lf_subs {
  pthread_mutex_t lock; /* libass objects are not thread safe */
  ASS_Library *library;
  ASS_Renderer *renderer; /* made at first use, after the fonts are in */
  int count;
  slot slots[];
};

static void quiet(int level, const char *format, va_list args, void *data) {
  (void)level, (void)format, (void)args, (void)data;
}

lf_subs *lf_subs_new(int count) {
  lf_subs *s = calloc(1, sizeof *s + (size_t)count * sizeof *s->slots);
  if (!s)
    return NULL;
  s->count = count;
  pthread_mutex_init(&s->lock, NULL);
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
    if (s->slots[i].track)
      ass_free_track(s->slots[i].track);
    avcodec_free_context(&s->slots[i].codec);
  }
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
  if (!kind || !(kind->props & AV_CODEC_PROP_TEXT_SUB))
    return;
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
  ASS_Track *track = ass_new_track(s->library);
  if (track && c->subtitle_header)
    ass_process_codec_private(track, (const char *)c->subtitle_header, c->subtitle_header_size);
  s->slots[i] = (slot){track, c};
  pthread_mutex_unlock(&s->lock);
}

/* A seek makes the same lines arrive again, under new read orders: libass would
 * stack them. Lines already there are kept, so seeking back still shows them. */
static void drop_repeat(ASS_Track *track) {
  const ASS_Event *last = &track->events[track->n_events - 1];
  for (int i = 0; i < track->n_events - 1; i++) {
    const ASS_Event *old = &track->events[i];
    if (old->Start == last->Start && old->Duration == last->Duration && old->Layer == last->Layer &&
        old->Style == last->Style && !strcmp(old->Text, last->Text)) {
      ass_free_event(track, --track->n_events);
      return;
    }
  }
}

int lf_subs_feed(lf_subs *s, int i, const AVPacket *pkt, double showing) {
  slot *to = &s->slots[i];
  if (!to->track || pkt->pts == AV_NOPTS_VALUE)
    return 0;
  AVSubtitle sub;
  int got = 0, covers = 0;
  /* The decoder is only ever used by the demux thread. */
  if (avcodec_decode_subtitle2(to->codec, &sub, &got, pkt) < 0 || !got)
    return 0;
  double tb = av_q2d(to->codec->pkt_timebase);
  long long start = (long long)(pkt->pts * tb * 1000) + sub.start_display_time;
  long long duration = (long long)(pkt->duration * tb * 1000);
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
      drop_repeat(to->track);
    covers |= showing * 1000 >= start && showing * 1000 < start + duration;
  }
  pthread_mutex_unlock(&s->lock);
  avsubtitle_free(&sub);
  return covers;
}

/* ponytail: read whole, before playback starts; a slow server delays the first
 * picture. Move to a thread of its own if that is ever felt. */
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
  if (fmt->nb_streams && fmt->streams[0]->codecpar->codec_type == AVMEDIA_TYPE_SUBTITLE) {
    lf_subs_open(s, i, fmt->streams[0]->codecpar, fmt->streams[0]->time_base);
    while (av_read_frame(fmt, pkt) >= 0) {
      if (pkt->stream_index == 0)
        lf_subs_feed(s, i, pkt, 0);
      av_packet_unref(pkt);
    }
  }
done:
  av_dict_free(&options);
  av_packet_free(&pkt);
  avformat_close_input(&fmt);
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

void lf_subs_draw(lf_subs *s, int i, double seconds, uint8_t *rgb, int width, int height) {
  pthread_mutex_lock(&s->lock);
  ASS_Track *track = s->slots[i].track;
  if (track && !s->renderer && (s->renderer = ass_renderer_init(s->library)))
    ass_set_fonts(s->renderer, NULL, "sans-serif", ASS_FONTPROVIDER_AUTODETECT, NULL, 1);
  if (track && s->renderer) {
    ass_set_frame_size(s->renderer, width, height);
    ass_set_storage_size(s->renderer, width, height);
    /* The half millisecond keeps a line that starts with this picture. */
    for (ASS_Image *image = ass_render_frame(s->renderer, track, (long long)(seconds * 1000 + 0.5), NULL);
         image; image = image->next)
      blend(rgb, width, image);
  }
  pthread_mutex_unlock(&s->lock);
}
