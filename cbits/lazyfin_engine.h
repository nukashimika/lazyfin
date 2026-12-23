/* The native playback engine, as Haskell sees it (Playback.Native).
 *
 * Threading: every function may be called from any thread, except that
 * lf_close must be the last call and no other call may be running. Only
 * lf_video_next blocks (for at most its timeout); everything else returns at
 * once, so it is safe next to the UI. Unless audio_only, keep calling
 * lf_video_next: unconsumed pictures stall the demuxer and playback never
 * finishes. The same holds for lf_pcm_read and sound. The engine never calls back into Haskell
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

/* ---- Sound --------------------------------------------------------------
 *
 * The engine decodes, resamples and changes tempo; the caller owns the output
 * device and pulls. Samples are interleaved float at LF_PCM_RATE in SDL3's
 * order for the channel count: mono, stereo, 2.1, quad, 4.1 (FL FR LFE BL BR),
 * 5.1, 6.1, 7.1. FFmpeg's default layouts differ at 4 and 5 channels.
 * Gain, pausing the device and latency are the caller's. All lf_pcm_* calls
 * come from one thread at a time.
 */
#define LF_PCM_RATE 48000
#define LF_PCM_MAX_CHANNELS 8

typedef struct lf_pcm {
  unsigned serial; /* a change means: drop everything queued in the device */
  int paused;
  int volume;      /* 0 .. 100; the caller applies it, cubed, as linear gain */
  int muted;
  int frames;      /* written to out; may be 0 */
  int eof;         /* every sample of this serial has been handed out */
  double speed;    /* tempo these samples were made at */
  double end;      /* media time after the last sample handed out */
} lf_pcm;

/* Fill *chunk (always) and up to max_frames frames of out, waiting at most
 * timeout_ms for data. Returns LF_OK, LF_ERR_STOPPED once the state is
 * LF_ENDED, or LF_ERR_ARGUMENT (channels outside 1 .. LF_PCM_MAX_CHANNELS).
 * The channel count may differ from the previous call. */
int lf_pcm_read(lf_engine *engine, float *out, int max_frames, int channels,
                lf_pcm *chunk, int timeout_ms);

/* The media time being heard now is pts, advancing at speed for at most
 * horizon real seconds. Call when the device has taken data, not while paused.
 * A stale serial is ignored. */
void lf_pcm_heard(lf_engine *engine, unsigned serial, double pts, double speed,
                  double horizon);

/* After eof: the last sample of this serial has been heard. */
void lf_pcm_drained(lf_engine *engine, unsigned serial);

/* No sound is possible (no device, or it stopped taking data). audio_failed is
 * set and video runs the clock; keep calling lf_pcm_read, which then discards
 * at playback pace and returns no frames. Lasts until lf_pcm_found. */
void lf_pcm_lost(lf_engine *engine);

/* There is an output again after lf_pcm_lost; otherwise does nothing. Sound
 * resumes from the current position without a seek: what was discarded stays
 * discarded and reads give silence up to the next audio still queued. The clock
 * runs on unheard until lf_pcm_heard takes it back. audio_failed stays set if
 * there is no decoder. */
void lf_pcm_found(lf_engine *engine);

/* Open the graphics card ahead of the first play, which would otherwise wait
 * for it. Blocks for about half a second; call from any thread. Without a usable
 * card it does nothing. */
void lf_gpu_prepare(void);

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
/* Add the contents of an SRT, ASS or WebVTT file to what is playing and show it.
 * Returns its track id, or 0 if it is not such a file.
 * Call from one thread only. */
int lf_add_subtitle(lf_engine *e, const char *text, size_t size, const char *title,
                    const char *language);
void lf_select_track(lf_engine *engine, int kind, int id); /* 0: none */

/* ---- Rewriting text subtitles -------------------------------------------
 *
 * Pulled, like everything else: the engine never waits for a rewrite, and draws
 * a line as it was read until one arrives. A line never changes while it is on
 * screen. Picture subtitles have no lines. */
#define LF_LINE_BYTES 4096
typedef struct lf_line {
  int track, index;         /* to hand back to lf_subtitle_replace */
  double start, end;
  char text[LF_LINE_BYTES]; /* the ASS event text, markup included */
} lf_line;

/* The next line of the selected track due within `ahead` seconds that is not on
 * screen and has not been handed out before. 1: *out is filled; 0: none. */
int lf_subtitle_next(lf_engine *engine, double ahead, lf_line *out);
/* The text on screen in the latest picture: the selected track's lines, markup
 * included, apart by '\n'; start and end span them. 0: none, or no text track.
 * track and index are not set. */
int lf_subtitle_current(lf_engine *engine, lf_line *out);
/* Too late, and ignored, if the line is on screen by now. */
void lf_subtitle_replace(lf_engine *engine, int track, int index, const char *text);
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
