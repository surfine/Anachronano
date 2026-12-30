/*
 * nano7_share.c -- contacts, calendar, reminders and notes: the same in iOS
 * and on the nano.
 *
 * On the nano these are apps that keep plain texts on its disk:
 *
 *   /Data/Contacts/items.txt             name\tphone\tmail\taddress\tnotes
 *   /Data/Calendar/events.txt            YYYY-MM-DD\tHH:MM, or -\ttext
 *   /Data/Reminders[/<list>]/items.txt   0 or 1\ttext
 *   /Data/Notes[/<folder>]/note<N>.txt
 *
 * They read them whenever they are opened and write a whole file for each
 * change, through a few functions of the OS with fixed addresses.  Those are
 * caught at their entry, and for these four folders the answer does not come
 * from the nano's disk, but from two folders here:
 *
 *   DIR/Data         the texts as iOS has them now.  Only the app's helper
 *                    (ios/pim.m) writes there.  A folder that it has not made
 *                    is not shared: the nano's own disk, as ever.
 *   DIR/Data.edits   what the nano has done, one file for each change, named
 *                    by its number.  The helper takes it away when iOS has it:
 *
 *       N7EDIT1 <time> <w|d|m> <bytes before> <bytes now>
 *       <path below /Data>
 *       <text before><text now>
 *
 *                    w written, d deleted, m a new folder; bytes -1: no text.
 *                    While the helper is at it the name ends with .taken.
 *
 * So there is no library that has to go in: an app shows what iOS has when it
 * is opened.  "Before" is what the app itself read or wrote last, even if that
 * was before the state was saved; iOS may be further by now, and with it the
 * helper can tell what of the text is the nano's doing.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include <dirent.h>
#include <sys/stat.h>
#include "exec/cpu-common.h"
#include "nano7_guest.h"
#include "nano7_osui.h"
#include "nano7_share.h"

#define TEXT_MAX    (64 * 1024)     /* the contacts are the largest one, 32 */
#define NAME_LEN    64              /* with its end; the OS's list has 80 */
#define SEEN_MAX    16
#define SEEN_BYTES  (256 * 1024)
#define SLOTS       8
#define KEEP        100000          /* us: the folder of changes is not read
                                     * again for each of 200 notes */

static const char *const folders[] = {
    "Contacts", "Calendar", "Reminders", "Notes",
};

typedef struct Edit {
    uint64_t no;
    bool taken;
    char kind;
    char *path;
    GBytes *was, *now;              /* NULL: no text */
} Edit;

typedef struct Text {               /* what an app read or wrote last */
    char *path;
    GBytes *b;
} Text;

typedef struct Slot {               /* a file or a list that is open */
    uint32_t at;                    /* the OS's object; 0: free */
    uint32_t pos;                   /* byte, or name */
    uint8_t write, cut;             /* cut: written to its end */
    uint8_t made;                   /* there was no such file before */
    char *path;
    GByteArray *text;               /* NULL: there is no such file */
    GPtrArray *names;               /* 'd' or 'f', then the name */
} Slot;

static struct {
    char *dir, *data, *edits;
    GPtrArray *list;                /* Edit, the oldest first */
    int64_t at;                     /* us: it was read */
    uint64_t last;                  /* the highest number so far */
    GPtrArray *seen;                /* Text, the latest last */
    GHashTable *listed;             /* a note -> what the text was when its
                                     * first words were read, for the list */
    Slot slot[SLOTS];
    unsigned next;
} sh;

static void edit_free(gpointer p)
{
    Edit *e = p;

    g_free(e->path);
    g_clear_pointer(&e->was, g_bytes_unref);
    g_clear_pointer(&e->now, g_bytes_unref);
    g_free(e);
}

static void text_free(gpointer p)
{
    Text *t = p;

    g_free(t->path);
    g_bytes_unref(t->b);
    g_free(t);
}

static void slot_free(Slot *s)
{
    g_free(s->path);
    g_clear_pointer(&s->text, g_byte_array_unref);
    g_clear_pointer(&s->names, g_ptr_array_unref);
    memset(s, 0, sizeof(*s));
}

