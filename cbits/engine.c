/* Public API, control and the demux thread. */
#include "video_priv.h"
#include "lf_net.h"

#include <libavutil/avstring.h>
#include <libavutil/display.h>
#include <libavutil/mem.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <malloc.h>

#define QUEUE_BYTES (64 * 1024 * 1024)
#define FETCH_TRIES 3
#define STALL_SECONDS 30
#define STREAMS 64

double lf_now(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}

static void lock(lf_engine *e) { pthread_mutex_lock(&e->lock); }
static void unlock(lf_engine *e) { pthread_mutex_unlock(&e->lock); }
static void news(lf_engine *e) { pthread_cond_broadcast(&e->changed); }

static void pause_briefly(void) {
  struct timespec t = {0, 10 * 1000000L};
  nanosleep(&t, NULL);
}

int lf_sound(lf_engine *e) {
  return e->audio && e->has_audio && !lf_audio_failed(e->audio);
}

/* The media time now, within the media. */
static double position(lf_engine *e) {
  double at = e->position;
  if (e->state == LF_PLAYING && !e->seek_pending) {
    double t = lf_clock_get(e->clock, e->serial);
    if (!isnan(t))
      at = e->played = t;
  }
  if (e->duration >= 0 && at > e->duration)
    at = e->duration;
  return at > 0 ? at : 0;
}

/* With the lock held. Buffering holds picture and sound as a pause does. */
static void hold(lf_engine *e) {
  int paused = e->paused || e->buffering;
  lf_clock_set_paused(e->clock, paused);
  if (e->audio)
    lf_audio_set_paused(e->audio, paused);
}

static void end(lf_engine *e, int reason) {
  if (e->state == LF_ENDED)
    return;
  position(e); /* note how far playing got */
  /* Short of the end the place is what was played, not where a seek that never
   * loaded was aimed. */
  e->position = reason == LF_END_FINISHED && e->duration >= 0 ? e->duration : e->played;
  e->state = LF_ENDED;
  e->end_reason = reason;
  news(e);
}

void lf_fail(lf_engine *e, const char *message) {
  if (e->state == LF_ENDED)
    return;
  snprintf(e->error, sizeof e->error, "%s",
           lf_net_tls_failed(e->net) ? "Certificate rejected or TLS handshake failed" : message);
  end(e, LF_END_FAILED);
}

void lf_drop_pictures(lf_engine *e) {
  while (e->count) {
    av_frame_free(&e->ring[e->head].frame);
    e->head = (e->head + 1) % LF_PICTURES;
    e->count--;
  }
}

void lf_check_finished(lf_engine *e) {
  if (e->state != LF_PLAYING || e->paused || e->seek_pending || e->read_all != e->serial)
    return;
  if (e->has_video && (e->decoded_all != e->serial || e->count))
    return;
  if (lf_sound(e) && !lf_audio_drained(e->audio, e->serial))
    return;
  if (e->cut_short)
    lf_fail(e, "The stream ended early");
  else
    end(e, LF_END_FINISHED);
}

/* Seconds and packets a queue holds; 0 for a stream that is not decoded. */
static int queued(lf_queue *q, int decoded, double *seconds) {
  int items = 0;
  size_t bytes;
  *seconds = 0;
  if (decoded)
    lf_queue_stats(q, &items, &bytes, seconds);
  return items;
}

/* With the lock held. A network slower than the media: once a decoder has run
 * out and nothing much is left for the other, hold until the queues are as full
 * as the demuxer fills them. Not for a file on disk or a live stream, which
 * arrives no faster than it plays. */
static void check_buffering(lf_engine *e) {
  int audio = e->has_audio && e->audio;
  double vs, as;
  int vn = queued(e->vq, e->has_video, &vs), an = queued(e->aq, audio, &as);
  int may = e->state == LF_PLAYING && !e->paused && !e->seek_pending &&
            e->read_all != e->serial && e->duration >= 0 &&
            strncmp(e->url, "file:", 5);
  int now;
  if (!e->buffering)
    /* Not before playing has begun: empty queues are how it starts. */
    now = may && !isnan(lf_clock_get(e->clock, e->serial)) &&
          ((audio && !an) || (e->has_video && !vn && !e->count)) &&
          (!audio || (as < 1 && an < 60)) && (!e->has_video || (vs < 1 && vn < 60));
  else {
    int video_full = !e->has_video || (vn >= 32 && (vs >= 2 || vn >= 200));
    int audio_full = !audio || (an >= 32 && (as >= 2 || an >= 200));
    /* Twice that in one alone: the other track has ended or is sparse. */
    now = may && !(video_full && audio_full) && vs < 4 && as < 4;
  }
  if (now != e->buffering) {
    e->buffering = now;
    hold(e);
    news(e);
  }
}

/* With the lock held. A network that goes quiet, or so nearly quiet that the
 * queues do not fill again in STALL_SECONDS, ends the playback: FFmpeg would
 * reconnect for ever. A live stream is never ahead, so there any packet counts. */
