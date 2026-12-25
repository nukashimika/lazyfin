/* lf_server_delay where there is no PipeWire: no answer. */
#include "lazyfin_engine.h"
#include <math.h>

double lf_server_delay(double timeout) {
  (void)timeout;
  return NAN;
}
