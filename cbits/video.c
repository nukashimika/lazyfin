/* Video decode (in hardware where it works), pacing and scaling. */
#include "video_priv.h"

#include <libavfilter/buffersink.h>
#include <libavfilter/buffersrc.h>
#include <libavutil/hwcontext.h>
#include <libavutil/imgutils.h>
#include <libavutil/mem.h>
#include <libavutil/opt.h>
#include <math.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

static void lock(lf_engine *e) { pthread_mutex_lock(&e->lock); }
static void unlock(lf_engine *e) { pthread_mutex_unlock(&e->lock); }

/* With the lock held: wait for news, but no longer than this. */
static void wait_for(lf_engine *e, double seconds) {
  struct timespec until;
  clock_gettime(CLOCK_MONOTONIC, &until);
  long ns = until.tv_nsec + (long)(seconds * 1e9);
  until.tv_sec += ns / 1000000000L;
  until.tv_nsec = ns % 1000000000L;
  pthread_cond_timedwait(&e->changed, &e->lock, &until);
}

/* ---- Decode thread ------------------------------------------------------ */

typedef struct decoder {
  AVCodecContext *codec;
  AVRational time_base;
  AVFrame *frame;
  unsigned serial;
  double skip_until, next_pts, duration;
  /* The device is made once; VA-API for AMD and Intel, NVDEC for NVIDIA. */
  AVBufferRef *device;
  enum AVPixelFormat surface; /* what the device decodes to */
  int probed, broken;         /* broken: it failed, software from now on */
} decoder;

static enum AVPixelFormat choose(AVCodecContext *codec, const enum AVPixelFormat *offered) {
  const decoder *d = codec->opaque;
  for (const enum AVPixelFormat *f = offered; *f != AV_PIX_FMT_NONE; f++)
    if (*f == d->surface)
      return *f;
  /* Not for this stream: FFmpeg asks again without it, and we take software. */
  return avcodec_default_get_format(codec, offered);
}

/* The format this codec decodes to on a device of this type. */
static enum AVPixelFormat surface_of(const AVCodec *codec, enum AVHWDeviceType type) {
  const AVCodecHWConfig *config;
  for (int i = 0; (config = avcodec_get_hw_config(codec, i)); i++)
    if (config->methods & AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX && config->device_type == type)
      return config->pix_fmt;
  return AV_PIX_FMT_NONE;
}

/* Opening the card costs about half a second, so each device is opened once and
 * kept for the life of the process.
 * ponytail: never reopened; if a suspend or driver reset kills one, pictures
 * fall back to the CPU until Lazyfin restarts. */
static const enum AVHWDeviceType device_types[] = {AV_HWDEVICE_TYPE_VAAPI, AV_HWDEVICE_TYPE_CUDA};
static pthread_mutex_t devices_lock = PTHREAD_MUTEX_INITIALIZER;

static AVBufferRef *shared_device(int i) {
  static AVBufferRef *devices[2];
  static int tried[2];
  pthread_mutex_lock(&devices_lock);
  if (!tried[i]) {
    tried[i] = 1;
    if (av_hwdevice_ctx_create(&devices[i], device_types[i], NULL, NULL, 0) < 0)
      devices[i] = NULL;
  }
  AVBufferRef *ref = devices[i] ? av_buffer_ref(devices[i]) : NULL;
  pthread_mutex_unlock(&devices_lock);
  return ref;
}

/* The Vulkan device of the card that holds the frames. */
static AVBufferRef *shared_vulkan(AVBufferRef *card) {
  static AVBufferRef *vulkan;
  static const uint8_t *of;
  pthread_mutex_lock(&devices_lock);
  if (vulkan && of != card->data)
    av_buffer_unref(&vulkan);
  if (!vulkan && av_hwdevice_ctx_create_derived(&vulkan, AV_HWDEVICE_TYPE_VULKAN, card, 0) >= 0)
    of = card->data;
  AVBufferRef *ref = vulkan ? av_buffer_ref(vulkan) : NULL;
  pthread_mutex_unlock(&devices_lock);
  return ref;
}

void lf_gpu_prepare(void) {
  lf_net_quiet(); /* libva complains through av_log */
  for (int i = 0; i < 2; i++) {
    AVBufferRef *card = shared_device(i);
    if (!card)
      continue;
    AVBufferRef *vulkan = shared_vulkan(card);
    av_buffer_unref(&vulkan);
    av_buffer_unref(&card);
    return;
  }
}