static void check_stalled(lf_engine *e) {
  double seconds;
  int dry = !queued(e->vq, e->has_video, &seconds) &&
            !queued(e->aq, e->has_audio && e->audio, &seconds);
  int waiting =
      e->state != LF_ENDED && !e->paused && strncmp(e->url, "file:", 5) &&
      e->read_all != e->serial &&
      (e->state == LF_OPENING || e->buffering || e->seek_pending ||
       (dry && (e->duration < 0 || isnan(lf_clock_get(e->clock, e->serial)))));
  if (!waiting)
    e->waiting_since = 0;
  else if (!e->waiting_since)
    e->waiting_since = lf_now();
  else if (lf_now() - e->waiting_since > STALL_SECONDS)
    lf_fail(e, "The stream stalled");
}

/* ---- Demux -------------------------------------------------------------- */

static int interrupted(void *arg) {
  return atomic_load(&((lf_engine *)arg)->stop);
}

static void failed_with(lf_engine *e, const char *what, int err) {
  char why[AV_ERROR_MAX_STRING_SIZE] = "", message[160];
  av_strerror(err, why, sizeof why);
  snprintf(message, sizeof message, "%s: %s", what, why);
  lock(e);
  lf_fail(e, message);
  unlock(e);
}

static void copy_tag(char *to, size_t size, const AVDictionary *from, const char *key) {
  const AVDictionaryEntry *entry = av_dict_get(from, key, NULL, 0);
  av_strlcpy(to, entry ? entry->value : "", size);
}

typedef struct input {
  AVFormatContext *fmt;
  int video, audio; /* stream indexes, -1: none */
  double origin;    /* media time zero, in the container's seconds */
  double reached;   /* the latest packet end seen */
  unsigned failures; /* fetches that had failed by the last seek */
  /* HLS, per stream: the last packet passed on, and what a retry has to skip. */
  int64_t last[STREAMS], floor[STREAMS];
  int tries;        /* at the fetch that fails at failed_at */
  double failed_at; /* what had been reached then */
} input;

/* After a seek nothing has been passed on. */
static void forget(input *in) {
  for (int i = 0; i < STREAMS; i++)
    in->last[i] = in->floor[i] = INT64_MIN;
  in->tries = 0;
  in->failed_at = -INFINITY;
}

static int is_hls(const input *in) { return !strcmp(in->fmt->iformat->name, "hls"); }

/* The stream of the nth audio track, counting from 1 in container order. */
static int audio_stream(const AVFormatContext *fmt, int id) {
  for (unsigned i = 0; i < fmt->nb_streams; i++)
    if (fmt->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_AUDIO && --id == 0)
      return (int)i;
  return -1;
}

/* The first video stream that is not cover art. */
static int video_stream(const AVFormatContext *fmt) {
  for (unsigned i = 0; i < fmt->nb_streams; i++)
    if (fmt->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_VIDEO &&
        !(fmt->streams[i]->disposition & AV_DISPOSITION_ATTACHED_PIC))
      return (int)i;
  return -1;
}

static int quarter_turns(const AVCodecParameters *par) {
  const AVPacketSideData *side = av_packet_side_data_get(
      par->coded_side_data, par->nb_coded_side_data, AV_PKT_DATA_DISPLAYMATRIX);
  if (!side)
    return 0;
  double anticlockwise = av_display_rotation_get((const int32_t *)side->data);
  if (isnan(anticlockwise))
    return 0;
  return ((int)lround(-anticlockwise / 90) % 4 + 4) % 4;
}

/* With the lock held, once the tracks are there. */
static void select_subtitle(lf_engine *e, int id) {
  int ids = 0;
  for (int i = 0; i < e->track_count; i++)
    if (e->tracks[i].kind == LF_SUBTITLE) {
      e->tracks[i].selected = e->tracks[i].id == id;
      ids = e->tracks[i].id;
    }
  e->subtitle = id <= ids ? id : 0;
  e->tracks_revision++;
  e->redraw = 1;
  news(e);
}

static int is_font(const AVStream *s) {
  const AVDictionaryEntry *type = av_dict_get(s->metadata, "mimetype", NULL, 0);
  return s->codecpar->codec_id == AV_CODEC_ID_TTF || s->codecpar->codec_id == AV_CODEC_ID_OTF ||
         (type && strstr(type->value, "font"));
}

/* Open the embedded text tracks, their fonts and the external files. */
static lf_subs *open_subtitles(lf_engine *e, AVFormatContext *fmt, int embedded) {
  lf_subs *subs = lf_subs_new(embedded + e->external_count);
  if (!subs || e->audio_only)
    return subs;
  int slot = 0;
  for (unsigned i = 0; i < fmt->nb_streams; i++) {
    const AVStream *s = fmt->streams[i];
    if (s->codecpar->codec_type == AVMEDIA_TYPE_SUBTITLE)
      lf_subs_open(subs, slot++, s->codecpar, s->time_base);
    else if (s->codecpar->codec_type == AVMEDIA_TYPE_ATTACHMENT && is_font(s) &&
             s->codecpar->extradata_size > 0) {
      const AVDictionaryEntry *name = av_dict_get(s->metadata, "filename", NULL, 0);
      lf_subs_font(subs, name ? name->value : "font", s->codecpar->extradata, s->codecpar->extradata_size);
    }
  }
  for (int i = 0; i < e->external_count; i++)
    lf_subs_load(subs, embedded + i, e->net, e->external[i].url,
                 (AVIOInterruptCB){interrupted, e});
  return subs;
}

