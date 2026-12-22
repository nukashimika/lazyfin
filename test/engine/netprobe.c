/* netprobe URL HEADER [CAFILE]: open through lf_net (net.c alone, so that a CA can be trusted) and read
 * everything. By jellyfin; built and run by tls.py. */
#include "lazyfin_engine.h"
#include "lf_net.h"
#include <stdio.h>
int main(int argc, char **argv) {
  if (argc < 3) return 2;
  lf_net *net = lf_net_new(argv[1], argv[2]);
  AVFormatContext *f = avformat_alloc_context();
  AVDictionary *o = NULL;
  if (!net || !f || lf_net_attach(net, f, &o) != LF_OK) return 2;
  if (argc > 3) av_dict_set(&o, "ca_file", argv[3], 0);
  int packets = 0, err = avformat_open_input(&f, argv[1], NULL, &o);
  AVPacket *p = av_packet_alloc();
  if (err >= 0) {
    while (av_read_frame(f, p) >= 0) packets++, av_packet_unref(p);
    avformat_close_input(&f);
  }
  printf("open=%d packets=%d failures=%u\n", err < 0 ? 0 : 1, packets, lf_net_failures(net));
  av_packet_free(&p); av_dict_free(&o); lf_net_free(net);
  return err < 0;
}
