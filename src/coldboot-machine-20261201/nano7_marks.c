/*
 * nano7_marks.c -- stars, "played" and the place to go on from, as iOS's
 * library has them, for the library the nano has.
 *
 * A change of one of these is no reason to load the library again.  pixosync
 * lists the items that iOS's library has not had as they are in the nano's, in
 * DIR/marks:
 *
 *   N7MARKS1 <id of the library>
 *   <pid> <stars * 20> <1: played> <place in ms> <the same as the library had
 *       them when the nano got it>                      ("-": does not matter)
 *   end
 *
 * and here the OS's own functions put in what has changed, on its UI thread
 * between two messages: its lists show it, its databases get it.
 *
 * What the nano says itself goes to iOS's library (nano7_link_stat) and comes
 * back in this list, maybe after the nano has said the next thing.  So what it
 * said is kept until it has come back, or for some minutes; that is no news.
 *
 * Stars given on the nano wait in its page until another song is played or the
 * player is left.  Here they are taken at once: else iOS would not see them,
 * and they would later replace what iOS says.
 *
 * Addresses are RetailOS 1.1.2's.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "nano7_guest.h"
#include "nano7_marks.h"
#include "nano7_osui.h"

#define MEM_NEW         0x0842d694u /* (bytes) */
#define MEM_FREE        0x0842ce24u
#define ITEM_NEW        0x084062e0u /* (to, -, pid: 64 bits), 88 bytes */
#define ITEM_END        0x0841b3f8u
#define ITEM_STARS      0x0847e09eu /* (item, stars * 20) */
#define ITEM_HEARD      0x0847de48u /* (item) */
#define ITEM_PLACE      0x0847dcdau /* (item, ms) */
#define ITEM_SIZE       88
#define ITEM_RECORD     0x083f89eau /* (item + 16): the song's data, */
#define RECORD_STATS    656         /* its numbers in there, */
#define STATS_PLAYED    0x08490226u /* (numbers, 1 or 0) */
#define PAGE_COMMIT     0x08264b68u /* (page with the stars) */
#define HEARD_ON        0x0847de9eu /* in ITEM_HEARD, 4 after the hook */

#define SAID    8                   /* how many of its own are kept, */
#define SAID_US (180 * G_USEC_PER_SEC)  /* and for how long */
#define NONE    (-1)

typedef struct Mark {
    uint64_t id;
    int64_t at;                     /* when the nano said something last */
    struct {
        int32_t ios;                /* what iOS had last, */
        int32_t due;                /* 1: which the nano has yet to get */
        int32_t said[SAID], n;      /* the nano's own, the oldest first */
    } of[NANO7_MARKS];
    int32_t left;                   /* where iOS went on from; an item that
                                     * the nano has open may still say so */
} Mark;

static struct {
    GHashTable *all;                /* &id -> Mark */
    GPtrArray *due;                 /* those with news */
    struct timespec seen;
    /* the calls under way */
    enum { NOTHING, MEMORY, ITEMS, LAST } stage;
    unsigned step;
    uint32_t r[15], mem;
    uint32_t page;                  /* has new stars */
} mk;

static Mark *mark_of(uint64_t id, bool make)
{
    Mark *k;

    if (!mk.all) {
        mk.all = g_hash_table_new_full(g_int64_hash, g_int64_equal, NULL,
                                       g_free);
        mk.due = g_ptr_array_new();
    }
    k = g_hash_table_lookup(mk.all, &id);
    if (!k && make) {
        k = g_new0(Mark, 1);
        k->id = id;
        for (int w = 0; w < NANO7_MARKS; w++) {
            k->of[w].ios = NONE;
        }
        k->left = NONE;
        g_hash_table_insert(mk.all, &k->id, k);
    }
    return k;
}

static void ios_says(Mark *k, int what, int32_t v, int32_t base)
{
    int32_t *said = k->of[what].said, had;

    if (k->of[what].ios == NONE) {
        k->of[what].ios = base;
    }
    had = k->of[what].ios;
    if (v == NONE || v == had) {
        return;
    }
    if (g_get_monotonic_time() - k->at > SAID_US) {
        k->of[what].n = 0;              /* iOS never got them */
    }
    k->of[what].ios = v;
    k->of[what].due = 1;
    for (int i = 0; i < k->of[what].n; i++) {
        if (said[i] == v) {             /* this one has come back */
            k->of[what].due = 0;
            k->of[what].n -= i + 1;
            memmove(said, said + i + 1, k->of[what].n * sizeof(*said));
            return;
        }
    }
    if (what == NANO7_MARK_PLACE) {
        k->left = had;
    }
}

