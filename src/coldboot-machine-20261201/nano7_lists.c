/*
 * nano7_lists.c -- the playlists made, changed and deleted on the nano, its
 * voice memos and its workouts.
 *
 * The OS does not write them into its database.  Each is a file beside it,
 * /iPod_Control/iTunes/Playlist_<pid in hex>.plist, for the computer to read
 * at the next sync; until then the OS lays them over the playlists of the
 * database.  One that has been deleted has such a file as well
 * ("playlistDeleted"), written when the editing is over.  A list Genius made is
 * GeniusPlaylist_<1, 2, ..>.plist; deleted, its file is gone.
 *
 * Here iOS's library stands for the computer.  DIR/lists says what there is:
 *
 *   N7LISTS1 <id of the library they lie over>
 *   list <pid> <hash, "-": deleted> <time> <the song it was made from, or 0>
 *        <name>
 *   songs <pid> ...
 *   base <name>                    what iOS had when this was begun
 *   had <pid> ...
 *   was <time> <pid> ...           versions since that; iOS may have taken one
 *   list <pid> gone <time> ...     a file that has been deleted on the nano,
 *                                  of a list that is not in the library
 *   end
 *
 * The hash is the SHA-1 of the name, a zero byte and the songs' pids, 8 bytes
 * each, the lowest first.  The time (UTC) is when this was seen first, or when
 * the state was saved that had it already; 0 = not known, an older version was
 * at work.  ios/lists.m does to iOS's playlists what makes the list differ from
 * its base, or from the last "was" iOS has taken, and notes in DIR/lists.done
 * which was the last one of each.  So what has been changed in iOS as well
 * stays.  No base: iOS had none, or it is not known.  The next library pixosync
 * makes has them, too; with it the files go (nano7_media.c), if nothing was
 * done to them since.  An older saved state may bring an older one back: the
 * time tells.
 *
 * The OS deletes a file and writes it anew: one that is not there counts as
 * deleted only if it is not there some seconds later either.
 *
 * A voice memo is a file in /Recordings, "YYYYMMDD HHMMSS[ <label>].m4a".  The
 * OS finds by itself what lies there, gives a file another name for another
 * label, and deletes it.  pixosync puts iOS's recordings there and notes them
 * in gen-<id>/memos; DIR/memos says what is there now:
 *
 *   N7MEMOS1 <id of the library>
 *   memo <name>\t<time>            the time as above; 0: as pixosync gave it
 *   gone <date and time>\t<time>   deleted on the nano
 *   end
 *
 * ios/memos.m does to iOS's recordings what has a time, and notes it in
 * DIR/memos.done.  A new library that comes first gets it as well.
 *
 * A workout is a file as well, "YYYY-MM-DD HH;MM;SS.xml", and iOS's Nike + iPod
 * keeps its own ones the same way.  They stand in the same lists, with that
 * date and time.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "qemu/bswap.h"
#include "nano7_lists.h"

#define GONE_MAX    64
#define GONE_WAIT   5000            /* ms: until a missing file counts */
#define HALF_MAX    10              /* looks at a file that stays broken */
#define TAKEN_WAIT  20000           /* ms: for ios/memos.m; it may be off */
#define WAS_MAX     8               /* "was" lines of one list */
#define STR_MAX     (4u << 20)
#define GENIUS      "Genius" NANO7_LISTS_PRE
#define LISTS_MAGIC 0x3454534cu         /* "LST4", in media.bin */
#define MEMOS_MAGIC 0x324d454du         /* "MEM2", behind it */
#define RUNS_MAGIC  0x314e5552u         /* "RUN1", behind that, twice */

typedef struct Head {
    uint64_t pid, seed;
    int64_t time;
    char hash[44];
    uint32_t genius;                /* GeniusPlaylist_<genius - 1>; 0: none */
} Head;                             /* in media.bin as it is */

typedef struct Own {
    Head h;
    char *text;                     /* "<name>\n< pid ..>" */
    char *base;                     /* the same of what iOS had before */
    char *was;                      /* the lines "was <time> <pid> .." */
    int64_t missing;                /* ms: when it was not there first */
} Own;