static void init(const char *dir)
{
    if (!sh.seen) {
        sh.seen = g_ptr_array_new_with_free_func(text_free);
        sh.listed = g_hash_table_new_full(g_str_hash, g_str_equal, g_free,
                                          g_free);
    }
    if (dir && g_strcmp0(dir, sh.dir)) {
        g_free(sh.dir);
        g_free(sh.data);
        g_free(sh.edits);
        sh.dir = g_strdup(dir);
        sh.data = g_build_filename(dir, "Data", NULL);
        sh.edits = g_build_filename(dir, "Data.edits", NULL);
        g_clear_pointer(&sh.list, g_ptr_array_unref);
    }
}

/* ---- the changes ------------------------------------------------------- */

/* the number a name begins with, and what follows it; 0: another file */
static uint64_t number(const char *name, const char **rest)
{
    char *end;
    uint64_t n = g_ascii_isxdigit(name[0]) ?
                 g_ascii_strtoull(name, &end, 16) : 0;

    if (!n || end - name != 16) {
        return 0;
    }
    *rest = end;
    return n;
}

static Edit *edit_read(const char *name)
{
    g_autofree char *p = g_build_filename(sh.edits, name, NULL);
    g_autofree char *t = NULL;
    const char *rest, *path, *body;
    long long time, was, now;
    char kind;
    int n = 0;
    gsize len;
    uint64_t no = number(name, &rest);
    Edit *e;

    if (!no || (*rest && strcmp(rest, ".taken")) ||
        !g_file_get_contents(p, &t, &len, NULL)) {
        return NULL;
    }
    if (sscanf(t, "N7EDIT1 %lld %c %lld %lld%n", &time, &kind, &was, &now,
               &n) != 4 || t[n] != '\n' ||
        !(body = strchr(path = t + n + 1, '\n')) || was < -1 || now < -1 ||
        t + len - ++body != MAX(was, 0) + MAX(now, 0)) {
        return NULL;
    }
    e = g_new0(Edit, 1);
    e->no = no;
    e->taken = *rest;
    e->kind = kind;
    e->path = g_strndup(path, body - 1 - path);
    e->was = was < 0 ? NULL : g_bytes_new(body, was);
    e->now = now < 0 ? NULL : g_bytes_new(body + MAX(was, 0), now);
    return e;
}

static gint by_number(gconstpointer a, gconstpointer b)
{
    const Edit *x = *(Edit *const *)a, *y = *(Edit *const *)b;

    return x->no < y->no ? -1 : x->no > y->no;
}

/* one that was being changed when QEMU went away */
static void edits_mend(void)
{
    DIR *d = opendir(sh.edits);
    struct dirent *de;

    while (d && (de = readdir(d))) {
        g_autofree char *p = g_build_filename(sh.edits, de->d_name, NULL);
        g_autofree char *to = NULL;
        const char *rest;

        if (de->d_name[0] != '.' || !number(de->d_name + 1, &rest)) {
            continue;
        }
        to = g_build_filename(sh.edits, de->d_name + 1, NULL);
        if (*rest || g_file_test(to, G_FILE_TEST_EXISTS) || rename(p, to)) {
            unlink(p);
        }
    }
    if (d) {
        closedir(d);
    }
}

static GPtrArray *edits(void)
{
    int64_t now = g_get_monotonic_time();
    struct dirent *de;
    DIR *d;

    if (sh.list && now - sh.at < KEEP) {
        return sh.list;
    }
    if (!sh.list) {
        edits_mend();
        sh.list = g_ptr_array_new_with_free_func(edit_free);
    }
    g_ptr_array_set_size(sh.list, 0);
    d = opendir(sh.edits);
    while (d && (de = readdir(d))) {
        Edit *e = de->d_name[0] == '.' ? NULL : edit_read(de->d_name);

        if (e) {
            g_ptr_array_add(sh.list, e);
            sh.last = MAX(sh.last, e->no);
        }
    }
    if (d) {
        closedir(d);
    }
    g_ptr_array_sort(sh.list, by_number);
    sh.at = now;
    return sh.list;
}

