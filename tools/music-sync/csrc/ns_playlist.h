#ifndef NS_PLAYLIST_H
#define NS_PLAYLIST_H
/* Playlists: <root>/Playlists/<name>.m3u or .m3u8 become user playlists in the Music app.
 * See ns_playlist.c for the file format and how lines are matched to songs. */
#include "ns.h"
#include "ns_manifest.h"

#define NS_MAX_PLAYLISTS 64

typedef struct {
    char    name[NS_MAX_STR];
    int64_t pid;
    int32_t date_cf;                /* playlist file mtime, CF epoch */
    int     first, count;           /* slice of the entries array (track indexes, file order) */
} ns_playlist;

typedef struct {
    char rel[NS_MAX_PLAYLISTS][NS_MAX_PATH / 2];   /* paths below Playlists/ */
    int  n;
} ns_playlist_files;

/* List Playlists/ and add each file (name + content hash) to the manifest. */
void ns_playlist_list(const char *root, ns_playlist_files *f, ns_manifest *man);

/* Parse every listed file and match its lines to tracks[0..n). Returns the playlist count
 * (or -1 out of memory); *entries (ns_mem_alloc, may be NULL) holds track indexes. */
int ns_playlist_build(const char *root, const ns_playlist_files *f, const ns_track *tracks, int n,
                      ns_playlist *out, int **entries, int *nentries);
#endif