/* libplacebo compiles its shaders for every new filter, about a quarter of a
 * second; kept on disk they load in a few tens of milliseconds. */
static void cache_shaders(AVFilterContext *filter) {
  const char *cache = getenv("XDG_CACHE_HOME"), *home = getenv("HOME");
  char path[1024];
  int n = cache && *cache == '/' ? snprintf(path, sizeof path, "%s", cache)
          : home                 ? snprintf(path, sizeof path, "%s/.cache", home)
                                 : -1;
  if (n < 0 || (size_t)n + sizeof "/lazyfin/shaders/" > sizeof path)
    return;
  const char *parts[] = {"", "/lazyfin", "/shaders"};
  for (int i = 0; i < 3; i++) {
    n += snprintf(path + n, sizeof path - (size_t)n, "%s", parts[i]);
    mkdir(path, 0700); /* usually there already */
  }
  snprintf(path + n, sizeof path - (size_t)n, "/");
  av_opt_set(filter, "shader_cache", path, AV_OPT_SEARCH_CHILDREN);
}

static void attach_device(decoder *d, const AVCodec *codec) {
  for (int i = 0; i < 2 && !d->probed; i++) {
    if (surface_of(codec, device_types[i]) == AV_PIX_FMT_NONE)
      continue;
    if ((d->device = shared_device(i)))
      break;
  }
  d->probed = 1; /* every seek reopens the decoder; do not try again */
  if (!d->device)
    return;
  d->surface = surface_of(codec, ((AVHWDeviceContext *)d->device->data)->type);
  if (d->surface == AV_PIX_FMT_NONE || !(d->codec->hw_device_ctx = av_buffer_ref(d->device)))
    return;
  d->codec->opaque = d;
  d->codec->get_format = choose;
  d->codec->extra_hw_frames = LF_PICTURES + 1; /* the ring and the current one */
  /* Each frame thread holds surfaces, and the hardware has only so many. */
  d->codec->thread_count = 4;
  d->codec->extra_hw_frames = LF_PICTURES + 4; /* the ring and the ones on screen */
}

static int stream_open(decoder *d, const lf_item *item, int hardware) {
  avcodec_free_context(&d->codec);
  const AVCodec *codec = avcodec_find_decoder(item->par->codec_id);
  if (!codec || !(d->codec = avcodec_alloc_context3(codec)))
    return 0;
  if (avcodec_parameters_to_context(d->codec, item->par) < 0)
    return 0;
  d->codec->pkt_timebase = item->time_base;
  d->codec->thread_count = 0;
  if (hardware && !d->broken)
    attach_device(d, codec);
  if (avcodec_open2(d->codec, codec, NULL) < 0) {
    if (!d->codec->hw_device_ctx)
      return 0;
    d->broken = 1;
    return stream_open(d, item, 0);
  }
  d->time_base = item->time_base;
  d->duration = item->par->framerate.num > 0 ? av_q2d(av_inv_q(item->par->framerate)) : 0.04;
  d->next_pts = d->skip_until;
  return 1;
}

/* Put a decoded frame into the ring, waiting for room. */
static void keep(lf_engine *e, decoder *d, int hardware) {
  int64_t ts = d->frame->best_effort_timestamp;
  double pts = ts == AV_NOPTS_VALUE ? d->next_pts : ts * av_q2d(d->time_base);
  d->next_pts = pts + d->duration;
  if (pts + d->duration <= d->skip_until + 0.001)
    return; /* before the seek target */
  AVFrame *held = av_frame_alloc();
  if (!held)
    return;
  av_frame_move_ref(held, d->frame);
  lock(e);
  while (e->count == LF_PICTURES && !atomic_load(&e->stop) && e->serial == d->serial)
    wait_for(e, 0.05);
  if (!atomic_load(&e->stop) && e->serial == d->serial) {
    lf_picture *slot = &e->ring[(e->head + e->count) % LF_PICTURES];
    slot->frame = held, slot->pts = pts, slot->serial = d->serial;
    slot->width = slot->height = slot->ready = 0;
    e->count++;
    e->hardware = hardware;
    held = NULL;
    pthread_cond_broadcast(&e->changed);
  }
  unlock(e);
  av_frame_free(&held);
}

/* The device let us down (one rejected packet is enough): software for the rest
 * of this playback, reopened by seeking to where we are, which sends the stream
 * again. The seek flushes sound too, so a short gap can be heard. */
