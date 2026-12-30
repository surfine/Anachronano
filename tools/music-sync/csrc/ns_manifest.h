#ifndef NS_MANIFEST_H
#define NS_MANIFEST_H
#include <stdint.h>
#include <stdbool.h>
/* Cheap change detector: a hash over (relative path, size) of every audio file under the
 * library roots. Stored in <root>/Apps/Data/NanoSync/manifest.bin after a successful sync. */
typedef struct { uint32_t magic, hash, count, size_lo; } ns_manifest;
void ns_manifest_compute(const char *root, ns_manifest *m);
void ns_manifest_add(ns_manifest *m, const char *sub, const char *rel, uint32_t size);   /* one file */
bool ns_manifest_load(const char *root, ns_manifest *m);
bool ns_manifest_save(const char *root, const ns_manifest *m);
bool ns_manifest_equal(const ns_manifest *a, const ns_manifest *b);
#define NS_MANIFEST_MAGIC 0x464e4d4eu
#endif
