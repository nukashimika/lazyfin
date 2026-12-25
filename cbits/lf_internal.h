/* Between the video side (engine.c, queue.c, video.c, subtitle.c; owner
 * `graphics`) and the audio side (audio.c, clock.c; owner `audio`).
 *
 * Audio sees only a packet queue to consume, a clock to drive, and the calls
 * below. It never touches lf_engine.
 */
#ifndef LF_INTERNAL_H
#define LF_INTERNAL_H

#include "lazyfin_engine.h"

#include <libavcodec/avcodec.h>
#include <pthread.h>
#include <stddef.h>
#include <time.h>

/* Condition variables timed on CLOCK_MONOTONIC. macOS cannot set a condition's
 * clock, so there the time left is waited for instead. */
static inline void lf_cond_init(pthread_cond_t *cond) {
#ifdef __APPLE__
  pthread_cond_init(cond, NULL);
#else
  pthread_condattr_t attr;
  pthread_condattr_init(&attr);
  pthread_condattr_setclock(&attr, CLOCK_MONOTONIC);
  pthread_cond_init(cond, &attr);
  pthread_condattr_destroy(&attr);
#endif
}

static inline int lf_cond_timedwait(pthread_cond_t *cond, pthread_mutex_t *lock,
                                    const struct timespec *until) {
#ifdef __APPLE__
  struct timespec left;
  clock_gettime(CLOCK_MONOTONIC, &left);
  left.tv_sec = until->tv_sec - left.tv_sec;
  left.tv_nsec = until->tv_nsec - left.tv_nsec;
  if (left.tv_nsec < 0)
    left.tv_sec--, left.tv_nsec += 1000000000L;
  if (left.tv_sec < 0)
    left.tv_sec = left.tv_nsec = 0;
  return pthread_cond_timedwait_relative_np(cond, lock, &left);
#else
  return pthread_cond_timedwait(cond, lock, until);
#endif
}

/* ---- Packet queue (queue.c) ---------------------------------------------
 *
 * One producer (demux thread), one consumer (a decoder thread). Push never
 * blocks: the demux thread bounds the queues by looking at lf_queue_stats, so
 * one full queue cannot starve the other.
 *
 * Every item carries the serial that was current when it was pushed. A seek or
 * track change flushes both queues with a new serial. A consumer that sees the
 * serial change must flush its decoder (and audio its output buffer), and must
 * not publish anything made from older items.
 *
 * The first item of every serial is LF_ITEM_STREAM (for a queue whose kind has
 * a selected stream), so a flush can never lose a pending stream change.
 */
typedef enum {
  LF_ITEM_STREAM, /* (re)open the decoder from par and time_base */
  LF_ITEM_PACKET, /* pkt; timestamps already rebased to media time zero */
  LF_ITEM_EOF,    /* drain the decoder; a later seek may follow */
} lf_item_kind;

typedef struct lf_item {
  lf_item_kind kind;
  unsigned serial;        /* set by push */
  AVPacket *pkt;          /* LF_ITEM_PACKET; owned by the item */
  AVCodecParameters *par; /* LF_ITEM_STREAM; owned by the item */
  AVRational time_base;   /* of the stream, for STREAM and PACKET */
  double skip_until;      /* where this serial starts (start or seek target):
                             discard output before it; audio pads from it */
} lf_item;

typedef struct lf_queue lf_queue;

lf_queue *lf_queue_new(void);
void lf_queue_free(lf_queue *q); /* frees what is left; no thread may use q */
/* Takes ownership of the item's pointers, also on failure. LF_OK or LF_ERR_. */
int lf_queue_push(lf_queue *q, lf_item item);
/* 1: *out now belongs to the caller, who calls lf_item_free; 0: nothing within
 * timeout_ms; LF_ERR_STOPPED: aborted, leave the thread. */
int lf_queue_pop(lf_queue *q, lf_item *out, int timeout_ms);
void lf_queue_flush(lf_queue *q, unsigned serial);
unsigned lf_queue_serial(lf_queue *q); /* cheap: is my work already stale? */
void lf_queue_abort(lf_queue *q);
void lf_queue_stats(lf_queue *q, int *items, size_t *bytes, double *seconds);
void lf_item_free(lf_item *item);

/* ---- Master clock (clock.c, audio) --------------------------------------
 *
 * The media time being heard now. Thread-safe. lf_audio_set_paused pauses it;
 * the engine may too (lf_clock_set_paused is idempotent). A video side that
 * drives it uses an INFINITY horizon and sets it again on a speed change. Audio sets it after each write
 * as (end of written pts) - (output latency * speed). With no audio stream, or
 * after audio failed, the video side sets it from its first picture instead. It
 * also takes over while the clock stands still, the audio queue is empty and
 * pictures are waiting (audio shorter than video, device lost); the next audio
 * write takes it back. Audio writes silence for gaps and a late start, never
 * shifting sound to an earlier time.
 */
typedef struct lf_clock lf_clock;

lf_clock *lf_clock_new(void);
void lf_clock_free(lf_clock *c);
/* It reads pts now and advances at speed, but for at most horizon seconds of
 * real time, so that a starved audio output stops the picture too. */
void lf_clock_set(lf_clock *c, unsigned serial, double pts, double speed,
                  double horizon);
void lf_clock_set_paused(lf_clock *c, int paused); /* freezes the reading */
/* NAN until the clock has been set for this serial. */
double lf_clock_get(lf_clock *c, unsigned serial);

/* ---- Audio pipeline (audio.c) -------------------------------------------
 *
 * queue -> decode -> resample / tempo, on the thread that calls lf_audio_read;
 * audio.c has no thread and no output device. The controls only record the wish
 * and return at once. The engine creates one even with no audio stream, and
 * sets paused, volume, muted and speed right after lf_audio_open, before it
 * pushes the first item.
 */
typedef struct lf_audio lf_audio;

/* in and clock outlive the lf_audio. NULL: no memory. */
lf_audio *lf_audio_open(lf_queue *in, lf_clock *clock);
/* The reader has stopped. */
void lf_audio_close(lf_audio *a);

void lf_audio_set_paused(lf_audio *a, int paused);
void lf_audio_set_volume(lf_audio *a, int percent); /* 0 .. 100 */
void lf_audio_set_muted(lf_audio *a, int muted);
void lf_audio_set_speed(lf_audio *a, double speed); /* pitch preserved */
/* These back lf_pcm_* (same contracts; engine.c forwards). */
int lf_audio_read(lf_audio *a, float *out, int max_frames, int channels,
                  lf_pcm *chunk, int timeout_ms);
void lf_audio_heard(lf_audio *a, unsigned serial, double pts, double speed,
                    double horizon);
void lf_audio_set_drained(lf_audio *a, unsigned serial);
void lf_audio_set_lost(lf_audio *a);
/* Undoes set_lost, on the reading thread. */
void lf_audio_set_found(lf_audio *a);

/* What set_drained recorded for this serial. */
int lf_audio_drained(lf_audio *a, unsigned serial);
/* No sound is possible (lost and not found again, or no decoder). Reads then discard at
 * playback pace, so that the demuxer does not stall, and set no clock. */
int lf_audio_failed(lf_audio *a);

#endif