/* Publish tracks, chapters and duration. */
static int describe(lf_engine *e, input *in) {
  AVFormatContext *fmt = in->fmt;
  lf_track *tracks = calloc(fmt->nb_streams + (size_t)e->external_count + 1, sizeof *tracks);
  double *chapters = calloc(fmt->nb_chapters + 1, sizeof *chapters);
  if (!tracks || !chapters) {
    free(tracks);
    free(chapters);
    return LF_ERR_MEMORY;
  }
  int count = 0, audios = 0, subtitles = 0, preferred = 0;
  for (unsigned i = 0; i < fmt->nb_streams; i++) {
    const AVStream *s = fmt->streams[i];
    int audio = s->codecpar->codec_type == AVMEDIA_TYPE_AUDIO;
    if (!audio && s->codecpar->codec_type != AVMEDIA_TYPE_SUBTITLE)
      continue;
    lf_track *t = &tracks[count++];
    t->id = audio ? ++audios : ++subtitles;
    t->kind = audio ? LF_AUDIO : LF_SUBTITLE;
    t->selected = (int)i == in->audio;
    copy_tag(t->title, sizeof t->title, s->metadata, "title");
    copy_tag(t->language, sizeof t->language, s->metadata, "language");
    av_strlcpy(t->codec, avcodec_get_name(s->codecpar->codec_id), sizeof t->codec);
    if (!audio && !preferred && s->disposition & (AV_DISPOSITION_DEFAULT | AV_DISPOSITION_FORCED))
      preferred = t->id;
  }
  int embedded = subtitles;
  for (int i = 0; i < e->external_count; i++) {
    lf_track *t = &tracks[count++];
    t->id = ++subtitles;
    t->kind = LF_SUBTITLE;
    av_strlcpy(t->title, e->external[i].title ? e->external[i].title : "", sizeof t->title);
    av_strlcpy(t->language, e->external[i].language ? e->external[i].language : "", sizeof t->language);
  }
  lf_subs *subs = open_subtitles(e, fmt, embedded);
  if (!subs) {
    free(tracks);
    free(chapters);
    return LF_ERR_MEMORY;
  }
  for (unsigned i = 0; i < fmt->nb_chapters; i++)
    chapters[i] = fmt->chapters[i]->start * av_q2d(fmt->chapters[i]->time_base) - in->origin;

  lock(e);
  e->tracks = tracks;
  e->track_count = count;
  e->subs = subs;
  e->embedded_subtitles = embedded;
  select_subtitle(e, e->subtitle < 0 ? preferred : e->subtitle);
  e->chapters = chapters;
  e->chapter_count = (int)fmt->nb_chapters;
  e->duration = fmt->duration == AV_NOPTS_VALUE ? -1 : (double)fmt->duration / AV_TIME_BASE;
  e->has_video = in->video >= 0;
  e->has_audio = in->audio >= 0;
  e->rotation = in->video >= 0 ? quarter_turns(fmt->streams[in->video]->codecpar) : 0;
  unlock(e);
  return LF_OK;
}

/* Tell a decoder which stream follows. */
static int announce(lf_queue *q, const AVStream *stream, double skip_until) {
  lf_item item = {.kind = LF_ITEM_STREAM, .time_base = stream->time_base, .skip_until = skip_until};
  item.par = avcodec_parameters_alloc();
  if (!item.par || avcodec_parameters_copy(item.par, stream->codecpar) < 0) {
    lf_item_free(&item);
    return LF_ERR_MEMORY;
  }
  /* Decoders want the frame rate the container knows. */
  item.par->framerate = stream->avg_frame_rate;
  return lf_queue_push(q, item);
}

static void announce_all(lf_engine *e, input *in, double skip_until) {
  if (in->video >= 0)
    announce(e->vq, in->fmt->streams[in->video], skip_until);
  if (in->audio >= 0 && e->audio)
    announce(e->aq, in->fmt->streams[in->audio], skip_until);
}

static int open_input(lf_engine *e, input *in) {
  AVDictionary *options = NULL;
  in->fmt = avformat_alloc_context();
  if (!in->fmt)
    return AVERROR(ENOMEM);
  in->fmt->interrupt_callback = (AVIOInterruptCB){interrupted, e};
  if (lf_net_attach(e->net, in->fmt, &options) != LF_OK) {
    av_dict_free(&options);
    avformat_free_context(in->fmt);
    in->fmt = NULL;
    return AVERROR(ENOMEM);
  }
  int err = avformat_open_input(&in->fmt, e->url, NULL, &options); /* frees fmt on failure */
  av_dict_free(&options);
  if (err < 0)
    return err;
  return avformat_find_stream_info(in->fmt, NULL);
}

