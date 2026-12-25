/* The second reader behind lf_clip.h. It shares nothing with a running engine. */
#include "lf_clip.h"
#include "lazyfin_engine.h"
#include "lf_net.h"

#include <libavcodec/avcodec.h>
#include <libavfilter/buffersink.h>
#include <libavfilter/buffersrc.h>
#include <libavutil/avstring.h>
#include <libavutil/display.h>
#include <libavutil/opt.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define AUDIO_BYTES (4u << 20) /* 60 s at 128 kbit/s is under 1 MiB */
#define IMAGE_BYTES (8u << 20)
#define IMAGE_SIDE 1920

typedef struct job {
  lf_net *net;
  AVFormatContext *in;
  AVCodecContext *dec, *enc;
  AVFilterGraph *graph;
  AVFilterContext *source, *sink;
  AVPacket *packet;
  AVFrame *frame, *kept; /* just decoded; the picture to take, or filtered sound */
  int stream;
  double origin; /* media time zero, in the container's seconds, as the engine has it */
  uint8_t *data;
  size_t size, room;
  const int *stop;
  char *error;
} job;

static int stopped(void *arg) {
  const job *j = arg;
  return atomic_load_explicit((const atomic_int *)j->stop, memory_order_relaxed);
}

/* Sets the message unless there is one already; returns err, or -1 for none. */
static int fail(job *j, const char *what, int err) {
  char why[AV_ERROR_MAX_STRING_SIZE] = "";
  if (!j->error[0]) {
    if (err && av_strerror(err, why, sizeof why) == 0)
      snprintf(j->error, LF_CLIP_ERROR, "%s: %s", what, why);
    else
      av_strlcpy(j->error, what, LF_CLIP_ERROR);
  }
  return err < 0 ? err : -1;
}

static int open_media(job *j, const char *url, const char *auth_header) {
  j->packet = av_packet_alloc();
  j->frame = av_frame_alloc();
  j->kept = av_frame_alloc();
  j->in = avformat_alloc_context();
  j->net = lf_net_new(url, auth_header); /* also silences FFmpeg */
  if (!j->packet || !j->frame || !j->kept || !j->in || !j->net)
    return fail(j, "Cannot open", 0); /* no memory, or a header with a line break */
  j->in->interrupt_callback = (AVIOInterruptCB){stopped, j};
  AVDictionary *options = NULL;
  if (lf_net_attach(j->net, j->in, &options) != LF_OK) {
    av_dict_free(&options);
    return fail(j, "Cannot open", AVERROR(ENOMEM));
  }
  int err = avformat_open_input(&j->in, url, NULL, &options); /* frees in on failure */
  av_dict_free(&options);
  if (err >= 0)
    err = avformat_find_stream_info(j->in, NULL);
  if (err < 0)
    return lf_net_tls_failed(j->net)
               ? fail(j, "Certificate rejected or TLS handshake failed", 0)
               : fail(j, "Cannot open", err);
  j->origin = j->in->start_time == AV_NOPTS_VALUE ? 0 : (double)j->in->start_time / AV_TIME_BASE;
  return 0;
}

/* A decoder for j->stream, and the input a second before `at`: decoders need a
 * run-up, and some containers land late. */
static int decode_from(job *j, double at) {
  const AVStream *s = j->in->streams[j->stream];
  const AVCodec *codec = avcodec_find_decoder(s->codecpar->codec_id);
  j->dec = avcodec_alloc_context3(codec);
  if (!codec || !j->dec)
    return fail(j, "Cannot decode", AVERROR_DECODER_NOT_FOUND);
  int err = avcodec_parameters_to_context(j->dec, s->codecpar);
  j->dec->pkt_timebase = s->time_base;
  j->dec->thread_count = 4;
  if (err >= 0)
    err = avcodec_open2(j->dec, codec, NULL);
  if (err < 0)
    return fail(j, "Cannot decode", err);
  /* Failing means reading from the start, which the time limit bounds. */
  if (at > 1)
    av_seek_frame(j->in, -1, (int64_t)((at - 1 + j->origin) * AV_TIME_BASE), AVSEEK_FLAG_BACKWARD);
  return 0;
}