void nano7_marks_clear(void)
{
    if (mk.all) {
        g_ptr_array_set_size(mk.due, 0);
        g_hash_table_remove_all(mk.all);
    }
    memset(&mk.seen, 0, sizeof(mk.seen));
    mk.stage = NOTHING;
    mk.page = 0;
}

static int32_t number(const char *s)
{
    return *s == '-' ? NONE : MIN(g_ascii_strtoull(s, NULL, 10), INT32_MAX);
}

void nano7_marks_look(const char *dir, const char *id)
{
    g_autofree char *p = g_build_filename(dir, "marks", NULL);
    g_autofree char *text = NULL;
    g_auto(GStrv) line = NULL;
    struct stat st;
    struct timespec t;
    unsigned n;

    if (mk.stage || !id || stat(p, &st)) {
        return;
    }
#ifdef __APPLE__
    t = st.st_mtimespec;
#else
    t = st.st_mtim;
#endif
    t.tv_nsec += st.st_ino;         /* iOS 5's disk has whole seconds only */
    if ((t.tv_sec == mk.seen.tv_sec && t.tv_nsec == mk.seen.tv_nsec) ||
        !g_file_get_contents(p, &text, NULL, NULL)) {
        return;
    }
    line = g_strsplit(text, "\n", -1);
    n = g_strv_length(line);
    if (n < 3 || strcmp(line[n - 2], "end") ||
        strncmp(line[0], "N7MARKS1 ", 9) || strcmp(line[0] + 9, id)) {
        return;             /* for the library that is about to come */
    }
    mk.seen = t;
    mark_of(0, false);                  /* the lists are there */
    g_ptr_array_set_size(mk.due, 0);
    for (unsigned i = 1; i < n - 2; i++) {
        g_auto(GStrv) f = g_strsplit(line[i], " ", -1);
        int due = 0;
        Mark *k;

        if (g_strv_length(f) != 1 + 2 * NANO7_MARKS) {
            continue;
        }
        k = mark_of(g_ascii_strtoull(f[0], NULL, 16), true);
        for (int w = 0; w < NANO7_MARKS; w++) {
            ios_says(k, w, number(f[1 + w]), number(f[1 + NANO7_MARKS + w]));
            due |= k->of[w].due;
        }
        if (due) {
            g_ptr_array_add(mk.due, k);
        }
    }
    if (mk.due->len) {
        fprintf(stderr, "[nano7-marks] news of %u items from iOS\n",
                mk.due->len);
    }
}

bool nano7_marks_said(uint64_t id, int what, int32_t value)
{
    Mark *k;

    if (mk.stage == ITEMS && mk.due->len &&
        ((Mark *)g_ptr_array_index(mk.due, 0))->id == id) {
        return false;
    }
    k = mark_of(id, true);
    if (what == NANO7_MARK_PLACE && k->left != NONE) {
        if (ABS(value - k->left) <= 1000) {
            return false;               /* it has not gone on here */
        }
        k->left = NONE;
    }
    if (k->of[what].n == SAID) {
        k->of[what].n--;
        memmove(k->of[what].said, k->of[what].said + 1,
                (SAID - 1) * sizeof(k->of[what].said[0]));
    }
    k->of[what].said[k->of[what].n++] = value;
    k->at = g_get_monotonic_time();
    return true;
}

bool nano7_marks_running(void)
{
    return mk.stage;
}

static bool known(void)
{
    static const uint32_t k[][2] = {
        { MEM_NEW, 0x2103b510 }, { MEM_FREE, 0xd0022800 },
        { ITEM_NEW, 0x2400b53e }, { ITEM_END, 0xb5104903 },
        { ITEM_STARS, 0x4604b570 }, { ITEM_HEARD, 0x41f0e92d },
        { ITEM_PLACE, 0x4604b570 }, { ITEM_RECORD, 0x4604b510 },
        { STATS_PLAYED, 0x460db570 }, { PAGE_COMMIT, 0x4604b570 },
        { HEARD_ON, 0x47884628 },
    };

    for (int i = 0; i < ARRAY_SIZE(k); i++) {
        if (g32(k[i][0]) != k[i][1]) {
            return false;
        }
    }
    return nano7_osui_call_ok();
}

static bool do_call(uint32_t *r, uint32_t fn, uint32_t a0, uint32_t a1,
                    uint32_t a2, uint32_t a3)
{
    const uint32_t a[4] = { a0, a1, a2, a3 };

    nano7_osui_call(r, mk.r, fn, a, 0);
    return true;
}

void nano7_marks_page(uint32_t page)
{
    mk.page = page;
}

/* in ITEM_HEARD, which only knows "played" */
bool nano7_marks_unheard(uint32_t *r)
{
    Mark *k = mk.stage == ITEMS && mk.due->len ? g_ptr_array_index(mk.due, 0) :
              NULL;

    if (!k || k->of[NANO7_MARK_HEARD].ios) {
        return false;
    }
    r[6] = 0;
    r[0] = g32(r[5]);                   /* the two instructions at the hook */
    r[1] = g32(r[0] + 36);
    r[14] = HEARD_ON | 1;
    return true;
}

