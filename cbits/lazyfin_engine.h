/* The native playback engine, as Haskell sees it (Playback.Native).
 *
 * Threading: every function may be called from any thread, except that
 * lf_close must be the last call and no other call may be running. Only
 * lf_video_next blocks (for at most its timeout); everything else returns at
 * once, so it is safe next to the UI. Unless audio_only, keep calling
 * lf_video_next: unconsumed pictures stall the demuxer and playback never
 * finishes. The engine never calls back into Haskell
 * and never writes to stdout or stderr: the terminal belongs to the UI.
 *
 * Times are seconds from the start of the media.
 *
 * Secrets: the authorization header and the URLs are copied by lf_open, wiped
 * by lf_close (strip api_key from URLs before passing them), sent only to the
 * origin (scheme, host, port) of the main URL,
 * and appear in no message, status or log.
 *
 * Track ids are what mpv used, so Jellyfin.Negotiate is unchanged: 1, 2, ...
 * per kind in container order; external subtitles follow the embedded ones in
 * the order given.
 */
#ifndef LAZYFIN_ENGINE_H
#define LAZYFIN_ENGINE_H

#include <stddef.h>
#include <stdint.h>

typedef struct lf_engine lf_engine;

/* Negative values are errors everywhere. */
enum {
  LF_OK = 0,
  LF_ERR_ARGUMENT = -1, /* e.g. CR or LF in the header */
  LF_ERR_MEMORY = -2,
  LF_ERR_THREAD = -3,
  LF_ERR_STOPPED = -4,  /* playback is over; no more frames */
};

enum { LF_AUDIO = 0, LF_SUBTITLE = 1 };

enum { LF_OPENING = 0, LF_PLAYING = 1, LF_ENDED = 2 };

/* Meaningful once state is LF_ENDED. */
enum { LF_END_FINISHED = 0, LF_END_STOPPED = 1, LF_END_FAILED = 2 };

typedef struct lf_subtitle_source {
  const char *url;
  const char *title;    /* may be NULL */
  const char *language; /* may be NULL */
} lf_subtitle_source;

typedef struct lf_config {
  const char *url;         /* http, https or a local path */
  const char *auth_header; /* "Name: value", or NULL */
  double start;
  double speed;            /* 0.25 .. 4 */
  int audio_only;          /* no video is decoded */
  int paused;              /* start paused: no sound, one picture */
  int volume;              /* 0 .. 100, applied before the first sound */
  int muted;
  int video_width;         /* box to fit frames into, pixels */
  int video_height;
  int hardware_decode;     /* try VA-API, fall back to software */
  int null_audio;          /* tests: no sound server, consume in real time;
                              audio_failed stays 0 */
  int audio_track;         /* 0: the file's default */
  int subtitle_track;      /* -1: the file's default or forced; 0: off */
  const lf_subtitle_source *subtitles;
  int subtitle_count;
} lf_config;

typedef struct lf_status {
  int state;             /* LF_OPENING .. */
  int end_reason;        /* LF_END_.. */
  double position;       /* the seek target while a seek is pending; from
                            lf_open on, the start position, never 0 first */
  double duration;       /* < 0: unknown */
  int paused;
  int buffering;         /* waiting for the network */
  double speed;
  int volume;            /* 0 .. 100, kept while muted */
  int muted;
  int hardware;          /* frames come from VA-API */
  int audio_failed;      /* no sound output; video plays on */
  unsigned tracks_revision; /* changes when lf_tracks would */
  char error[160];       /* for LF_END_FAILED; never holds a URL or header */
} lf_status;

typedef struct lf_track {
  int id;
  int kind;       /* LF_AUDIO or LF_SUBTITLE */
  int selected;
  char title[128]; /* UTF-8, may be empty */
  char language[16];
  char codec[32];
} lf_track;

/* Copies the config and starts playing in the background; open failures show
 * up in the status. NULL on failure, with the LF_ERR_ code in *error. */
lf_engine *lf_open(const lf_config *config, int *error);

/* Stop if needed, join every thread, free everything. NULL is allowed. */
void lf_close(lf_engine *engine);

/* End playback without freeing: wakes lf_video_next, state becomes LF_ENDED. */
void lf_stop(lf_engine *engine);

void lf_get_status(lf_engine *engine, lf_status *out);

/* Fill at most max entries; return the number of tracks there are. */
int lf_tracks(lf_engine *engine, lf_track *out, int max);

/* The file's own chapter starts, for when the server has none. */
int lf_chapters(lf_engine *engine, double *starts, int max);

/* Exact seek, clamped to 0 .. duration (no upper bound if unknown); seeking to
 * the end finishes. A seek is pending from this call until the clock is set for
 * it (while paused without video: until resumed). Meanwhile a relative request
 * is based on the pending target, so +30 twice is +60, and an absolute one
 * replaces it. The position is the target as soon as this returns. */
void lf_seek(lf_engine *engine, double seconds, int relative);
void lf_set_paused(lf_engine *engine, int paused);
void lf_set_speed(lf_engine *engine, double speed);
void lf_set_volume(lf_engine *engine, int percent); /* cubic loudness curve */
void lf_set_muted(lf_engine *engine, int muted);
void lf_select_track(lf_engine *engine, int kind, int id); /* 0: none */
void lf_set_video_size(lf_engine *engine, int width, int height);

/* Wait until a picture is due and copy it, subtitles included, as packed RGB24
 * of *width x *height (the display aspect fitted into the video size).
 * Returns 1: a picture; 0: none within timeout_ms; LF_ERR_STOPPED. A buffer
 * too small for the current video size gives LF_ERR_ARGUMENT. After a seek,
 * resize or subtitle change a picture is delivered even while paused. With no
 * video (audio_only, or none in the file) it just waits. LF_ERR_STOPPED once
 * the state is LF_ENDED, however it ended. One thread at a time. */
int lf_video_next(lf_engine *engine, uint8_t *rgb, size_t capacity,
                  int *width, int *height, int timeout_ms);

#endif