/* The next frame of j->stream in j->frame: 1, 0 at the end, or an error. */
static int next_frame(job *j) {
  for (;;) {
    if (stopped(j))
      return AVERROR_EXIT;
    int err = avcodec_receive_frame(j->dec, j->frame);
    if (!err)
      return 1;
    if (err == AVERROR_EOF)
      return 0;
    if (err != AVERROR(EAGAIN) && err != AVERROR_INVALIDDATA)
      return err;
    err = av_read_frame(j->in, j->packet);
    if (err >= 0) {
      err = j->packet->stream_index == j->stream ? avcodec_send_packet(j->dec, j->packet) : 0;
      av_packet_unref(j->packet);
    } else {
      /* A connection that broke is not the end of the file. */
      if (j->in->pb && j->in->pb->error < 0 && j->in->pb->error != AVERROR_EOF)
        return j->in->pb->error;
      if (err != AVERROR_EOF)
        return err;
      err = avcodec_send_packet(j->dec, NULL);
    }
    /* A damaged packet is skipped, as in the player. */
    if (err < 0 && err != AVERROR_INVALIDDATA && err != AVERROR_EOF)
      return err;
  }
}

/* When j->frame is, in media time; NAN: it does not say. */
static double frame_time(const job *j) {
  int64_t ts = j->frame->best_effort_timestamp;
  return ts == AV_NOPTS_VALUE ? NAN
                              : (double)ts * av_q2d(j->in->streams[j->stream]->time_base) - j->origin;
}

static int append(job *j, const AVPacket *packet, size_t limit) {
  size_t size = j->size + (size_t)packet->size;
  if (size > limit)
    return fail(j, "The result is too large", 0);
  if (size > j->room) {
    size_t room = size * 2 < limit ? size * 2 : limit;
    uint8_t *data = realloc(j->data, room);
    if (!data)
      return fail(j, "Cannot encode", AVERROR(ENOMEM));
    j->data = data;
    j->room = room;
  }
  memcpy(j->data + j->size, packet->data, (size_t)packet->size);
  j->size = size;
  return 0;
}

/* Encode one frame, or with NULL what is left. */
static int encode(job *j, const AVFrame *frame, size_t limit) {
  int err = avcodec_send_frame(j->enc, frame);
  while (err >= 0) {
    err = avcodec_receive_packet(j->enc, j->packet);
    if (err == AVERROR(EAGAIN) || err == AVERROR_EOF)
      return 0;
    if (err >= 0) {
      int full = append(j, j->packet, limit);
      av_packet_unref(j->packet);
      if (full < 0)
        return full;
    }
  }
  return fail(j, "Cannot encode", err);
}

/* j->source -> chain -> j->sink; `audio` picks which kind of ends. */
static int build_graph(job *j, int audio, AVBufferSrcParameters *par, const char *chain) {
  avfilter_graph_free(&j->graph);
  j->graph = avfilter_graph_alloc();
  AVFilterInOut *from = avfilter_inout_alloc(), *to = avfilter_inout_alloc();
  int err = AVERROR(ENOMEM);
  if (j->graph && from && to &&
      (j->source = avfilter_graph_alloc_filter(
           j->graph, avfilter_get_by_name(audio ? "abuffer" : "buffer"), "in"))) {
    err = av_buffersrc_parameters_set(j->source, par);
    if (err >= 0)
      err = avfilter_init_str(j->source, NULL);
    if (err >= 0)
      err = avfilter_graph_create_filter(&j->sink, avfilter_get_by_name(audio ? "abuffersink" : "buffersink"),
                                         "out", NULL, NULL, j->graph);
    if (err >= 0) {
      /* "from" is the chain's open input end, "to" its output end. */
      *from = (AVFilterInOut){.name = av_strdup("in"), .filter_ctx = j->source};
      *to = (AVFilterInOut){.name = av_strdup("out"), .filter_ctx = j->sink};
      err = from->name && to->name ? avfilter_graph_parse_ptr(j->graph, chain, &to, &from, NULL)
                                   : AVERROR(ENOMEM);
    }
    if (err >= 0)
      err = avfilter_graph_config(j->graph, NULL);
  }
  avfilter_inout_free(&from);
  avfilter_inout_free(&to);
  return err;
}

/* ---- Sound --------------------------------------------------------------- */

/* The engine's numbering and default (engine.c), so that a track is the same
 * one here. */