static bool edit_write(uint64_t no, char kind, const char *path, GBytes *was,
                       GBytes *now)
{
    g_autofree char *tmp = g_strdup_printf("%s/.%016" PRIx64 ".new", sh.edits,
                                           no);
    g_autofree char *to = g_strdup_printf("%s/%016" PRIx64, sh.edits, no);
    gsize n[2] = { 0, 0 };
    const void *b[2] = { was ? g_bytes_get_data(was, &n[0]) : NULL,
                         now ? g_bytes_get_data(now, &n[1]) : NULL };
    FILE *f = fopen(tmp, "wb");
    bool ok;

    if (!f && errno == ENOENT && !g_mkdir_with_parents(sh.edits, 0755)) {
        f = fopen(tmp, "wb");
    }
    if (!f) {
        return false;
    }
    ok = fprintf(f, "N7EDIT1 %lld %c %lld %lld\n%s\n", (long long)time(NULL),
                 kind, was ? (long long)n[0] : -1, now ? (long long)n[1] : -1,
                 path) > 0;
    for (int i = 0; i < 2; i++) {
        ok = ok && (!n[i] || fwrite(b[i], n[i], 1, f) == 1);
    }
    ok = fclose(f) == 0 && ok && !rename(tmp, to);
    if (!ok) {
        unlink(tmp);
    }
    return ok;
}

static bool say_not(void)
{
    fprintf(stderr, "[nano7-share] a change could not be written: %s\n",
            strerror(errno));
    return false;
}

/* contacts, events, reminders: a line each, and a file for each change */
static bool in_lines(const char *path)
{
    return g_str_has_suffix(path, "/items.txt") ||
           g_str_has_suffix(path, "/events.txt");
}

/* A note is written with each letter: its last change is changed, unless the
 * helper has it.  Afterwards the nano finds `now` at this path. */
static bool edit_add(char kind, const char *path, GBytes *was, GBytes *now)
{
    GPtrArray *a = edits();
    Edit *e = NULL;
    uint64_t no;
    bool ok;

    for (guint i = a->len; i-- > 0 && !e;) {
        e = g_ptr_array_index(a, i);
        if (strcmp(e->path, path)) {
            e = NULL;
        }
    }
    if (e && !e->taken && e->kind == 'w' && kind != 'm' && !in_lines(path) &&
        was && e->now && g_bytes_equal(was, e->now)) {
        g_autofree char *p = g_strdup_printf("%s/%016" PRIx64, sh.edits,
                                             e->no);
        g_autofree char *q = g_strdup_printf("%s/.%016" PRIx64, sh.edits,
                                             e->no);

        if (!rename(p, q)) {        /* it was not taken in the meantime */
            ok = (kind == 'w' ? e->was && g_bytes_equal(e->was, now) :
                  !e->was) ||
                 edit_write(e->no, kind, path, e->was, now);
            if (!ok) {
                say_not();
                rename(q, p);
            } else {
                unlink(q);
            }
            sh.at = 0;
            return ok;
        }
    }
    no = MAX(sh.last + 1, (uint64_t)g_get_real_time());
    ok = edit_write(no, kind, path, was, now) || say_not();
    sh.last = no;
    sh.at = 0;
    return ok;
}

/* ---- what the nano finds ----------------------------------------------- */

/* 'd' a folder, 'f' a file (and its text, if text), 0 nothing */
static char find(const char *path, GBytes **text)
{
    g_autofree char *p = NULL;
    GPtrArray *a = edits();
    struct stat st;

    for (guint i = a->len; i-- > 0;) {
        Edit *e = g_ptr_array_index(a, i);

        if (!strcmp(e->path, path)) {
            if (e->kind == 'w' && text) {
                *text = e->now ? g_bytes_ref(e->now) : g_bytes_new(NULL, 0);
            }
            return e->kind == 'm' ? 'd' : e->kind == 'w' ? 'f' : 0;
        }
    }
    p = g_build_filename(sh.data, path, NULL);
    if (stat(p, &st)) {
        return 0;
    }
    if (S_ISREG(st.st_mode) && text) {
        char *t;
        gsize len;

        if (!g_file_get_contents(p, &t, &len, NULL)) {
            return 0;
        }
        *text = g_bytes_new_take(t, len);
    }
    return S_ISDIR(st.st_mode) ? 'd' : S_ISREG(st.st_mode) ? 'f' : 0;
}

static gint by_name(gconstpointer a, gconstpointer b)
{
    return g_ascii_strcasecmp(*(char *const *)a + 1, *(char *const *)b + 1);
}

