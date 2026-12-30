#ifndef NS_JPEG_H
#define NS_JPEG_H
#include <stdint.h>
#include <stdbool.h>
/* Small-memory JPEG decoder for cover thumbnails (baseline + progressive, Huffman, 8-bit,
 * 1 or 3 components). It decodes at 1/1, 1/2, 1/4 or 1/8 scale, keeping only the coefficients
 * that scale needs, so the output is the smallest power-of-two reduction that is still at least
 * `target` pixels on its long side (or smaller, if `budget` bytes would be exceeded).
 * All memory comes from `alloc` (never freed here: the caller resets its arena).
 * Output: packed RGB, *w x *h. */
typedef void *(*ns_jpeg_alloc_fn)(uint32_t n);
bool ns_jpeg_decode(const uint8_t *data, uint32_t len, int target, uint32_t budget,
                    ns_jpeg_alloc_fn alloc, uint8_t **rgb, int *w, int *h, int *scale_out);
#endif