/* Serve a seek or a track change: one path for both. */
static void serve_seek(lf_engine *e, input *in) {
  lock(e);
  double target = e->seek_target;
  int track = e->track_pending;
  e->seek_pending = 0;
  e->track_pending = -1;
  if (e->duration >= 0 && target > e->duration)
    target = e->duration;
  if (target < 0)
    target = 0;
  unsigned serial = ++e->serial;
  e->position = target;
  e->buffering = 0;
  hold(e);
  if (track >= 0) {
    in->audio = track ? audio_stream(in->fmt, track) : -1;
    e->has_audio = in->audio >= 0;
    for (int i = 0; i < e->track_count; i++)
      if (e->tracks[i].kind == LF_AUDIO)
        e->tracks[i].selected = e->tracks[i].id == track;
    e->tracks_revision++;
  }
  lf_drop_pictures(e);
  lf_queue_flush(e->vq, serial);
  lf_queue_flush(e->aq, serial);
  news(e);
  unlock(e);

  int64_t ts = (int64_t)((target + in->origin) * AV_TIME_BASE);
  /* Failing leaves us where we were; decoders then discard up to the target. */
  in->failures = lf_net_failures(e->net);
  forget(in);
  in->reached = target; /* what was read further on says nothing about here */
  av_seek_frame(in->fmt, -1, ts, AVSEEK_FLAG_BACKWARD);
  announce_all(e, in, target);
}

static int enough(lf_queue *q, size_t *total) {
  int items;
  size_t bytes;
  double seconds;
  lf_queue_stats(q, &items, &bytes, &seconds);
  *total += bytes;
  return items >= 32 && (seconds >= 2 || items >= 200);
}

static int queues_full(lf_engine *e, const input *in) {
  size_t total = 0;
  int video = in->video >= 0, audio = in->audio >= 0 && e->audio;
  int video_enough = enough(e->vq, &total), audio_enough = enough(e->aq, &total);
  return total >= QUEUE_BYTES ||
         ((video || audio) && (!video || video_enough) && (!audio || audio_enough));
}

/* Rebase the packet to media time zero and hand it to its decoder. */
static void route(lf_engine *e, input *in, AVPacket *pkt, double skip_until) {
  const AVStream *s = in->fmt->streams[pkt->stream_index];
  int64_t origin = (int64_t)llround(in->origin / av_q2d(s->time_base));
  if (pkt->pts != AV_NOPTS_VALUE)
    pkt->pts -= origin;
  if (pkt->dts != AV_NOPTS_VALUE)
    pkt->dts -= origin;
  if (pkt->pts != AV_NOPTS_VALUE) {
    double reached = (pkt->pts + pkt->duration) * av_q2d(s->time_base);
    if (reached > in->reached)
      in->reached = reached;
  }
  if (s->codecpar->codec_type == AVMEDIA_TYPE_SUBTITLE && !e->audio_only) {
    int slot = 0;
    for (int i = 0; i < pkt->stream_index; i++)
      slot += in->fmt->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_SUBTITLE;
    lock(e);
    double showing = e->current_pts;
    unlock(e);
    /* A line for the picture already up: show it, paused or not. */
    if (slot < e->embedded_subtitles && lf_subs_feed(e->subs, slot, pkt, showing)) {
      lock(e);
      if (e->subtitle == slot + 1) {
        e->redraw = 1;
        news(e);
      }
      unlock(e);
    }
    return;
  }
  lf_queue *q = pkt->stream_index == in->video   ? e->vq
                : pkt->stream_index == in->audio && e->audio ? e->aq
                                                             : NULL;
  if (!q)
    return;
  if (e->duration < 0) {
    lock(e);
    e->waiting_since = 0;
    unlock(e);
  }
  lf_item item = {.kind = LF_ITEM_PACKET, .time_base = s->time_base, .skip_until = skip_until};
  item.pkt = av_packet_alloc();
  if (!item.pkt)
    return;
  av_packet_move_ref(item.pkt, pkt);
  lf_queue_push(q, item);
}

static void exhausted(lf_engine *e, input *in, double skip_until, int err) {
  lf_item eof = {.kind = LF_ITEM_EOF, .skip_until = skip_until};
  if (in->video >= 0)
    lf_queue_push(e->vq, eof);
  if (in->audio >= 0 && e->audio)
    lf_queue_push(e->aq, eof);
  lock(e);
  e->read_all = e->serial;
  /* A cut file reads as a normal end; only its duration tells. */
  double slack = fmin(5, e->duration * 0.1);
  /* HLS skips a segment it cannot open and still ends normally. */
  e->cut_short = err != AVERROR_EOF || lf_net_failures(e->net) != in->failures ||
                 (e->duration > 0 && in->reached < e->duration - slack &&
                  /* A guess from the bitrate (VBR without an index) proves nothing. */
                  in->fmt->duration_estimation_method != AVFMT_DURATION_FROM_BITRATE);
  news(e);
  unlock(e);
}

