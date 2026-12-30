#ifndef NS_SHA1_H
#define NS_SHA1_H
#include <stdint.h>
#include <stddef.h>
typedef struct { uint32_t h[5]; uint64_t len; uint8_t buf[64]; size_t n; } ns_sha1;
void ns_sha1_init(ns_sha1 *s);
void ns_sha1_update(ns_sha1 *s, const void *data, size_t len);
void ns_sha1_final(ns_sha1 *s, uint8_t out[20]);
void ns_sha1_digest(const void *data, size_t len, uint8_t out[20]);
#endif
