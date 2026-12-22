/* Master clock: the media time being heard. Owner `audio`. */
#include "lf_internal.h"

#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <time.h>

struct lf_clock {
  pthread_mutex_t lock;
  int set, paused;
  unsigned serial;
  double pts, speed;
  double horizon; /* real seconds the reading may still advance from pts */
  double since;   /* monotonic time at which it read pts */
};

static double now(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}

static double elapsed(const lf_clock *c) {
  if (c->paused)
    return 0;
  return fmin(now() - c->since, c->horizon);
}

lf_clock *lf_clock_new(void) {
  lf_clock *c = calloc(1, sizeof *c);
  if (c && pthread_mutex_init(&c->lock, NULL) != 0) {
    free(c);
    return NULL;
  }
  return c;
}

void lf_clock_free(lf_clock *c) {
  if (!c)
    return;
  pthread_mutex_destroy(&c->lock);
  free(c);
}

void lf_clock_set(lf_clock *c, unsigned serial, double pts, double speed,
                  double horizon) {
  pthread_mutex_lock(&c->lock);
  c->set = 1;
  c->serial = serial;
  c->pts = pts;
  c->speed = speed;
  c->horizon = horizon;
  c->since = now();
  pthread_mutex_unlock(&c->lock);
}

void lf_clock_set_paused(lf_clock *c, int paused) {
  pthread_mutex_lock(&c->lock);
  if (!!paused != c->paused) {
    double e = elapsed(c); /* 0 when resuming */
    c->pts += e * c->speed;
    c->horizon -= e;
    c->since = now();
    c->paused = !!paused;
  }
  pthread_mutex_unlock(&c->lock);
}

double lf_clock_get(lf_clock *c, unsigned serial) {
  pthread_mutex_lock(&c->lock);
  double t = c->set && c->serial == serial ? c->pts + elapsed(c) * c->speed : NAN;
  pthread_mutex_unlock(&c->lock);
  return t;
}