static GPtrArray *names(const char *path)
{
    GPtrArray *n = g_ptr_array_new_with_free_func(g_free), *a = edits();
    g_autofree char *p = g_build_filename(sh.data, path, NULL);
    gsize len = strlen(path);
    struct dirent *de;
    DIR *d = opendir(p);

    while (d && (de = readdir(d))) {
        g_autofree char *q = g_build_filename(p, de->d_name, NULL);
        struct stat st;

        if (de->d_name[0] != '.' && strlen(de->d_name) < NAME_LEN &&
            !stat(q, &st)) {
            g_ptr_array_add(n, g_strdup_printf("%c%s", S_ISDIR(st.st_mode) ?
                                               'd' : 'f', de->d_name));
        }
    }
    if (d) {
        closedir(d);
    }
    for (guint i = 0; i < a->len; i++) {
        Edit *e = g_ptr_array_index(a, i);
        const char *name = e->path + len + 1;
        guint k;

        if (strncmp(e->path, path, len) || e->path[len] != '/' ||
            strchr(name, '/')) {
            continue;
        }
        for (k = 0; k < n->len &&
             strcmp((char *)g_ptr_array_index(n, k) + 1, name); k++) {
        }
        if (e->kind == 'd' && k < n->len) {
            g_ptr_array_remove_index(n, k);
        } else if (e->kind != 'd' && k == n->len) {
            g_ptr_array_add(n, g_strdup_printf("%c%s", e->kind == 'm' ? 'd' :
                                               'f', name));
        }
    }
    g_ptr_array_sort(n, by_name);
    return n;
}

/* ---- what the apps know ------------------------------------------------ */

static GBytes *seen(const char *path)
{
    for (guint i = 0; i < sh.seen->len; i++) {
        Text *t = g_ptr_array_index(sh.seen, i);

        if (!strcmp(t->path, path)) {
            return t->b;
        }
    }
    return NULL;
}

/* b NULL: it is gone */
static void see(const char *path, GBytes *b)
{
    gsize all = 0;
    Text *t;

    if (b) {
        g_bytes_ref(b);             /* it may be the one that goes */
    }
    for (guint i = sh.seen->len; i-- > 0;) {
        t = g_ptr_array_index(sh.seen, i);
        all += g_bytes_get_size(t->b);
        if (!strcmp(t->path, path) || (b && all > SEEN_BYTES) ||
            (b && sh.seen->len - i >= SEEN_MAX)) {
            g_ptr_array_remove_index(sh.seen, i);
        }
    }
    if (b) {
        t = g_new0(Text, 1);
        t->path = g_strdup(path);
        t->b = b;
        g_ptr_array_add(sh.seen, t);
    }
}

static bool is_note(const char *path)
{
    return g_str_has_prefix(path, "Notes/");
}

static uint64_t sum(const void *p, gsize n)
{
    uint64_t h = 14695981039346656037ull;

    for (const uint8_t *b = p; n--;) {
        h = (h ^ *b++) * 1099511628211ull;
    }
    return h;
}

/* The app makes its list of a folder: what it knows of the notes there is
 * void, but for the ones it reads again now.  One that is gone may leave its
 * number to a new one. */
static void seen_list(const char *folder, GPtrArray *names)
{
    GHashTableIter it;
    gpointer path;

    if (strcmp(folder, "Notes") && !is_note(folder)) {
        return;
    }
    for (guint i = sh.seen->len; i-- > 0;) {
        Text *t = g_ptr_array_index(sh.seen, i);
        g_autofree char *up = g_path_get_dirname(t->path);

        if (!strcmp(up, folder)) {
            g_ptr_array_remove_index(sh.seen, i);
        }
    }
    g_hash_table_iter_init(&it, sh.listed);
    while (g_hash_table_iter_next(&it, &path, NULL)) {
        g_autofree char *up = g_path_get_dirname(path);
        const char *name = strrchr(path, '/') + 1;
        guint i;

        for (i = 0; i < names->len &&
             strcmp((char *)g_ptr_array_index(names, i) + 1, name); i++) {
        }
        if (!strcmp(up, folder) && i == names->len) {
            g_hash_table_iter_remove(&it);
        }
    }
}

/* ---- the OS's functions ------------------------------------------------ */