typedef struct Memo {
    int64_t time;
    uint32_t gone;
    char *name;
    int64_t missing;
} Memo;

static struct {
    GPtrArray *own, *gone;          /* Own: the files there were last, and
                                     * those there were before */
    GPtrArray *memos;               /* Memo */
    bool known, memos_known;        /* ... have been looked at */
    int64_t saved[2];               /* a state was loaded: when it was saved,
                                     * until the first look at each */
    int half;                       /* looks with a broken file */
    int64_t untaken;                /* ms: since when iOS does not have all that
                                     * was done to the memos */
} ls;

static void own_free(gpointer p)
{
    Own *o = p;

    g_free(o->text);
    g_free(o->base);
    g_free(o->was);
    g_free(o);
}

static void memo_free(gpointer p)
{
    g_free(((Memo *)p)->name);
    g_free(p);
}

static void init(void)
{
    if (!ls.own) {
        ls.own = g_ptr_array_new_with_free_func(own_free);
        ls.gone = g_ptr_array_new_with_free_func(own_free);
        ls.memos = g_ptr_array_new_with_free_func(memo_free);
    }
}

bool nano7_lists_block(const uint8_t *b)
{
    if (!memcmp(b, "<?xml", 5)) {
        return memmem(b, 4096, "ersistentID", 11) != NULL;
    }
    /* a folder with PLAYLI~1.PLI or GENIUS~1.PLI in it, or with 202612~1.M4A
     * or 2026-1~1.XML; the first letter is another one when it has just been
     * deleted */
    for (int i = 0; i < 4096; i += 32) {
        const uint8_t *e = b + i;

        if (e[11] != 0x0f && (((!memcmp(e + 1, "LAYL", 4) ||
                                !memcmp(e + 1, "ENIU", 4)) &&
                               !memcmp(e + 8, "PLI", 3)) ||
                              (g_ascii_isdigit(e[1]) &&
                               (!memcmp(e + 8, "M4A", 3) ||
                                !memcmp(e + 8, "XML", 3))))) {
            return true;
        }
    }
    return false;
}

/* The OS writes its property lists itself, always alike. */
static const char *value(const char *text, const char *key)
{
    g_autofree char *k = g_strdup_printf("<key>%s</key>", key);
    const char *p = strstr(text, k);

    return p ? strchr(p + strlen(k), '<') : NULL;
}

static uint64_t integer(const char *p)
{
    if (!p || strncmp(p, "<integer>", 9)) {
        return 0;
    }
    p += 9;
    return *p == '-' ? (uint64_t)g_ascii_strtoll(p, NULL, 10) :
                       g_ascii_strtoull(p, NULL, 10);
}

static char *string(const char *p)
{
    static const struct { const char *s; char c; } ent[] = {
        { "&amp;", '&' }, { "&lt;", '<' }, { "&gt;", '>' }, { "&quot;", '"' },
        { "&apos;", '\'' },
    };
    const char *end;
    GString *s;

    if (!p || strncmp(p, "<string>", 8) || !(end = strstr(p, "</string>"))) {
        return g_strdup("");
    }
    s = g_string_new(NULL);
    for (p += 8; p < end; p++) {
        int i;

        for (i = 0; i < ARRAY_SIZE(ent) && strncmp(p, ent[i].s,
                                                   strlen(ent[i].s)); i++) {
        }
        if (i < ARRAY_SIZE(ent)) {
            g_string_append_c(s, ent[i].c);
            p += strlen(ent[i].s) - 1;
        } else {
            g_string_append_c(s, (uint8_t)*p < ' ' ? ' ' : *p);
        }
    }
    return g_string_free(s, false);
}

static Own *find(GPtrArray *a, uint64_t pid)
{
    for (guint i = 0; i < a->len; i++) {
        Own *o = g_ptr_array_index(a, i);

        if (o->h.pid == pid) {
            return o;
        }
    }
    return NULL;
}

