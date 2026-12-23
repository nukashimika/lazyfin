/* Every open FFmpeg makes for the engine, nested ones (HLS playlists, segments,
 * keys) included, goes through io_open below. FFmpeg's own defaults send custom
 * headers to other origins and do not verify certificates. */
#include "lazyfin_engine.h"
#include "lf_net.h"

#include <libavutil/avstring.h>
#include <libavutil/log.h>
#include <libavutil/mem.h>
#include <stdatomic.h>
#include <string.h>

typedef struct origin {
  char scheme[8], host[1024];
  int port;
} origin;

struct lf_net {
  origin main;
  int network;  /* the main URL is http or https, otherwise a local path */
  char *header; /* "Name: value\r\n", or NULL */
  atomic_uint failures;
  atomic_int tls_failed;
};

/* Set by quiet() on the thread whose open logged a TLS error: FFmpeg reports a
 * rejected certificate as a plain I/O error and only its log tells. */
static _Thread_local int tls_error;

/* A copy of url with "HTTP://" or "Https://" in lower case: users type any case,
 * FFmpeg knows its protocols only in lower case. NULL: no memory. */
static char *lower_scheme(const char *url) {
  char *copy = av_strdup(url);
  if (copy && (!av_strncasecmp(url, "http://", 7) ||
               !av_strncasecmp(url, "https://", 8)))
    for (char *p = copy; *p != ':'; p++)
      *p = av_tolower(*p);
  return copy;
}

/* 1 if url is http(s). Parsed by av_url_split, as FFmpeg's http does, so both
 * agree on where a request goes. Anything else (crypto+, subfile, a path) and a
 * host too long to compare is no origin. */
static int parse_origin(const char *url, origin *o) {
  av_url_split(o->scheme, sizeof o->scheme, NULL, 0, o->host, sizeof o->host,
               &o->port, NULL, 0, url);
  int tls = !strcmp(o->scheme, "https");
  if (!tls && strcmp(o->scheme, "http"))
    return 0;
  if (o->port < 0)
    o->port = tls ? 443 : 80;
  return o->host[0] && strlen(o->host) < sizeof o->host - 1;
}

static int same_origin(const origin *a, const origin *b) {
  return a->port == b->port && !strcmp(a->scheme, b->scheme) &&
         !av_strcasecmp(a->host, b->host);
}

static int open_url(AVFormatContext *s, AVIOContext **pb, const char *url,
                    int flags, AVDictionary **options) {
  const lf_net *net = s->opaque;
  if (flags & AVIO_FLAG_WRITE)
    return AVERROR(EPERM);

  origin to;
  int ours = net->header && net->network && parse_origin(url, &to) &&
             same_origin(&net->main, &to);

  /* HLS hands the main request's options down, so remove as well as add. */
  int err = av_dict_set(options, "headers", ours ? net->header : NULL, 0);
  if (!ours)
    av_dict_set(options, "cookies", NULL, 0);
  if (err >= 0)
    err = av_dict_set(options, "protocol_whitelist",
                      net->network ? "http,https,tcp,tls,crypto,httpproxy"
                                   : "file,crypto",
                      0);
  if (err >= 0)
    err = av_dict_set(options, "max_redirects", "0", 0);
  if (err >= 0)
    err = av_dict_set(options, "tls_verify", "1", 0);
  if (err >= 0 && net->network)
    err = av_dict_set(options, "rw_timeout", "20000000", 0); /* us */
  /* As mpv does (stream_lavf.c): a dropped connection is asked for again from
   * where it broke, by the same context, so same URL, headers and redirect
   * limit. Not reconnect_streamed: with a server that cannot resume midway it
   * would start the body over. */
  if (err >= 0 && net->network)
    err = av_dict_set(options, "reconnect", "1", 0);
  if (err >= 0 && net->network)
    err = av_dict_set(options, "reconnect_delay_max", "7", 0); /* s */
  if (err >= 0)
    err = avio_open2(pb, url, flags, &s->interrupt_callback, options);
  return err;
}

static int io_open(AVFormatContext *s, AVIOContext **pb, const char *url,
                   int flags, AVDictionary **options) {
  AVDictionary *mine = NULL;
  int err = options ? av_dict_copy(&mine, *options, 0) : 0;
  char *lower = lower_scheme(url);
  if (!lower)
    err = AVERROR(ENOMEM);
  tls_error = 0;
  if (err >= 0)
    err = open_url(s, pb, lower, flags, &mine);
  av_free(lower);
  /* What the open did not use goes back to the caller, never the header. */
  av_dict_set(&mine, "headers", NULL, 0);
  if (options) {
    av_dict_free(options);
    *options = mine;
  } else {
    av_dict_free(&mine);
  }
  if (err < 0) {
    lf_net *net = s->opaque;
    if (tls_error)
      atomic_store(&net->tls_failed, 1);
    net->failures++;
  }
  return err;
}

/* HLS closes a segment that broke off midway and carries on as if it were whole. */
static int io_close(AVFormatContext *s, AVIOContext *pb) {
  lf_net *net = s->opaque;
  if (pb && pb->error < 0 && pb->error != AVERROR_EOF && pb->error != AVERROR_EXIT)
    net->failures++;
  return avio_close(pb);
}

unsigned lf_net_failures(const lf_net *net) { return atomic_load(&net->failures); }

int lf_net_tls_failed(const lf_net *net) { return atomic_load(&net->tls_failed); }

/* Prints nothing; only notes that the TLS layer complained. */
static void quiet(void *ctx, int level, const char *fmt, va_list args) {
  (void)fmt, (void)args;
  const AVClass *class = ctx ? *(const AVClass **)ctx : NULL;
  if (level <= AV_LOG_ERROR && class && !strcmp(class->item_name(ctx), "tls"))
    tls_error = 1;
}

void lf_net_quiet(void) { av_log_set_callback(quiet); }

lf_net *lf_net_new(const char *url, const char *auth_header) {
  /* FFmpeg logs URLs and request headers, and the terminal is the UI's. */
  lf_net_quiet();
  if (auth_header && strpbrk(auth_header, "\r\n"))
    return NULL;
  lf_net *net = av_mallocz(sizeof *net);
  if (!net)
    return NULL;
  char *lower = lower_scheme(url);
  if (lower)
    net->network = parse_origin(lower, &net->main);
  if (!lower || (auth_header &&
                 !(net->header = av_asprintf("%s\r\n", auth_header)))) {
    av_free(lower);
    av_free(net);
    return NULL;
  }
  av_free(lower);
  return net;
}

void lf_net_free(lf_net *net) {
  if (!net)
    return;
  if (net->header)
    explicit_bzero(net->header, strlen(net->header));
  av_free(net->header);
  av_free(net);
}

int lf_net_attach(lf_net *net, AVFormatContext *fmt, AVDictionary **opts) {
  fmt->opaque = net;
  fmt->io_open = io_open;
  fmt->io_close2 = io_close;
  /* A reused HLS connection would not pass through io_open. */
  if (av_dict_set(opts, "http_persistent", "0", 0) < 0 ||
      av_dict_set(opts, "http_multiple", "0", 0) < 0)
    return LF_ERR_MEMORY;
  return LF_OK;
}