static int audio_stream(const AVFormatContext *in, int track, const char *language) {
  int found = -1, video = -1;
  for (unsigned i = 0; i < in->nb_streams; i++) {
    const AVStream *s = in->streams[i];
    if (video < 0 && s->codecpar->codec_type == AVMEDIA_TYPE_VIDEO &&
        !(s->disposition & AV_DISPOSITION_ATTACHED_PIC))
      video = (int)i;
    if (s->codecpar->codec_type != AVMEDIA_TYPE_AUDIO)
      continue;
    if (track > 0) {
      if (--track == 0)
        return (int)i;
    } else if (language) {
      const AVDictionaryEntry *tag = av_dict_get(s->metadata, "language", NULL, 0);
      if (tag && !av_strcasecmp(tag->value, language) &&
          (found < 0 || s->disposition & AV_DISPOSITION_DEFAULT))
        found = (int)i;
    }
  }
  if (track > 0 || language)
    return found;
  return av_find_best_stream((AVFormatContext *)in, AVMEDIA_TYPE_AUDIO, -1, video, NULL, 0);
}

static int open_mp3(job *j) {
  const AVCodec *codec = avcodec_find_encoder(AV_CODEC_ID_MP3);
  j->enc = avcodec_alloc_context3(codec);
  if (!codec || !j->enc)
    return fail(j, "Cannot encode", AVERROR_ENCODER_NOT_FOUND);
  j->enc->sample_rate = av_buffersink_get_sample_rate(j->sink);
  j->enc->sample_fmt = av_buffersink_get_format(j->sink);
  j->enc->time_base = av_buffersink_get_time_base(j->sink);
  j->enc->bit_rate = 128000;
  int err = av_buffersink_get_ch_layout(j->sink, &j->enc->ch_layout);
  if (err >= 0)
    err = avcodec_open2(j->enc, codec, NULL);
  if (err < 0)
    return fail(j, "Cannot encode", err);
  av_buffersink_set_frame_size(j->sink, (unsigned)j->enc->frame_size);
  return 0;
}

/* What the sound graph holds, into the encoder. */
static int drain_sound(job *j) {
  for (;;) {
    int err = av_buffersink_get_frame(j->sink, j->kept);
    if (err == AVERROR(EAGAIN) || err == AVERROR_EOF)
      return 0;
    if (err < 0)
      return fail(j, "Cannot convert the sound", err);
    err = encode(j, j->kept, AUDIO_BYTES);
    av_frame_unref(j->kept);
    if (err < 0)
      return err;
  }
}

static int cut_sound(job *j, double start, double end) {
  int rate = 0, format = 0, got;
  AVChannelLayout layout = {0};
  double next = NAN; /* where a frame without a time goes */
  int err = 0;
  while (!err && (got = next_frame(j)) == 1) {
    AVFrame *f = j->frame;
    if (f->ch_layout.order == AV_CHANNEL_ORDER_UNSPEC) {
      int channels = f->ch_layout.nb_channels;
      av_channel_layout_default(&f->ch_layout, channels);
    }
    double at = frame_time(j);
    if (isnan(at))
      at = next;
    if (isnan(at) || f->sample_rate <= 0) {
      av_frame_unref(f);
      continue;
    }
    if (at >= end) {
      av_frame_unref(f);
      break;
    }
    next = at + (double)f->nb_samples / f->sample_rate;
    if (!j->graph) {
      rate = f->sample_rate, format = f->format;
      AVBufferSrcParameters *par = av_buffersrc_parameters_alloc();
      err = par && av_channel_layout_copy(&layout, &f->ch_layout) >= 0 ? 0 : AVERROR(ENOMEM);
      if (!err) {
        par->format = format, par->sample_rate = rate, par->time_base = (AVRational){1, rate};
        par->ch_layout = layout; /* copied by the source */
        char chain[192];
        /* Counted in samples, so that no locale writes the numbers. */
        snprintf(chain, sizeof chain,
                 "atrim=start_pts=%lld:end_pts=%lld,aresample=48000,"
                 "aformat=sample_fmts=fltp:channel_layouts=mono|stereo",
                 llround(start * rate), llround(end * rate));
        err = build_graph(j, 1, par, chain);
      }
      av_free(par);
      if (err < 0)
        err = fail(j, "Cannot convert the sound", err);
      else
        err = open_mp3(j);
    } else if (f->sample_rate != rate || f->format != format ||
               av_channel_layout_compare(&f->ch_layout, &layout)) {
      err = fail(j, "The sound changes its format within the clip", 0);
    }
    if (!err) {
      f->pts = llround(at * rate);
      err = av_buffersrc_add_frame_flags(j->source, f, 0);
      if (err < 0)
        err = fail(j, "Cannot convert the sound", err);
      else
        err = drain_sound(j);
    }
    av_frame_unref(f);
  }
  av_channel_layout_uninit(&layout);
  if (err)
    return err;
  if (got < 0)
    return fail(j, "Cannot read", got);
  if (j->graph) {
    err = av_buffersrc_add_frame_flags(j->source, NULL, 0);
    if (err < 0)
      return fail(j, "Cannot convert the sound", err);
    if ((err = drain_sound(j)) < 0 || (err = encode(j, NULL, AUDIO_BYTES)) < 0)
      return err;
  }
  return j->size ? 0 : fail(j, "There is no sound there", 0);
}