/* one file; NULL: it is none, or half of one */
static Own *parse(const Nano7DiskText *t)
{
    const char *text = t->data, *p, *end;
    uint64_t pid = integer(value(text, "playlistPersistentID"));
    g_autofree char *raw = NULL, *name = NULL;
    g_autoptr(GChecksum) c = g_checksum_new(G_CHECKSUM_SHA1);
    GString *s;
    Own *o;

    if (!pid || !strstr(text, "</plist>")) {
        return NULL;
    }
    o = g_new0(Own, 1);
    o->h.pid = pid;
    o->h.seed = integer(value(text, "seedTrackPersistentID"));
    if (g_str_has_prefix(t->name, GENIUS)) {
        o->h.genius = 1 + g_ascii_strtoull(t->name + strlen(GENIUS), NULL, 10);
    }
    raw = string(value(text, "name"));
    name = g_utf8_make_valid(raw, -1);
    s = g_string_new(name);
    g_string_append_c(s, '\n');
    g_checksum_update(c, (uint8_t *)name, strlen(name) + 1);
    p = value(text, "trackPersistentIDs");
    end = p ? strstr(p, "</array>") : NULL;
    for (; end && (p = strstr(p, "<integer>")) && p < end; p++) {
        uint64_t id = integer(p), le = cpu_to_le64(id);

        g_checksum_update(c, (uint8_t *)&le, 8);
        g_string_append_printf(s, " %016" PRIx64, id);
    }
    o->text = g_string_free(s, false);
    p = value(text, "playlistDeleted");
    g_strlcpy(o->h.hash, p && !strncmp(p, "<true", 5) ? "-" :
                         g_checksum_get_string(c), sizeof(o->h.hash));
    return o;
}

/* a file in DIR; "" if there is none */
static char *whole(const char *dir, const char *id, const char *name)
{
    g_autofree char *gen = id ? g_strdup_printf("gen-%s", id) : g_strdup(".");
    g_autofree char *p = g_build_filename(dir, gen, name, NULL);
    char *t = NULL;

    return g_file_get_contents(p, &t, NULL, NULL) ? t : g_strdup("");
}

/* the line "list <pid> ..." in one of them, behind the pid */
static const char *line_of(const char *file, uint64_t pid)
{
    char want[32];
    const char *p;

    snprintf(want, sizeof(want), "\nlist %016" PRIx64 " ", pid);
    p = strstr(file, want);
    return p ? p + strlen(want) : NULL;
}

/* the time of the last one iOS has taken, or decided on; -1: none */
static int64_t taken(const char *done, uint64_t pid)
{
    const char *p = line_of(done, pid);

    p = p ? strchr(p, ' ') : NULL;
    return p ? g_ascii_strtoll(p, NULL, 10) : -1;
}

/* what the library has of it: "name <name>" and "songs <pid> ..", the next
 * lines */
static char *given(const char *lib, uint64_t pid)
{
    const char *p = line_of(lib, pid), *q, *end;

    p = p ? strchr(p, '\n') : NULL;
    q = p && !strncmp(p, "\nname ", 6) ? strchr(p + 6, '\n') : NULL;
    if (!q || strncmp(q, "\nsongs", 6) || !(end = strchr(q + 6, '\n'))) {
        return NULL;
    }
    return g_strdup_printf("%.*s\n%.*s", (int)(q - p - 6), p + 6,
                           (int)(end - q - 6), q + 6);
}

/* When something that is new was done.  now: this moment, or for what a loaded
 * state has when that was saved (first).  A clock that has been put back must
 * not make it older than what it follows. */
static int64_t later(int64_t now, bool first, int64_t was, int64_t done)
{
    now = MAX(now, was + 1);
    return first ? now : MAX(now, done + 1);
}

/* o comes after was.  t: the time of the last one iOS has taken */
static void follow(Own *o, const Own *was, int64_t t)
{
    bool list = strcmp(was->h.hash, "-");
    char *base = g_strdup(was->base), *lines = g_strdup(was->was);

    if (list && t >= was->h.time) {
        g_free(base);
        g_clear_pointer(&lines, g_free);
        base = g_strdup(was->text);
    } else if (list) {                  /* it may be taking it just now */
        g_autofree char *old = lines;
        const char *from = old ? old : "";
        int n = 1;

        for (const char *p = from; (p = strchr(p, '\n')); p++) {
            n++;
        }
        while (n-- > WAS_MAX) {
            from = strchr(from, '\n') + 1;
        }
        lines = g_strdup_printf("%swas %" PRId64 "%s\n", from, was->h.time,
                                strchr(was->text, '\n') + 1);
    }
    g_free(o->base);
    g_free(o->was);
    o->base = base;
    o->was = lines;
}

