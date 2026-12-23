/* Audio pipeline: queue -> decode -> float 48 kHz in the output's layout ->
 * atempo. Owner `audio`.
 *
 * No thread and no device: the caller pulls with lf_audio_read, which does the
 * decoding, and reports back what has been heard (lf_pcm_* in
 * lazyfin_engine.h). The controls and the queries only touch atomics.
 */
#include "lazyfin_engine.h"
#include "lf_internal.h"

#include <libavfilter/avfilter.h>
#include <libavfilter/buffersink.h>
#include <libavfilter/buffersrc.h>
#include <libavutil/opt.h>
#include <libswresample/swresample.h>

#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define RATE LF_PCM_RATE
#define MAX_CHANNELS LF_PCM_MAX_CHANNELS
#define GAP_SECONDS 0.05    /* smaller timestamp jitter is left alone */
#define MAX_GAP_SECONDS 600 /* beyond this the timestamps are not believed */

struct lf_audio {
  lf_queue *in;
  lf_clock *clock;
  atomic_int paused, muted, volume, failed, lost;
  _Atomic double speed;
  atomic_llong drained; /* serial, or -1 */

  /* Below: the reading thread only. */
  int decoder_failed;
  AVChannelLayout layout; /* of everything from the resampler on */
  int channels;
  size_t frame_bytes;

  unsigned serial;
  AVCodecContext *codec;
  AVRational time_base;
  SwrContext *swr;
  int in_rate, in_format;
  AVChannelLayout in_layout;
  AVFilterGraph *graph;
  AVFilterContext *source, *sink;
  double graph_speed;
  AVFrame *frame, *filtered;

  float *pending; /* frames not yet handed out */
  size_t pending_size, pending_at, pending_len;
  double skip_until;
  double in_end;    /* media time where the next input is expected; NAN: any */
  double media_end; /* media time at the end of pending */
  double out_speed; /* tempo of what is in pending */
  double unclocked; /* when to stop waiting for someone to set the clock; 0: not waiting */
  int have_output;  /* something of this serial reached pending */
  int draining;     /* EOF seen; nothing more will be appended */
  lf_item held;     /* popped, not yet due (no sound only) */
  int holding;
};

static double now(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}

static void nap(int ms) {
  struct timespec t = {0, ms * 1000000L};
  nanosleep(&t, NULL);
}

/* ---- Layout ------------------------------------------------------------- */

/* The speakers SDL3 assumes for a channel count, in its order. FFmpeg's default
 * layout is the same except for four and five channels. */
static void set_layout(lf_audio *a, int channels) {
  av_channel_layout_uninit(&a->layout);
  if (channels == 4)
    av_channel_layout_from_mask(&a->layout, AV_CH_LAYOUT_QUAD);
  else if (channels == 5)
    av_channel_layout_from_mask(&a->layout, AV_CH_LAYOUT_QUAD | AV_CH_LOW_FREQUENCY);
  else
    av_channel_layout_default(&a->layout, channels);
  a->channels = channels;
  a->frame_bytes = (size_t)channels * sizeof(float);
}

/* ---- Pipeline ----------------------------------------------------------- */

static void graph_free(lf_audio *a) {
  avfilter_graph_free(&a->graph);
  a->source = a->sink = NULL;
}

static void stream_close(lf_audio *a) {
  avcodec_free_context(&a->codec);
  swr_free(&a->swr);
  av_channel_layout_uninit(&a->in_layout);
  graph_free(a);
  a->in_rate = 0;
}

/* Forget everything made from older items. */
static void reset(lf_audio *a, unsigned serial) {
  a->serial = serial;
  if (a->codec)
    avcodec_flush_buffers(a->codec);
  swr_free(&a->swr);
  a->in_rate = 0;
  graph_free(a);
  a->pending_len = a->pending_at = 0;
  a->in_end = a->media_end = NAN;
  a->skip_until = 0;
  a->unclocked = 0;
  a->have_output = a->draining = 0;
  atomic_store(&a->drained, -1);
  if (a->holding)
    lf_item_free(&a->held);
  a->holding = 0;
}