/* 1 if the wait ran out, 0 if there is something else to do. */
static int back_off(lf_engine *e, int tries) {
  double until = lf_now() + (1 << tries);
  while (lf_now() < until) {
    lock(e);
    int other = e->seek_pending || e->state == LF_ENDED;
    unlock(e);
    if (other || atomic_load(&e->stop))
      return 0;
    pause_briefly();
  }
  return 1;
}

/* A piece of an HLS stream did not arrive and FFmpeg would play on past it. Go
 * back to just before and read again, leaving what is queued to play; give up
 * after FETCH_TRIES at the same place. */
static void refetch(lf_engine *e, input *in, double skip_until) {
  if (in->reached > in->failed_at + 0.5)
    in->tries = 0;
  in->failed_at = in->reached;
  if (in->tries == FETCH_TRIES) {
    exhausted(e, in, skip_until, AVERROR(EIO));
    return;
  }
  if (!back_off(e, in->tries))
    return;
  in->tries++;
  in->failures = lf_net_failures(e->net);
  memcpy(in->floor, in->last, sizeof in->floor);
  /* A second early: the parser may still hold the last packet before the gap. */
  double at = fmax(in->reached - 1, 0) + in->origin;
  av_seek_frame(in->fmt, -1, (int64_t)(at * AV_TIME_BASE), AVSEEK_FLAG_BACKWARD);
}

/* HLS skips a segment it cannot get while opening, too. */
static int open_whole(lf_engine *e, input *in) {
  for (int tries = 0;; tries++) {
    unsigned failures = lf_net_failures(e->net);
    int err = open_input(e, in);
    if (err < 0 || !is_hls(in) || lf_net_failures(e->net) == failures)
      return err;
    if (tries == FETCH_TRIES || !back_off(e, tries))
      return AVERROR(EIO);
    avformat_close_input(&in->fmt);
  }
}

static void *demux(void *arg) {
  lf_engine *e = arg;
  input in = {.video = -1, .audio = -1};
  AVPacket *pkt = av_packet_alloc();
  forget(&in);
  int err = pkt ? open_whole(e, &in) : AVERROR(ENOMEM);
  if (err < 0) {
    failed_with(e, "Cannot open", err);
    goto done;
  }
  in.origin = in.fmt->start_time == AV_NOPTS_VALUE ? 0 : (double)in.fmt->start_time / AV_TIME_BASE;
  in.video = e->audio_only ? -1 : video_stream(in.fmt);
  in.audio = e->want_audio > 0 ? audio_stream(in.fmt, e->want_audio) : -1;
  if (in.audio < 0)
    in.audio = av_find_best_stream(in.fmt, AVMEDIA_TYPE_AUDIO, -1, in.video, NULL, 0);
  if (in.audio < 0)
    in.audio = -1;
  if (in.video < 0 && in.audio < 0) {
    failed_with(e, "Nothing to play", AVERROR_STREAM_NOT_FOUND);
    goto done;
  }
  if (describe(e, &in) != LF_OK) {
    failed_with(e, "Cannot open", AVERROR(ENOMEM));
    goto done;
  }

  double skip_until = 0;
  /* A subtitle file that would not open says nothing about the media. */
  in.failures = lf_net_failures(e->net);
  lock(e);
  int resume = e->start > 0 && !e->seek_pending;
  if (resume) {
    e->seek_pending = 1;
    e->seek_target = e->start;
  }
  if (e->state == LF_OPENING)
    e->state = LF_PLAYING;
  int seek = e->seek_pending;
  unlock(e);
  if (!seek)
    announce_all(e, &in, 0);

  while (!atomic_load(&e->stop)) {
    lock(e);
    seek = e->seek_pending;
    skip_until = seek ? e->seek_target : skip_until;
    int over = e->read_all == e->serial;
    int ended = e->state == LF_ENDED;
    unlock(e);
    if (ended)
      break;
    if (seek) {
      serve_seek(e, &in);
      continue;
    }
    if (over || queues_full(e, &in)) {
      pause_briefly();
      continue;
    }
    err = av_read_frame(in.fmt, pkt);
    /* A live stream cannot be gone back in. */
    if (is_hls(&in) && e->duration >= 0 && lf_net_failures(e->net) != in.failures) {
      if (err >= 0)
        av_packet_unref(pkt);
      if (!atomic_load(&e->stop))
        refetch(e, &in, skip_until);
      continue;
    }
    if (err == AVERROR(EAGAIN)) {
      pause_briefly();
    } else if (err < 0) {
      if (!atomic_load(&e->stop))
        exhausted(e, &in, skip_until, err);
    } else {
      int i = pkt->stream_index;
      if (i < STREAMS && pkt->dts != AV_NOPTS_VALUE) {
        if (pkt->dts <= in.floor[i]) {
          av_packet_unref(pkt);
          continue;
        }
        in.last[i] = pkt->dts;
      }
      route(e, &in, pkt, skip_until);
      av_packet_unref(pkt);
    }
  }
done:
  av_packet_free(&pkt);
  avformat_close_input(&in.fmt);
  return NULL;
}