static void give_up_hardware(lf_engine *e, decoder *d) {
  d->broken = 1;
  avcodec_free_context(&d->codec);
  lf_seek(e, 0, 1);
}

/* Bring a picture out of the device; the ring holds only system memory. */
static int download(AVFrame *frame) {
  AVFrame *copy = av_frame_alloc();
  int ok = copy && av_hwframe_transfer_data(copy, frame, 0) >= 0 && av_frame_copy_props(copy, frame) >= 0;
  if (ok) {
    av_frame_unref(frame);
    av_frame_move_ref(frame, copy);
  }
  av_frame_free(&copy);
  return ok;
}

static void decode(lf_engine *e, decoder *d, const AVPacket *pkt) {
  if (!d->codec)
    return;
  int on_device = d->codec->hw_device_ctx != NULL;
  int err = avcodec_send_packet(d->codec, pkt);
  if (err < 0 && pkt) {
    if (on_device)
      give_up_hardware(e, d);
    return; /* in software a damaged packet is skipped */
  }
  while (!atomic_load(&e->stop)) {
    err = avcodec_receive_frame(d->codec, d->frame);
    if (err < 0)
      break;
    int hardware = d->frame->hw_frames_ctx != NULL;
    /* NVIDIA frames stay on the card for libplacebo. */
    int stays = d->frame->format == AV_PIX_FMT_CUDA && !atomic_load(&e->no_gpu_filter);
    if (hardware && !stays && !download(d->frame)) {
      av_frame_unref(d->frame);
      give_up_hardware(e, d);
      return;
    }
    keep(e, d, hardware);
    av_frame_unref(d->frame);
  }
  if (on_device && err != AVERROR(EAGAIN) && err != AVERROR_EOF && err < 0)
    give_up_hardware(e, d);
}

void *lf_video_decode(void *arg) {
  lf_engine *e = arg;
  decoder d = {.frame = av_frame_alloc()};
  lf_item item;
  int r;
  if (!d.frame) {
    lock(e);
    lf_fail(e, "Out of memory");
    unlock(e);
    return NULL;
  }
  while ((r = lf_queue_pop(e->vq, &item, 100)) != LF_ERR_STOPPED) {
    if (r != 1)
      continue;
    if (item.serial != d.serial) {
      if (d.codec)
        avcodec_flush_buffers(d.codec);
      d.serial = item.serial;
      d.next_pts = item.skip_until;
    }
    d.skip_until = item.skip_until;
    switch (item.kind) {
    case LF_ITEM_STREAM:
      if (!stream_open(&d, &item, e->want_hardware)) {
        avcodec_free_context(&d.codec);
        lock(e);
        lf_fail(e, "No decoder for this video");
        unlock(e);
      }
      break;
    case LF_ITEM_PACKET:
      decode(e, &d, item.pkt);
      break;
    case LF_ITEM_EOF:
      decode(e, &d, NULL);
      if (!d.codec)
        break; /* gave up while draining: the seek brings this round again */
      avcodec_flush_buffers(d.codec); /* a later seek may follow */
      lock(e);
      e->decoded_all = d.serial;
      pthread_cond_broadcast(&e->changed);
      unlock(e);
      break;
    }
    lf_item_free(&item);
  }
  av_frame_free(&d.frame);
  avcodec_free_context(&d.codec);
  av_buffer_unref(&d.device);
  return NULL;
}

/* ---- Pacing ------------------------------------------------------------- */

/* With the lock held: move the picture at the head of the ring to current. */
static void take(lf_engine *e) {
  lf_picture *p = &e->ring[e->head];
  av_frame_unref(e->current);
  av_frame_move_ref(e->current, p->frame);
  av_frame_free(&p->frame);
  e->taken = p->ready ? e->head : -1;
  e->current_pts = p->pts;
  e->current_serial = p->serial;
  if (!e->seek_pending)
    e->position = e->played = p->pts;
  e->head = (e->head + 1) % LF_PICTURES;
  e->count--;
  pthread_cond_broadcast(&e->changed); /* room in the ring */
}

/* Sound has stopped moving the clock although pictures wait: move it ourselves. */
static int stalled(lf_engine *e, double reading) {
  int items;
  size_t bytes;
  double seconds;
  if (reading != e->stall_reading && !(isnan(reading) && isnan(e->stall_reading))) {
    e->stall_reading = reading;
    e->stall_since = lf_now();
    return 0;
  }
  lf_queue_stats(e->aq, &items, &bytes, &seconds);
  return items == 0 && lf_now() - e->stall_since > 0.5;
}