/* ---- Picture ------------------------------------------------------------- */

static int quarter_turns(const AVCodecParameters *par) {
  const AVPacketSideData *side = av_packet_side_data_get(
      par->coded_side_data, par->nb_coded_side_data, AV_PKT_DATA_DISPLAYMATRIX);
  if (!side)
    return 0;
  double anticlockwise = av_display_rotation_get((const int32_t *)side->data);
  if (isnan(anticlockwise))
    return 0;
  return ((int)lround(-anticlockwise / 90) % 4 + 4) % 4;
}

/* j->kept as the encoder wants it: fitted, upright, and BT.601 full range as
 * JPEG readers assume; HDR mapped down as video.c does without a GPU. */
static int convert_picture(job *j) {
  AVFrame *f = j->kept;
  int hdr = f->color_trc == AVCOL_TRC_SMPTE2084 || f->color_trc == AVCOL_TRC_ARIB_STD_B67;
  if (f->color_range == AVCOL_RANGE_UNSPECIFIED)
    f->color_range = AVCOL_RANGE_MPEG;
  if (f->colorspace == AVCOL_SPC_UNSPECIFIED)
    f->colorspace = hdr ? AVCOL_SPC_BT2020_NCL : f->height >= 720 ? AVCOL_SPC_BT709 : AVCOL_SPC_SMPTE170M;
  if (hdr && f->color_primaries == AVCOL_PRI_UNSPECIFIED)
    f->color_primaries = AVCOL_PRI_BT2020;

  double sar = f->sample_aspect_ratio.num > 0 ? av_q2d(f->sample_aspect_ratio) : 1;
  double w = f->width * sar, h = f->height;
  double scale = fmin(1, IMAGE_SIDE / fmax(w, h));
  /* Even sizes: the JPEG's colour is half as fine. */
  int width = 2 * (int)fmax(1, lround(w * scale / 2)), height = 2 * (int)fmax(1, lround(h * scale / 2));
  int turns = quarter_turns(j->in->streams[j->stream]->codecpar);
  static const char *const turned[] = {"", "transpose=clock,", "hflip,vflip,", "transpose=cclock,"};

  AVBufferSrcParameters *par = av_buffersrc_parameters_alloc();
  if (!par)
    return fail(j, "Cannot convert the picture", AVERROR(ENOMEM));
  par->format = f->format, par->width = f->width, par->height = f->height;
  par->time_base = (AVRational){1, 25};
  par->sample_aspect_ratio = f->sample_aspect_ratio;
  par->color_space = f->colorspace, par->color_range = f->color_range;
  char chain[384];
  int err = -1;
  if (hdr) {
    snprintf(chain, sizeof chain,
             "zscale=w=%d:h=%d,zscale=t=linear:npl=203,format=gbrpf32le,zscale=p=bt709,"
             "tonemap=hable:desat=0,zscale=t=bt709:m=170m:r=pc,%sformat=yuv420p",
             width, height, turned[turns]);
    err = build_graph(j, 0, par, chain);
  }
  /* Without zimg an HDR picture comes out washed out, which beats none. */
  if (err < 0) {
    snprintf(chain, sizeof chain,
             "scale=w=%d:h=%d:out_color_matrix=bt601:out_range=pc,setsar=1,%sformat=yuv420p",
             width, height, turned[turns]);
    err = build_graph(j, 0, par, chain);
  }
  av_free(par);
  f->pts = 0;
  if (err >= 0)
    err = av_buffersrc_add_frame_flags(j->source, f, 0);
  if (err >= 0)
    err = av_buffersrc_add_frame_flags(j->source, NULL, 0);
  if (err >= 0)
    err = av_buffersink_get_frame(j->sink, f); /* f was taken by the source */
  return err < 0 ? fail(j, "Cannot convert the picture", err) : 0;
}

