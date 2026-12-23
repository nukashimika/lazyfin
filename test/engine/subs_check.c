/* Subtitles against the fixtures: MEDIA_DIR [BASE_URL HEADER]. Lines show 1-3 s of every 4 s.
 * By graphics; built and run by run.py. */
#include "lazyfin_engine.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int failures;
#define CHECK(c, ...) do { if (!(c)) { failures++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)
static uint8_t rgb[640 * 360 * 3], plain[640 * 360 * 3], first[640 * 360 * 3];

/* The last picture that arrives within a short while; 0: none. */
static int settle(lf_engine *e, uint8_t *to) {
  int got = 0;
  for (int i = 0; i < 25; i++) {
    int w, h;
    if (lf_video_next(e, rgb, sizeof rgb, &w, &h, 20) == 1) {
      CHECK(w == 640 && h == 360, "%dx%d", w, h);
      memcpy(to, rgb, sizeof rgb);
      got = 1;
    }
  }
  return got;
}

/* Pixels that differ, in the lower half. */
static long differ(const uint8_t *a, const uint8_t *b) {
  long n = 0;
  for (size_t i = sizeof rgb / 2; i < sizeof rgb; i += 3) n += memcmp(a + i, b + i, 3) != 0;
  return n;
}

static void at(lf_engine *e, double seconds) {
  lf_seek(e, seconds, 0);
  settle(e, plain);
}

/* How much track id changes the paused picture at this time. */
static long effect(lf_engine *e, int id, double seconds, uint8_t *with) {
  lf_select_track(e, LF_SUBTITLE, 0);
  at(e, seconds);
  lf_select_track(e, LF_SUBTITLE, id);
  if (!settle(e, with)) return 0;
  return differ(plain, with);
}

/* The paused picture of `file` at 2 s with subtitle `id`; `off` gets it without one. */
static const char *auth; /* over HTTP the server wants it */
static long shown(const char *file, const lf_subtitle_source *external, int id, uint8_t *with) {
  lf_config c = {.url = file, .auth_header = auth, .speed = 1, .paused = 1, .video_width = 640, .video_height = 640,
                 .subtitles = external, .subtitle_count = external != NULL};
  int error;
  lf_engine *e = lf_open(&c, &error);
  if (!e) return -1;
  settle(e, plain);
  long on = effect(e, id, 2, with);
  if (effect(e, id, 3.5, rgb) != 0) on = -2; /* still there after the line ended */
  lf_close(e);
  return on;
}

static void other_kinds(const char *base) {
  static char video[600], vtt[600], movtext[600], font[600], nofont[600];
  static uint8_t with_font[sizeof rgb], without[sizeof rgb];
  snprintf(video, sizeof video, "%s/sync.mkv", base);
  snprintf(vtt, sizeof vtt, "%s/external.vtt", base);
  snprintf(movtext, sizeof movtext, "%s/movtext.mp4", base);
  snprintf(font, sizeof font, "%s/font.mkv", base);
  snprintf(nofont, sizeof nofont, "%s/nofont.mkv", base);
  lf_subtitle_source web = {vtt, "Web", "eng"};
  long n = shown(video, &web, 1, rgb);
  CHECK(n > 200, "VTT: %ld", n);
  n = shown(movtext, NULL, 1, rgb);
  CHECK(n > 200, "mov_text: %ld", n);
  n = shown(font, NULL, 1, with_font);
  CHECK(n > 200, "embedded font: %ld", n);
  n = shown(nofont, NULL, 1, without);
  CHECK(n > 200, "same line without the font: %ld", n);
  CHECK(differ(with_font, without) > 200, "the embedded font was not used");
}