/* With the lock held. 1: current is a new picture; otherwise *due says how long
 * until looking again is worthwhile. */
static int advance(lf_engine *e, double *due) {
  *due = 0.01;
  while (e->count && e->ring[e->head].serial != e->serial) {
    av_frame_free(&e->ring[e->head].frame);
    e->head = (e->head + 1) % LF_PICTURES;
    e->count--;
  }
  if (!e->count || e->seek_pending)
    return 0;
  double pts = e->ring[e->head].pts;
  if (e->current_serial != e->serial) { /* the first one shows at once, even paused */
    if (!lf_sound(e))
      lf_clock_set(e->clock, e->serial, pts, e->speed, INFINITY);
    take(e);
    return 1;
  }
  if (e->paused || e->buffering)
    return 0;
  double t = lf_clock_get(e->clock, e->serial);
  if ((lf_sound(e) && stalled(e, t)) || (!lf_sound(e) && isnan(t))) {
    lf_clock_set(e->clock, e->serial, pts, e->speed, INFINITY);
    t = pts;
  }
  if (isnan(t))
    return 0;
  /* Preparing a picture takes a while, and more of the film passes meanwhile the
   * faster it plays: start that much early. */
  t += e->lead * e->speed;
  if (pts > t) {
    *due = fmin((pts - t) / e->speed, 0.01);
    return 0;
  }
  /* Late pictures are dropped while a newer one is also due. */
  while (e->count > 1 && e->ring[(e->head + 1) % LF_PICTURES].pts <= t) {
    av_frame_free(&e->ring[e->head].frame);
    e->head = (e->head + 1) % LF_PICTURES;
    e->count--;
  }
  take(e);
  return 1;
}

/* ---- Scaling ------------------------------------------------------------ */

/* The size a frame is shown at: its display aspect fitted into the box. */
static void fitted(const AVFrame *f, int turns, int box_w, int box_h, int *width, int *height) {
  double sar = f->sample_aspect_ratio.num > 0 ? av_q2d(f->sample_aspect_ratio) : 1;
  double w = f->width * sar, h = f->height;
  if (turns % 2) {
    double swap = w;
    w = h;
    h = swap;
  }
  double scale = box_w >= 2 && box_h >= 2 ? fmin(box_w / w, box_h / h) : 1;
  *width = (int)fmax(2, lround(w * scale));
  *height = (int)fmax(2, lround(h * scale));
}

/* Quarter turns clockwise; w and h are the source's size. */
static void rotate(const uint8_t *from, int stride, int w, int h, int turns, uint8_t *to) {
  int out_w = turns % 2 ? h : w, out_h = turns % 2 ? w : h;
  for (int y = 0; y < out_h; y++)
    for (int x = 0; x < out_w; x++) {
      int sx = turns == 1 ? y : turns == 2 ? w - 1 - x : w - 1 - y;
      int sy = turns == 1 ? h - 1 - x : turns == 2 ? h - 1 - y : x;
      memcpy(to + 3 * (y * out_w + x), from + sy * stride + 3 * sx, 3);
    }
}

/* PQ or HLG, which look washed out when shown as they are, or Dolby Vision:
 * profile 5 declares no transfer and comes out green without its metadata. */
static int is_hdr(const AVFrame *f) {
  return f->color_trc == AVCOL_TRC_SMPTE2084 || f->color_trc == AVCOL_TRC_ARIB_STD_B67 ||
         av_frame_get_side_data(f, AV_FRAME_DATA_DOVI_METADATA);
}

