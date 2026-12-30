#ifndef NS_LIB_H
#define NS_LIB_H
typedef struct { int tracks, covers, carried; } ns_lib_stats;
/* Scan root/{iPod_Control/Music,Music,Audiobooks}, write the library + artwork under root.
 * Returns the number of tracks, 0 if none, -1 on error. */
int ns_lib_build(const char *root, ns_lib_stats *stats);                 /* always rebuilds */
#include <stdbool.h>
#define NS_LIB_UNCHANGED (-2)
int ns_lib_sync(const char *root, ns_lib_stats *stats, bool force);    /* NS_LIB_UNCHANGED if nothing changed */
#endif