/* ---- Interface ---------------------------------------------------------- */

static double clamp_speed(double speed) {
  return speed >= 0.25 ? fmin(speed, 4) : speed > 0 ? 0.25 : 1;
}

static int clamp_volume(int percent) {
  return percent < 0 ? 0 : percent > 100 ? 100 : percent;
}

/* A path may hold a colon; say that it is a path. */
static char *location(const char *url) {
  return strstr(url, "://") ? av_strdup(url) : av_asprintf("file:%s", url);
}

static int copy_sources(lf_engine *e, const lf_config *c) {
  e->external = calloc((size_t)c->subtitle_count, sizeof *e->external);
  if (!e->external)
    return LF_ERR_MEMORY;
  e->external_count = c->subtitle_count;
  for (int i = 0; i < c->subtitle_count; i++) {
    const lf_subtitle_source *from = &c->subtitles[i];
    lf_subtitle_source *to = &e->external[i];
    to->url = location(from->url ? from->url : "");
    to->title = from->title ? av_strdup(from->title) : NULL;
    to->language = from->language ? av_strdup(from->language) : NULL;
    if (!to->url)
      return LF_ERR_MEMORY;
  }
  return LF_OK;
}

static void wipe(char *secret) {
  if (secret)
    explicit_bzero(secret, strlen(secret));
  av_free(secret);
}

lf_engine *lf_open(const lf_config *c, int *error) {
  *error = LF_ERR_ARGUMENT;
  if (!c || !c->url || (c->auth_header && strpbrk(c->auth_header, "\r\n")))
    return NULL;
  *error = LF_ERR_MEMORY;
  lf_engine *e = calloc(1, sizeof *e);
  if (!e)
    return NULL;
  pthread_condattr_t attr;
  pthread_condattr_init(&attr);
  pthread_condattr_setclock(&attr, CLOCK_MONOTONIC);
  pthread_mutex_init(&e->lock, NULL);
  pthread_cond_init(&e->changed, &attr);
  pthread_condattr_destroy(&attr);

  e->url = location(c->url);
  e->audio_only = c->audio_only;
  e->want_hardware = c->hardware_decode;
  e->want_audio = c->audio_track;
  e->start = e->position = e->played = c->start > 0 ? c->start : 0;
  e->duration = -1;
  e->paused = !!c->paused;
  e->muted = !!c->muted;
  e->volume = clamp_volume(c->volume);
  e->speed = clamp_speed(c->speed);
  e->serial = 1;
  e->track_pending = -1;
  e->subtitle = c->subtitle_track < 0 ? -1 : c->subtitle_track;
  e->box_width = c->video_width;
  e->box_height = c->video_height;
  e->vq = lf_queue_new();
  e->aq = lf_queue_new();
  e->clock = lf_clock_new();
  e->current = av_frame_alloc();
  e->net = e->url ? lf_net_new(e->url, c->auth_header) : NULL;
  if (!e->url || !e->vq || !e->aq || !e->clock || !e->current || !e->net)
    goto fail;
  if (c->subtitle_count > 0 && copy_sources(e, c) != LF_OK)
    goto fail;
  lf_queue_flush(e->vq, e->serial);
  lf_queue_flush(e->aq, e->serial);
  lf_clock_set_paused(e->clock, e->paused);
  /* NULL: play on without sound. */
  e->audio = lf_audio_open(e->aq, e->clock);
  if (e->audio) {
    lf_audio_set_paused(e->audio, e->paused);
    lf_audio_set_volume(e->audio, e->volume);
    lf_audio_set_muted(e->audio, e->muted);
    lf_audio_set_speed(e->audio, e->speed);
  }

  *error = LF_ERR_THREAD;
  if (pthread_create(&e->decode, NULL, lf_video_decode, e) != 0)
    goto fail;
  e->decode_started = 1;
  if (pthread_create(&e->demux, NULL, demux, e) != 0)
    goto fail;
  e->demux_started = 1;
  *error = LF_OK;
  return e;
fail:
  lf_close(e);
  return NULL;
}

void lf_stop(lf_engine *e) {
  lock(e);
  end(e, LF_END_STOPPED);
  atomic_store(&e->stop, 1);
  news(e);
  unlock(e);
  if (e->vq)
    lf_queue_abort(e->vq);
  if (e->aq)
    lf_queue_abort(e->aq);
}