/* A graph from frames like f, through `chain`, to RGB24. NULL: it cannot be built. */
static int build_graph(lf_engine *e, const AVFrame *f, const char *chain) {
  AVFilterGraph *graph = avfilter_graph_alloc();
  AVBufferSrcParameters *par = av_buffersrc_parameters_alloc();
  AVFilterInOut *in = NULL, *out = NULL;
  AVFilterContext *source = NULL, *sink = NULL;
  AVFilterGraphSegment *segment = NULL;
  int ok = graph && par && (source = avfilter_graph_alloc_filter(graph, avfilter_get_by_name("buffer"), "in"));
  if (ok) {
    par->format = f->format, par->width = f->width, par->height = f->height;
    par->time_base = (AVRational){1, 25};
    par->sample_aspect_ratio = f->sample_aspect_ratio;
    par->color_space = f->colorspace, par->color_range = f->color_range;
    par->hw_frames_ctx = f->hw_frames_ctx;
    ok = av_buffersrc_parameters_set(source, par) >= 0 && avfilter_init_str(source, NULL) >= 0 &&
         avfilter_graph_create_filter(&sink, avfilter_get_by_name("buffersink"), "out", NULL, NULL, graph) >= 0 &&
         avfilter_graph_segment_parse(graph, chain, 0, &segment) >= 0 &&
         avfilter_graph_segment_create_filters(segment, 0) >= 0;
  }
  /* Frames on the card: hwupload and libplacebo need the same Vulkan device,
   * derived from the frames', before they start. */
  if (ok && f->hw_frames_ctx) {
    AVBufferRef *card = ((AVHWFramesContext *)f->hw_frames_ctx->data)->device_ref;
    if (!e->vulkan)
      ok = (e->vulkan = shared_vulkan(card)) != NULL;
    for (unsigned i = 0; i < graph->nb_filters && ok; i++)
      if (graph->filters[i]->filter->flags & AVFILTER_FLAG_HWDEVICE)
        ok = (graph->filters[i]->hw_device_ctx = av_buffer_ref(e->vulkan)) != NULL;
  }
  for (unsigned i = 0; ok && i < graph->nb_filters; i++)
    if (!strcmp(graph->filters[i]->filter->name, "libplacebo"))
      cache_shaders(graph->filters[i]);
  if (ok)
    ok = avfilter_graph_segment_apply(segment, 0, &in, &out) >= 0 && in && out &&
         avfilter_link(source, 0, in->filter_ctx, in->pad_idx) >= 0 &&
         avfilter_link(out->filter_ctx, out->pad_idx, sink, 0) >= 0;
  avfilter_graph_segment_free(&segment);
  if (ok) {
    ok = avfilter_graph_config(graph, NULL) >= 0;
  }
  avfilter_inout_free(&in);
  avfilter_inout_free(&out);
  av_free(par);
  if (!ok)
    avfilter_graph_free(&graph);
  e->graph = graph, e->graph_in = source, e->graph_out = sink;
  return ok;
}

/* f as RGB24 of at least width x height, by libplacebo on the GPU or by zscale
 * (HDR only, even sizes only). NULL: that way does not work here. */
static AVFrame *filtered(lf_engine *e, const AVFrame *f, int width, int height, int gpu) {
  AVFrame *in = av_frame_clone(f), *out = av_frame_alloc();
  if (!in || !out)
    goto failed;
  if (is_hdr(in)) {
    if (in->colorspace == AVCOL_SPC_UNSPECIFIED)
      in->colorspace = AVCOL_SPC_BT2020_NCL;
    if (in->color_primaries == AVCOL_PRI_UNSPECIFIED)
      in->color_primaries = AVCOL_PRI_BT2020;
  }
  if (in->color_range == AVCOL_RANGE_UNSPECIFIED)
    in->color_range = AVCOL_RANGE_MPEG;
  if (!gpu)
    width = (width + 1) & ~1, height = (height + 1) & ~1;

  struct lf_graph_key key;
  memset(&key, 0, sizeof key);
  key.surfaces = in->hw_frames_ctx ? in->hw_frames_ctx->data : NULL;
  key.format = in->format, key.source_width = in->width, key.source_height = in->height;
  key.width = width, key.height = height, key.trc = in->color_trc, key.gpu = gpu;
  if (memcmp(&key, &e->graph_key, sizeof key)) {
    char chain[512];
    if (gpu)
      /* The same library mpv maps with. Frames on the card go to Vulkan first. */
      snprintf(chain, sizeof chain,
               "%slibplacebo=w=%d:h=%d:colorspace=gbr:color_primaries=bt709:color_trc=bt709:range=pc:format=rgba"
               "%s,format=rgb24",
               in->hw_frames_ctx ? "hwupload," : "", width, height,
               in->hw_frames_ctx ? ",hwdownload,format=rgba" : "");
    else
      /* Scale first: mapping 4K costs five times as much. A 203 nit reference
       * white is close to what libplacebo gives. */
      snprintf(chain, sizeof chain,
               "zscale=w=%d:h=%d,zscale=t=linear:npl=203,format=gbrpf32le,zscale=p=bt709,"
               "tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=pc,format=rgb24",
               width, height);
    avfilter_graph_free(&e->graph);
    build_graph(e, in, chain);
    e->graph_key = key;
  }
  /* libplacebo keeps a frame until it has seen the next one: send this one
   * twice and take the output that carries the first timestamp. */
  int64_t wanted = e->graph_pts;
  e->graph_pts += 2;
  if (!e->graph)
    goto failed;
  for (int64_t pts = wanted; pts < wanted + 2; pts++) {
    in->pts = pts;
    in->duration = 1;
    if (av_buffersrc_add_frame_flags(e->graph_in, in, AV_BUFFERSRC_FLAG_KEEP_REF) < 0)
      goto failed;
  }
  do {
    av_frame_unref(out);
    if (av_buffersink_get_frame(e->graph_out, out) < 0)
      goto failed;
  } while (out->pts < wanted);
  av_frame_free(&in);
  return out;
failed:
  av_frame_free(&in);
  av_frame_free(&out);
  return NULL;
}