/* The path below /Data, if it is in a folder that is shared; else NULL. */
static char *path_of(uint32_t at)
{
    g_autofree char *top = NULL;
    char p[160];
    int n = 0, parts = 0;
    char *s;

    if (!at) {
        return NULL;
    }
    do {
        if (!in_ram(at + n, 1)) {
            return NULL;
        }
        p[n] = g8(at + n);
        if (n < 6 && p[n] != "/Data/"[n]) {
            return NULL;            /* nearly all */
        }
    } while (p[n++] && n < sizeof(p));
    if (p[n - 1]) {
        return NULL;
    }
    for (n--; n > 6 && p[n - 1] == '/';) {
        p[--n] = 0;
    }
    for (s = p + 5; *s; s++) {
        if ((uint8_t)*s < 0x20 || (*s == '/' && (s[1] == '/' || s[1] == '.' ||
                                                 ++parts > 3))) {
            return NULL;
        }
    }
    for (int i = 0; i < ARRAY_SIZE(folders); i++) {
        gsize len = strlen(folders[i]);

        if (!strncmp(p + 6, folders[i], len) &&
            (!p[6 + len] || p[6 + len] == '/')) {
            top = g_build_filename(sh.data, folders[i], NULL);
            return g_file_test(top, G_FILE_TEST_IS_DIR) ? g_strdup(p + 6) :
                   NULL;
        }
    }
    return NULL;
}

static Slot *slot_at(uint32_t at)
{
    for (int i = 0; i < SLOTS && at; i++) {
        if (sh.slot[i].at == at) {
            return &sh.slot[i];
        }
    }
    return NULL;
}

static Slot *slot_new(uint32_t at, char *path)
{
    Slot *s = slot_at(at);

    for (int i = 0; i < SLOTS && !s; i++) {
        s = sh.slot[i].at ? NULL : &sh.slot[i];
    }
    if (!s) {
        s = &sh.slot[sh.next++ % SLOTS];
    }
    slot_free(s);
    s->at = at;
    s->path = path;
    return s;
}

static bool done(uint32_t *r, uint32_t result)
{
    r[0] = result;
    return true;
}

static bool f_open(uint32_t *r)
{
    char *path = r[3] ? NULL : path_of(r[1]);
    Slot *s = slot_at(r[0]);
    GBytes *t = NULL;
    char is;

    if (s) {
        slot_free(s);               /* the OS uses this place again */
    }
    if (!path) {
        return false;
    }
    is = find(path, &t);
    if (!r[2] && is && in_lines(path) && !seen(path)) {
        /* an app that was open before this was shared: what it has is on the
         * nano's own disk */
        g_clear_pointer(&t, g_bytes_unref);
        g_free(path);
        return false;
    }
    s = slot_new(r[0], path);
    if (r[2]) {
        if (is == 'f') {
            s->text = g_byte_array_new();
            g_byte_array_append(s->text, g_bytes_get_data(t, NULL),
                                g_bytes_get_size(t));
        } else if (!is && in_lines(path)) {
            t = g_bytes_new(NULL, 0);
            see(path, t);           /* a new list, there is nothing in it */
        }
    } else if (is != 'd') {
        g_autofree char *up = g_path_get_dirname(path);

        /* an app that is open goes on with a list of reminders, even if that
         * has another name in iOS now, or is gone */
        if (find(up, NULL) == 'd' || seen(path)) {
            s->text = g_byte_array_new();
            s->write = 1;
            s->made = !is;
        }
    }
    g_clear_pointer(&t, g_bytes_unref);
    return done(r, r[0]);
}

static bool f_read(uint32_t *r, Slot *s)
{
    uint32_t n = 0;

    if (s->text && !s->write) {
        n = MIN(r[1], s->text->len - s->pos);
        if (!in_ram(r[2], n)) {
            return done(r, 1);
        }
        cpu_physical_memory_write(r[2] & 0x7fffffff, s->text->data + s->pos,
                                  n);
        s->pos += n;
    }
    if (in_ram(r[3], 4)) {
        p32(r[3], n);
    }
    return done(r, s->text && !s->write ? 0 : 1);
}

