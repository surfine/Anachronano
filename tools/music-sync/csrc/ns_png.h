#ifndef NS_PNG_H
#define NS_PNG_H
#include <stdint.h>
#include <stdbool.h>
/* Streaming PNG decode: calls row(user, y, rgb) once per scanline with w*3 bytes of RGB
 * (alpha composited on black). Memory from `alloc`, never freed here (caller's arena). */
typedef void *(*ns_png_alloc_fn)(uint32_t n);
typedef void (*ns_png_row_fn)(void *user, int y, const uint8_t *rgb);
bool ns_png_info(const uint8_t *data, uint32_t len, int *w, int *h);
bool ns_png_decode(const uint8_t *data, uint32_t len, ns_png_alloc_fn alloc, ns_png_row_fn row, void *user);
#endif