static int render(lf_engine *e, const AVFrame *f, int turns, int width, int height, uint8_t *rgb) {
  int w = turns % 2 ? height : width, h = turns % 2 ? width : height;
  /* The GPU takes what is already on it, and HDR. Ordinary pictures in system
   * memory are cheap enough for swscale. */
  AVFrame *mapped = NULL, *local = NULL;
  if ((f->hw_frames_ctx || is_hdr(f)) && !atomic_load(&e->no_gpu_filter)) {
    mapped = filtered(e, f, w, h, 1);
    if (!mapped)
      atomic_store(&e->no_gpu_filter, 1);
  }
  if (!mapped && f->hw_frames_ctx) {
    local = av_frame_alloc();
    if (!local || av_hwframe_transfer_data(local, f, 0) < 0 || av_frame_copy_props(local, f) < 0) {
      av_frame_free(&local);
      return 0;
    }
    f = local;
  }
  if (!mapped && is_hdr(f))
    mapped = filtered(e, f, w, h, 0);
  if (mapped) {
    if (turns)
      rotate(mapped->data[0], mapped->linesize[0], w, h, turns, rgb);
    else
      for (int y = 0; y < height; y++)
        memcpy(rgb + (size_t)y * width * 3, mapped->data[0] + (ptrdiff_t)y * mapped->linesize[0], (size_t)width * 3);
    av_frame_free(&mapped);
    av_frame_free(&local);
    return 1;
  }
  /* swscale may write past the end of a row: give it room of its own. */
  int stride = (w * 3 + 127) & ~63;
  size_t size = (size_t)stride * (size_t)(h + 1);
  if (size > e->scaled_size) {
    av_free(e->scaled);
    e->scaled = av_malloc(size);
    e->scaled_size = e->scaled ? size : 0;
    if (!e->scaled) {
      av_frame_free(&local);
      return 0;
    }
  }
  e->sws = sws_getCachedContext(e->sws, f->width, f->height, f->format, w, h,
                                AV_PIX_FMT_RGB24, SWS_BILINEAR, NULL, NULL, NULL);
  if (!e->sws) {
    av_frame_free(&local);
    return 0;
  }
  int space = f->colorspace != AVCOL_SPC_UNSPECIFIED ? (int)f->colorspace
              : f->height >= 720                     ? SWS_CS_ITU709
                                                     : SWS_CS_ITU601;
  /* Refused for sources that are RGB already, which need no matrix. */
  sws_setColorspaceDetails(e->sws, sws_getCoefficients(space), f->color_range == AVCOL_RANGE_JPEG,
                           sws_getCoefficients(SWS_CS_DEFAULT), 1, 0, 1 << 16, 1 << 16);
  uint8_t *planes[4] = {e->scaled};
  int strides[4] = {stride};
  sws_scale(e->sws, (const uint8_t *const *)f->data, f->linesize, 0, f->height, planes, strides);
  av_frame_free(&local);
  if (turns)
    rotate(e->scaled, stride, w, h, turns, rgb);
  else
    for (int y = 0; y < height; y++)
      memcpy(rgb + (size_t)y * width * 3, e->scaled + (size_t)y * stride, (size_t)width * 3);
  return 1;
}

/* With the lock held: scale and convert one of the next pictures ahead of time.
 * 0: there is none to do. Unlocks while it works. */
