/* Packet queue: one producer, one consumer. */
#include "lazyfin_engine.h"
#include "lf_internal.h"

#include <errno.h>
#include <pthread.h>
#include <stdlib.h>
#include <time.h>

typedef struct node {
  lf_item item;
  struct node *next;
} node;

struct lf_queue {
  pthread_mutex_t lock;
  pthread_cond_t filled;
  node *head, *tail;
  unsigned serial;
  int aborted, items;
  size_t bytes;
  double seconds;
};

lf_queue *lf_queue_new(void) {
  lf_queue *q = calloc(1, sizeof *q);
  if (!q)
    return NULL;
  pthread_condattr_t attr;
  pthread_condattr_init(&attr);
  pthread_condattr_setclock(&attr, CLOCK_MONOTONIC);
  pthread_mutex_init(&q->lock, NULL);
  pthread_cond_init(&q->filled, &attr);
  pthread_condattr_destroy(&attr);
  return q;
}

static size_t item_bytes(const lf_item *item) {
  return item->pkt ? (size_t)item->pkt->size : 0;
}

static double item_seconds(const lf_item *item) {
  return item->pkt && item->pkt->duration > 0
             ? item->pkt->duration * av_q2d(item->time_base)
             : 0;
}

/* With the lock held. */
static void clear(lf_queue *q) {
  while (q->head) {
    node *n = q->head;
    q->head = n->next;
    lf_item_free(&n->item);
    free(n);
  }
  q->tail = NULL;
  q->items = 0;
  q->bytes = 0;
  q->seconds = 0;
}

void lf_queue_free(lf_queue *q) {
  if (!q)
    return;
  clear(q);
  pthread_cond_destroy(&q->filled);
  pthread_mutex_destroy(&q->lock);
  free(q);
}

int lf_queue_push(lf_queue *q, lf_item item) {
  node *n = malloc(sizeof *n);
  if (!n) {
    lf_item_free(&item);
    return LF_ERR_MEMORY;
  }
  pthread_mutex_lock(&q->lock);
  if (q->aborted) {
    pthread_mutex_unlock(&q->lock);
    lf_item_free(&item);
    free(n);
    return LF_ERR_STOPPED;
  }
  item.serial = q->serial;
  *n = (node){item, NULL};
  if (q->tail)
    q->tail->next = n;
  else
    q->head = n;
  q->tail = n;
  q->items++;
  q->bytes += item_bytes(&item);
  q->seconds += item_seconds(&item);
  pthread_cond_signal(&q->filled);
  pthread_mutex_unlock(&q->lock);
  return LF_OK;
}

int lf_queue_pop(lf_queue *q, lf_item *out, int timeout_ms) {
  struct timespec until;
  clock_gettime(CLOCK_MONOTONIC, &until);
  until.tv_sec += timeout_ms / 1000;
  until.tv_nsec += timeout_ms % 1000 * 1000000L;
  if (until.tv_nsec >= 1000000000L)
    until.tv_sec++, until.tv_nsec -= 1000000000L;
  int result = 0;
  pthread_mutex_lock(&q->lock);
  while (!q->head && !q->aborted)
    if (pthread_cond_timedwait(&q->filled, &q->lock, &until) == ETIMEDOUT)
      break;
  if (q->aborted) {
    result = LF_ERR_STOPPED;
  } else if (q->head) {
    node *n = q->head;
    q->head = n->next;
    if (!q->head)
      q->tail = NULL;
    q->items--;
    q->bytes -= item_bytes(&n->item);
    q->seconds -= item_seconds(&n->item);
    *out = n->item;
    free(n);
    result = 1;
  }
  pthread_mutex_unlock(&q->lock);
  return result;
}

void lf_queue_flush(lf_queue *q, unsigned serial) {
  pthread_mutex_lock(&q->lock);
  clear(q);
  q->serial = serial;
  pthread_mutex_unlock(&q->lock);
}

unsigned lf_queue_serial(lf_queue *q) {
  pthread_mutex_lock(&q->lock);
  unsigned serial = q->serial;
  pthread_mutex_unlock(&q->lock);
  return serial;
}

void lf_queue_abort(lf_queue *q) {
  pthread_mutex_lock(&q->lock);
  q->aborted = 1;
  pthread_cond_broadcast(&q->filled);
  pthread_mutex_unlock(&q->lock);
}

void lf_queue_stats(lf_queue *q, int *items, size_t *bytes, double *seconds) {
  pthread_mutex_lock(&q->lock);
  *items = q->items;
  *bytes = q->bytes;
  *seconds = q->seconds;
  pthread_mutex_unlock(&q->lock);
}

void lf_item_free(lf_item *item) {
  av_packet_free(&item->pkt);
  avcodec_parameters_free(&item->par);
}