void lf_close(lf_engine *e) {
  if (!e)
    return;
  lf_stop(e);
  if (e->demux_started)
    pthread_join(e->demux, NULL);
  if (e->decode_started)
    pthread_join(e->decode, NULL);
  if (e->audio)
    lf_audio_close(e->audio);
  lf_drop_pictures(e);
  av_frame_free(&e->current);
  sws_freeContext(e->sws);
  avfilter_graph_free(&e->graph);
  av_buffer_unref(&e->vulkan);
  av_free(e->scaled);
  av_free(e->spare);
  for (int i = 0; i < LF_PICTURES; i++)
    av_free(e->ring[i].rgb);
  lf_queue_free(e->vq);
  lf_queue_free(e->aq);
  lf_clock_free(e->clock);
  lf_subs_free(e->subs);
  lf_net_free(e->net);
  wipe(e->url);
  for (int i = 0; i < e->external_count; i++) {
    wipe((char *)e->external[i].url);
    av_free((char *)e->external[i].title);
    av_free((char *)e->external[i].language);
  }
  free(e->external);
  free(e->tracks);
  free(e->chapters);
  pthread_cond_destroy(&e->changed);
  pthread_mutex_destroy(&e->lock);
  free(e);
  /* glibc keeps what the decoders freed: reopening grew memory by 85 MB in ten
   * minutes while the heap in use stayed near 30 MB. */
  malloc_trim(0);
}

void lf_get_status(lf_engine *e, lf_status *out) {
  memset(out, 0, sizeof *out);
  lock(e);
  check_buffering(e);
  check_stalled(e);
  lf_check_finished(e);
  out->buffering = e->buffering;
  out->state = e->state;
  out->end_reason = e->end_reason;
  out->position = e->seek_pending && e->state != LF_ENDED ? e->seek_target : position(e);
  out->duration = e->duration;
  out->paused = e->paused;
  out->speed = e->speed;
  out->volume = e->volume;
  out->muted = e->muted;
  out->hardware = e->hardware;
  out->audio_failed = e->has_audio && !lf_sound(e);
  out->tracks_revision = e->tracks_revision;
  memcpy(out->error, e->error, sizeof out->error);
  unlock(e);
}

int lf_tracks(lf_engine *e, lf_track *out, int max) {
  lock(e);
  int count = e->track_count;
  if (max > 0 && count > 0)
    memcpy(out, e->tracks, (size_t)(count < max ? count : max) * sizeof *out);
  unlock(e);
  return count;
}

int lf_chapters(lf_engine *e, double *starts, int max) {
  lock(e);
  int count = e->chapter_count;
  if (max > 0 && count > 0)
    memcpy(starts, e->chapters, (size_t)(count < max ? count : max) * sizeof *starts);
  unlock(e);
  return count;
}

/* With the lock held. */
static void want(lf_engine *e, double target) {
  if (e->duration >= 0 && target > e->duration)
    target = e->duration;
  e->seek_target = target > 0 ? target : 0;
  e->seek_pending = 1;
  news(e);
}

void lf_seek(lf_engine *e, double seconds, int relative) {
  lock(e);
  if (e->state != LF_ENDED && isfinite(seconds))
    want(e, !relative ? seconds : seconds + (e->seek_pending ? e->seek_target : position(e)));
  unlock(e);
}

void lf_set_paused(lf_engine *e, int paused) {
  lock(e);
  e->paused = !!paused;
  if (e->paused)
    e->buffering = 0;
  hold(e);
  news(e);
  unlock(e);
}

void lf_set_speed(lf_engine *e, double speed) {
  lock(e);
  e->speed = clamp_speed(speed);
  if (e->audio)
    lf_audio_set_speed(e->audio, e->speed);
  double t = lf_clock_get(e->clock, e->serial);
  if (!lf_sound(e) && !isnan(t))
    lf_clock_set(e->clock, e->serial, t, e->speed, INFINITY);
  news(e);
  unlock(e);
}

void lf_set_volume(lf_engine *e, int percent) {
  lock(e);
  e->volume = clamp_volume(percent);
  if (e->audio)
    lf_audio_set_volume(e->audio, e->volume);
  unlock(e);
}

void lf_set_muted(lf_engine *e, int muted) {
  lock(e);
  e->muted = !!muted;
  if (e->audio)
    lf_audio_set_muted(e->audio, e->muted);
  unlock(e);
}

/* ---- Sound: the pipeline is audio.c's, the state is ours ---------------- */

static int ended(lf_engine *e) {
  lock(e);
  int result = e->state == LF_ENDED;
  unlock(e);
  return result;
}

/* With the lock held. Once sound has failed, or with neither sound nor picture
 * to drive it, nobody reports what is heard: let the clock run, or the
 * discarding stops where the clock does and playback never ends. With video the
 * video side starts a clock that was never set. */
static void run_unheard(lf_engine *e) {
  if (e->state != LF_PLAYING || e->seek_pending || lf_sound(e) ||
      (e->has_video && !e->has_audio))
    return;
  double t = lf_clock_get(e->clock, e->serial);
  if (isnan(t) && !e->has_video)
    t = e->position;
  if (!isnan(t))
    lf_clock_set(e->clock, e->serial, t, e->speed, INFINITY);
}

