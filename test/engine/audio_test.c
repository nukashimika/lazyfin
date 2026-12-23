/* Drives cbits/audio.c and clock.c as the engine and Playback.Audio would, with
 * no sound server. Run by audio_test.py:  audio_test CASE DIR */
#include "lazyfin_engine.h"
#include "lf_internal.h"

#include <libavformat/avformat.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static void nap(int ms) {
  struct timespec t = {ms / 1000, (ms % 1000) * 1000000L};
  nanosleep(&t, NULL);
}

static double mono(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}

static int queued(lf_queue *q) {
  int items;
  size_t bytes;
  double seconds;
  lf_queue_stats(q, &items, &bytes, &seconds);
  return items;
}

/* ---- demux -------------------------------------------------------------- */

/* Push the first audio stream of `path` from `from` seconds on, then EOF. */
static void demux(lf_queue *q, const char *path, double from) {
  AVFormatContext *f = NULL;
  if (avformat_open_input(&f, path, NULL, NULL) < 0 || avformat_find_stream_info(f, NULL) < 0) {
    fprintf(stderr, "cannot open %s\n", path);
    exit(2);
  }
  int at = av_find_best_stream(f, AVMEDIA_TYPE_AUDIO, -1, -1, NULL, 0);
  AVStream *s = f->streams[at];
  lf_item item = {.kind = LF_ITEM_STREAM, .time_base = s->time_base, .skip_until = from};
  item.par = avcodec_parameters_alloc();
  avcodec_parameters_copy(item.par, s->codecpar);
  lf_queue_push(q, item);
  if (from > 0)
    avformat_seek_file(f, -1, INT64_MIN, (int64_t)(from * AV_TIME_BASE), (int64_t)(from * AV_TIME_BASE), 0);
  AVPacket *p = av_packet_alloc();
  while (av_read_frame(f, p) >= 0) {
    if (p->stream_index == at) {
      lf_item packet = {.kind = LF_ITEM_PACKET, .time_base = s->time_base, .skip_until = from};
      packet.pkt = av_packet_clone(p);
      if (f->start_time != AV_NOPTS_VALUE && packet.pkt->pts != AV_NOPTS_VALUE) {
        int64_t zero = av_rescale_q(f->start_time, AV_TIME_BASE_Q, s->time_base);
        packet.pkt->pts -= zero;
        packet.pkt->dts -= zero;
      }
      lf_queue_push(q, packet);
    }
    av_packet_unref(p);
  }
  lf_queue_push(q, (lf_item){.kind = LF_ITEM_EOF, .time_base = s->time_base, .skip_until = from});
  av_packet_free(&p);
  avformat_close_input(&f);
}

/* ---- cases -------------------------------------------------------------- */

static int failures;

static void expect(int ok, const char *what, double got) {
  printf("  %s %s (%.3f)\n", ok ? "ok  " : "FAIL", what, got);
  failures += !ok;
}

static void near(const char *what, double got, double want, double slack) {
  expect(fabs(got - want) <= slack, what, got);
}

typedef struct {
  lf_queue *q;
  lf_clock *clock;
  lf_audio *audio;
  pthread_t output;
  atomic_int find; /* ask the reading thread to call set_found */
  float peak;      /* loudest sample read since then */
  atomic_int frames, rises; /* of the left channel, for its pitch */
  int low; /* the channel has been clearly negative since the last rise */
} rig;

/* The caller's side of lf_audio_read, as Playback.Audio does it, into a queue
 * that empties in real time. Ends when the packet queue is aborted. */
static void *output(void *arg) {
  rig *r = arg;
  static float samples[4800 * 2];
  double queued = 0, at = mono();
  unsigned serial = 0;
  int paused = 0, started = 0;
  for (;;) {
    double t = mono(), before = queued;
    if (!paused)
      queued = fmax(0, queued - (t - at));
    at = t;
    int room = (int)((0.2 - queued) * LF_PCM_RATE);
    lf_pcm p;
    if (atomic_exchange(&r->find, 0)) {
      lf_audio_set_found(r->audio);
      r->peak = 0;
    }
    if (lf_audio_read(r->audio, samples, room > 4800 ? 4800 : room, 2, &p, 5) != LF_OK)
      return NULL;
    for (int i = 0; i < p.frames * 2; i++)
      r->peak = fmaxf(r->peak, fabsf(samples[i]));
    for (int i = 0; i < p.frames; i++) {
      /* Ignore coding noise about zero: DTS has plenty. */
      if (samples[2 * i] < -0.02f) {
        r->low = 1;
      } else if (r->low && samples[2 * i] >= 0.02f) {
        r->low = 0;
        r->rises++;
      }
    }
    r->frames += p.frames;
    int fresh = !started || p.serial != serial;
    int taken = !fresh && queued < before;
    if (fresh)
      queued = 0;
    started = 1;
    serial = p.serial;
    paused = p.paused;
    queued += p.frames / (double)LF_PCM_RATE;
    if (taken && !paused)
      lf_audio_heard(r->audio, serial, p.end - queued * p.speed, p.speed, queued + 0.1);
    if (p.eof && !paused && queued <= 0 && !lf_audio_drained(r->audio, serial))
      lf_audio_set_drained(r->audio, serial);
    nap(5);
  }
}

