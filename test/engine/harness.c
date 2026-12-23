/* Headless tests of the engine's C API: harness CASE FIXTURE_DIR, or harness fetch URL HEADER. Built and run by run.py.
 * The engine has no sound output of its own; a thread here pulls its PCM and discards it at playback pace. */
#include "lazyfin_engine.h"

#include <dirent.h>
#include <fcntl.h>
#include <math.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define CAPACITY (1280 * 1280 * 3)

static const char *fixtures;
static FILE *report;
static uint8_t rgb[CAPACITY];

#define CHECK(cond, ...)                                                  \
  do {                                                                    \
    if (!(cond)) {                                                        \
      fprintf(report, "  harness.c:%d: %s: ", __LINE__, #cond);           \
      fprintf(report, __VA_ARGS__);                                       \
      fputc('\n', report);                                                \
      exit(1);                                                            \
    }                                                                     \
  } while (0)

static double now(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec + t.tv_nsec / 1e9;
}

static const char *path(const char *name) {
  static char buf[4096];
  snprintf(buf, sizeof buf, "%s/%s", fixtures, name);
  return buf;
}

static lf_config config(const char *url) {
  lf_config c = {0};
  c.url = url;
  c.speed = 1;
  c.volume = 100;
  c.video_width = 320;
  c.video_height = 180;
  c.subtitle_track = -1;
  return c;
}

/* The caller's side of lf_pcm_*, as Playback.Audio does it, into a queue that
 * empties in real time. One engine at a time; ends once the engine has. */
static pthread_t listener;

static void *listen_to(void *e) {
  static float samples[4800 * 2];
  double queued = 0, at = now();
  unsigned serial = 0, drained = 0;
  int paused = 1, started = 0, said = 0;
  for (;;) {
    double t = now(), before;
    before = queued;
    if (!paused)
      queued = fmax(0, queued - (t - at));
    at = t;
    int room = (int)((0.2 - queued) * LF_PCM_RATE);
    lf_pcm p;
    if (lf_pcm_read(e, samples, room > 4800 ? 4800 : room, 2, &p, 10) != LF_OK)
      return NULL;
    int fresh = !started || p.serial != serial;
    int taken = !fresh && queued < before;
    if (fresh)
      queued = 0;
    started = 1;
    serial = p.serial;
    paused = p.paused;
    queued += p.frames / (double)LF_PCM_RATE;
    if (taken && !paused)
      lf_pcm_heard(e, serial, p.end - queued * p.speed, p.speed, queued + 0.1);
    if (p.eof && !paused && queued <= 0 && !(said && drained == serial)) {
      lf_pcm_drained(e, serial);
      said = 1, drained = serial;
    }
    usleep(5000);
  }
}

static lf_engine *open_config(const lf_config *c) {
  int error = LF_OK;
  double t = now();
  lf_engine *e = lf_open(c, &error);
  CHECK(e, "lf_open failed with %d", error);
  CHECK(now() - t < 0.5, "lf_open blocked for %.2f s", now() - t);
  CHECK(!pthread_create(&listener, NULL, listen_to, e), "no thread");
  return e;
}

static lf_engine *open_file(const char *name) {
  lf_config c = config(path(name));
  return open_config(&c);
}

static lf_status status(lf_engine *e) {
  lf_status s;
  memset(&s, 0x5a, sizeof s);
  lf_get_status(e, &s);
  return s;
}

static void close_quickly(lf_engine *e) {
  double t = now();
  lf_stop(e);
  pthread_join(listener, NULL);
  lf_close(e);
  CHECK(now() - t < 2, "lf_close took %.2f s", now() - t);
}

typedef struct {
  int frames, distinct, width, height;
  double seconds;
} pulled;

static uint64_t hash(const uint8_t *p, size_t n) {
  uint64_t h = 1469598103934665603u;
  for (size_t i = 0; i < n; i++) h = (h ^ p[i]) * 1099511628211u;
  return h;
}

/* Pull pictures until playback ends or `limit` seconds pass. */
static pulled pull(lf_engine *e, double limit) {
  pulled p = {0};
  uint64_t last = 0;
  double start = now();
  while (now() - start < limit) {
    int w = 0, h = 0;
    int r = lf_video_next(e, rgb, sizeof rgb, &w, &h, 50);
    if (r == 1) {
      CHECK(w > 0 && h > 0 && (size_t)w * h * 3 <= sizeof rgb, "picture %dx%d", w, h);
      uint64_t now_hash = hash(rgb, (size_t)w * h * 3);
      p.distinct += now_hash != last;
      last = now_hash;
      p.frames++, p.width = w, p.height = h;
    } else if (r == LF_ERR_STOPPED) {
      break;
    } else {
      CHECK(r == 0, "lf_video_next returned %d", r);
      /* Music never has a picture: the end shows in the status only. */
      if (status(e).state == LF_ENDED) break;
    }
  }
  p.seconds = now() - start;
  return p;
}

static void expect_end(lf_engine *e, int reason) {
  lf_status s = status(e);
  CHECK(s.state == LF_ENDED, "state %d, position %.2f", s.state, s.position);
  CHECK(s.end_reason == reason, "end reason %d, wanted %d (%.160s)", s.end_reason, reason, s.error);
  int w, h;
  int r = lf_video_next(e, rgb, sizeof rgb, &w, &h, 100);
  CHECK(r == LF_ERR_STOPPED, "lf_video_next after the end returned %d", r);
}

/* Play a whole file at 4x. duration 0: do not check it. */
static void finish(const char *name, double duration, int video) {
  lf_config c = config(path(name));
  c.speed = 4;
  c.audio_only = !video;
  lf_engine *e = open_config(&c);
  double length = duration > 0 ? duration : 10;
  pulled p = pull(e, length / 4 + 6);
  expect_end(e, LF_END_FINISHED);
  lf_status s = status(e);
  if (duration > 0) {
    CHECK(fabs(s.duration - duration) < 1.5, "duration %.2f, wanted %.0f", s.duration, duration);
    CHECK(s.position > duration - 1.5, "ended at position %.2f of %.0f", s.position, duration);
  }
  CHECK(p.seconds > length / 4 - 1, "%.0f s of media ended after %.2f s at 4x", length, p.seconds);
  if (video) {
    /* The sync clip (and its MP4 and HLS copies) is black with a flash every 2 s: two changes each. */
    int flashes = !strncmp(name, "sync.", 5) || !strncmp(name, "hls/", 4);
    CHECK(p.distinct >= (flashes ? 18 : length * 4), "only %d different pictures in %.0f s of media", p.distinct, length);
    CHECK(p.width == 320 && p.height == 180, "picture %dx%d", p.width, p.height);
  } else {
    CHECK(p.frames == 0, "%d pictures with audio_only", p.frames);
  }
  close_quickly(e);
}

/* A server transcode as Jellyfin serves it (hls.py): a master playlist, then the whole film. */
static void hls_vod(const char *url, const char *header) {
  lf_config c = config(url);
  c.auth_header = header;
  c.paused = 1;
  c.start = 13;
  lf_engine *e = open_config(&c);
  pulled p = pull(e, 3);
  lf_status s = status(e);
  CHECK(p.frames == 1 && fabs(s.position - 13) < 0.1, "resume: %d pictures, position %.2f (%.160s)", p.frames, s.position, s.error);
  CHECK(fabs(s.duration - 20) < 1.5, "duration %.2f", s.duration);
  lf_set_paused(e, 0);
  pull(e, 1);
  CHECK(fabs(status(e).position - 14) < 0.5, "position %.2f a second after resuming at 13", status(e).position);
  lf_seek(e, 5, 0);
  pull(e, 1);
  CHECK(fabs(status(e).position - 6) < 0.5, "position %.2f a second after seeking back to 5", status(e).position);
  lf_seek(e, 10, 1);
  pull(e, 1);
  CHECK(fabs(status(e).position - 17) < 0.5, "position %.2f a second after seeking on by 10", status(e).position);
  pull(e, 6);
  expect_end(e, LF_END_FINISHED);
  close_quickly(e);
}

/* A channel: the playlist has no end and grows while it plays. */
static void hls_live(const char *url, const char *header) {
  lf_config c = config(url);
  c.auth_header = header;
  lf_engine *e = open_config(&c);
  pulled p = pull(e, 30);
  expect_end(e, LF_END_FINISHED);
  lf_status s = status(e);
  CHECK(s.position > 17, "ended at %.2f (%.160s)", s.position, s.error);
  CHECK(p.distinct >= 18, "only %d different pictures", p.distinct);
  close_quickly(e);
}

/* Play a network source to the end it should come to. until: where a failed one must have stopped. */
static void over_network(const char *url, const char *header, int reason, double from, double until) {
  lf_config c = config(url);
  c.auth_header = header;
  lf_engine *e = open_config(&c);
  pull(e, 35);
  expect_end(e, reason);
  lf_status s = status(e);
  CHECK(s.position >= from && s.position <= until, "ended at %.2f, wanted %.0f to %.0f (%.160s)",
        s.position, from, until, s.error);
  close_quickly(e);
}

/* A failure behind the furthest point already read is retried where it is. */
static void hls_back(const char *url, const char *header) {
  lf_config c = config(url);
  c.auth_header = header;
  c.start = 16;
  lf_engine *e = open_config(&c);
  pull(e, 1);
  lf_seek(e, 2, 0);
  pull(e, 30);
  expect_end(e, LF_END_FINISHED);
  close_quickly(e);
}

/* A link slower than the media: play stops, fills up and goes on, in stretches
 * worth watching, never a stutter. Position and sound come from one clock, so a
 * held clock is what keeps them in step. */
static void slow(const char *url, const char *header) {
  lf_config c = config(url);
  c.auth_header = header;
  lf_engine *e = open_config(&c);
  double start = now(), last = 0, moved = 0, since = 0, shortest = 1e9;
  int stops = 0, held = 0, unflagged = 0, standing = 1;
  while (status(e).state != LF_ENDED && now() - start < 90) {
    int w, h;
    lf_video_next(e, rgb, sizeof rgb, &w, &h, 20);
    lf_status s = status(e);
    double t = now();
    held += s.buffering;
    CHECK(!s.paused, "buffering shows as a user pause");
    if (s.position > last + 0.001) {
      if (standing)
        since = t;
      standing = 0, moved = t, last = s.position;
    } else if (!standing && t - moved > 0.15 && s.state == LF_PLAYING && s.position < s.duration - 1) {
      standing = 1, stops++;
      if (stops > 1) /* the first is the opening picture, before the queues fill */
        shortest = fmin(shortest, moved - since);
      unflagged += !s.buffering;
    }
  }
  expect_end(e, LF_END_FINISHED);
  CHECK(stops >= 1 && held, "%d stops, buffering seen %d times", stops, held);
  CHECK(stops <= 8 && shortest > 0.8 && !unflagged, "%d stops, shortest run %.2f s, %d not buffering",
        stops, shortest, unflagged);
  close_quickly(e);
}

/* A server that goes quiet, or all but: a failure within a minute, where it got to. */
static void hung(const char *url, const char *header) {
  lf_config c = config(url);
  c.auth_header = header;
  lf_engine *e = open_config(&c);
  double start = now();
  pull(e, 55);
  expect_end(e, LF_END_FAILED);
  CHECK(now() - start < 50, "took %.0f s", now() - start);
  CHECK(status(e).position > 0.5 && status(e).position < 8, "ended at %.2f", status(e).position);
  close_quickly(e);
}

/* A seek that never loads: whether it times out or the user quits, the place is
 * where playing stopped, not where the seek was aimed. */
static void hls_hang(const char *url, const char *header, int quit) {
  lf_config c = config(url);
  c.auth_header = header;
  lf_engine *e = open_config(&c);
  pull(e, 2);
  double played = status(e).position;
  lf_seek(e, 14, 0);
  pull(e, quit ? 2 : 45);
  if (quit)
    lf_stop(e);
  lf_status s = status(e);
  CHECK(s.state == LF_ENDED && s.end_reason == (quit ? LF_END_STOPPED : LF_END_FAILED), "state %d, reason %d", s.state, s.end_reason);
  CHECK(fabs(s.position - played) < 1, "position %.2f after playing to %.2f and seeking to 14", s.position, played);
  close_quickly(e);
}

/* Opening the GPU at the menu must not let libva write on it. */
static void gpu_quiet(void) {
  lf_gpu_prepare();
}

static void fails(const char *name) {
  lf_engine *e = open_file(name);
  pulled p = pull(e, 5);
  expect_end(e, LF_END_FAILED);
  lf_status s = status(e);
  CHECK(p.frames == 0, "%d pictures", p.frames);
  CHECK(s.error[0] && memchr(s.error, 0, sizeof s.error), "no error message");
  CHECK(!strstr(s.error, fixtures), "error message holds the path: %s", s.error);
  close_quickly(e);
}

/* 30 fps at 1x: at least 25 pictures a second, and not racing ahead. */
static void rate(void) {
  lf_engine *e = open_file("silent.mkv");
  pull(e, 1);
  pulled p = pull(e, 4);
  CHECK(p.distinct >= 100 && p.frames <= 132, "%d pictures (%d different) in 4 s of 30 fps", p.frames, p.distinct);
  double at = status(e).position;
  CHECK(at > 4 && at < 6, "position %.2f after 5 s", at);
  close_quickly(e);
}

static void paused(void) {
  lf_config c = config(path("sync.mkv"));
  c.paused = 1;
  lf_engine *e = open_config(&c);
  pulled p = pull(e, 2);
  CHECK(p.frames == 1, "%d pictures while paused", p.frames);
  lf_status s = status(e);
  CHECK(s.state == LF_PLAYING && s.paused && s.position < 0.2, "state %d paused %d position %.2f", s.state, s.paused, s.position);
  lf_set_video_size(e, 160, 90);
  p = pull(e, 1);
  CHECK(p.frames == 1 && p.width == 160 && p.height == 90, "after resize: %d pictures, %dx%d", p.frames, p.width, p.height);
  lf_set_video_size(e, 320, 180);
  int w, h, r = 0;
  for (int i = 0; i < 20 && r == 0; i++) r = lf_video_next(e, rgb, 100, &w, &h, 100);
  CHECK(r == LF_ERR_ARGUMENT, "a 100 byte buffer gave %d", r);
  lf_set_paused(e, 0);
  p = pull(e, 1);
  CHECK(p.frames > 15, "%d pictures in 1 s after unpausing", p.frames);
  close_quickly(e);
}

static void shape(const char *name, int width, int height) {
  lf_config c = config(path(name));
  c.video_width = c.video_height = 640;
  lf_engine *e = open_config(&c);
  pulled p = pull(e, 1);
  CHECK(p.frames > 0, "no picture");
  CHECK(abs(p.width - width) <= 1 && abs(p.height - height) <= 1, "%dx%d, wanted %dx%d", p.width, p.height, width, height);
  close_quickly(e);
}

static void aspect(void) {
  shape("sync.mkv", 640, 360);
  shape("anamorphic.mkv", 640, 180);
  shape("rotated.mp4", 360, 640);
}

/* HDR is tone mapped. Shown unmapped the patches would be about 95, 127, 146, 190;
 * mapped, shadows go down and highlights up (libplacebo: 63, 114, 156, 253; the
 * zscale fallback: 73, 124, 158, 233). */
static void hdr(void) {
  lf_engine *e = open_file("hdr.mkv");
  pulled p = pull(e, 1);
  CHECK(p.frames > 0 && p.width == 320 && p.height == 180, "%d pictures, %dx%d", p.frames, p.width, p.height);
  int dark = rgb[(90 * 320 + 40) * 3], bright = rgb[(90 * 320 + 280) * 3];
  CHECK(dark > 60 && dark < 85, "30 nits shows as %d", dark);
  CHECK(bright > 220, "1000 nits shows as %d", bright);
  close_quickly(e);
}

static int text_tracks(lf_engine *e) {
  lf_track t[32];
  int n = lf_tracks(e, t, 32), count = 0;
  for (int i = 0; i < n && i < 32; i++)
    count += t[i].kind == LF_SUBTITLE;
  return count;
}

static void added_subtitle(void) {
  lf_engine *e = open_file("silent.mkv");
  static const char srt[] = "1\n00:00:00,000 --> 00:10:00,000\nADDED LINE\n";
  static const char list[] = "ffconcat version 1.0\nfile /etc/hostname\n";
  for (int i = 0; i < 100 && !lf_add_subtitle(e, list, sizeof list - 1, "x", "") && text_tracks(e) == 0; i++)
    usleep(20000);
  int before = text_tracks(e);
  CHECK(!lf_add_subtitle(e, list, sizeof list - 1, "x", ""), "a list of files was taken as a subtitle");
  CHECK(!lf_add_subtitle(e, "nonsense", 8, "x", ""), "nonsense was taken as a subtitle");
  int added = 0;
  for (int i = 0; i < 100 && !(added = lf_add_subtitle(e, srt, sizeof srt - 1, "Added", "eng")); i++)
    usleep(20000);
  CHECK(added == before + 1, "track id %d after %d subtitle tracks", added, before);
  lf_track t[32];
  int n = lf_tracks(e, t, 32), chosen = 0;
  for (int i = 0; i < n && i < 32; i++)
    if (t[i].kind == LF_SUBTITLE && t[i].selected)
      chosen = t[i].id;
  CHECK(chosen == added, "track %d is selected", chosen);
  int more = 0;
  while (more < 100 && lf_add_subtitle(e, srt, sizeof srt - 1, "More", ""))
    more++;
  CHECK(more == 100 && lf_tracks(e, NULL, 0) >= 100, "%d more were taken", more);
  close_quickly(e);
}

static void cover(void) {
  lf_engine *e = open_file("cover.mp3");
  pulled p = pull(e, 1.5);
  CHECK(p.frames == 0, "cover art was played as video: %d pictures", p.frames);
  CHECK(status(e).state == LF_PLAYING, "state %d", status(e).state);
  close_quickly(e);
}

static void tracks(void) {
  lf_engine *e = open_file("tracks.mkv");
  pull(e, 1);
  static const char *languages[] = {"eng", "jpn", "ger", "eng", "jpn", "ger", "fre"};
  lf_track t[16];
  int n = lf_tracks(e, t, 16);
  CHECK(n == 7, "%d tracks", n);
  for (int i = 0; i < n; i++) {
    int kind = i < 3 ? LF_AUDIO : LF_SUBTITLE, id = i < 3 ? i + 1 : i - 2, found = 0;
    for (int j = 0; j < n; j++)
      if (t[j].kind == kind && t[j].id == id)
        found = !strcmp(t[j].language, languages[i]) && t[j].codec[0];
    CHECK(found, "kind %d id %d is not the %s track", kind, id, languages[i]);
  }
  lf_track one[1];
  CHECK(lf_tracks(e, one, 1) == 7, "count with a short array");
  double starts[8];
  CHECK(lf_chapters(e, starts, 8) == 3, "chapters");
  CHECK(fabs(starts[0]) < 0.1 && fabs(starts[1] - 6.667) < 0.1 && fabs(starts[2] - 13.333) < 0.1,
        "chapter starts %.2f %.2f %.2f", starts[0], starts[1], starts[2]);
  close_quickly(e);
}

static void stop(void) {
  lf_engine *e = open_file("sync.mkv");
  CHECK(pull(e, 1).frames > 0, "no picture before stopping");
  lf_stop(e);
  lf_stop(e);
  expect_end(e, LF_END_STOPPED);
  close_quickly(e);
  lf_close(NULL);
}

static atomic_int woke;

static void *wait_for_picture(void *e) {
  int w, h, r;
  do r = lf_video_next(e, rgb, sizeof rgb, &w, &h, 10000);
  while (r == 1);
  atomic_store(&woke, r == LF_ERR_STOPPED ? 1 : 2);
  return NULL;
}

static void wake(void) {
  lf_config c = config(path("sync.mkv"));
  c.paused = 1;
  lf_engine *e = open_config(&c);
  pthread_t t;
  pthread_create(&t, NULL, wait_for_picture, e);
  usleep(1000000); /* one picture, then blocked */
  double at = now();
  lf_stop(e);
  pthread_join(t, NULL);
  CHECK(atomic_load(&woke) == 1 && now() - at < 1, "lf_stop did not wake lf_video_next (%d, %.2f s)", woke, now() - at);
  close_quickly(e);
}

/* A server that accepts the connection and never answers. */
static void stall(void) {
  int s = socket(AF_INET, SOCK_STREAM, 0);
  struct sockaddr_in a = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
  socklen_t len = sizeof a;
  CHECK(!bind(s, (struct sockaddr *)&a, sizeof a) && !listen(s, 8) && !getsockname(s, (struct sockaddr *)&a, &len), "no socket");
  char url[64];
  snprintf(url, sizeof url, "http://127.0.0.1:%d/a.mkv", ntohs(a.sin_port));
  lf_config c = config(url);
  lf_engine *e = open_config(&c);
  pulled p = pull(e, 1);
  CHECK(!p.frames && status(e).state == LF_OPENING, "state %d while nothing has arrived", status(e).state);
  close_quickly(e);
  close(s);
}

static int entries(const char *dir) {
  DIR *d = opendir(dir);
  int n = 0;
  while (d && readdir(d)) n++;
  if (d) closedir(d);
  return n;
}

/* Open and close over and over, at different points of start-up. */
static void cycles(void) {
  int fds = 0, threads = 0;
  for (int i = 0; i <= 100; i++) {
    lf_engine *e = open_file("tracks.mkv");
    if (i % 4 == 1) usleep(1000);
    if (i % 4 == 2) usleep(20000);
    if (i % 4 == 3) pull(e, 0.1);
    close_quickly(e);
    if (i == 0) fds = entries("/proc/self/fd"), threads = entries("/proc/self/task");
  }
  usleep(200000);
  CHECK(entries("/proc/self/fd") <= fds, "descriptors %d -> %d", fds, entries("/proc/self/fd"));
  CHECK(entries("/proc/self/task") <= threads, "threads %d -> %d", threads, entries("/proc/self/task"));
}

static atomic_int done;

static void *poke(void *p) {
  lf_engine *e = p;
  lf_track t[16];
  double starts[16];
  for (int i = 0; !atomic_load(&done); i++) {
    status(e);
    lf_tracks(e, t, 16);
    lf_chapters(e, starts, 16);
    lf_set_volume(e, i % 101);
    lf_set_muted(e, i & 1);
    if (i % 50 == 0) lf_set_paused(e, (i / 50) & 1);
    if (i % 30 == 0) lf_set_video_size(e, 160 + i % 160, 180);
    if (i % 70 == 0) lf_set_speed(e, i % 140 ? 1.5 : 1);
    if (i % 90 == 0) lf_seek(e, i % 180 ? 5 : -2, 1);
    if (i % 110 == 0) lf_select_track(e, i % 220 ? LF_AUDIO : LF_SUBTITLE, i % 3);
    usleep(2000);
  }
  return NULL;
}

static void seek(void) {
  lf_config c = config(path("sync.mkv"));
  c.paused = 1;
  c.start = 12;
  lf_engine *e = open_config(&c);
  CHECK(status(e).position > 11.9, "position %.2f before the resume point loaded", status(e).position);
  pulled p = pull(e, 1);
  CHECK(p.frames == 1 && fabs(status(e).position - 12) < 0.1, "resume: %d pictures, position %.2f", p.frames, status(e).position);
  static const struct { double to; int relative; double want; } step[] = {{5, 0, 5}, {10, 1, 15}, {-4, 1, 11}, {-99, 1, 0}};
  for (int i = 0; i < 4; i++) {
    lf_seek(e, step[i].to, step[i].relative);
    p = pull(e, 1);
    CHECK(p.frames == 1 && fabs(status(e).position - step[i].want) < 0.1, "seek %d: %d pictures, position %.2f, wanted %.0f",
          i, p.frames, status(e).position, step[i].want);
  }
  lf_seek(e, 3, 0);
  lf_seek(e, 2, 1);
  lf_seek(e, 2, 1);
  pull(e, 1);
  CHECK(fabs(status(e).position - 7) < 0.1, "3 +2 +2 ended at %.2f", status(e).position);
  lf_set_paused(e, 0);
  lf_seek(e, 500, 0);
  pull(e, 5);
  expect_end(e, LF_END_FINISHED);
  close_quickly(e);
}

/* Play a URL with a header, for leaks.py. Whether it plays is not judged here. */
static void fetch(const char *url, const char *header) {
  lf_config c = config(url);
  c.auth_header = header;
  c.speed = 4;
  lf_engine *e = open_config(&c);
  pull(e, 5);
  lf_status s = status(e);
  CHECK(!strstr(s.error, "Token"), "the header is in the error message");
  fprintf(report, "end=%d error=%.160s\n", s.state == LF_ENDED ? s.end_reason : -1, s.error);
  close_quickly(e);
}

/* Every control from another thread while pictures are pulled; for the sanitizers. */
static void concurrent(void) {
  lf_engine *e = open_file("tracks.mkv");
  pthread_t t;
  pthread_create(&t, NULL, poke, e);
  pulled p = pull(e, 4);
  atomic_store(&done, 1);
  pthread_join(t, NULL);
  CHECK(p.frames > 10, "%d pictures", p.frames);
  close_quickly(e);
}

static void arguments(void) {
  lf_config c = config(path("sync.mkv"));
  c.auth_header = "Authorization: fixture";
  close_quickly(open_config(&c)); /* so that a refusal below means something */
  c.auth_header = "Authorization: a\r\nInjected: b";
  int error = LF_OK;
  lf_engine *e = lf_open(&c, &error);
  CHECK(!e && error == LF_ERR_ARGUMENT, "CR LF in the header: %p, %d", (void *)e, error);
}

static void run(const char *name) {
#define IS(n) (!strcmp(name, n))
  if (IS("play")) finish("sync.mkv", 20, 1);
  else if (IS("play-silent")) finish("silent.mkv", 20, 1);
  else if (IS("play-short-audio")) finish("short-audio.mkv", 20, 1);
  else if (IS("play-late-audio")) finish("late-audio.mkv", 20, 1);
  else if (IS("play-mp4")) finish("sync.mp4", 20, 1);
  else if (IS("play-hevc10")) finish("hevc10.mkv", 20, 1);
  else if (IS("play-hls")) finish("hls/index.m3u8", 20, 1);
  else if (IS("play-ts-change")) finish("change.ts", 0, 1);
  else if (IS("play-flac")) finish("song.flac", 20, 0);
  else if (IS("play-mp3")) finish("cover.mp3", 20, 0);
  else if (IS("truncated")) { /* half a file may count as finished; it must end */
    lf_engine *e = open_file("truncated.mkv");
    pull(e, 15);
    CHECK(status(e).state == LF_ENDED, "state %d", status(e).state);
    close_quickly(e);
  }
  else if (IS("missing")) fails("no-such-file.mkv");
  else if (IS("garbage")) fails("garbage.mkv");
  else if (IS("rate")) rate();
  else if (IS("paused")) paused();
  else if (IS("aspect")) aspect();
  else if (IS("hdr")) hdr();
  else if (IS("cover-art")) cover();
  else if (IS("added-subtitle")) added_subtitle();
  else if (IS("tracks")) tracks();
  else if (IS("seek")) seek();
  else if (IS("estimated-duration")) finish("estimated.mp3", 0, 0);
  else if (IS("stop")) stop();
  else if (IS("wake")) wake();
  else if (IS("stall")) stall();
  else if (IS("cycles")) cycles();
  else if (IS("concurrent")) concurrent();
  else if (IS("arguments")) arguments();
  else if (IS("gpu-quiet")) gpu_quiet();
  else CHECK(0, "no case %s", name);
}

int main(int argc, char **argv) {
  int fetching = argc == 4 && !strcmp(argv[1], "fetch");
  int served = argc == 4 && !fetching; /* CASE URL HEADER */
  if (argc != 3 && !fetching && !served) return 2;
  fixtures = argv[2];
  /* The engine must write nothing: catch stdout and stderr in a file. */
  report = fdopen(dup(2), "w");
  setvbuf(report, NULL, _IONBF, 0);
  FILE *terminal = tmpfile();
  dup2(fileno(terminal), 1);
  dup2(fileno(terminal), 2);
  if (fetching) fetch(argv[2], argv[3]);
  else if (served && !strcmp(argv[1], "hls-vod")) hls_vod(argv[2], argv[3]);
  else if (served && !strcmp(argv[1], "hls-live")) hls_live(argv[2], argv[3]);
  else if (served && !strcmp(argv[1], "hls-back")) hls_back(argv[2], argv[3]);
  else if (served && !strcmp(argv[1], "slow")) slow(argv[2], argv[3]);
  else if (served && !strcmp(argv[1], "hung")) hung(argv[2], argv[3]);
  else if (served && !strncmp(argv[1], "hls-hang", 8)) hls_hang(argv[2], argv[3], !strcmp(argv[1], "hls-hang-quit"));
  /* The sixth of ten 2 s segments never arrives whole: stop before it, as a failure. */
  else if (served && (!strcmp(argv[1], "hls-gone") || !strcmp(argv[1], "hls-cut")))
    over_network(argv[2], argv[3], LF_END_FAILED, 8, 11);
  /* A failure that passes must not show. */
  else if (served) over_network(argv[2], argv[3], LF_END_FINISHED, 19, 21);
  else run(argv[1]);
  fflush(NULL);
  char noise[200] = {0};
  ssize_t n = pread(fileno(terminal), noise, sizeof noise - 1, 0);
  CHECK(n == 0, "the engine wrote to the terminal: %s", noise);
  fclose(terminal);
  return 0;
}
