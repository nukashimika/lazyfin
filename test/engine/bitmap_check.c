/* Picture subtitles: MEDIA_DIR. A 100x20 box at (110,140) of a 320x180 canvas, 1-3 s of every 4 s.
 * By graphics; built and run by run.py. */
#include "lazyfin_engine.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures;
#define CHECK(c, ...) do { if (!(c)) { failures++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)
static uint8_t rgb[640 * 360 * 3], plain[640 * 360 * 3], with[640 * 360 * 3];

static int settle(lf_engine *e, uint8_t *to) {
  int got = 0;
  for (int i = 0; i < 25; i++) {
    int w, h;
    if (lf_video_next(e, rgb, sizeof rgb, &w, &h, 20) == 1) memcpy(to, rgb, sizeof rgb), got = 1;
  }
  return got;
}

/* The box of pixels that differ clearly, and how many. */
static long changed(int *x0, int *y0, int *x1, int *y1) {
  long n = 0;
  *x0 = *y0 = 10000, *x1 = *y1 = -1;
  for (int y = 0; y < 360; y++)
    for (int x = 0; x < 640; x++) {
      int i = 3 * (y * 640 + x), d = 0;
      for (int c = 0; c < 3; c++) d |= with[i + c] > plain[i + c] + 8 || plain[i + c] > with[i + c] + 8;
      if (!d) continue;
      n++;
      if (x < *x0) *x0 = x;
      if (x > *x1) *x1 = x;
      if (y < *y0) *y0 = y;
      if (y > *y1) *y1 = y;
    }
  return n;
}

static void check_track(lf_engine *e, const char *name, int id, double seconds, int visible) {
  int x0, y0, x1, y1;
  lf_select_track(e, LF_SUBTITLE, 0);
  lf_seek(e, seconds - 1.5, 0); /* read the line before seeking into it */
  settle(e, plain);
  lf_seek(e, seconds, 0);
  settle(e, plain);
  lf_select_track(e, LF_SUBTITLE, id);
  memcpy(with, plain, sizeof with);
  settle(e, with);
  long n = changed(&x0, &y0, &x1, &y1);
  if (!visible) {
    CHECK(n == 0, "%s still shows at %.1f (%ld)", name, seconds, n);
    return;
  }
  CHECK(n > 4000, "%s shows nothing at %.1f (%ld)", name, seconds, n);
  if (n > 4000)
    CHECK(x0 >= 214 && x0 <= 226 && x1 >= 413 && x1 <= 426 && y0 >= 274 && y0 <= 286 && y1 >= 313 && y1 <= 326,
          "%s at %d,%d-%d,%d, wanted 220,280-419,319", name, x0, y0, x1, y1);
}

/* Nothing listens: the video runs the clock, and the sound is still consumed. */
static void discard_sound(lf_engine *e) {
  static float samples[4800 * 2];
  lf_pcm p;
  lf_pcm_read(e, samples, 4800, 2, &p, 0);
}

static lf_engine *open_(const char *url, const lf_subtitle_source *external, int count, int paused, int track, double start) {
  lf_config c = {.url = url, .speed = 1, .paused = paused, .video_width = 640, .video_height = 640,
                 .subtitle_track = track, .subtitles = external, .subtitle_count = count, .start = start};
  int error;
  lf_engine *e = lf_open(&c, &error);
  if (!e) {
    printf("FAIL: lf_open %d\n", error);
    exit(1);
  }
  return e;
}

int main(int argc, char **argv) {
  static char media[600], sup[600], dvb[600];
  snprintf(media, sizeof media, "%s/tracks.mkv", argv[argc - 1]);
  snprintf(sup, sizeof sup, "%s/bitmap.sup", argv[argc - 1]);
  snprintf(dvb, sizeof dvb, "%s/dvb.mkv", argv[argc - 1]);
  lf_subtitle_source external = {sup, "Box", "eng"};
  lf_engine *e = open_(media, &external, 1, 1, 0, 0);
  settle(e, plain);
  const char *names[] = {"PGS", "DVD", "external PGS"};
  int ids[] = {3, 4, 5};
  for (int i = 0; i < 3; i++) {
    check_track(e, names[i], ids[i], 10, 1);
    check_track(e, names[i], ids[i], 11.5, 0);
    check_track(e, names[i], ids[i], 10, 1); /* again, after seeking back */
  }
  lf_close(e);
  e = open_(dvb, NULL, 0, 1, 0, 0);
  settle(e, plain);
  check_track(e, "DVB", 1, 10, 1);
  check_track(e, "DVB", 1, 11.5, 0);
  lf_close(e);
  /* Playing: appears and goes by itself. */
  e = open_(media, NULL, 0, 0, 3, 0);
  lf_engine *bare = open_(media, NULL, 0, 0, 0, 0);
  long seen = 0;
  lf_pcm_lost(e);
  lf_pcm_lost(bare);
  for (int i = 0; i < 160; i++) {
    int w, h, x0, y0, x1, y1;
    int a = lf_video_next(e, with, sizeof with, &w, &h, 25);
    int b = lf_video_next(bare, plain, sizeof plain, &w, &h, 25);
    discard_sound(e);
    discard_sound(bare);
    lf_status s;
    lf_get_status(e, &s);
    if (a == 1 && b == 1 && s.position > 1.3 && s.position < 2.7) seen += changed(&x0, &y0, &x1, &y1) > 4000;
    if (s.position > 3.3) break;
  }
  CHECK(seen > 0, "PGS never appeared while playing");
  lf_get_status(e, &(lf_status){0});
  lf_close(bare);
  lf_close(e);
  printf("%d failures\n", failures);
  return failures != 0;
}