static void say(GString *s, const Own *o)
{
    const char *n = strchr(o->text, '\n');

    g_string_append_printf(s, "list %016" PRIx64 " %s %" PRId64
                           " %016" PRIx64 " %.*s\nsongs%s\n", o->h.pid,
                           o->h.hash, o->h.time, o->h.seed,
                           (int)(n - o->text), o->text, n + 1);
    n = o->base ? strchr(o->base, '\n') : NULL;
    if (n) {
        g_string_append_printf(s, "base %.*s\nhad%s\n", (int)(n - o->base),
                               o->base, n + 1);
    }
    g_string_append(s, o->was ? o->was : "");
}

static void put(const char *dir, const char *name, const GString *s,
                const char *what, guint n, guint gone)
{
    g_autofree char *p = g_build_filename(dir, name, NULL);
    g_autofree char *had = NULL;

    if (!g_file_get_contents(p, &had, NULL, NULL) || strcmp(had, s->str)) {
        fprintf(stderr, "[nano7-lists] %u %s, %u deleted\n", n, what, gone);
        g_file_set_contents(p, s->str, s->len, NULL);
    }
}

bool nano7_lists_look(const char *dir, const char *id, GPtrArray *files,
                      bool fresh)
{
    g_autofree char *done = whole(dir, NULL, "lists.done");
    g_autofree char *lib = whole(dir, id ? id : "-", "lists");
    g_autoptr(GString) s = g_string_new(NULL);
    GPtrArray *now = g_ptr_array_new_with_free_func(own_free);
    int64_t ms = g_get_monotonic_time() / 1000;
    bool first, half = false, again = false;
    int64_t at;

    init();
    first = ls.saved[0];
    at = first ? ls.saved[0] : time(NULL);
    ls.saved[0] = 0;
    for (guint i = 0; i < files->len; i++) {
        Own *o = parse(g_ptr_array_index(files, i)), *was, *too;

        if (!o) {
            half = true;
            continue;
        }
        too = find(now, o->h.pid);
        if (too && !strcmp(too->h.hash, "-")) {
            own_free(o);
            continue;
        }
        if (too) {                      /* two files of one: the later one */
            g_ptr_array_remove(now, too);
        }
        g_ptr_array_add(now, o);
        was = find(ls.own, o->h.pid);
        if (was && !strcmp(was->h.hash, o->h.hash)) {
            o->h.time = was->h.time;
            o->base = g_strdup(was->base);
            o->was = g_strdup(was->was);
        } else if (ls.known) {
            int64_t t = taken(done, o->h.pid);

            o->h.time = later(at, first, was ? was->h.time : -1, t);
            if (was) {
                follow(o, was, t);
            } else {
                o->base = given(lib, o->h.pid);
            }
        }
    }
    ls.half = half ? ls.half + 1 : 0;
    for (guint i = 0; i < ls.own->len && !fresh; i++) {
        Own *o = g_ptr_array_index(ls.own, i);
        int64_t t;

        if (find(now, o->h.pid)) {
            continue;
        }
        if (!half && !o->missing) {
            o->missing = ms;
        }
        if (half || ms - o->missing < GONE_WAIT) {
            again |= !half;
        } else if (line_of(lib, o->h.pid)) {
            continue;                   /* the library's is there again */
        } else {
            t = taken(done, o->h.pid);
            follow(o, o, t);
            o->h.time = later(at, first, o->h.time, t);
            strcpy(o->h.hash, "gone");
        }
        g_ptr_array_index(ls.own, i) = g_new0(Own, 1);
        g_ptr_array_add(strcmp(o->h.hash, "gone") ? now : ls.gone, o);
    }
    for (guint i = ls.gone->len; i-- > 0;) {
        Own *o = g_ptr_array_index(ls.gone, i);

        if (find(now, o->h.pid) || taken(done, o->h.pid) >= o->h.time ||
            ls.gone->len > GONE_MAX + i) {
            g_ptr_array_remove_index(ls.gone, i);
        }
    }
    g_string_append_printf(s, "N7LISTS1 %s\n", id ? id : "-");
    for (guint i = 0; i < now->len; i++) {
        say(s, g_ptr_array_index(now, i));
    }
    for (guint i = 0; i < ls.gone->len; i++) {
        say(s, g_ptr_array_index(ls.gone, i));
    }
    g_string_append(s, "end\n");
    g_ptr_array_unref(ls.own);
    ls.own = now;
    ls.known = true;
    put(dir, "lists", s, "playlists of the nano's own", now->len,
        ls.gone->len);
    return again || (half && ls.half < HALF_MAX);
}

