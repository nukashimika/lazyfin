/* Audio pipeline: queue -> decode -> stereo float 48 kHz -> atempo -> gain ->
 * PulseAudio (or nothing). Owner `audio`.
 *
 * One thread owns everything here, the PulseAudio main loop included, and no
 * call in it blocks for more than a few milliseconds, so closing is prompt even
 * when the sound server has stalled. The controls only store atomics.
 */
#include "lazyfin_engine.h"
#include "lf_internal.h"

#include <libavfilter/avfilter.h>
#include <libavfilter/buffersink.h>
#include <libavfilter/buffersrc.h>
#include <libavutil/opt.h>
#include <libswresample/swresample.h>
#include <pulse/pulseaudio.h>

#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define RATE 48000
#define FRAME (2 * sizeof(float))
#define BUFFER_SECONDS 0.1
#define STALL_SECONDS 5.0
#define GAP_SECONDS 0.05    /* smaller timestamp jitter is left alone */
#define MAX_GAP_SECONDS 600 /* beyond this the timestamps are not believed */

struct lf_audio {
  lf_queue *in;
  lf_clock *clock;
  pthread_t thread;
  atomic_int quit, paused, muted, volume, failed;
  _Atomic double speed;
  atomic_llong drained; /* serial, or -1 */

  /* Below: the audio thread only. */
  int null_output, device_failed, decoder_failed, corked;
  pa_mainloop *loop;
  pa_context *context;
  pa_stream *stream;
  pa_operation *drain;
  double null_end;  /* null output: when what was written will have played */
  double null_left; /* and what was left of it at a pause */
  double stalled_since;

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

