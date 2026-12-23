/* The window output. SDL wants one thread for video and events, so a thread
 * here has both; callers hand it pictures and take requests from it. */
#include "window.h"

#include <SDL.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define REQUESTS 16

struct lf_window {
  pthread_t thread;
  pthread_mutex_t lock;
  pthread_cond_t changed;
  char *title;
  int ready; /* 0 starting, 1 open, -1 failed */
  int stop, fresh;
  uint8_t *rgb; /* the latest picture */
  size_t room;
  int width, height;           /* of that picture */
  int out_width, out_height;   /* of the window, in pixels */
  int requests[REQUESTS], count;
};

static void ask(lf_window *w, int request) {
  pthread_mutex_lock(&w->lock);
  if (w->count < REQUESTS)
    w->requests[w->count++] = request;
  pthread_cond_broadcast(&w->changed);
  pthread_mutex_unlock(&w->lock);
}

static void measure(lf_window *w, SDL_Renderer *renderer) {
  int width, height;
  if (SDL_GetRendererOutputSize(renderer, &width, &height) != 0)
    return;
  pthread_mutex_lock(&w->lock);
  w->out_width = width;
  w->out_height = height;
  pthread_mutex_unlock(&w->lock);
}

/* Centred, as large as fits in its shape, black around it. */
static void present(SDL_Renderer *renderer, SDL_Texture *texture) {
  SDL_SetRenderDrawColor(renderer, 0, 0, 0, 255);
  SDL_RenderClear(renderer);
  int width, height, out_width, out_height;
  if (texture && SDL_QueryTexture(texture, NULL, NULL, &width, &height) == 0 &&
      SDL_GetRendererOutputSize(renderer, &out_width, &out_height) == 0) {
    SDL_Rect to = {0, 0, out_width, (int)((long long)out_width * height / width)};
    if (to.h > out_height) {
      to.h = out_height;
      to.w = (int)((long long)out_height * width / height);
    }
    to.x = (out_width - to.w) / 2;
    to.y = (out_height - to.h) / 2;
    SDL_RenderCopy(renderer, texture, NULL, &to);
  }
  SDL_RenderPresent(renderer);
}

static void key(lf_window *w, SDL_Window *window, const SDL_KeyboardEvent *k) {
  switch (k->keysym.sym) {
  case SDLK_SPACE:
    if (!k->repeat)
      ask(w, LF_WINDOW_PAUSE);
    break;
  case SDLK_LEFT:
    ask(w, LF_WINDOW_BACK);
    break;
  case SDLK_RIGHT:
    ask(w, LF_WINDOW_FORWARD);
    break;
  case SDLK_q:
    ask(w, LF_WINDOW_QUIT);
    break;
  case SDLK_f:
    if (!k->repeat) {
      int full = !(SDL_GetWindowFlags(window) & SDL_WINDOW_FULLSCREEN);
      SDL_SetWindowFullscreen(window, full ? SDL_WINDOW_FULLSCREEN_DESKTOP : 0);
      SDL_ShowCursor(full ? SDL_DISABLE : SDL_ENABLE);
    }
    break;
  default:
    break;
  }
}