static float *pending_space(lf_audio *a, size_t frames) {
  if (a->pending_at) {
    memmove(a->pending, a->pending + a->channels * a->pending_at, a->pending_len * a->frame_bytes);
    a->pending_at = 0;
  }
  if (a->pending_len + frames > a->pending_size) {
    size_t size = (a->pending_len + frames) * 2;
    float *p = realloc(a->pending, size * a->frame_bytes);
    if (!p)
      return NULL;
    a->pending = p;
    a->pending_size = size;
  }
  return a->pending + a->channels * a->pending_len;
}

static void append(lf_audio *a, const float *samples, size_t frames) {
  float *to = pending_space(a, frames);
  if (!to)
    return;
  memcpy(to, samples, frames * a->frame_bytes);
  a->pending_len += frames;
  a->have_output = 1;
}

/* abuffer -> atempo [-> atempo] -> abuffersink; atempo goes down to 0.5 only. */
static int graph_open(lf_audio *a, double speed) {
  char chain[128], layout[128], format[256];
  AVFilterInOut *in = avfilter_inout_alloc(), *out = avfilter_inout_alloc();
  int ok = 0;
  graph_free(a);
  a->graph = avfilter_graph_alloc();
  if (!a->graph || !in || !out || av_channel_layout_describe(&a->layout, layout, sizeof layout) < 0)
    goto done;
  snprintf(format, sizeof format, "sample_rate=48000:sample_fmt=flt:channel_layout=%s:time_base=1/48000", layout);
  if (avfilter_graph_create_filter(&a->source, avfilter_get_by_name("abuffer"), "in",
                                   format, NULL, a->graph) < 0 ||
      avfilter_graph_create_filter(&a->sink, avfilter_get_by_name("abuffersink"), "out",
                                   NULL, NULL, a->graph) < 0)
    goto done;
  if (speed < 0.5)
    snprintf(chain, sizeof chain, "atempo=0.5,atempo=%f,aformat=sample_fmts=flt", speed / 0.5);
  else
    snprintf(chain, sizeof chain, "atempo=%f,aformat=sample_fmts=flt", speed);
  *out = (AVFilterInOut){av_strdup("in"), a->source, 0, NULL};
  *in = (AVFilterInOut){av_strdup("out"), a->sink, 0, NULL};
  ok = avfilter_graph_parse_ptr(a->graph, chain, &in, &out, NULL) >= 0 &&
       avfilter_graph_config(a->graph, NULL) >= 0;
  a->graph_speed = speed;
done:
  avfilter_inout_free(&in);
  avfilter_inout_free(&out);
  if (!ok)
    graph_free(a);
  return ok;
}

/* Take what atempo has ready. */
static void graph_drain(lf_audio *a) {
  while (av_buffersink_get_frame(a->sink, a->filtered) >= 0) {
    a->out_speed = a->graph_speed;
    append(a, (const float *)a->filtered->data[0], (size_t)a->filtered->nb_samples);
    a->media_end += a->filtered->nb_samples / (double)RATE * a->graph_speed;
    av_frame_unref(a->filtered);
  }
}

/* One run of converted samples ending at media time `end`. */
static void stretch(lf_audio *a, const float *samples, size_t frames, double end) {
  double speed = atomic_load(&a->speed);
  if (speed != 1 && (!a->graph || a->graph_speed != speed)) {
    /* What an old graph still held is dropped: tens of milliseconds. */
    if (graph_open(a, speed))
      a->media_end = end - frames / (double)RATE;
  }
  if (speed == 1 || !a->graph) {
    graph_free(a);
    a->out_speed = 1;
    append(a, samples, frames);
    a->media_end = end;
    return;
  }
  AVFrame *f = av_frame_alloc();
  if (!f)
    return;
  f->format = AV_SAMPLE_FMT_FLT;
  f->sample_rate = RATE;
  f->nb_samples = (int)frames;
  if (av_channel_layout_copy(&f->ch_layout, &a->layout) >= 0 && av_frame_get_buffer(f, 0) >= 0) {
    memcpy(f->data[0], samples, frames * a->frame_bytes);
    if (av_buffersrc_add_frame(a->source, f) >= 0)
      graph_drain(a);
  }
  av_frame_free(&f);
}