static gint by_name(gconstpointer a, gconstpointer b)
{
    return strcmp((*(Memo *const *)a)->name, (*(Memo *const *)b)->name);
}

static Memo *memo_of(GPtrArray *a, const char *name)
{
    int key = nano7_rec_key(name);

    for (guint i = 0; i < a->len; i++) {
        Memo *o = g_ptr_array_index(a, i);

        if (!strncmp(o->name, name, key)) {
            return o;
        }
    }
    return NULL;
}

/* as taken(), of a voice memo */
static int64_t memo_taken(const char *done, const char *name)
{
    int key = nano7_rec_key(name);

    for (const char *p = done; (p = strchr(p, '\n')); p++) {
        const char *t = strchr(p + 1, '\t'), *end = strchr(p + 1, '\n');

        if (t && (!end || t < end) && !strncmp(p + 6, name, key)) {
            return g_ascii_strtoll(t + 1, NULL, 10);
        }
    }
    return -1;
}

/* it was done on the nano, and iOS is still to see to it */
static bool waits(const char *dir, const Memo *o, const char *done)
{
    g_autofree char *on = g_build_filename(dir, "stats-on", NULL);

    return o->time > 0 && memo_taken(done, o->name) < o->time &&
           !access(on, F_OK);
}

void nano7_memos_keep(const char *dir, GPtrArray *files, GPtrArray *host)
{
    g_autofree char *done = whole(dir, NULL, "memos.done");

    init();
    for (guint i = files->len; i-- > 0;) {
        Nano7DiskFile *f = g_ptr_array_index(files, i);
        const char *name = strrchr(f->path, '/');
        Memo *o = name && nano7_rec_key(++name) ? memo_of(ls.memos, name) :
                                                  NULL;

        if (!o || !waits(dir, o, done)) {
            continue;
        }
        if (o->gone) {
            g_ptr_array_remove_index(files, i);
            g_ptr_array_remove_index(host, i);
        } else {
            char *p = g_strdup_printf("%.*s%s", (int)(name - f->path), f->path,
                                      o->name);

            g_free(f->path);
            f->path = p;
        }
    }
}