static void *run(void *arg) {
  lf_window *w = arg;
  SDL_Window *window = NULL;
  SDL_Renderer *renderer = NULL;
  SDL_Texture *texture = NULL;
  int width = 0, height = 0;
  /* The application handles its own signals. */
  SDL_SetHint(SDL_HINT_NO_SIGNAL_HANDLERS, "1");
  SDL_SetHint(SDL_HINT_RENDER_SCALE_QUALITY, "linear");
  int up = SDL_InitSubSystem(SDL_INIT_VIDEO) == 0;
  if (up)
    window = SDL_CreateWindow(w->title, SDL_WINDOWPOS_UNDEFINED, SDL_WINDOWPOS_UNDEFINED, 1280, 720,
                              SDL_WINDOW_RESIZABLE | SDL_WINDOW_ALLOW_HIGHDPI);
  if (window)
    renderer = SDL_CreateRenderer(window, -1, 0);
  if (renderer) {
    measure(w, renderer);
    present(renderer, NULL);
  }
  pthread_mutex_lock(&w->lock);
  w->ready = renderer ? 1 : -1;
  pthread_cond_broadcast(&w->changed);
  int stop = !renderer;
  pthread_mutex_unlock(&w->lock);

  while (!stop) {
    SDL_Event event;
    int redraw = 0;
    /* ponytail: a new picture waits up to this long; a user event would wake
     * us at once if frame timing ever shows it. */
    for (int more = SDL_WaitEventTimeout(&event, 5); more; more = SDL_PollEvent(&event)) {
      if (event.type == SDL_QUIT)
        ask(w, LF_WINDOW_QUIT);
      else if (event.type == SDL_KEYDOWN)
        key(w, window, &event.key);
      else if (event.type == SDL_WINDOWEVENT)
        redraw = 1;
    }
    if (redraw)
      measure(w, renderer);
    pthread_mutex_lock(&w->lock);
    stop = w->stop;
    if (w->fresh) {
      if (!texture || width != w->width || height != w->height) {
        if (texture)
          SDL_DestroyTexture(texture);
        width = w->width;
        height = w->height;
        texture = SDL_CreateTexture(renderer, SDL_PIXELFORMAT_RGB24, SDL_TEXTUREACCESS_STREAMING,
                                    width, height);
      }
      if (texture)
        SDL_UpdateTexture(texture, NULL, w->rgb, width * 3);
      w->fresh = 0;
      redraw = 1;
    }
    pthread_mutex_unlock(&w->lock);
    if (redraw)
      present(renderer, texture);
  }

  if (texture)
    SDL_DestroyTexture(texture);
  if (renderer)
    SDL_DestroyRenderer(renderer);
  if (window)
    SDL_DestroyWindow(window);
  if (up)
    SDL_QuitSubSystem(SDL_INIT_VIDEO);
  return NULL;
}

static void release(lf_window *w) {
  pthread_cond_destroy(&w->changed);
  pthread_mutex_destroy(&w->lock);
  free(w->title);
  free(w->rgb);
  free(w);
}

lf_window *lf_window_open(const char *title) {
  lf_window *w = calloc(1, sizeof *w);
  if (!w)
    return NULL;
  pthread_condattr_t monotonic;
  pthread_condattr_init(&monotonic);
  pthread_condattr_setclock(&monotonic, CLOCK_MONOTONIC);
  pthread_cond_init(&w->changed, &monotonic);
  pthread_condattr_destroy(&monotonic);
  pthread_mutex_init(&w->lock, NULL);
  w->title = strdup(title ? title : "");
  if (!w->title || pthread_create(&w->thread, NULL, run, w) != 0) {
    release(w);
    return NULL;
  }
  pthread_mutex_lock(&w->lock);
  while (!w->ready)
    pthread_cond_wait(&w->changed, &w->lock);
  int ok = w->ready == 1;
  pthread_mutex_unlock(&w->lock);
  if (ok)
    return w;
  pthread_join(w->thread, NULL);
  release(w);
  return NULL;
}

void lf_window_close(lf_window *w) {
  if (!w)
    return;
  pthread_mutex_lock(&w->lock);
  w->stop = 1;
  pthread_mutex_unlock(&w->lock);
  pthread_join(w->thread, NULL);
  release(w);
}

void lf_window_size(lf_window *w, int *width, int *height) {
  pthread_mutex_lock(&w->lock);
  *width = w->out_width;
  *height = w->out_height;
  pthread_mutex_unlock(&w->lock);
}

void lf_window_show(lf_window *w, const uint8_t *rgb, int width, int height) {
  if (width <= 0 || height <= 0)
    return;
  size_t size = (size_t)width * height * 3;
  pthread_mutex_lock(&w->lock);
  if (size > w->room) {
    uint8_t *grown = realloc(w->rgb, size);
    if (grown) {
      w->rgb = grown;
      w->room = size;
    }
  }
  if (size <= w->room) {
    memcpy(w->rgb, rgb, size);
    w->width = width;
    w->height = height;
    w->fresh = 1;
  }
  pthread_mutex_unlock(&w->lock);
}

int lf_window_key(lf_window *w, int timeout_ms) {
  struct timespec until;
  clock_gettime(CLOCK_MONOTONIC, &until);
  long long ns = until.tv_nsec + (long long)timeout_ms * 1000000;
  until.tv_sec += ns / 1000000000;
  until.tv_nsec = ns % 1000000000;
  int request = LF_WINDOW_NONE;
  pthread_mutex_lock(&w->lock);
  while (!w->count && pthread_cond_timedwait(&w->changed, &w->lock, &until) == 0) {
  }
  if (w->count) {
    request = w->requests[0];
    memmove(w->requests, w->requests + 1, (size_t)--w->count * sizeof w->requests[0]);
  }
  pthread_mutex_unlock(&w->lock);
  return request;
}
