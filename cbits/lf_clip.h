/* A sound clip or one picture, read from the media beside the player: each call
 * opens its own input through lf_net.h and frees everything before returning.
 * Times are the player's media time, in seconds. Nothing is printed. */
#ifndef LF_CLIP_H
#define LF_CLIP_H

#include <stddef.h>
#include <stdint.h>

#define LF_CLIP_MAX_SECONDS 60
#define LF_CLIP_ERROR 200 /* bytes of an error message, never with a URL */

/* MP3, mono or stereo, of start to end of one audio track: track counts from 1
 * among the audio streams; 0: the first in language (ISO 639-2), or with no
 * language the one the player would take. url and auth_header as for lf_open.
 * A nonzero *stop, set from any thread, ends the call soon.
 * The bytes are the caller's to free(). NULL: error says why. */
uint8_t *lf_clip_audio(const char *url, const char *auth_header, int track,
                       const char *language, double start, double end,
                       const int *stop, size_t *size, char *error);

/* JPEG of the picture on screen at `at`, without subtitles, upright and in its
 * display aspect, at most 1920 pixels a side. The rest as above. */
uint8_t *lf_clip_frame(const char *url, const char *auth_header, double at,
                       const int *stop, size_t *size, char *error);

#endif
