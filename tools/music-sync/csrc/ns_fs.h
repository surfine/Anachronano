/* ns_fs.h — the only I/O the core touches. Two back ends:
 *   ns_fs_host.c  POSIX (testing on the Mac / mini PC)
 *   ns_fs_nano.c  NanoApps SDK (the firmware's sequential file objects)
 * Reads are sequential streams with skip (the nano has no seek); writes are
 * whole-file or append streams (the nano's writer is append-only).
 */
#ifndef NS_FS_H
#define NS_FS_H
#include <stdint.h>
#include <stdbool.h>

typedef struct ns_file ns_file;

ns_file *ns_fs_open(const char *path);                       /* read stream; NULL if missing */
uint32_t ns_fs_read(ns_file *f, void *buf, uint32_t n);      /* returns bytes read (0 = EOF/err) */
bool     ns_fs_skip(ns_file *f, uint32_t n);                 /* advance n bytes (seeks) */
bool     ns_fs_seek(ns_file *f, uint32_t pos);               /* absolute position */
uint32_t ns_fs_pos(ns_file *f);
void     ns_fs_close(ns_file *f);

uint32_t ns_fs_size(const char *path);                       /* 0 if missing */
bool     ns_fs_exists(const char *path);
bool     ns_fs_mkdir(const char *path);                      /* mkdir -p */
bool     ns_fs_remove(const char *path);

bool     ns_fs_write(const char *path, const void *data, uint32_t len);   /* create/truncate */
typedef struct ns_wfile ns_wfile;                           /* append streams (several may be open) */
ns_wfile *ns_fs_wopen(const char *path);
bool      ns_fs_wappend(ns_wfile *w, const void *data, uint32_t len);
bool      ns_fs_wclose(ns_wfile *w);
int64_t   ns_fs_mtime(const char *path);                    /* unix seconds, 0 if unknown */

/* Directory walk: calls cb(path_relative_to_dir, is_dir, user) for every entry below dir
 * (recursive). Paths use '/' and no leading slash. Returns false if dir is missing. */
typedef void (*ns_dir_cb)(const char *rel, bool is_dir, void *user);
bool     ns_fs_walk(const char *dir, ns_dir_cb cb, void *user);

/* read a whole file into a buffer from ns_mem_alloc; returns NULL if missing/too big */
void    *ns_fs_read_all(const char *path, uint32_t *len, uint32_t cap);

/* ---- memory (ns_mem.c): sqlite's allocator on the nano (memsys5 arena), malloc on hosts */
void    *ns_mem_alloc(uint32_t n);
void    *ns_mem_realloc(void *p, uint32_t n);
void     ns_mem_free(void *p);

/* ---- time: unix seconds (0 if unknown) */
int64_t  ns_time_now(void);
uint32_t ns_time_ms(void);                                   /* monotonic milliseconds */
uint32_t ns_heap_free_kb(void);
bool     ns_sqlite_setup(uint32_t ntracks);   /* allocate SQLite's heap (nano) / no-op (host) */
void     ns_sqlite_teardown(void);

#endif