  float *pending; /* stereo frames waiting for the device */
  size_t pending_size, pending_at, pending_len;
  double skip_until;
  double in_end;    /* media time where the next input is expected; NAN: any */
  double media_end; /* media time at the end of pending */
  int have_output;  /* something of this serial reached pending */
  int draining;     /* EOF seen; finish what is left */
  lf_item held;     /* popped, not yet due (failed output only) */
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

/* ---- Output ------------------------------------------------------------- */

static void turn(lf_audio *a, int ms) {
  if (pa_mainloop_prepare(a->loop, ms * 1000) >= 0 && pa_mainloop_poll(a->loop) >= 0)
    pa_mainloop_dispatch(a->loop);
}

static void drain_cancel(lf_audio *a) {
  if (!a->drain)
    return;
  pa_operation_cancel(a->drain);
  pa_operation_unref(a->drain);
  a->drain = NULL;
}

static void device_close(lf_audio *a) {
  drain_cancel(a);
  if (a->stream) {
    pa_stream_disconnect(a->stream);
    pa_stream_unref(a->stream);
    a->stream = NULL;
  }
  if (a->context) {
    pa_context_disconnect(a->context);
    pa_context_unref(a->context);
    a->context = NULL;
  }
  if (a->loop) {
    pa_mainloop_free(a->loop);
    a->loop = NULL;
  }
}

static void device_fail(lf_audio *a) {
  device_close(a);
  a->device_failed = 1;
  a->pending_len = a->pending_at = 0;
}

static int device_alive(lf_audio *a) {
  return PA_CONTEXT_IS_GOOD(pa_context_get_state(a->context)) &&
         (!a->stream || PA_STREAM_IS_GOOD(pa_stream_get_state(a->stream)));
}

static void device_open(lf_audio *a) {
  const pa_sample_spec spec = {PA_SAMPLE_FLOAT32NE, RATE, 2};
  const uint32_t none = (uint32_t)-1;
  const pa_buffer_attr attr = {
      .maxlength = none, .tlength = (uint32_t)(RATE * BUFFER_SECONDS) * FRAME,
      .prebuf = none, .minreq = none, .fragsize = none};
  double give_up = now() + STALL_SECONDS;

  a->loop = pa_mainloop_new();
  if (a->loop)
    a->context = pa_context_new(pa_mainloop_get_api(a->loop), "lazyfin");
  if (!a->context || pa_context_connect(a->context, NULL, PA_CONTEXT_NOFLAGS, NULL) < 0)
    goto fail;
  while (pa_context_get_state(a->context) != PA_CONTEXT_READY) {
    if (!device_alive(a) || now() > give_up || atomic_load(&a->quit))
      goto fail;
    turn(a, 10);
  }
  a->stream = pa_stream_new(a->context, "playback", &spec, NULL);
  a->corked = atomic_load(&a->paused);
  if (!a->stream ||
      pa_stream_connect_playback(a->stream, NULL, &attr,
                                 PA_STREAM_ADJUST_LATENCY | PA_STREAM_INTERPOLATE_TIMING |
                                     PA_STREAM_AUTO_TIMING_UPDATE |
                                     (a->corked ? PA_STREAM_START_CORKED : 0),
                                 NULL, NULL) < 0)
    goto fail;
  while (pa_stream_get_state(a->stream) != PA_STREAM_READY) {
    if (!device_alive(a) || now() > give_up || atomic_load(&a->quit))
      goto fail;
    turn(a, 10);
  }
  return;
fail:
  device_fail(a);
}

/* Let a request run; nobody waits for its result. */
static void forget(pa_operation *op) {
  if (op)
    pa_operation_unref(op);
}

static void output_cork(lf_audio *a, int cork) {
  if (cork == a->corked)
    return;
  a->corked = cork;
  if (a->stream) {
    forget(pa_stream_cork(a->stream, cork, NULL, NULL));
  } else if (cork) {
    a->null_left = fmax(a->null_end - now(), 0);
  } else {
    a->null_end = now() + a->null_left;
  }
}

static void output_flush(lf_audio *a) {
  drain_cancel(a);
  if (a->stream) {
    forget(pa_stream_flush(a->stream, NULL, NULL));
    forget(pa_stream_update_timing_info(a->stream, NULL, NULL));
  }
  a->null_end = now();
  a->null_left = 0;
}

/* Frames the device will take now. */
static size_t output_room(lf_audio *a) {
  if (a->null_output) {
    double queued = fmax(a->null_end - now(), 0);
    return queued < BUFFER_SECONDS ? (size_t)((BUFFER_SECONDS - queued) * RATE) : 0;
  }
  size_t bytes = a->stream ? pa_stream_writable_size(a->stream) : 0;
  return bytes == (size_t)-1 ? 0 : bytes / FRAME;
}

/* Seconds until the last written sample is heard; < 0: not known yet. */
static double output_latency(lf_audio *a) {
  pa_usec_t usec;
  int negative;
  if (a->null_output)
    return a->corked ? a->null_left : fmax(a->null_end - now(), 0);
  if (!a->stream || pa_stream_get_latency(a->stream, &usec, &negative) < 0)
    return -1;
  return negative ? 0 : (double)usec / 1e6;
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
  output_flush(a);
  a->pending_len = a->pending_at = 0;
  a->in_end = a->media_end = NAN;
  a->skip_until = 0;
  a->have_output = a->draining = 0;
  atomic_store(&a->drained, -1);
  if (a->holding)
    lf_item_free(&a->held);
  a->holding = 0;
}

static float *pending_space(lf_audio *a, size_t frames) {
  if (a->pending_at) {
    memmove(a->pending, a->pending + 2 * a->pending_at, a->pending_len * FRAME);
    a->pending_at = 0;
  }
  if (a->pending_len + frames > a->pending_size) {
    size_t size = (a->pending_len + frames) * 2;
    float *p = realloc(a->pending, size * FRAME);
    if (!p)
      return NULL;
    a->pending = p;
    a->pending_size = size;
  }
  return a->pending + 2 * a->pending_len;
}

static void append(lf_audio *a, const float *samples, size_t frames) {
  float *to = pending_space(a, frames);
  if (!to)
    return;
  memcpy(to, samples, frames * FRAME);
  a->pending_len += frames;
  a->have_output = 1;
}

/* abuffer -> atempo [-> atempo] -> abuffersink; atempo goes down to 0.5 only. */
static int graph_open(lf_audio *a, double speed) {
  char chain[128];
  AVFilterInOut *in = avfilter_inout_alloc(), *out = avfilter_inout_alloc();
  int ok = 0;
  graph_free(a);
  a->graph = avfilter_graph_alloc();
  if (!a->graph || !in || !out)
    goto done;
  if (avfilter_graph_create_filter(&a->source, avfilter_get_by_name("abuffer"), "in",
                                   "sample_rate=48000:sample_fmt=flt:channel_layout=stereo:time_base=1/48000",
                                   NULL, a->graph) < 0 ||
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
  f->ch_layout = (AVChannelLayout)AV_CHANNEL_LAYOUT_STEREO;
  if (av_frame_get_buffer(f, 0) >= 0) {
    memcpy(f->data[0], samples, frames * FRAME);
    if (av_buffersrc_add_frame(a->source, f) >= 0)
      graph_drain(a);
  }
  av_frame_free(&f);
}

static void silence(lf_audio *a, double from, double seconds) {
  static const float quiet[2 * 4800];
  size_t left = (size_t)(seconds * RATE);
  while (left) {
    size_t n = left < 4800 ? left : 4800;
    left -= n;
    stretch(a, quiet, n, from + seconds - left / (double)RATE);
  }
}

static int resampler(lf_audio *a, const AVFrame *f) {
  const AVChannelLayout stereo = AV_CHANNEL_LAYOUT_STEREO;
  AVChannelLayout from = {0};
  if (a->swr && f->sample_rate == a->in_rate && f->format == a->in_format &&
      !av_channel_layout_compare(&f->ch_layout, &a->in_layout))
    return 1;
  swr_free(&a->swr);
  if (f->ch_layout.order == AV_CHANNEL_ORDER_UNSPEC)
    av_channel_layout_default(&from, f->ch_layout.nb_channels);
  else if (av_channel_layout_copy(&from, &f->ch_layout) < 0)
    return 0;
  int ok = swr_alloc_set_opts2(&a->swr, &stereo, AV_SAMPLE_FMT_FLT, RATE, &from,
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
  float *out = room > 0 ? malloc((size_t)room * FRAME) : NULL;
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
      stretch(a, out + 2 * skip, (size_t)n - skip, end);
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
    drain_cancel(a);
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

/* Without output, keep the queue about a second ahead of the picture. */
static int due(lf_audio *a, const lf_item *item) {
  if (!atomic_load(&a->failed) || item->kind != LF_ITEM_PACKET ||
      item->pkt->pts == AV_NOPTS_VALUE)
    return 1;
  double t = lf_clock_get(a->clock, a->serial);
  return isnan(t) || item->pkt->pts * av_q2d(item->time_base) < t + 1;
}

static void feed(lf_audio *a) {
  if (!a->holding) {
    int r = lf_queue_pop(a->in, &a->held, 5);
    if (r == LF_ERR_STOPPED)
      nap(5);
    if (r != 1)
      return;
    a->holding = 1;
  }
  if (a->held.serial != a->serial) {
    if (a->held.serial != lf_queue_serial(a->in)) { /* stale */
      lf_item_free(&a->held);
      a->holding = 0;
      return;
    }
    lf_item item = a->held;
    a->holding = 0;
    reset(a, item.serial);
    a->held = item;
    a->holding = 1;
  }
  if (!due(a, &a->held)) {
    nap(5);
    return;
  }
  a->holding = 0;
  consume(a, &a->held);
}

/* Write what the device takes and set the clock from it. */
static void play(lf_audio *a) {
  size_t n = output_room(a);
  if (n > a->pending_len)
    n = a->pending_len;
  if (!n) {
    if (!a->pending_len || a->corked || a->null_output)
      a->stalled_since = 0;
    else if (!a->stalled_since)
      a->stalled_since = now();
    else if (now() - a->stalled_since > STALL_SECONDS)
      device_fail(a);
    return;
  }
  a->stalled_since = 0;
  double speed = atomic_load(&a->speed);
  float *from = a->pending + 2 * a->pending_at;
  double gain = atomic_load(&a->muted) ? 0 : pow(atomic_load(&a->volume) / 100.0, 3);
  for (size_t i = 0; i < 2 * n; i++)
    from[i] = (float)fmax(-1, fmin(1, from[i] * gain));
  if (a->null_output) {
    a->null_end = fmax(a->null_end, now()) + n / (double)RATE;
  } else if (pa_stream_write(a->stream, from, n * FRAME, NULL, 0, PA_SEEK_RELATIVE) < 0) {
    device_fail(a);
    return;
  }
  a->pending_at += n;
  a->pending_len -= n;
  double latency = output_latency(a);
  if (latency >= 0)
    lf_clock_set(a->clock, a->serial,
                 a->media_end - (a->pending_len / (double)RATE + latency) * speed,
                 speed, latency + 0.1);
}

/* Has all that was written been heard? */
static int heard(lf_audio *a) {
  if (atomic_load(&a->failed) || !a->have_output)
    return 1;
  if (a->null_output)
    return output_latency(a) <= 0.005;
  if (!a->drain) /* also starts a stream too short to fill its prebuffer */
    a->drain = pa_stream_drain(a->stream, NULL, NULL);
  if (a->drain && pa_operation_get_state(a->drain) == PA_OPERATION_RUNNING)
    return 0;
  drain_cancel(a);
  return 1;
}

/* EOF was reached and everything is written. */
static void settle(lf_audio *a) {
  if (!heard(a))
    return;
  a->draining = 0;
  atomic_store(&a->drained, a->serial);
  /* Nothing more to hear: the rest of the picture runs on its own. */
  if (!atomic_load(&a->failed))
    lf_clock_set(a->clock, a->serial, a->have_output ? a->media_end : a->skip_until,
                 atomic_load(&a->speed), INFINITY);
}

static void *run(void *arg) {
  lf_audio *a = arg;
  if (!a->null_output)
    device_open(a);
  while (!atomic_load(&a->quit)) {
    unsigned serial = lf_queue_serial(a->in);
    if (serial != a->serial)
      reset(a, serial);
    atomic_store(&a->failed, a->device_failed || a->decoder_failed);
    output_cork(a, atomic_load(&a->paused));
    if (a->loop) {
      turn(a, 0);
      if (!device_alive(a))
        device_fail(a);
    }
    if (a->corked && !atomic_load(&a->failed)) {
      /* Still open the decoder, so that failure is known while paused. */
      if (!a->codec && !a->pending_len)
        feed(a);
      else
        nap(5);
      continue;
    }
    if (a->pending_len) {
      play(a);
      nap(5);
    } else if (a->draining) {
      settle(a);
      if (a->draining)
        nap(5);
      else
        feed(a);
    } else {
      feed(a);
    }
  }
  if (a->holding)
    lf_item_free(&a->held);
  stream_close(a);
  device_close(a);
  return NULL;
}

/* ---- Interface ---------------------------------------------------------- */

lf_audio *lf_audio_open(lf_queue *in, lf_clock *clock, int null_output) {
  lf_audio *a = calloc(1, sizeof *a);
  if (!a)
    return NULL;
  a->in = in;
  a->clock = clock;
  a->null_output = null_output;
  a->volume = 100;
  a->speed = 1;
  a->drained = -1;
  a->in_end = a->media_end = NAN;
  a->serial = lf_queue_serial(in);
  a->frame = av_frame_alloc();
  a->filtered = av_frame_alloc();
  if (!a->frame || !a->filtered || pthread_create(&a->thread, NULL, run, a) != 0) {
    av_frame_free(&a->frame);
    av_frame_free(&a->filtered);
    free(a);
    return NULL;
  }
  return a;
}

void lf_audio_close(lf_audio *a) {
  if (!a)
    return;
  atomic_store(&a->quit, 1);
  pthread_join(a->thread, NULL);
  av_frame_free(&a->frame);
  av_frame_free(&a->filtered);
  free(a->pending);
  free(a);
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
