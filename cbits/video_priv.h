/* The engine object, shared by engine.c and video.c (owner `graphics`). */
#ifndef LF_VIDEO_PRIV_H
#define LF_VIDEO_PRIV_H

#include "lazyfin_engine.h"
#include "lf_internal.h"
#include "lf_net.h"

#include <libavfilter/avfilter.h>
#include <libavformat/avformat.h>
#include <libswscale/swscale.h>
#include <pthread.h>
#include <stdatomic.h>

#define LF_PICTURES 8 /* decoded ahead */
#define LF_READY 3    /* of those, scaled and converted before they are due */

typedef struct lf_picture {
  AVFrame *frame;
  double pts;
  unsigned serial;
  /* The lf_video_next thread's: RGB24 of frame at width x height. The buffer
   * stays with the slot; width 0 means nothing was prepared for this frame. */
  uint8_t *rgb;
  size_t room;
  int width, height, ready;
} lf_picture;

/* Text subtitles (subtitle.c). Slots count from 0 in track id order. Feeding is
 * for one thread; drawing may run beside it. */
typedef struct lf_subs lf_subs;
lf_subs *lf_subs_new(int count);
/* Make sure there are this many slots. 0: out of memory. */
int lf_subs_reserve(lf_subs *s, int count);
void lf_subs_free(lf_subs *s); /* NULL is ok */
void lf_subs_font(lf_subs *s, const char *name, const uint8_t *data, int size);
/* An embedded track; ignored unless it is text. */
void lf_subs_open(lf_subs *s, int slot, const AVCodecParameters *par, AVRational time_base);
/* 1: the packet added a line that is visible at `showing` seconds. */
int lf_subs_feed(lf_subs *s, int slot, const AVPacket *pkt, double showing);
/* An external file, read whole. On failure the slot stays empty. */
void lf_subs_load(lf_subs *s, int slot, struct lf_net *net, const char *url, AVIOInterruptCB interrupt);
/* The same from memory, SRT, ASS or WebVTT only. 1 if the slot was filled. */
int lf_subs_load_text(lf_subs *s, int slot, const uint8_t *data, size_t size);
void lf_subs_draw(lf_subs *s, int slot, double seconds, uint8_t *rgb, int width, int height);
/* See lf_subtitle_next and lf_subtitle_replace; `now` in seconds. */
int lf_subs_next(lf_subs *s, int slot, double now, double ahead, lf_line *out);
void lf_subs_replace(lf_subs *s, int slot, int index, const char *text);
int lf_subs_current(lf_subs *s, int slot, lf_line *out);

struct lf_engine {
  /* Fixed by lf_open. */
  char *url;
  struct lf_net *net;
  int audio_only, want_audio, want_hardware;
  double start;
  lf_queue *vq, *aq;
  lf_clock *clock;
  lf_audio *audio;
  lf_subtitle_source *external; /* our copies */
  int external_count;
  pthread_t demux, decode;
  int demux_started, decode_started;
  atomic_int stop;

  /* Everything below is guarded by lock; changed is broadcast on news. */
  pthread_mutex_t lock;
  pthread_cond_t changed;
  int state, end_reason;
  char error[160];
  double duration;
  double position; /* what to report while the clock cannot say */
  double played;   /* the last media time shown or heard: the resume point */
  double waiting_since; /* for the network; 0: not waiting */
  int paused, muted, volume;
  int buffering; /* waiting for the network: held like a pause */
  double speed;
  unsigned serial;
  int seek_pending, track_pending;
  double seek_target;
  lf_track *tracks;
  int track_count;
  unsigned tracks_revision;
  double *chapters;
  int chapter_count;

  lf_subs *subs;          /* NULL until the tracks are known */
  int subtitle;           /* selected id; 0: off; -1: not yet decided */
  int embedded_subtitles; /* their slots come first */

  int has_video, has_audio; /* streams being decoded */
  int rotation;             /* quarter turns clockwise */
  int hardware;             /* the latest picture was decoded by a device */
  unsigned read_all;        /* serial for which the input is exhausted */
  unsigned decoded_all;     /* serial for which the video decoder drained */
  int cut_short;            /* the input ended before the media did */

  lf_picture ring[LF_PICTURES];
  int head, count;
  AVFrame *current; /* the picture last handed out */
  double current_pts;
  double lead; /* seconds it lately took to prepare a picture */
  unsigned current_serial;
  int taken;       /* slot current came from, if its pixels are ready; else -1 */
  uint8_t *spare;  /* lf_video_next thread: the buffer being prepared into */
  size_t spare_room;
  double cost;     /* seconds it lately took to prepare one ahead */
  int box_width, box_height, redraw;
  double stall_reading, stall_since;

  /* The lf_video_next thread only. */
  struct SwsContext *sws;
  AVFilterGraph *graph; /* libplacebo or zscale; NULL after a build that failed */
  AVFilterContext *graph_in, *graph_out;
  struct lf_graph_key {
    const void *surfaces; /* hw_frames_ctx data; a new decoder brings new ones */
    int format, source_width, source_height, width, height, trc, gpu;
  } graph_key;
  int64_t graph_pts;
  AVBufferRef *vulkan; /* derived from the decoder's device */
  atomic_int no_gpu_filter; /* libplacebo failed once: CPU from then on */
  uint8_t *scaled;
  size_t scaled_size;
};

double lf_now(void);
/* The next three need the lock. */
void lf_fail(lf_engine *e, const char *message);
void lf_check_finished(lf_engine *e);
void lf_drop_pictures(lf_engine *e);
int lf_sound(lf_engine *e); /* audio is playing and drives the clock */
void *lf_video_decode(void *engine);

#endif