bool nano7_memos_look(const char *dir, const char *id, GPtrArray *files,
                      bool fresh)
{
    g_autofree char *done = whole(dir, NULL, "memos.done");
    g_autoptr(GString) s = g_string_new(NULL);
    GPtrArray *now = g_ptr_array_new_with_free_func(memo_free);
    int64_t ms = g_get_monotonic_time() / 1000;
    bool first, again = false, untaken = false;
    guint gone = 0;
    int64_t at;

    init();
    first = ls.saved[1];
    at = first ? ls.saved[1] : time(NULL);
    ls.saved[1] = 0;
    if (fresh) {                        /* as they are in the library */
        for (guint i = ls.memos->len; i-- > 0;) {
            if (!waits(dir, g_ptr_array_index(ls.memos, i), done)) {
                g_ptr_array_remove_index(ls.memos, i);
            }
        }
        ls.memos_known = false;
    }
    for (guint i = 0; files && i < files->len; i++) {
        Nano7DiskText *t = g_ptr_array_index(files, i);
        Memo *was = memo_of(ls.memos, t->name), *o;

        if (!nano7_rec_key(t->name) || memo_of(now, t->name)) {
            continue;
        }
        o = g_new0(Memo, 1);
        o->name = g_utf8_make_valid(t->name, -1);
        if (was && !was->gone && !strcmp(was->name, o->name)) {
            o->time = was->time;
        } else if (ls.memos_known) {
            o->time = later(at, first, was ? was->time : -1,
                            memo_taken(done, o->name));
        }
        g_ptr_array_add(now, o);
    }
    for (guint i = 0; i < ls.memos->len; i++) {
        Memo *o = g_ptr_array_index(ls.memos, i);

        if (memo_of(now, o->name) || (fresh && !o->gone)) {
            continue;
        }
        if (!o->gone && !o->missing) {
            o->missing = ms;
        }
        if (!o->gone && ms - o->missing < GONE_WAIT) {
            again = true;
        } else if (!o->gone) {
            o->gone = 1;
            o->time = later(at, first, o->time, memo_taken(done, o->name));
        }
        g_ptr_array_index(ls.memos, i) = g_new0(Memo, 1);
        g_ptr_array_add(now, o);
    }
    g_ptr_array_sort(now, by_name);
    g_string_append_printf(s, "N7MEMOS1 %s\n", id ? id : "-");
    for (guint i = 0; i < now->len; i++) {
        Memo *o = g_ptr_array_index(now, i);

        g_string_append_printf(s, "%s %.*s\t%" PRId64 "\n",
                               o->gone ? "gone" : "memo",
                               o->gone ? nano7_rec_key(o->name) : INT_MAX,
                               o->name, o->time);
        gone += o->gone;
        untaken |= o->time > 0 && memo_taken(done, o->name) < o->time;
    }
    /* they are better off in another library when iOS has it all */
    ls.untaken = !untaken ? 0 : ls.untaken ? ls.untaken : ms;
    again |= untaken && ms - ls.untaken < TAKEN_WAIT;
    g_string_append(s, "end\n");
    g_ptr_array_unref(ls.memos);
    ls.memos = now;
    ls.memos_known = true;
    put(dir, "memos", s, "voice memos", now->len - gone, gone);
    return again;
}

const char *nano7_lists_old(const char *path, int64_t time)
{
    const char *p = strstr(path, NANO7_LISTS_PRE);
    char own[80];
    Own *o;

    init();
    o = p ? find(ls.own, g_ascii_strtoull(p + strlen(NANO7_LISTS_PRE), NULL,
                                          16)) : NULL;
    if (o ? o->h.time > time : ls.known) {
        return NULL;
    }
    if (!o || !o->h.genius) {
        return path;
    }
    snprintf(own, sizeof(own), NANO7_LISTS_DIR "/" GENIUS "%u.plist",
             o->h.genius - 1);
    return g_intern_string(own);
}

static bool put_str(FILE *f, const char *s)
{
    uint32_t n = s ? strlen(s) : UINT32_MAX;

    return fwrite(&n, 4, 1, f) == 1 && (!s || !n || fwrite(s, n, 1, f) == 1);
}

/* false: the end of what can be read */
static bool get_str(FILE *f, char **s)
{
    uint32_t n;

    *s = NULL;
    if (fread(&n, 4, 1, f) != 1 || (n != UINT32_MAX && n > STR_MAX)) {
        return false;
    }
    if (n == UINT32_MAX) {
        return true;
    }
    *s = g_malloc0(n + 1);
    return !n || fread(*s, n, 1, f) == 1;
}

static bool put_own(FILE *f, GPtrArray *a)
{
    bool ok = true;

    for (guint i = 0; i < a->len && ok; i++) {
        Own *o = g_ptr_array_index(a, i);

        ok = fwrite(&o->h, sizeof(o->h), 1, f) == 1 && put_str(f, o->text) &&
             put_str(f, o->base) && put_str(f, o->was);
    }
    return ok;
}