static bool f_write(uint32_t *r, Slot *s)
{
    uint32_t n = r[1];
    bool ok = s->text && s->write && n <= TEXT_MAX &&
              s->pos + n <= TEXT_MAX && in_ram(r[2], n);

    if (ok) {
        if (s->text->len < s->pos + n) {
            g_byte_array_set_size(s->text, s->pos + n);
        }
        if (n) {
            cpu_physical_memory_read(r[2] & 0x7fffffff, s->text->data + s->pos,
                                     n);
        }
        s->pos += n;
    }
    if (in_ram(r[3], 4)) {
        p32(r[3], ok ? n : 0);
    }
    return done(r, ok ? 0 : 1);
}

static bool f_cut(uint32_t *r, Slot *s)
{
    if (!s->text || !s->write || r[1] > s->text->len) {
        return done(r, 1);
    }
    g_byte_array_set_size(s->text, r[1]);
    s->pos = MIN(s->pos, r[1]);
    s->cut = 1;
    return done(r, 0);
}

static bool f_close(uint32_t *r, Slot *s)
{
    g_autofree char *path = g_steal_pointer(&s->path);
    GBytes *now, *was;

    if (s->text && !s->write) {
        if (is_note(path)) {
            uint64_t h = sum(s->text->data, s->text->len);

            g_hash_table_replace(sh.listed, g_strdup(path),
                                 g_memdup2(&h, sizeof(h)));
        }
        if (s->pos == s->text->len) {
            now = g_bytes_new(s->text->data, s->text->len);
            see(path, now);         /* all of it, not only how it begins */
            g_bytes_unref(now);
        }
    } else if (s->text && s->write && s->cut) {
        bool ok;

        now = g_bytes_new(s->text->data, s->text->len);
        was = seen(path);
        if (s->made && !s->text->len && is_note(path)) {
            /* a new one; or one that is gone in iOS was opened: the app puts
             * its text back at once, and there is none */
            ok = g_hash_table_contains(sh.listed, path) ||
                 edit_add('w', path, NULL, now);
        } else {
            ok = (was && g_bytes_equal(was, now)) ||
                 edit_add('w', path, was, now);
        }
        if (ok) {                   /* else the next one tells both */
            see(path, now);
        }
        g_bytes_unref(now);
    }
    slot_free(s);
    return done(r, 0);
}

static bool f_path(int k, uint32_t *r)
{
    g_autofree char *path = r[k == NANO7_SHARE_SIZE ||
                              k == NANO7_SHARE_ATTR ? 2 : 1] ? NULL :
                            path_of(r[0]);
    GBytes *t = NULL;
    char is;

    if (!path) {
        return false;
    }
    is = find(path, k == NANO7_SHARE_SIZE || k == NANO7_SHARE_REMOVE ? &t :
              NULL);
    switch (k) {
    case NANO7_SHARE_EXISTS:
        r[0] = is != 0;
        break;
    case NANO7_SHARE_ATTR:
        if (is && in_ram(r[1], 1)) {
            uint8_t v = is == 'd';

            cpu_physical_memory_write(r[1] & 0x7fffffff, &v, 1);
        }
        r[0] = is ? 0 : 2;
        break;
    case NANO7_SHARE_SIZE:
        if (is == 'f' && in_ram(r[1], 8)) {
            p32(r[1], g_bytes_get_size(t));
            p32(r[1] + 4, 0);
        }
        r[0] = is == 'f' ? 0 : 2;
        break;
    case NANO7_SHARE_REMOVE:
        /* only a note: nobody deletes all the contacts by deleting a file.
         * And only if this is what the app has shown. */
        r[0] = is ? 5 : 2;
        if (is == 'f' && is_note(path)) {
            uint64_t *h = g_hash_table_lookup(sh.listed, path);
            GBytes *was = seen(path);

            if (!was && h && *h == sum(g_bytes_get_data(t, NULL),
                                       g_bytes_get_size(t))) {
                was = t;
            }
            if (was && edit_add('d', path, was, NULL)) {
                see(path, NULL);
                g_hash_table_remove(sh.listed, path);
                r[0] = 0;
            }
        }
        break;
    case NANO7_SHARE_MKDIR: {
        g_autofree char *up = g_path_get_dirname(path);

        r[0] = is == 'd' ? 13 : !is && find(up, NULL) == 'd' &&
               edit_add('m', path, NULL, NULL) ? 0 : 3;
        break;
    }
    }
    g_clear_pointer(&t, g_bytes_unref);
    return true;
}

