#ifndef NS_TAGS_H
#define NS_TAGS_H
#include "ns.h"
/* Fill m from the audio file at path (size = file size). Returns false if the file is
 * not a supported audio file. Missing tags are left empty for the caller to default. */
bool ns_tags_read(const char *path, uint32_t size, ns_meta *m);   /* by ending, else by content */
enum { NS_SNIFF_NONE, NS_SNIFF_MP3, NS_SNIFF_MP4 };
int  ns_tags_sniff(const char *path);                               /* from the first bytes */

/* Read the cover bytes recorded for a track (cover_off/len) into a fresh ns_mem buffer. */
void *ns_tags_read_cover(const char *path, uint32_t cover_off, uint32_t cover_len, uint32_t *len);
#endif