/* Rewriting lines: before they show, never while they do, and for good. */
static void rewriting(lf_config c) {
  static lf_line line;
  int error;
  c.paused = 1, c.start = 0, c.subtitle_track = 1;
  lf_engine *e = lf_open(&c, &error);
  settle(e, plain);
  CHECK(lf_subtitle_next(e, 2, &line) == 1 && line.track == 1 && fabs(line.start - 1) < 0.1, "first line, at %f", line.start);
  CHECK(lf_subtitle_next(e, 2, &line) == 0, "the same line twice");
  lf_subtitle_replace(e, line.track, line.index, "");
  CHECK(effect(e, 1, 2, rgb) == 0, "a hidden line shows");
  at(e, 8.5);
  at(e, 0.2); /* from the start: the line is read again */
  CHECK(effect(e, 1, 2, rgb) == 0, "reading the line again brought it back");

  lf_seek(e, 0, 0);
  lf_select_track(e, LF_SUBTITLE, 7);
  settle(e, plain);
  CHECK(lf_subtitle_next(e, 2, &line) == 1 && fabs(line.start - 1) < 0.1, "external line");
  CHECK(effect(e, 7, 2, first) > 200, "external line shows");
  lf_subtitle_replace(e, line.track, line.index, "");
  CHECK(effect(e, 7, 2, rgb) > 200, "too late, yet changed while on screen");
  CHECK(effect(e, 7, 2, rgb) > 200 && lf_subtitle_current(e, &line) == 1 && fabs(line.start - 1) < 0.1 && line.text[0],
        "no text for the line on screen");
  effect(e, 7, 3.5, rgb);
  CHECK(lf_subtitle_current(e, &line) == 0, "text after the line ended: %s", line.text);
  lf_select_track(e, LF_SUBTITLE, 0);
  CHECK(lf_subtitle_current(e, &line) == 0, "text with subtitles off");
  effect(e, 6, 2, rgb); /* its first line is up, never handed out */
  CHECK(lf_subtitle_next(e, 10, &line) == 1 && line.start > 3, "a line on screen was handed out: %f", line.start);
  lf_close(e);
}

int main(int argc, char **argv) {
  static char media[600], srt[600], ass[600], gone[600];
  const char *base = argc > 2 ? argv[2] : argv[1];
  snprintf(media, sizeof media, "%s/tracks.mkv", base);
  snprintf(srt, sizeof srt, "%s/external.srt", base);
  snprintf(ass, sizeof ass, "%s/external.ass", base);
  snprintf(gone, sizeof gone, "%s/no-such.srt", base);
  lf_subtitle_source external[] = {{gone, "Gone", "eng"}, {srt, "Text", "fre"}, {ass, "Styled", "ger"}};
  lf_config c = {.url = media, .auth_header = argc > 3 ? argv[3] : NULL, .speed = 1, .paused = 1,
                 .video_width = 640, .video_height = 640, .subtitle_track = 0,
                 .subtitles = external, .subtitle_count = 3};
  int error;
  lf_engine *e = lf_open(&c, &error);
  if (!e) {
    printf("FAIL: lf_open %d\n", error);
    return 1;
  }
  settle(e, plain);

  lf_track t[16];
  int n = lf_tracks(e, t, 16);
  CHECK(n == 10, "%d tracks", n);
  if (n == 10)
    CHECK(t[7].kind == LF_SUBTITLE && t[7].id == 5 && !strcmp(t[7].title, "Gone") && t[9].id == 7 &&
              !strcmp(t[9].title, "Styled") && !strcmp(t[9].language, "ger"), "external tracks after embedded ones");

  int ids[] = {1, 2, 6, 7}; /* embedded SRT and ASS, external SRT and ASS */
  for (int i = 0; i < 4; i++) {
    long on = effect(e, ids[i], 2, rgb), off = effect(e, ids[i], 3.5, rgb);
    CHECK(on > 200, "track %d shows nothing at 2 s (%ld)", ids[i], on);
    CHECK(off == 0, "track %d still shows at 3.5 s (%ld)", ids[i], off);
  }
  CHECK(effect(e, 5, 2, rgb) == 0, "a missing file shows something");
  CHECK(lf_tracks(e, t, 16) == 10 && t[7].selected, "selection reported");

  /* Reading the same lines again must not stack them. */
  for (int i = 0; i < 2; i++) {
    /* ffmpeg indexes no subtitle lines: read this one before seeking into it. */
    at(e, 8.5);
    CHECK(effect(e, 1, 10, first) > 200, "embedded at 10 s");
    effect(e, 1, 2, rgb);
    at(e, 8.5);
    effect(e, 1, 10, rgb);
    CHECK(differ(first, rgb) == 0, "picture at 10 s changed after seeking about");
  }

  lf_status s;
  lf_get_status(e, &s);
  CHECK(s.state == LF_PLAYING, "state %d %s", s.state, s.error);
  lf_close(e);

  /* Chosen at open, playing: the line appears by itself. */
  c.paused = 0, c.subtitle_track = 6, c.start = 1.2, c.speed = 1;
  e = lf_open(&c, &error);
  settle(e, first);
  c.subtitle_track = 0;
  lf_engine *bare = lf_open(&c, &error);
  settle(bare, plain);
  CHECK(differ(plain, first) > 200, "subtitle chosen at open");
  lf_close(bare);
  lf_close(e);
  auth = c.auth_header;
  rewriting(c);
  other_kinds(base);
  printf("%d failures\n", failures);
  return failures != 0;
}