bool nano7_lists_save(FILE *f, const Nano7DiskDir *at)
{
    uint32_t head[8] = { LISTS_MAGIC, at->spc, at->fat, at->data, at->nclus,
                         at->clus };
    uint32_t memos[8] = { MEMOS_MAGIC, at[1].spc, at[1].fat, at[1].data,
                          at[1].nclus, at[1].clus };
    int64_t when = time(NULL);
    bool ok;

    init();
    if (!ls.known) {
        return true;
    }
    head[6] = ls.own->len;
    head[7] = ls.gone->len;
    memos[6] = ls.memos->len;
    memos[7] = ls.memos_known;
    ok = fwrite(head, sizeof(head), 1, f) == 1 &&
         fwrite(&when, sizeof(when), 1, f) == 1 && put_own(f, ls.own) &&
         put_own(f, ls.gone) && fwrite(memos, sizeof(memos), 1, f) == 1;
    for (guint i = 0; i < ls.memos->len && ok; i++) {
        Memo *o = g_ptr_array_index(ls.memos, i);

        ok = fwrite(&o->time, sizeof(o->time), 1, f) == 1 &&
             fwrite(&o->gone, sizeof(o->gone), 1, f) == 1 &&
             put_str(f, o->name);
    }
    for (int i = NANO7_AT_RUNS; i < NANO7_ATS && ok; i++) {
        uint32_t runs[8] = { RUNS_MAGIC, at[i].spc, at[i].fat, at[i].data,
                             at[i].nclus, at[i].clus };

        ok = fwrite(runs, sizeof(runs), 1, f) == 1;
    }
    return ok;
}

static void place(Nano7DiskDir *at, const uint32_t *head)
{
    at->spc = head[1];
    at->fat = head[2];
    at->data = head[3];
    at->nclus = head[4];
    at->clus = head[5];
}

void nano7_lists_load(FILE *f, Nano7DiskDir *at)
{
    uint32_t head[8];
    int64_t when = 0;
    long from;

    init();
    g_ptr_array_set_size(ls.own, 0);
    g_ptr_array_set_size(ls.gone, 0);
    g_ptr_array_set_size(ls.memos, 0);
    ls.known = ls.memos_known = false;
    ls.saved[0] = ls.saved[1] = 0;
    ls.half = 0;
    ls.untaken = 0;
    for (int i = 0; i < NANO7_ATS; i++) {
        at[i].spc = 0;              /* not known until the next library */
    }
    if (!f) {
        return;
    }
    from = ftell(f);
    if (fread(head, sizeof(head), 1, f) != 1 || head[0] != LISTS_MAGIC ||
        fread(&when, sizeof(when), 1, f) != 1) {
        fseek(f, from, SEEK_SET);   /* what follows is not this */
        return;
    }
    for (uint32_t i = 0; i < head[6] + head[7]; i++) {
        Own *o = g_new0(Own, 1);

        if (fread(&o->h, sizeof(o->h), 1, f) != 1 || !get_str(f, &o->text) ||
            !get_str(f, &o->base) || !get_str(f, &o->was) || !o->text ||
            !strchr(o->text, '\n')) {
            own_free(o);
            return;                 /* cut off: as if there were nothing */
        }
        o->h.hash[sizeof(o->h.hash) - 1] = 0;
        g_ptr_array_add(i < head[6] ? ls.own : ls.gone, o);
    }
    place(at, head);
    ls.known = true;
    ls.saved[0] = ls.saved[1] = when;
    if (fread(head, sizeof(head), 1, f) != 1 || head[0] != MEMOS_MAGIC) {
        return;
    }
    for (uint32_t i = 0; i < head[6]; i++) {
        Memo *o = g_new0(Memo, 1);

        if (fread(&o->time, sizeof(o->time), 1, f) != 1 ||
            fread(&o->gone, sizeof(o->gone), 1, f) != 1 ||
            !get_str(f, &o->name) || !o->name || !nano7_rec_key(o->name)) {
            memo_free(o);
            g_ptr_array_set_size(ls.memos, 0);
            return;
        }
        g_ptr_array_add(ls.memos, o);
    }
    place(&at[1], head);
    ls.memos_known = head[7];
    for (int i = NANO7_AT_RUNS; i < NANO7_ATS; i++) {
        from = ftell(f);
        if (fread(head, sizeof(head), 1, f) != 1 || head[0] != RUNS_MAGIC) {
            fseek(f, from, SEEK_SET);
            break;
        }
        place(&at[i], head);
    }
}