static void silence(lf_audio *a, double from, double seconds) {
  static const float quiet[MAX_CHANNELS * 4800];
  size_t left = (size_t)(seconds * RATE);
  while (left) {
    size_t n = left < 4800 ? left : 4800;
    left -= n;
    stretch(a, quiet, n, from + seconds - left / (double)RATE);
  }
}

static int resampler(lf_audio *a, const AVFrame *f) {
  AVChannelLayout from = {0};
  if (a->swr && f->sample_rate == a->in_rate && f->format == a->in_format &&
      !av_channel_layout_compare(&f->ch_layout, &a->in_layout))
    return 1;
  swr_free(&a->swr);
  if (f->ch_layout.order == AV_CHANNEL_ORDER_UNSPEC)
    av_channel_layout_default(&from, f->ch_layout.nb_channels);
  else if (av_channel_layout_copy(&from, &f->ch_layout) < 0)
    return 0;
  int ok = swr_alloc_set_opts2(&a->swr, &a->layout, AV_SAMPLE_FMT_FLT, RATE, &from,
                               f->format, f->sample_rate, 0, NULL) >= 0 &&
           swr_init(a->swr) >= 0 &&
           av_channel_layout_copy(&a->in_layout, &f->ch_layout) >= 0;
  av_channel_layout_uninit(&from);
  a->in_rate = f->sample_rate;
  a->in_format = f->format;
  if (!ok)
    swr_free(&a->swr);
  return ok;
}

/* Resample one decoded frame, trim it to the seek target, fill any gap before
 * it and pass it on. */
static void convert(lf_audio *a, const AVFrame *f) {
  if (f->sample_rate <= 0 || !resampler(a, f))
    return;
  int64_t ts = f->best_effort_timestamp;
  double start = ts != AV_NOPTS_VALUE ? ts * av_q2d(a->time_base)
                 : isnan(a->in_end)   ? a->skip_until
                                      : a->in_end;
  double end = start + f->nb_samples / (double)f->sample_rate;
  start -= (double)swr_get_delay(a->swr, f->sample_rate) / f->sample_rate;

  int room = swr_get_out_samples(a->swr, f->nb_samples);
  float *out = room > 0 ? malloc((size_t)room * a->frame_bytes) : NULL;
  if (!out)
    return;
  uint8_t *planes[] = {(uint8_t *)out};
  int n = swr_convert(a->swr, planes, room, (const uint8_t **)f->extended_data, f->nb_samples);
  if (n > 0) {
    end = start + n / (double)RATE;
    size_t skip = 0;
    if (start < a->skip_until)
      skip = (size_t)fmin((a->skip_until - start) * RATE, n);
    if (skip < (size_t)n) {
      double expected = isnan(a->in_end) ? a->skip_until : a->in_end;
      double first = start + skip / (double)RATE;
      if (first - expected > GAP_SECONDS && first - expected < MAX_GAP_SECONDS)
        silence(a, expected, first - expected);
      stretch(a, out + a->channels * skip, (size_t)n - skip, end);
      a->in_end = end;
    }
  }
  free(out);
}

static void decode(lf_audio *a, const AVPacket *pkt) {
  if (!a->codec)
    return;
  /* A damaged packet is skipped. */
  if (avcodec_send_packet(a->codec, pkt) < 0 && pkt)
    return;
  while (avcodec_receive_frame(a->codec, a->frame) >= 0) {
    convert(a, a->frame);
    av_frame_unref(a->frame);
  }
}

static void stream_open(lf_audio *a, const lf_item *item) {
  stream_close(a);
  const AVCodec *codec = item->par ? avcodec_find_decoder(item->par->codec_id) : NULL;
  if (codec)
    a->codec = avcodec_alloc_context3(codec);
  a->time_base = item->time_base;
  if (a->codec && avcodec_parameters_to_context(a->codec, item->par) >= 0) {
    a->codec->pkt_timebase = item->time_base;
    if (avcodec_open2(a->codec, codec, NULL) >= 0) {
      a->decoder_failed = 0;
      return;
    }
  }
  avcodec_free_context(&a->codec);
  a->decoder_failed = 1;
}

