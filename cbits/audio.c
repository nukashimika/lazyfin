/* Audio pipeline: queue -> decode -> float 48 kHz in the output's layout ->
 * atempo -> gain -> PulseAudio (or nothing). Owner `audio`.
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
#define MAX_CHANNELS 8
#define BUFFER_SECONDS 0.1
#define STALL_SECONDS 5.0
#define PROBE_SECONDS 1.0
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
  AVChannelLayout layout; /* of everything from the resampler on */
  int channels;
  size_t frame_bytes;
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

/* Stereo unless the sink has more. */
static void set_layout(lf_audio *a, uint64_t mask) {
  av_channel_layout_uninit(&a->layout);
  av_channel_layout_from_mask(&a->layout, mask);
  a->channels = a->layout.nb_channels;
  a->frame_bytes = (size_t)a->channels * sizeof(float);
}

/* The positions both sides have a name for, in FFmpeg's order. */
static const struct {
  uint64_t av;
  pa_channel_position_t pa;
} positions[] = {
    {AV_CH_FRONT_LEFT, PA_CHANNEL_POSITION_FRONT_LEFT},
    {AV_CH_FRONT_RIGHT, PA_CHANNEL_POSITION_FRONT_RIGHT},
    {AV_CH_FRONT_CENTER, PA_CHANNEL_POSITION_FRONT_CENTER},
    {AV_CH_LOW_FREQUENCY, PA_CHANNEL_POSITION_LFE},
    {AV_CH_BACK_LEFT, PA_CHANNEL_POSITION_REAR_LEFT},
    {AV_CH_BACK_RIGHT, PA_CHANNEL_POSITION_REAR_RIGHT},
    {AV_CH_BACK_CENTER, PA_CHANNEL_POSITION_REAR_CENTER},
    {AV_CH_SIDE_LEFT, PA_CHANNEL_POSITION_SIDE_LEFT},
    {AV_CH_SIDE_RIGHT, PA_CHANNEL_POSITION_SIDE_RIGHT},
};
#define POSITIONS (sizeof positions / sizeof *positions)

/* The sink's speakers, or 0 for "use stereo": two or fewer, or positions with
 * no meaning (the AUX channels of pro-audio devices). */
static uint64_t surround_mask(const pa_channel_map *map) {
  uint64_t mask = 0;
  if (!map || map->channels <= 2 || map->channels > MAX_CHANNELS)
    return 0;
  for (int c = 0; c < map->channels; c++) {
    size_t i = 0;
    while (i < POSITIONS && positions[i].pa != map->map[c])
      i++;
    if (i == POSITIONS || (mask & positions[i].av))
      return 0;
    mask |= positions[i].av;
  }
  return mask;
}

/* A new stream, corked if asked, waited for. With PA_STREAM_FIX_CHANNELS the
 * server replaces the channel map by the sink's. */
static int stream_connect(lf_audio *a, const pa_channel_map *map, int flags, double give_up) {
  const pa_sample_spec spec = {PA_SAMPLE_FLOAT32NE, RATE, map->channels};
  const uint32_t none = (uint32_t)-1;
  const pa_buffer_attr attr = {
      .maxlength = none, .tlength = (uint32_t)((size_t)(RATE * BUFFER_SECONDS) * map->channels * sizeof(float)),
      .prebuf = none, .minreq = none, .fragsize = none};
  a->stream = pa_stream_new(a->context, "playback", &spec, map);
  if (!a->stream || pa_stream_connect_playback(a->stream, NULL, &attr, (pa_stream_flags_t)flags, NULL, NULL) < 0)
    return 0;
  while (pa_stream_get_state(a->stream) != PA_STREAM_READY) {
    if (!device_alive(a) || now() > give_up || atomic_load(&a->quit))
      return 0;
    turn(a, 10);
  }
  return 1;
}

static void stream_drop(lf_audio *a) {
  pa_stream_disconnect(a->stream);
  pa_stream_unref(a->stream);
  a->stream = NULL;
}

static void device_open(lf_audio *a) {
  double give_up = now() + STALL_SECONDS;
  pa_channel_map map;
  uint64_t mask = 0;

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
  /* A silent stream that is never started, to learn the sink's speakers.
   * Without an answer we play stereo. */
  pa_channel_map_init_stereo(&map);
  if (stream_connect(a, &map, PA_STREAM_FIX_CHANNELS | PA_STREAM_START_CORKED, now() + PROBE_SECONDS))
    mask = surround_mask(pa_stream_get_channel_map(a->stream));
  if (a->stream)
    stream_drop(a);
  if (!device_alive(a) || atomic_load(&a->quit))
    goto fail;
  give_up = now() + STALL_SECONDS;
  if (mask) {
    set_layout(a, mask);
    int c = 0;
    for (size_t i = 0; i < POSITIONS; i++)
      if (mask & positions[i].av)
        map.map[c++] = positions[i].pa;
    map.channels = (uint8_t)c;
  }
  a->corked = atomic_load(&a->paused);
  /* Not PA_STREAM_ADJUST_LATENCY: with it, PipeWire 1.6 takes data at 0.6 of
   * the rate after a cork, until the next flush. */
  if (!stream_connect(a, &map,
                      PA_STREAM_INTERPOLATE_TIMING |
                          PA_STREAM_AUTO_TIMING_UPDATE | (a->corked ? PA_STREAM_START_CORKED : 0),
                      give_up))
    goto fail;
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
  return bytes == (size_t)-1 ? 0 : bytes / a->frame_bytes;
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
  float *from = a->pending + a->channels * a->pending_at;
  double gain = atomic_load(&a->muted) ? 0 : pow(atomic_load(&a->volume) / 100.0, 3);
  for (size_t i = 0; i < a->channels * n; i++)
    from[i] = (float)fmax(-1, fmin(1, from[i] * gain));
  if (a->null_output) {
    a->null_end = fmax(a->null_end, now()) + n / (double)RATE;
  } else if (pa_stream_write(a->stream, from, n * a->frame_bytes, NULL, 0, PA_SEEK_RELATIVE) < 0) {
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
  set_layout(a, AV_CH_LAYOUT_STEREO);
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
  av_channel_layout_uninit(&a->layout);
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