int lf_pcm_read(lf_engine *e, float *out, int max_frames, int channels,
                lf_pcm *chunk, int timeout_ms) {
  *chunk = (lf_pcm){0};
  if (channels < 1 || channels > LF_PCM_MAX_CHANNELS)
    return LF_ERR_ARGUMENT;
  lock(e);
  check_buffering(e); /* often, also while the demuxer waits for the network */
  check_stalled(e);
  run_unheard(e);
  unlock(e);
  if (e->audio) {
    int result = lf_audio_read(e->audio, out, max_frames, channels, chunk, timeout_ms);
    return ended(e) ? LF_ERR_STOPPED : result;
  }
  /* No pipeline: nothing to hand out, but the caller's loop must not spin. */
  double deadline = lf_now() + timeout_ms / 1000.0;
  while (!ended(e) && lf_now() < deadline)
    pause_briefly();
  lock(e);
  chunk->serial = e->serial;
  chunk->paused = e->paused;
  chunk->volume = e->volume;
  chunk->muted = e->muted;
  chunk->speed = e->speed;
  int result = e->state == LF_ENDED ? LF_ERR_STOPPED : LF_OK;
  unlock(e);
  return result;
}

void lf_pcm_heard(lf_engine *e, unsigned serial, double pts, double speed,
                  double horizon) {
  if (e->audio)
    lf_audio_heard(e->audio, serial, pts, speed, horizon);
}

void lf_pcm_drained(lf_engine *e, unsigned serial) {
  if (!e->audio)
    return;
  lf_audio_set_drained(e->audio, serial);
  lock(e);
  lf_check_finished(e);
  unlock(e);
}

void lf_pcm_lost(lf_engine *e) {
  if (!e->audio)
    return;
  lf_audio_set_lost(e->audio);
  lock(e);
  run_unheard(e);
  news(e);
  unlock(e);
}

void lf_pcm_found(lf_engine *e) {
  if (!e->audio)
    return;
  lf_audio_set_found(e->audio);
  lock(e);
  news(e);
  unlock(e);
}

void lf_select_track(lf_engine *e, int kind, int id) {
  lock(e);
  if (kind == LF_SUBTITLE && id >= 0 && e->state != LF_ENDED) {
    if (e->subs)
      select_subtitle(e, id);
    else
      e->subtitle = id; /* applied once the tracks are known */
  }
  if (kind == LF_AUDIO && id >= 0 && e->state == LF_PLAYING) {
    e->track_pending = id;
    want(e, e->seek_pending ? e->seek_target : position(e));
  }
  unlock(e);
}

int lf_subtitle_next(lf_engine *e, double ahead, lf_line *out) {
  lock(e);
  lf_subs *subs = e->state == LF_PLAYING ? e->subs : NULL;
  int subtitle = e->subtitle;
  double now = e->seek_pending ? e->seek_target : position(e);
  unlock(e);
  if (!subs || subtitle <= 0 || !lf_subs_next(subs, subtitle - 1, now, ahead, out))
    return 0;
  out->track = subtitle;
  return 1;
}

int lf_subtitle_current(lf_engine *e, lf_line *out) {
  lock(e);
  lf_subs *subs = e->subs;
  int subtitle = e->subtitle;
  unlock(e);
  return subs && subtitle > 0 && lf_subs_current(subs, subtitle - 1, out);
}

void lf_subtitle_replace(lf_engine *e, int track, int index, const char *text) {
  lock(e);
  lf_subs *subs = e->subs;
  unlock(e);
  if (subs && track > 0 && index >= 0)
    lf_subs_replace(subs, track - 1, index, text);
}

int lf_add_subtitle(lf_engine *e, const char *text, size_t size, const char *title,
                    const char *language) {
  lock(e);
  lf_subs *subs = e->state != LF_ENDED && !e->audio_only ? e->subs : NULL;
  int slot = 0;
  for (int i = 0; i < e->track_count; i++)
    slot += e->tracks[i].kind == LF_SUBTITLE;
  unlock(e);
  if (!subs || !lf_subs_reserve(subs, slot + 1) ||
      !lf_subs_load_text(subs, slot, (const uint8_t *)text, size))
    return 0;
  lock(e);
  lf_track *grown = realloc(e->tracks, (size_t)(e->track_count + 1) * sizeof *grown);
  if (!grown) {
    unlock(e);
    return 0;
  }
  e->tracks = grown;
  lf_track *t = &e->tracks[e->track_count++];
  *t = (lf_track){.id = slot + 1, .kind = LF_SUBTITLE};
  av_strlcpy(t->title, title ? title : "", sizeof t->title);
  av_strlcpy(t->language, language ? language : "", sizeof t->language);
  av_strlcpy(t->codec, "added", sizeof t->codec);
  select_subtitle(e, t->id);
  unlock(e);
  return t->id;
}

void lf_set_video_size(lf_engine *e, int width, int height) {
  lock(e);
  if (width != e->box_width || height != e->box_height) {
    e->box_width = width;
    e->box_height = height;
    e->redraw = 1;
    news(e);
  }
  unlock(e);
}