/* one call for the item in mk.mem, or none; the next step is mk.step */
static bool put_in(uint32_t *r, Mark *k)
{
    enum { MAKE, STARS, PLACE, HEARD, RECORD, PLAYED, END };
    uint32_t r0 = r[0];
    typeof(k->of[0]) *of;

    for (;;) {
        switch (mk.step++) {
        case MAKE:
            return do_call(r, ITEM_NEW, mk.mem, 0, k->id, k->id >> 32);
        case STARS:
            of = &k->of[NANO7_MARK_STARS];
            if (of->due) {
                of->due = 0;
                return do_call(r, ITEM_STARS, mk.mem, of->ios, 0, 0);
            }
            break;
        case PLACE:
            of = &k->of[NANO7_MARK_PLACE];
            if (of->due) {
                of->due = 0;
                return do_call(r, ITEM_PLACE, mk.mem, of->ios, 0, 0);
            }
            break;
        case HEARD:
            of = &k->of[NANO7_MARK_HEARD];
            if (of->due) {
                of->due = 0;
                mk.step = of->ios ? END : RECORD;
                return do_call(r, ITEM_HEARD, mk.mem, 0, 0, 0);
            }
            mk.step = END;
            break;
        case RECORD:
            return do_call(r, ITEM_RECORD, mk.mem + 16, 0, 0, 0);
        case PLAYED:
            if (in_ram(r0, RECORD_STATS + 172)) {
                return do_call(r, STATS_PLAYED, r0 + RECORD_STATS, 0, 0, 0);
            }
            break;
        case END:
            return do_call(r, ITEM_END, mk.mem, 0, 0, 0);
        default:
            mk.step = 0;
            return false;
        }
    }
}

bool nano7_marks_hook(uint32_t *r)
{
    uint32_t r0 = r[0], page = mk.page;

    switch (mk.stage) {
    case NOTHING:
        if (!page && (!mk.due || !mk.due->len)) {
            return false;
        }
        mk.page = 0;
        if (!known()) {
            if (mk.due) {
                g_ptr_array_set_size(mk.due, 0);
            }
            return false;
        }
        memcpy(mk.r, r, sizeof(mk.r));
        if (page) {
            mk.stage = LAST;
            return do_call(r, PAGE_COMMIT, page, 0, 0, 0);
        }
        mk.stage = MEMORY;
        return do_call(r, MEM_NEW, ITEM_SIZE, 0, 0, 0);
    case MEMORY:
        if (r[13] != mk.r[13]) {
            return false;                   /* a loop inside a call */
        }
        if (!in_ram(r0, ITEM_SIZE)) {
            break;
        }
        mk.mem = r0;
        mk.step = 0;
        mk.stage = ITEMS;
        /* fall through */
    case ITEMS:
        if (r[13] != mk.r[13]) {
            return false;
        }
        while (mk.due->len) {
            if (put_in(r, g_ptr_array_index(mk.due, 0))) {
                return true;
            }
            g_ptr_array_remove_index(mk.due, 0);
        }
        mk.stage = LAST;
        return do_call(r, MEM_FREE, mk.mem, 0, 0, 0);
    default:
        if (r[13] != mk.r[13]) {
            return false;
        }
    }
    memcpy(r, mk.r, sizeof(mk.r));
    mk.stage = NOTHING;
    return false;
}

/* The calls under way are not kept: what an item object holds is little, and
 * the UI thread goes on after them by itself. */
bool nano7_marks_save(FILE *f)
{
    uint32_t n = mk.all ? g_hash_table_size(mk.all) : 0;
    uint32_t head[4] = { 0x4b52414d, sizeof(Mark), n, 0 };
    bool ok = fwrite(head, sizeof(head), 1, f) == 1;
    GHashTableIter it;
    gpointer v;

    if (n) {
        g_hash_table_iter_init(&it, mk.all);
        while (ok && g_hash_table_iter_next(&it, NULL, &v)) {
            ok = fwrite(v, sizeof(Mark), 1, f) == 1;
        }
    }
    return ok;
}

void nano7_marks_load(FILE *f)
{
    uint32_t head[4];
    Mark m;

    nano7_marks_clear();
    if (fread(head, sizeof(head), 1, f) != 1 || head[0] != 0x4b52414d ||
        head[1] != sizeof(Mark)) {
        return;                     /* a state from before there were any */
    }
    while (head[2]-- && fread(&m, sizeof(m), 1, f) == 1) {
        m.at = g_get_monotonic_time();
        *mark_of(m.id, true) = m;
    }
}