static bool f_list(uint32_t *r)
{
    char *path = r[3] ? NULL : path_of(r[1]);
    Slot *s = slot_at(r[0]);

    if (s) {
        slot_free(s);
    }
    if (!path) {
        return false;
    }
    s = slot_new(r[0], path);
    s->names = names(path);
    seen_list(path, s->names);
    return done(r, r[0]);
}

/* "blx r4; add sp, #40; pop {r4, pc}" and "movs r0, #1; pop {r4, pc}" */
#define OS_ONE      0x080010b8u
#define OS_PATH     0x084255d4u     /* (path object, text): makes it */

static bool os_ok(void)
{
    static int ok;

    if (!ok) {
        ok = nano7_osui_call_ok() && g32(OS_ONE) == 0xbd102001 &&
             g32(OS_PATH) == 0xf001b510 ? 1 : -1;
        if (ok < 0) {
            fprintf(stderr, "[nano7-share] another OS: left alone\n");
        }
    }
    return ok > 0;
}

/* The name goes into the OS's list, whose place it is, and from there its own
 * function makes a path of it.  That returns by way of OS_ONE: "true". */
static bool f_next(uint32_t *r, Slot *s)
{
    uint32_t was[15], sp = r[13] - 56, at = r[0];
    const uint32_t a[4] = { r[1], at };
    const char *name;
    uint8_t dir;

    if (!s->names || s->pos >= s->names->len || !in_ram(at, NAME_LEN)) {
        return done(r, 0);
    }
    name = g_ptr_array_index(s->names, s->pos++);
    dir = *name++ == 'd';
    cpu_physical_memory_write(at & 0x7fffffff, name, strlen(name) + 1);
    if (in_ram(r[2], 1)) {
        cpu_physical_memory_write(r[2] & 0x7fffffff, &dir, 1);
    }
    p32(sp + 48, r[4]);
    p32(sp + 52, r[14]);
    memcpy(was, r, sizeof(was));
    was[13] = sp + 48;
    nano7_os_call(r, was, OS_PATH, a, 0, OS_ONE);
    return true;
}

bool nano7_share_hook(int k, const char *dir, uint32_t *r)
{
    Slot *s;

    init(dir);
    switch (k) {
    case NANO7_SHARE_OPEN:
        return os_ok() && f_open(r);
    case NANO7_SHARE_LIST:
        return os_ok() && f_list(r);
    case NANO7_SHARE_EXISTS:
    case NANO7_SHARE_REMOVE:
    case NANO7_SHARE_MKDIR:
    case NANO7_SHARE_SIZE:
    case NANO7_SHARE_ATTR:
        return os_ok() && f_path(k, r);
    }
    s = slot_at(r[0]);
    if (!s) {
        return false;
    }
    switch (k) {
    case NANO7_SHARE_READY:
        return done(r, s->text != NULL);
    case NANO7_SHARE_READ:
        return f_read(r, s);
    case NANO7_SHARE_WRITE:
        return f_write(r, s);
    case NANO7_SHARE_CUT:
        return f_cut(r, s);
    case NANO7_SHARE_FLUSH:
        return done(r, 0);
    case NANO7_SHARE_CLOSE:
        return f_close(r, s);
    case NANO7_SHARE_NEXT:
        return f_next(r, s);
    case NANO7_SHARE_LISTED:
        slot_free(s);
        return done(r, r[0]);
    }
    return false;
}

/* ---- in a saved state -------------------------------------------------- */

#define SHARE_MAGIC 0x31524853u     /* "SHR1" */

static bool put(FILE *f, const void *p, uint32_t n)
{
    return fwrite(&n, 4, 1, f) == 1 && (!p || !n || fwrite(p, n, 1, f) == 1);
}

/* false: the end of what can be read; *p NULL: UINT32_MAX was written */
static bool get(FILE *f, char **p, uint32_t *n)
{
    *p = NULL;
    if (fread(n, 4, 1, f) != 1 || (*n != UINT32_MAX && *n > TEXT_MAX)) {
        return false;
    }
    if (*n == UINT32_MAX) {
        return true;
    }
    *p = g_malloc0(*n + 1);
    return !*n || fread(*p, *n, 1, f) == 1;
}