static int prepare(lf_engine *e, AVFrame *held) {
  if (e->seek_pending || e->current_serial != e->serial)
    return 0;
  double t = lf_clock_get(e->clock, e->serial);
  for (int i = 0; i < e->count && i < LF_READY; i++) {
    int at = (e->head + i) % LF_PICTURES;
    lf_picture *p = &e->ring[at];
    int turns = e->rotation, w, h;
    if (p->serial != e->serial)
      return 0;
    fitted(p->frame, turns, e->box_width, e->box_height, &w, &h);
    if (p->width == w && p->height == h)
      continue;
    /* Not while it would make the picture due next late. */
    if (i && !e->paused && (e->ring[e->head].pts - t) / e->speed < e->cost)
      return 0;
    size_t size = (size_t)w * (size_t)h * 3;
    if (size > e->spare_room) {
      av_free(e->spare);
      e->spare = av_malloc(size);
      e->spare_room = e->spare ? size : 0;
    }
    if (!e->spare || av_frame_ref(held, p->frame) < 0)
      return 0;
    AVFrame *frame = p->frame;
    double pts = p->pts;
    unsigned serial = p->serial;
    unlock(e);
    double began = lf_now();
    int ok = render(e, held, turns, w, h, e->spare);
    av_frame_unref(held);
    double took = fmin(lf_now() - began, 0.1);
    lock(e);
    e->cost += (took - e->cost) / 8;
    /* A seek may have emptied the slot, or filled it again, meanwhile. */
    if (p->frame == frame && p->pts == pts && p->serial == serial) {
      uint8_t *rgb = p->rgb;
      size_t room = p->room;
      p->rgb = e->spare, p->room = e->spare_room;
      e->spare = rgb, e->spare_room = room;
      p->width = w, p->height = h, p->ready = ok;
    }
    return 1;
  }
  return 0;
}

int lf_video_next(lf_engine *e, uint8_t *rgb, size_t capacity,
                  int *width, int *height, int timeout_ms) {
  *width = *height = 0;
  double deadline = lf_now() + timeout_ms / 1000.0;
  AVFrame *shown = av_frame_alloc();
  if (!shown)
    return LF_ERR_MEMORY;
  int result;
  lock(e);
  for (;;) {
    lf_check_finished(e);
    if (e->state == LF_ENDED) {
      result = LF_ERR_STOPPED;
      break;
    }
    double due;
    int fresh = advance(e, &due);
    if (fresh || (e->redraw && e->current->buf[0] && e->current_serial == e->serial)) {
      int turns = e->rotation, w, h;
      fitted(e->current, turns, e->box_width, e->box_height, &w, &h);
      if ((size_t)w * (size_t)h * 3 > capacity) {
        e->redraw = 1; /* for the next call, with room */
        result = LF_ERR_ARGUMENT;
        break;
      }
      e->redraw = 0;
      if (av_frame_ref(shown, e->current) < 0) {
        result = LF_ERR_MEMORY;
        break;
      }
      lf_subs *subs = e->subs;
      int subtitle = e->subtitle;
      double pts = e->current_pts;
      /* Prepared already: only this thread touches a slot's pixels, so they
       * stay ours after the lock. */
      const uint8_t *ready = NULL;
      if (fresh && e->taken >= 0 && e->ring[e->taken].width == w && e->ring[e->taken].height == h)
        ready = e->ring[e->taken].rgb;
      unlock(e);
      double began = lf_now();
      if (ready)
        memcpy(rgb, ready, (size_t)w * (size_t)h * 3);
      result = ready ? 1 : render(e, shown, turns, w, h, rgb);
      av_frame_free(&shown);
      if (result) {
        if (subs && subtitle > 0)
          lf_subs_draw(subs, subtitle - 1, pts, rgb, w, h);
        *width = w, *height = h;
        /* ponytail: the terminal's own drawing is not counted; measure it on the
         * screen if the picture still trails. */
        double took = fmin(lf_now() - began, 0.1);
        lock(e);
        e->lead += (took - e->lead) / 8;
        unlock(e);
        return result;
      }
      /* A black picture for ever would say nothing: give up. */
      lock(e);
      lf_fail(e, "Cannot convert the picture");
      unlock(e);
      return LF_ERR_STOPPED;
    }
    double left = deadline - lf_now();
    if (left <= 0) {
      result = 0;
      break;
    }
    if (prepare(e, shown))
      continue;
    wait_for(e, fmin(left, due));
  }
  unlock(e);
  av_frame_free(&shown);
  return result;
}