static void consume(lf_audio *a, lf_item *item) {
  a->skip_until = fmax(a->skip_until, item->skip_until);
  switch (item->kind) {
  case LF_ITEM_STREAM:
    stream_open(a, item);
    break;
  case LF_ITEM_PACKET:
    a->draining = 0;
    atomic_store(&a->drained, -1);
    if (!atomic_load(&a->failed))
      decode(a, item->pkt);
    break;
  case LF_ITEM_EOF:
    decode(a, NULL);
    if (a->codec)
      avcodec_flush_buffers(a->codec); /* a later seek may follow */
    if (a->graph && av_buffersrc_add_frame(a->source, NULL) >= 0)
      graph_drain(a);
    graph_free(a);
    a->draining = 1;
    break;
  }
  lf_item_free(item);
}

static void set_failed(lf_audio *a) {
  atomic_store(&a->failed, a->decoder_failed || atomic_load(&a->lost));
}

/* Without output, keep the queue about a second ahead of the picture. After a
 * seek or a failed decoder the clock may not be set yet; give the video side or
 * the engine a second to do it before discarding unpaced. */
static int due(lf_audio *a, const lf_item *item) {
  if (!atomic_load(&a->failed) || item->kind != LF_ITEM_PACKET ||
      item->pkt->pts == AV_NOPTS_VALUE)
    return 1;
  double t = lf_clock_get(a->clock, a->serial);
  if (!isnan(t))
    return item->pkt->pts * av_q2d(item->time_base) < t + 1;
  if (!a->unclocked)
    a->unclocked = now() + 1;
  return now() > a->unclocked;
}

/* Consume at most one item, waiting at most ms for it. LF_ERR_STOPPED: the
 * queue was aborted. 1: something may have changed. 0: nothing yet. */
static int feed(lf_audio *a, int ms) {
  if (!a->holding) {
    int r = lf_queue_pop(a->in, &a->held, ms);
    if (r != 1)
      return r;
    a->holding = 1;
  }
  if (a->held.serial != a->serial) {
    a->holding = 0;
    if (a->held.serial != lf_queue_serial(a->in)) { /* stale */
      lf_item_free(&a->held);
      return 1;
    }
    reset(a, a->held.serial);
    a->holding = 1;
  }
  if (!due(a, &a->held)) {
    nap(ms);
    return 0;
  }
  a->holding = 0;
  consume(a, &a->held);
  set_failed(a);
  if (atomic_load(&a->failed))
    a->pending_len = a->pending_at = 0;
  return 1;
}

/* ---- Interface ---------------------------------------------------------- */

lf_audio *lf_audio_open(lf_queue *in, lf_clock *clock) {
  lf_audio *a = calloc(1, sizeof *a);
  if (!a)
    return NULL;
  a->in = in;
  a->clock = clock;
  a->volume = 100;
  set_layout(a, 2);
  a->speed = 1;
  a->out_speed = 1;
  a->drained = -1;
  a->in_end = a->media_end = NAN;
  a->serial = lf_queue_serial(in);
  a->frame = av_frame_alloc();
  a->filtered = av_frame_alloc();
  if (!a->frame || !a->filtered) {
    lf_audio_close(a);
    return NULL;
  }
  return a;
}

void lf_audio_close(lf_audio *a) {
  if (!a)
    return;
  if (a->holding)
    lf_item_free(&a->held);
  stream_close(a);
  av_frame_free(&a->frame);
  av_frame_free(&a->filtered);
  av_channel_layout_uninit(&a->layout);
  free(a->pending);
  free(a);
}

