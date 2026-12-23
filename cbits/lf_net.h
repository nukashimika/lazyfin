/* The one way the engine opens inputs (net.c, owner `jellyfin`). */
#ifndef LF_NET_H
#define LF_NET_H

#include <libavformat/avformat.h>

typedef struct lf_net lf_net;

/* Silences av_log, process-wide: for what runs before any lf_net_new. */
void lf_net_quiet(void);

/* url is the main media URL: its origin is the only one that gets the header.
 * auth_header is "Name: value" or NULL. Also silences av_log, process-wide.
 * NULL: CR or LF in the header, or no memory. */
lf_net *lf_net_new(const char *url, const char *auth_header);

/* Wipes the header. No context attached to it may still be open. NULL is ok. */
void lf_net_free(lf_net *net);

/* Call on a fresh avformat_alloc_context() before avformat_open_input, for the
 * main input and for every external subtitle, after setting
 * fmt->interrupt_callback, and pass opts to that open. Sets opaque and io_open.
 * A network main URL opens only network protocols, a local one only files.
 * The header is added per request inside io_open and must never be put into opts, so that
 * anything opening without the hook goes out without it. LF_OK or LF_ERR_. */
int lf_net_attach(lf_net *net, AVFormatContext *fmt, AVDictionary **opts);

/* How many opens and reads have failed so far. FFmpeg's HLS skips a failed segment and
 * ends with a normal end of file; this is how the demuxer notices. */
unsigned lf_net_failures(const lf_net *net);

/* Whether any open failed in TLS: a rejected certificate or a broken handshake. */
int lf_net_tls_failed(const lf_net *net);

#endif
