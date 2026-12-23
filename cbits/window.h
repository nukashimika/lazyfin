/* Lazyfin's own video window (SDL2). One thread inside owns SDL; every call
 * here is safe from any thread. */
#ifndef LF_WINDOW_H
#define LF_WINDOW_H

#include <stdint.h>

typedef struct lf_window lf_window;

/* What the user asked for. Fullscreen is the window's own business. */
enum { LF_WINDOW_NONE, LF_WINDOW_PAUSE, LF_WINDOW_BACK, LF_WINDOW_FORWARD, LF_WINDOW_QUIT };

/* NULL if no window can be opened. */
lf_window *lf_window_open(const char *title);
void lf_window_close(lf_window *w);

/* Pixels to fit pictures into, now. */
void lf_window_size(lf_window *w, int *width, int *height);

/* Show a packed RGB24 picture; it is copied. */
void lf_window_show(lf_window *w, const uint8_t *rgb, int width, int height);

/* The next request, waiting up to timeout_ms; LF_WINDOW_NONE if none. */
int lf_window_key(lf_window *w, int timeout_ms);

#endif