static int cut_picture(job *j, double at) {
  int got;
  /* The one on screen is the last that starts no later than `at`. */
  while ((got = next_frame(j)) == 1) {
    double t = frame_time(j);
    int later = !isnan(t) && t > at + 0.001;
    if (later && j->kept->buf[0])
      break;
    av_frame_unref(j->kept);
    av_frame_move_ref(j->kept, j->frame);
    if (later)
      break;
  }
  av_frame_unref(j->frame);
  if (got < 0)
    return fail(j, "Cannot read", got);
  if (!j->kept->buf[0])
    return fail(j, "There is no picture there", 0);
  int err = convert_picture(j);
  if (err < 0)
    return err;

  AVFrame *f = j->kept;
  const AVCodec *codec = avcodec_find_encoder(AV_CODEC_ID_MJPEG);
  j->enc = avcodec_alloc_context3(codec);
  if (!codec || !j->enc)
    return fail(j, "Cannot encode", AVERROR_ENCODER_NOT_FOUND);
  j->enc->width = f->width, j->enc->height = f->height, j->enc->pix_fmt = f->format;
  j->enc->time_base = (AVRational){1, 25};
  j->enc->color_range = f->color_range = AVCOL_RANGE_JPEG;
  j->enc->flags |= AV_CODEC_FLAG_QSCALE;
  j->enc->global_quality = f->quality = 3 * FF_QP2LAMBDA;
  err = avcodec_open2(j->enc, codec, NULL);
  if (err < 0)
    return fail(j, "Cannot encode", err);
  if ((err = encode(j, f, IMAGE_BYTES)) < 0 || (err = encode(j, NULL, IMAGE_BYTES)) < 0)
    return err;
  return j->size ? 0 : fail(j, "Cannot encode", 0);
}

/* ---- Entry points -------------------------------------------------------- */

/* Frees all but the result, which is handed over only if all went well. */
static uint8_t *finish(job *j, int err, size_t *size) {
  if (stopped(j)) {
    j->error[0] = 0;
    err = fail(j, "Cancelled", 0);
  }
  avfilter_graph_free(&j->graph);
  avcodec_free_context(&j->dec);
  avcodec_free_context(&j->enc);
  av_frame_free(&j->frame);
  av_frame_free(&j->kept);
  av_packet_free(&j->packet);
  avformat_close_input(&j->in);
  lf_net_free(j->net);
  if (err) {
    free(j->data);
    return NULL;
  }
  *size = j->size;
  return j->data;
}

uint8_t *lf_clip_audio(const char *url, const char *auth_header, int track,
                       const char *language, double start, double end,
                       const int *stop, size_t *size, char *error) {
  job j = {.stop = stop, .error = error};
  error[0] = 0;
  int err = open_media(&j, url, auth_header);
  if (!err) {
    j.stream = audio_stream(j.in, track, language);
    err = j.stream < 0 ? fail(&j, "The file has no such audio track", 0) : decode_from(&j, start);
  }
  if (!err)
    err = cut_sound(&j, start, fmin(end, start + LF_CLIP_MAX_SECONDS));
  return finish(&j, err, size);
}

uint8_t *lf_clip_frame(const char *url, const char *auth_header, double at,
                       const int *stop, size_t *size, char *error) {
  job j = {.stop = stop, .error = error, .stream = -1};
  error[0] = 0;
  int err = open_media(&j, url, auth_header);
  if (!err) {
    for (unsigned i = 0; i < j.in->nb_streams && j.stream < 0; i++)
      if (j.in->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_VIDEO &&
          !(j.in->streams[i]->disposition & AV_DISPOSITION_ATTACHED_PIC))
        j.stream = (int)i;
    err = j.stream < 0 ? fail(&j, "There is no picture to take", 0) : decode_from(&j, at);
  }
  if (!err)
    err = cut_picture(&j, at);
  return finish(&j, err, size);
}