int lf_audio_read(lf_audio *a, float *out, int max_frames, int channels,
                  lf_pcm *chunk, int timeout_ms) {
  *chunk = (lf_pcm){0};
  if (channels < 1 || channels > MAX_CHANNELS)
    return LF_ERR_ARGUMENT;
  if (channels != a->channels) {
    /* What was made for the old layout is dropped. */
    free(a->pending);
    a->pending = NULL;
    a->pending_size = a->pending_at = a->pending_len = 0;
    swr_free(&a->swr);
    graph_free(a);
    set_layout(a, channels);
  }

  double give_up = now() + timeout_ms / 1000.0;
  int result = LF_OK;
  for (;;) {
    unsigned serial = lf_queue_serial(a->in);
    if (serial != a->serial)
      reset(a, serial);
    set_failed(a);
    if (atomic_load(&a->failed))
      a->pending_len = a->pending_at = 0;
    if (a->pending_len)
      break;
    double left = give_up - now();
    /* Short waits, so that a seek is noticed. */
    int r = feed(a, left > 0.005 ? 5 : left > 0 ? (int)(left * 1000) : 0);
    if (r == LF_ERR_STOPPED) {
      result = LF_ERR_STOPPED;
      break;
    }
    /* Discarding is cheap: take all that is due, however short the wait, or a
     * caller that reads rarely lets the queue fill and stall the demuxer. */
    if (a->pending_len || (now() >= give_up && !(r == 1 && atomic_load(&a->failed))))
      break;
  }

  size_t n = max_frames > 0 ? (size_t)max_frames : 0;
  if (n > a->pending_len)
    n = a->pending_len;
  if (n) {
    memcpy(out, a->pending + a->channels * a->pending_at, n * a->frame_bytes);
    a->pending_at += n;
    a->pending_len -= n;
  }

  chunk->serial = a->serial;
  chunk->paused = atomic_load(&a->paused);
  chunk->volume = atomic_load(&a->volume);
  chunk->muted = atomic_load(&a->muted);
  chunk->frames = (int)n;
  chunk->eof = a->draining && !a->pending_len;
  chunk->speed = a->have_output ? a->out_speed : atomic_load(&a->speed);
  chunk->end = a->have_output
                   ? a->media_end - a->pending_len / (double)RATE * a->out_speed
                   : a->skip_until;
  return result;
}

void lf_audio_heard(lf_audio *a, unsigned serial, double pts, double speed,
                    double horizon) {
  if (atomic_load(&a->failed) || serial != a->serial || serial != lf_queue_serial(a->in))
    return;
  lf_clock_set(a->clock, serial, pts, speed, horizon);
}

void lf_audio_set_drained(lf_audio *a, unsigned serial) {
  if (!a->draining || serial != a->serial || serial != lf_queue_serial(a->in))
    return;
  atomic_store(&a->drained, serial);
  /* Nothing more to hear: the rest of the picture runs on its own. */
  if (!atomic_load(&a->failed))
    lf_clock_set(a->clock, serial, a->have_output ? a->media_end : a->skip_until,
                 atomic_load(&a->speed), INFINITY);
}

void lf_audio_set_lost(lf_audio *a) {
  atomic_store(&a->lost, 1);
  atomic_store(&a->failed, 1);
}

/* Start afresh from where the picture is: what the decoder and tempo held is
 * stale, and the next audio is padded up to with silence. */
void lf_audio_set_found(lf_audio *a) {
  if (!atomic_exchange(&a->lost, 0))
    return;
  set_failed(a);
  if (atomic_load(&a->failed))
    return;
  if (a->codec)
    avcodec_flush_buffers(a->codec);
  swr_free(&a->swr);
  graph_free(a);
  a->pending_len = a->pending_at = 0;
  a->have_output = 0;
  a->in_end = a->media_end = NAN;
  a->unclocked = 0;
  double t = lf_clock_get(a->clock, a->serial);
  if (!isnan(t))
    a->skip_until = t;
}

void lf_audio_set_paused(lf_audio *a, int paused) {
  atomic_store(&a->paused, !!paused);
  lf_clock_set_paused(a->clock, paused);
}

void lf_audio_set_volume(lf_audio *a, int percent) {
  atomic_store(&a->volume, percent < 0 ? 0 : percent > 100 ? 100 : percent);
}

void lf_audio_set_muted(lf_audio *a, int muted) { atomic_store(&a->muted, !!muted); }

void lf_audio_set_speed(lf_audio *a, double speed) {
  atomic_store(&a->speed, fmin(4, fmax(0.25, speed)));
}

int lf_audio_drained(lf_audio *a, unsigned serial) {
  return atomic_load(&a->drained) == (long long)serial;
}

int lf_audio_failed(lf_audio *a) { return atomic_load(&a->failed); }