static void up(rig *r) {
  memset(r, 0, sizeof *r);
  r->q = lf_queue_new();
  r->clock = lf_clock_new();
  r->audio = r->q && r->clock ? lf_audio_open(r->q, r->clock) : NULL;
  if (!r->audio || pthread_create(&r->output, NULL, output, r) != 0) {
    printf("  FAIL no audio pipeline\n");
    exit(1);
  }
}

static double down(rig *r) {
  lf_queue_abort(r->q);
  double t = mono();
  pthread_join(r->output, NULL);
  lf_audio_close(r->audio);
  t = mono() - t;
  lf_clock_free(r->clock);
  lf_queue_free(r->q);
  return t;
}

/* Seconds until drained, or -1 after `limit`. */
static double until_drained(rig *r, unsigned serial, double limit) {
  double t = mono();
  while (!lf_audio_drained(r->audio, serial)) {
    if (mono() - t > limit)
      return -1;
    nap(5);
  }
  return mono() - t;
}

static void cases(const char *name, const char *dir) {
  char path[1024];
  rig r;
#define FIXTURE(f) (snprintf(path, sizeof path, "%s/%s", dir, f), path)
  if (!strcmp(name, "clock")) { /* real time, pause, resume */
    up(&r);
    expect(isnan(lf_clock_get(r.clock, 0)), "no reading before sound", 0);
    demux(r.q, FIXTURE("sync.mkv"), 0);
    nap(1000);
    near("after 1 s", lf_clock_get(r.clock, 0), 1, 0.08);
    lf_audio_set_paused(r.audio, 1);
    double at = lf_clock_get(r.clock, 0);
    nap(500);
    near("frozen while paused", lf_clock_get(r.clock, 0), at, 0.001);
    lf_audio_set_paused(r.audio, 0);
    nap(1000);
    near("resumes where it was", lf_clock_get(r.clock, 0), at + 1, 0.15);
    near("close while playing", down(&r), 0, 0.2);
  } else if (!strcmp(name, "late")) { /* audio starting at 2 s must not move time */
    up(&r);
    demux(r.q, FIXTURE("late-audio.mkv"), 0);
    nap(1000);
    near("clock during the leading gap", lf_clock_get(r.clock, 0), 1, 0.08);
    down(&r);
  } else if (!strcmp(name, "speed")) {
    const double speeds[] = {0.25, 1.5, 4};
    for (int i = 0; i < 3; i++) {
      up(&r);
      lf_audio_set_speed(r.audio, speeds[i]);
      demux(r.q, FIXTURE("song.flac"), 0);
      nap(500);
      double a = lf_clock_get(r.clock, 0), t = mono();
      r.frames = 0;
      r.rises = 0;
      nap(2000);
      near("media seconds per second", (lf_clock_get(r.clock, 0) - a) / (mono() - t), speeds[i], 0.05 * speeds[i]);
      near("pitch in Hz", r.rises * (double)LF_PCM_RATE / r.frames, 440, 12);
      down(&r);
    }
  } else if (!strcmp(name, "codecs")) {
    static const char *names[] = {"aac", "ac3", "eac3", "dts", "truehd", "flac", "mp3", "opus", "vorbis"};
    for (int i = 0; i < 9; i++) {
      char path[600];
      snprintf(path, sizeof path, "%s/codec-%s.mka", dir, names[i]);
      up(&r);
      demux(r.q, path, 0);
      nap(1500);
      printf("  %s\n", names[i]);
      expect(r.peak > 0.05 && !lf_audio_failed(r.audio), "audible", r.peak);
      near("pitch in Hz", r.rises * (double)LF_PCM_RATE / r.frames, 440, 15);
      down(&r);
    }
  } else if (!strcmp(name, "end")) { /* 20 s at 4x: drained on time, clock then runs on */
    up(&r);
    lf_audio_set_speed(r.audio, 4);
    demux(r.q, FIXTURE("sync.mkv"), 0);
    near("drained after", until_drained(&r, 0, 8), 5, 0.3);
    near("clock at the end", lf_clock_get(r.clock, 0), 20, 0.3);
    double a = lf_clock_get(r.clock, 0);
    nap(500);
    near("keeps running after the sound ends", lf_clock_get(r.clock, 0) - a, 2, 0.2);
    down(&r);
  } else if (!strcmp(name, "seek")) {
    up(&r);
    demux(r.q, FIXTURE("sync.mkv"), 0);
    nap(500);
    lf_queue_flush(r.q, 1);
    expect(isnan(lf_clock_get(r.clock, 1)), "no reading for the new serial yet", 0);
    demux(r.q, FIXTURE("sync.mkv"), 10);
    nap(500);
    near("0.5 s after seeking to 10", lf_clock_get(r.clock, 1), 10.5, 0.1);
    lf_audio_set_paused(r.audio, 1);
    lf_queue_flush(r.q, 2);
    demux(r.q, FIXTURE("sync.mkv"), 4);
    nap(300);
    expect(isnan(lf_clock_get(r.clock, 2)), "paused seek plays nothing", 0);
    lf_audio_set_paused(r.audio, 0);
    nap(500);
    near("0.5 s after resuming at 4", lf_clock_get(r.clock, 2), 4.5, 0.1);
    lf_queue_flush(r.q, 3); /* past the end of the sound */
    demux(r.q, FIXTURE("short-audio.mkv"), 15);
    expect(until_drained(&r, 3, 1) >= 0, "seek past the audio drains", 0);
    near("and the clock starts at the target", lf_clock_get(r.clock, 3), 15, 0.5);
    down(&r);
  } else if (!strcmp(name, "change")) { /* 44.1k mono to 48k stereo */
    up(&r);
    lf_audio_set_speed(r.audio, 2);
    demux(r.q, FIXTURE("change.ts"), 0);
    double took = until_drained(&r, 0, 9);
    near("10 s of media at 2x", took, 5, 0.4);
    expect(!lf_audio_failed(r.audio), "no failure", 0);
    down(&r);
  } else if (!strcmp(name, "broken")) { /* no decoder: consume, do not stall */
    up(&r);
    lf_item item = {.kind = LF_ITEM_STREAM, .time_base = {1, 1000}};
    item.par = avcodec_parameters_alloc();
    item.par->codec_type = AVMEDIA_TYPE_AUDIO;
    item.par->codec_id = AV_CODEC_ID_NONE;
    lf_queue_push(r.q, item);
    for (int i = 0; i < 100; i++) {
      lf_item p = {.kind = LF_ITEM_PACKET, .time_base = {1, 1000}};
      p.pkt = av_packet_alloc();
      lf_queue_push(r.q, p);
    }
    nap(1500);
    expect(lf_audio_failed(r.audio), "reports failure", 0);
    expect(queued(r.q) == 0, "queue consumed", queued(r.q));
    lf_audio_set_lost(r.audio);
    r.find = 1;
    nap(100);
    expect(lf_audio_failed(r.audio), "finding an output does not mend the decoder", 0);
    down(&r);
  } else if (!strcmp(name, "lost")) { /* no sound output */
    up(&r);
    lf_audio_set_lost(r.audio);
    demux(r.q, FIXTURE("sync.mkv"), 0);
    nap(500);
    expect(queued(r.q) > 100, "waits for a clock", queued(r.q));
    lf_clock_set(r.clock, 0, 5, 1, INFINITY);
    nap(500);
    int ahead = queued(r.q);
    nap(500);
    expect(queued(r.q) > 0 && queued(r.q) < ahead, "discards at the clock's pace", queued(r.q));
    expect(lf_audio_failed(r.audio), "reports failure", 0);
    lf_queue_flush(r.q, 1);
    demux(r.q, FIXTURE("sync.mkv"), 0);
    nap(1500);
    expect(queued(r.q) == 0, "but not for ever without one", queued(r.q));
    expect(isnan(lf_clock_get(r.clock, 1)), "leaves the clock to the video", 0);
    near("close", down(&r), 0, 0.2);
  } else if (!strcmp(name, "found")) { /* the output comes back */
    up(&r);
    demux(r.q, FIXTURE("sync.mkv"), 0);
    nap(1000);
    r.find = 1; /* nothing was lost: no effect */
    nap(500);
    near("found without a loss changes nothing", lf_clock_get(r.clock, 0), 1.5, 0.3);
    lf_audio_set_lost(r.audio);
    double at = lf_clock_get(r.clock, 0), t = mono();
    lf_clock_set(r.clock, 0, at, 1, INFINITY); /* as the video side takes over */
    nap(3000);
    r.find = 1;
    nap(300);
    expect(!lf_audio_failed(r.audio), "no longer reports failure", 0);
    nap(1700);
    near("carries on where the picture is, no jump back", lf_clock_get(r.clock, 0), at + mono() - t, 0.3);
    nap(1500);
    near("and keeps time", lf_clock_get(r.clock, 0), at + mono() - t, 0.3);
    expect(r.peak > 0.05, "sound again", r.peak);
    down(&r);
  } else {
    expect(0, "unknown case", 0);
  }
}

int main(int argc, char **argv) {
  av_log_set_level(AV_LOG_QUIET);
  if (argc < 3)
    return 2;
  cases(argv[1], argv[2]);
  return failures != 0;
}