bool nano7_share_save(FILE *f)
{
    uint32_t head[4] = { SHARE_MAGIC, 0, 0, 0 };
    GHashTableIter it;
    gpointer path, h;
    bool ok;

    init(NULL);
    head[1] = sh.seen->len;
    head[3] = g_hash_table_size(sh.listed);
    for (int i = 0; i < SLOTS; i++) {
        head[2] += sh.slot[i].at != 0;
    }
    if (!head[1] && !head[2] && !head[3]) {
        return true;
    }
    ok = fwrite(head, sizeof(head), 1, f) == 1;
    for (guint i = 0; i < sh.seen->len && ok; i++) {
        Text *t = g_ptr_array_index(sh.seen, i);
        gsize n;
        const void *b = g_bytes_get_data(t->b, &n);

        ok = put(f, t->path, strlen(t->path)) && put(f, b, n);
    }
    for (int i = 0; i < SLOTS && ok; i++) {
        Slot *s = &sh.slot[i];
        uint32_t v[4] = { s->at, s->pos,
                          s->write | s->cut << 1 | s->made << 2,
                          s->names ? s->names->len : UINT32_MAX };

        if (!s->at) {
            continue;
        }
        ok = fwrite(v, sizeof(v), 1, f) == 1 &&
             put(f, s->path, strlen(s->path)) &&
             put(f, s->text ? s->text->data : NULL,
                 s->text ? s->text->len : UINT32_MAX);
        for (guint j = 0; s->names && j < s->names->len && ok; j++) {
            const char *name = g_ptr_array_index(s->names, j);

            ok = put(f, name, strlen(name));
        }
    }
    g_hash_table_iter_init(&it, sh.listed);
    while (ok && g_hash_table_iter_next(&it, &path, &h)) {
        ok = put(f, path, strlen(path)) && put(f, h, sizeof(uint64_t));
    }
    return ok;
}

void nano7_share_load(FILE *f)
{
    uint32_t head[4], n;
    long at = f ? ftell(f) : 0;

    init(NULL);
    g_ptr_array_set_size(sh.seen, 0);
    g_hash_table_remove_all(sh.listed);
    for (int i = 0; i < SLOTS; i++) {
        slot_free(&sh.slot[i]);
    }
    if (!f) {
        return;
    }
    if (fread(head, sizeof(head), 1, f) != 1 || head[0] != SHARE_MAGIC) {
        fseek(f, at, SEEK_SET);
        return;
    }
    for (uint32_t i = 0; i < head[1]; i++) {
        g_autofree char *path = NULL;
        char *b = NULL;

        if (!get(f, &path, &n) || !path || !get(f, &b, &n) || !b) {
            g_free(b);
            return;
        }
        Text *t = g_new0(Text, 1);

        t->path = g_steal_pointer(&path);
        t->b = g_bytes_new_take(b, n);
        g_ptr_array_add(sh.seen, t);
    }
    for (uint32_t i = 0; i < MIN(head[2], SLOTS); i++) {
        Slot *s = &sh.slot[i];
        char *b = NULL;
        uint32_t v[4];
        bool ok = fread(v, sizeof(v), 1, f) == 1 && get(f, &s->path, &n) &&
                  s->path && get(f, &b, &n);

        if (ok && b) {
            s->text = g_byte_array_new_take((guint8 *)g_steal_pointer(&b), n);
        }
        g_free(b);
        if (ok && v[3] != UINT32_MAX) {
            s->names = g_ptr_array_new_with_free_func(g_free);
        }
        for (uint32_t j = 0; ok && s->names && j < v[3]; j++) {
            ok = get(f, &b, &n) && b;
            if (b) {
                g_ptr_array_add(s->names, g_steal_pointer(&b));
            }
        }
        if (!ok) {
            slot_free(s);
            return;
        }
        s->at = v[0];
        s->pos = s->text ? MIN(v[1], s->text->len) : v[1];
        s->write = v[2] & 1;
        s->cut = v[2] >> 1 & 1;
        s->made = v[2] >> 2 & 1;
    }
    for (uint32_t i = 0; i < head[3]; i++) {
        g_autofree char *path = NULL;
        char *h = NULL;

        if (!get(f, &path, &n) || !path || !get(f, &h, &n) || !h || n != 8) {
            g_free(h);
            return;
        }
        g_hash_table_replace(sh.listed, g_steal_pointer(&path), h);
    }
}
