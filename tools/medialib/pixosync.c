/*
 * pixosync.c -- make the iPod nano's media library out of the one iOS has.
 *
 *   pixosync [-m /var/mobile/Media] [-o DIR] [-f] [-v] [-p PID]
 *
 * -p: stay as long as process PID does, and do it again when iOS's library
 * has changed and then been left alone for some seconds (after a sync).
 *
 * iOS's library (MediaLibrary.sqlitedb) is copied and only the copy is
 * opened; nothing below -m is ever written.  Out come, in DIR:
 *
 *   gen-<id>/        the nano's five databases, ArtworkDB, "Photo Database"
 *                    and "photos", the list of the photos
 *   art-<n>/         the covers and the small photos in the nano's sizes; only
 *                    ever added to
 *   big/             smaller copies of photos that take long to read
 *   manifest         what is where, for nano7_media.c in the emulator
 *   state            what iOS's library looked like then
 *
 *   marks            stars, "played" and the place to go on from, of those
 *                    items where the nano has or had them otherwise, and as
 *                    gen-<id> has them
 *
 * <id> is a hash of the result without the play counts and all else that a
 * song played changes in iOS's library: that is no reason for the nano to load
 * another one.  What it needs of it goes into "marks", which nano7_marks.c
 * reads.  Nor is a playlist that iOS has from the nano: "lists" says which the
 * nano has beside its library (nano7_lists.c), "lists.done" which of them iOS
 * has got (ios/lists.m).  "memos" and "memos.done" are the same for the voice
 * memos and the workouts.  The song files stay where they are; the manifest
 * names them.
 *
 * What is taken: songs, podcasts, audiobooks and iTunes U the nano can play
 * (AAC, Apple Lossless, MP3, up to 48 kHz, not protected), and videos with
 * H.264 that are neither protected nor rented (film.c), whose file is there,
 * their albums, artists, composers, genres, covers, lyrics,
 * chapters, ratings, play counts and places to go on from, the playlists, and
 * what iTunes has worked out for Genius.
 * The order of names is the one iOS has worked out, so Chinese names stand
 * where the iPod touch has them.  And the photos, with the albums that have a
 * name, the voice memos with their labels, and the workouts of Nike + iPod.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include <CommonCrypto/CommonDigest.h>
#include <dirent.h>
#include <errno.h>
#include <signal.h>
#include <spawn.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <sqlite3.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/file.h>
#include <sys/mount.h>
#include <sys/param.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <unistd.h>
#include "art.h"
#include "film.h"
#include "nano7_schema.h"
#include "photo.h"

#define ITUNES  "iTunes_Control/iTunes"
#define DB_PID      157777808517414330LL
#define MASTER_PID  8017845573367250220LL
#define N7(p)   "/iPod_Control/" p
#define STAMP   64                  /* "size.time size.time" of a database */
#define MORE    2                   /* the exit status: run it again */
#define SOME    40                  /* photos the songs may wait for */
#define STATE   "5"                 /* another one makes another library */

static const char *media = "/var/mobile/Media";
static const char *out = "/var/mobile/nanoontouch4/media";
static bool verbose, force;
static sqlite3 *db;

static void die(const char *fmt, ...) __attribute__((noreturn, format(printf, 1, 2)));
static void die(const char *fmt, ...)
{
    va_list a;

    va_start(a, fmt);
    fprintf(stderr, "pixosync: ");
    vfprintf(stderr, fmt, a);
    fprintf(stderr, "\n");
    va_end(a);
    exit(1);
}

static double now(void)
{
    struct timeval t;

    gettimeofday(&t, NULL);
    return t.tv_sec + t.tv_usec / 1e6;
}

static char *path(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static char *path(const char *fmt, ...)
{
    va_list a;
    char *s = NULL;

    va_start(a, fmt);
    if (vasprintf(&s, fmt, a) < 0) {
        die("no memory");
    }
    va_end(a);
    return s;
}

static void sql(const char *s)
{
    char *e = NULL;

    if (sqlite3_exec(db, s, NULL, NULL, &e) != SQLITE_OK) {
        die("%s in: %.200s", e, s);
    }
}

static sqlite3_stmt *prep(const char *s)
{
    sqlite3_stmt *q;

    if (sqlite3_prepare_v2(db, s, -1, &q, NULL) != SQLITE_OK) {
        die("%s in: %.200s", sqlite3_errmsg(db), s);
    }
    return q;
}

static bool row(sqlite3_stmt *q)
{
    int r = sqlite3_step(q);

    if (r != SQLITE_ROW && r != SQLITE_DONE) {
        die("%s", sqlite3_errmsg(db));
    }
    return r == SQLITE_ROW;
}

static void run(sqlite3_stmt *q)
{
    row(q);
    sqlite3_reset(q);
}

static int64_t num(const char *s)
{
    sqlite3_stmt *q = prep(s);
    int64_t r = row(q) ? sqlite3_column_int64(q, 0) : 0;

    sqlite3_finalize(q);
    return r;
}

static void remove_tree(const char *p)
{
    DIR *d = opendir(p);
    struct dirent *e;

    while (d && (e = readdir(d))) {
        char *f;

        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) {
            continue;
        }
        f = path("%s/%s", p, e->d_name);
        if (e->d_type == DT_DIR) {
            remove_tree(f);
        } else {
            unlink(f);
        }
        free(f);
    }
    if (d) {
        closedir(d);
    }
    rmdir(p);
}

/* ------------------------------------------------------------- the copy */
static void look(const char *p, char *s, size_t n)
{
    struct stat st;

    if (stat(p, &st)) {
        snprintf(s, n, "-");
    } else {
        snprintf(s, n, "%lld.%ld", (long long)st.st_size,
                 (long)st.st_mtimespec.tv_sec);
    }
}

static bool copy(const char *a, const char *b)
{
    static char buf[1 << 16];
    int i = open(a, O_RDONLY), o = open(b, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    ssize_t n = -1;

    while (i >= 0 && o >= 0 && (n = read(i, buf, sizeof(buf))) > 0) {
        if (write(o, buf, n) != n) {
            n = -1;
            break;
        }
    }
    if (i >= 0) {
        close(i);
    }
    if (o >= 0 && close(o)) {
        n = -1;
    }
    return n == 0;
}

/* iOS's databases, below -m */
static const char music_db[] = ITUNES "/MediaLibrary.sqlitedb";
static const char photo_file[] = "PhotoData/Photos.sqlite";
static const char memo_file[] = "Recordings/Recordings.db";
#define TRAINER "iTunes_Control/Device/Trainer/"        /* Nike + iPod */
static const char run_file[] = TRAINER "WorkoutData.sqlite";

static void stamp(const char *file, char s[STAMP])
{
    char a[STAMP / 2], b[STAMP / 2];
    char *p = path("%s/%s", media, file), *w = path("%s-wal", p);

    look(p, a, sizeof(a));
    look(w, b, sizeof(b));
    snprintf(s, STAMP, "%s %s", a, b);
    free(p);
    free(w);
}

/* A copy of a database and its log, taken while nobody wrote to them */
static bool take(const char *file, const char *to, char s[STAMP], int tries)
{
    char *p = path("%s/%s", media, file);
    char *w = path("%s-wal", p), *tp = path("%s", to);
    char *tw = path("%s-wal", tp), after[STAMP];

    for (int i = 0; i < tries && !access(p, R_OK); i++) {
        stamp(file, s);
        unlink(tw);
        if (copy(p, tp) && (access(w, F_OK) || copy(w, tw))) {
            stamp(file, after);
            if (!strcmp(s, after)) {
                sqlite3 *t;
                bool ok;

                if (sqlite3_open(tp, &t) == SQLITE_OK) {
                    sqlite3_stmt *q = NULL;

                    ok = sqlite3_prepare_v2(t, "pragma quick_check(1)", -1, &q,
                                            NULL) == SQLITE_OK &&
                         sqlite3_step(q) == SQLITE_ROW &&
                         !strcmp((char *)sqlite3_column_text(q, 0), "ok");
                    sqlite3_finalize(q);
                    sqlite3_close(t);
                    if (ok) {
                        return true;
                    }
                }
            }
        }
        sleep(1);
    }
    return false;
}

/* the copy and what SQLite put beside it */
static void untake(const char *to)
{
    static const char *const end[] = { "", "-wal", "-shm" };

    for (int i = 0; i < 3; i++) {
        char *p = path("%s%s", to, end[i]);

        unlink(p);
        free(p);
    }
}

/* --------------------------------------------------------- the databases */
static void make_db(const char *dir, const char *name, int page, int version,
                    const char *schema)
{
    char *p = path("%s/%s.itdb", dir, name), s[200];
    sqlite3 *d;

    unlink(p);
    snprintf(s, sizeof(s), "pragma page_size=%d; pragma encoding='UTF-8';"
             "pragma journal_mode=off; pragma user_version=%d; begin;", page,
             version);
    if (sqlite3_open(p, &d) != SQLITE_OK ||
        sqlite3_exec(d, s, NULL, NULL, NULL) != SQLITE_OK ||
        sqlite3_exec(d, schema, NULL, NULL, NULL) != SQLITE_OK ||
        sqlite3_exec(d, "commit", NULL, NULL, NULL) != SQLITE_OK) {
        die("%s: %s", name, sqlite3_errmsg(d));
    }
    sqlite3_close(d);
    free(p);
}

static void attach(const char *p, const char *as)
{
    char *s = sqlite3_mprintf("attach %Q as %s", p, as);

    sql(s);
    sqlite3_free(s);
}

/*
 * media_kind is a number that iTunes, iOS and the nano have in common: 1 a
 * song, 2 a film, 4 a podcast, 8 an audiobook, 32 a music video, 64 a part of
 * a TV show, 2097152 iTunes U.  A podcast or a lecture with pictures has the 2
 * as well.
 */
#define PODCASTS    "f.kind&2097156<>0"
#define VIDEOS      "f.kind&98<>0"

static void write_whole(const char *name, const char *text);

static void films_write(const Films *films)
{
    char *p = films->text ? path("N7FILMS1\n%send\n", films->text)
                          : path("%s/films", out);

    if (films->text) {
        write_whole("films", p);
    } else {
        unlink(p);
    }
    free(p);
}

#include "../../ios/nano_audio_check.h"

/* A 6G FAT image has to fit beside the originals on an iOS 5 device.
 * Partition before building any indices, keeping the PID order stable. */
static int sixPage;
#define PAGE_BYTES (256LL << 20)

/* What can be played: table f */
static int songs(void)
{
    static const struct { const char *ext; int code, video; } known[] = {
        { ".m4a", 0x4d344120, 0 }, { ".mp3", 0x4d503320, 0 },
        { ".m4b", 0x4d344220, 0 },
        { ".m4v", 0x4d345620, 1 }, { ".mp4", 0x4d503420, 1 },
        { ".mov", 0x4d4f5620, 1 },
    };
    const int nknown = sizeof(known) / sizeof(known[0]);
    sqlite3_stmt *q, *in;
    int n = 0, gone = 0, other = 0;
    Films films = { NULL, 0 };
    int page = 1, invalid = 0;
    int64_t used = 0;

    sql("create temp table f (pid integer primary key, host text, nano text,"
        " size integer, mtime integer, ext integer, kind integer)");
    in = prep("insert into f values (?,?,?,?,?,?,?)");
    q = prep("select i.item_pid, b.path, e.location,"
             " case when e.media_kind in (1,4,8,2097152,2097156)"
             "  then e.audio_format in (0,301,502,601)"
             "   and e.sample_rate<=48000 and e.is_audible_audio_book=0"
             "  when e.media_kind in (2,6,32,64,2097154,2097158)"
             "  then 2*(e.is_rental=0 and e.key_id=0) else 0 end, e.media_kind, e.key_id, e.is_user_disabled, e.total_time_ms"
             " from i.item i join i.item_extra e using (item_pid)"
             " left join i.base_location b using (base_location_id)"
             " where e.location<>'' order by i.item_pid");
    while (row(q)) {
        int64_t pid = sqlite3_column_int64(q, 0);
        const char *base = (const char *)sqlite3_column_text(q, 1);
        const char *loc = (const char *)sqlite3_column_text(q, 2);
        const char *dot = strrchr(loc, '.'), *dir = strrchr(base ? base : "", '/');
        char *host, *nano;
        struct stat st;
        int k;

        for (k = 0; k < nknown &&
             (!dot || strcasecmp(dot, known[k].ext)); k++) {
        }
        if (k == nknown || sqlite3_column_int(q, 3) != 1 + known[k].video) {
            other++;
            continue;
        }
        host = path("%s/%s/%s", media, base ? base : "", loc);
        if (stat(host, &st) || !S_ISREG(st.st_mode) || !st.st_size) {
            free(host);
            gone++;
            continue;
        }
        if (sixPage) {
            char real[PATH_MAX], root[PATH_MAX];
            if (known[k].video || !pid || pid == -1 || sqlite3_column_int64(q, 5) ||
                sqlite3_column_int(q, 6) || sqlite3_column_int64(q, 7) <= 0 ||
                strpbrk(host, "\r\n\t") || !realpath(media, root) || !realpath(host, real) ||
                strncmp(real, root, strlen(root)) ||
                strncmp(real + strlen(root), "/iTunes_Control/Music/", 22)) {
                free(host);
                other++;
                continue;
            }
            if (used && used + st.st_size > PAGE_BYTES) {
                page++;
                used = 0;
            }
            used += st.st_size;
            if (page != sixPage) {
                free(host);
                continue;
            }
            if (!nano_audio_check(host, false)) {
                invalid++;
                free(host);
                continue;
            }
        }
        if (st.st_size > 0xffffffffLL ||        /* too long for its disk */
            (known[k].video && !film_fits(&films, host))) {
            free(host);
            other++;
            continue;
        }
        if (!sixPage && dir && dir[1] == 'F' && strlen(dir) == 4 && !strchr(loc, '/')) {
            nano = path("%s/%s", dir + 1, loc);
        } else {
            nano = path("F99/%016llX%s", (unsigned long long)pid, dot);
        }
        sqlite3_bind_int64(in, 1, pid);
        sqlite3_bind_text(in, 2, host, -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(in, 3, nano, -1, SQLITE_TRANSIENT);
        sqlite3_bind_int64(in, 4, st.st_size);
        sqlite3_bind_int64(in, 5, st.st_mtime);
        sqlite3_bind_int(in, 6, known[k].code);
        sqlite3_bind_int(in, 7, sqlite3_column_int(q, 4));
        run(in);
        free(host);
        free(nano);
        n++;
    }
    sqlite3_finalize(q);
    sqlite3_finalize(in);
    if (sixPage) {
        char stats[120];
        snprintf(stats, sizeof(stats), "%d %d %d %d %d\n", page, n, invalid, gone, other);
        write_whole("pages", stats);
    }
    films_write(&films);
    printf("%d songs; %d without a file, %d of another kind; %d films made "
           "smaller\n", n, gone, other, films.n);
    free(films.text);
    return n;
}

/*
 * iOS and the nano keep the same facts under slightly other names.  iOS's
 * *_order columns are places in one long sorted list of all names; the nano's
 * are small numbers, and are made by counting along.
 */
static const char library[] =
    /* the artist an album is filed under: the album's, else the song's */
    "create temp table s as select i.item_pid pid,"
    "  case when aa.album_artist<>'' then aa.album_artist else ia.item_artist end an,"
    "  case when aa.album_artist<>'' then coalesce(nullif(aa.sort_album_artist,''),aa.album_artist)"
    "    else coalesce(nullif(ia.sort_item_artist,''),ia.item_artist) end asn,"
    "  case when aa.album_artist<>'' then i.album_artist_order else i.item_artist_order end ao,"
    "  case when aa.album_artist<>'' then i.album_artist_pid else i.item_artist_pid end ap"
    " from i.item i join f on f.pid=i.item_pid"
    " left join i.item_artist ia using (item_artist_pid)"
    " left join i.album_artist aa using (album_artist_pid);"
    "create index temp.s1 on s (pid);"
    "create temp table ar as select 0 pid, an, min(asn) asn, min(ao) ao, min(ap) ap from s"
    "  group by an order by 4, 2;"
    "update ar set pid=ap; create index temp.ar1 on ar (an);"
    "create temp table alb as select i.album_pid pid, a.album name,"
    "  coalesce(nullif(a.sort_album,''),a.album) sn, min(i.album_order) o,"
    "  min(s.ao) ao, min(s.an) an from i.item i join s on s.pid=i.item_pid"
    "  join i.album a using (album_pid) group by i.album_pid order by 4, 2, 5, 1;"
    "create index temp.alb1 on alb (pid);"
    "create temp table aba as select pid from alb order by ao, an, o, name, pid;"
    "create index temp.aba1 on aba (pid);"
    "create temp table ti as select i.item_pid pid from i.item i join f on f.pid=i.item_pid"
    "  order by i.title_order, i.item_pid;"
    "create index temp.ti1 on ti (pid);"
    "create temp table ta as select i.item_artist_pid pid, a.item_artist name,"
    "  coalesce(nullif(a.sort_item_artist,''),a.item_artist) sn from i.item i"
    "  join f on f.pid=i.item_pid join i.item_artist a using (item_artist_pid)"
    "  group by 1 order by min(i.item_artist_order), 2;"
    "create index temp.ta1 on ta (pid);"
    "create temp table co as select i.composer_pid pid, c.composer name,"
    "  coalesce(nullif(c.sort_composer,''),c.composer) sn from i.item i"
    "  join f on f.pid=i.item_pid join i.composer c using (composer_pid)"
    "  where c.composer<>'' group by 1 order by min(i.composer_order), 2;"
    "create index temp.co1 on co (pid);"
    "create temp table ge as select i.genre_id pid, g.genre name from i.item i"
    "  join f on f.pid=i.item_pid join i.genre g using (genre_id)"
    "  group by 1 order by min(i.genre_order), 2;"
    "create index temp.ge1 on ge (pid);"
    "create temp table se as select i.item_pid pid, a.name name, a.sn sn from (select"
    "  item_artist_pid, coalesce(nullif(series_name,''),item_artist) name,"
    "  coalesce(nullif(sort_series_name,''),nullif(series_name,''),"
    "    nullif(sort_item_artist,''),item_artist) sn from i.item_artist) a"
    "  join i.item i using (item_artist_pid) join f on f.pid=i.item_pid"
    "  where f.kind=64 order by i.series_name_order, 2;"
    "create index temp.se1 on se (pid);"
    "create temp table ph as select pid from f order by pid;"
    "create index temp.ph1 on ph (pid);"

    "insert into n.version_info values (1,1,117,0,0,1109,1);"
    "insert into n.location_kind_map select location_kind_id, kind from i.location_kind;"
    "insert into n.track_size_calc select 1,'audio',coalesce(sum(size),0) from f"
    "  where not " VIDEOS ";"
    "insert into n.track_size_calc select 2,'video',coalesce(sum(size),0) from f"
    "  where " VIDEOS " and kind<>32;"
    "insert into n.track_size_calc select 3,'music_video',coalesce(sum(size),0)"
    "  from f where kind=32;"

    "insert into n.item (pid,media_kind,is_song,is_audio_book,is_podcast,is_itunes_u,"
    "  is_movie,is_music_video,is_tv_show,"
    "  date_modified,year,content_rating,"
    "  content_rating_level,is_compilation,is_user_disabled,remember_bookmark,"
    "  exclude_from_shuffle,artwork_status,artwork_cache_id,start_time_ms,stop_time_ms,"
    "  total_time_ms,track_number,track_count,disc_number,disc_count,bpm,relative_volume,"
    "  eq_preset,genius_id,genre_id,category_id,album_pid,artist_pid,composer_pid,title,"
    "  artist,album,album_artist,composer,sort_title,sort_artist,sort_album,"
    "  sort_album_artist,sort_composer,title_order,artist_order,album_order,genre_order,"
    "  composer_order,album_artist_order,album_by_artist_order,series_name_order,comment,"
    "  grouping,description,copyright,track_artist_pid,physical_order,has_lyrics,"
    "  date_released)"
    " select i.item_pid,f.kind,f.kind=1,f.kind=8,f.kind&4<>0,f.kind&2097152<>0,"
    "  f.kind=2,f.kind=32,f.kind=64,"
    "  e.date_modified,e.year,e.content_rating,"
    "  e.content_rating_level,e.is_compilation,e.is_user_disabled,"
    "  f.kind not in (1,32) or e.remember_bookmark,"
    "  f.kind not in (1,32) or e.exclude_from_shuffle,0,0,e.start_time_ms,e.stop_time_ms,"
    "  e.total_time_ms,i.track_number,e.track_count,i.disc_number,e.disc_count,e.bpm,"
    "  coalesce(e.relative_volume,0),"
    "  e.eq_preset,coalesce(gm.genius_id,0),ge.rowid,0,i.album_pid,ar.pid,coalesce(co.pid,1),e.title,"
    "  coalesce(se.name,ta.name),alb.name,aa.album_artist,co.name,"
    "  coalesce(nullif(e.sort_title,''),e.title),coalesce(se.sn,ta.sn),alb.sn,"
    "  coalesce(nullif(aa.sort_album_artist,''),aa.album_artist),co.sn,"
    "  ti.rowid*100,ar.rowid*100,alb.rowid*100,ge.rowid*100,"
    "  coalesce(co.rowid*100,4294967295),ar.rowid*100,aba.rowid*100,"
    "  coalesce((select min(s2.rowid)*100 from se s2 where s2.name=se.name),100),e.comment,"
    "  e.grouping,e.description,e.copyright,ta.rowid,ph.rowid,"
    "  exists(select 1 from i.lyrics l where l.item_pid=i.item_pid and l.lyrics<>''),"
    "  e.date_released"
    " from f join i.item i on i.item_pid=f.pid join i.item_extra e on e.item_pid=f.pid"
    "  join s on s.pid=f.pid join ar on ar.an=s.an join ta on ta.pid=i.item_artist_pid"
    "  join alb on alb.pid=i.album_pid join aba on aba.pid=i.album_pid"
    "  join ti on ti.pid=f.pid join ph on ph.pid=f.pid join ge on ge.pid=i.genre_id"
    "  left join co on co.pid=i.composer_pid left join se on se.pid=f.pid"
    "  left join i.album_artist aa on aa.album_artist_pid=i.album_artist_pid"
    "  left join i.genius_metadata gm on gm.genius_id=e.genius_id"
    " order by ph.rowid;"

    "insert into n.avformat_info (item_pid,sub_id,audio_format,bit_rate,channels,"
    "  sample_rate,duration,gapless_heuristic_info,gapless_encoding_delay,"
    "  gapless_encoding_drain,gapless_last_frame_resynch,analysis_inhibit_flags,"
    "  audio_fingerprint,volume_normalization_energy)"
    " select f.pid,0,audio_format,bit_rate,2,sample_rate,duration,gapless_heuristic_info,"
    "  gapless_encoding_delay,gapless_encoding_drain,gapless_last_frame_resynch,"
    "  analysis_inhibit_flags,audio_fingerprint,volume_normalization_energy"
    " from f join i.item_extra e on e.item_pid=f.pid order by f.pid;"

    "insert into n.video_info (item_pid,has_alternate_audio,has_subtitles,"
    "  characteristics_valid,has_closed_captions,is_self_contained,is_compressed,"
    "  is_anamorphic,is_hd,season_number,audio_language,audio_track_index,audio_track_id,"
    "  subtitle_language,subtitle_track_index,subtitle_track_id,series_name,"
    "  sort_series_name,episode_id,episode_sort_id,network_name,extended_content_rating,"
    "  movie_info)"
    " select f.pid,e.has_alternate_audio,e.has_subtitles,0,0,1,0,0,0,"
    "  e.season_number,e.audio_language,e.audio_track_index,e.audio_track_id,"
    "  e.subtitle_language,e.subtitle_track_index,e.subtitle_track_id,se.name,se.sn,"
    "  e.episode_id,i.episode_sort_id,e.network_name,e.extended_content_rating,"
    "  e.movie_info from f join i.item i on i.item_pid=f.pid"
    "  join i.item_extra e on e.item_pid=f.pid left join se on se.pid=f.pid"
    "  where " VIDEOS " order by f.pid;"

    /* the menus of the music count songs only */
    "insert into n.artist select ar.pid,2,0,0,ar.an,ar.rowid*100,ar.asn,ar.an='',"
    "  max(it.is_song),max(it.is_music_video),"
    "  max((it.is_song or it.is_music_video) and not it.is_compilation),"
    "  count(distinct case when it.is_song then it.album_pid end)"
    " from ar join n.item it on it.artist_pid=ar.pid group by ar.rowid;"
    "insert into n.track_artist select ta.rowid,ta.name,ta.rowid*100,ta.sn,"
    "  max(it.is_song),max(it.is_music_video),"
    "  max((it.is_song or it.is_music_video) and not it.is_compilation),ta.name='',"
    "  count(distinct case when it.is_song then it.album_pid end)"
    " from ta join n.item it on it.track_artist_pid=ta.rowid group by ta.rowid;"
    "insert into n.composer values (1,'Unknown Composer',4294967295,'Unknown Composer',1,1);"
    "insert or ignore into n.composer select co.pid,co.name,co.rowid*100,co.sn,0,"
    "  max(it.is_song) from co join n.item it on it.composer_pid=co.pid group by co.rowid;"
    "insert into n.genre_map select ge.rowid,ge.name,ge.rowid*100,ge.name='',max(it.is_song),"
    "  count(distinct case when it.is_song then it.artist_pid end),"
    "  count(distinct case when it.is_song then it.album_pid end),"
    "  count(distinct case when it.is_song and it.is_compilation then it.album_pid end),"
    "  count(distinct case when it.is_song then it.artist_pid end)"
    " from ge join n.item it on it.genre_id=ge.rowid group by ge.rowid;"
    "insert into n.album (pid,kind,artwork_status,artwork_item_pid,artist_pid,user_rating,"
    "  name,name_order,all_compilations,feed_url,season_number,is_unknown,has_songs,"
    "  sort_order,artist_order,has_any_compilations,sort_name,artist_count_calc,item_count,"
    "  min_volume_normalization_energy,has_music_videos,has_movies)"
    " select alb.pid,2,0,0,min(it.artist_pid),a.user_rating,alb.name,alb.rowid*100,"
    "  min(it.is_compilation),max(nullif(a.feed_url,'')),coalesce(max(v.season_number),0),"
    "  alb.name='',max(it.is_song),"
    "  alb.rowid*100,min(it.artist_order),"
    "  max(it.is_compilation),alb.sn,count(distinct it.artist_pid),count(*),"
    "  min(av.volume_normalization_energy),max(it.is_music_video),max(it.is_movie)"
    " from alb join n.item it on it.album_pid=alb.pid join i.album a on a.album_pid=alb.pid"
    "  join n.avformat_info av on av.item_pid=it.pid"
    "  left join n.video_info v on v.item_pid=it.pid group by alb.rowid;"

    "insert into n.podcast_info select f.pid,coalesce(nullif(e.date_released,0),"
    "  e.date_created),e.external_guid,e.feed_url,null"
    " from f join i.item_extra e on e.item_pid=f.pid where " PODCASTS " order by 1;"
    /* the date under an episode of a show */
    "insert into n.store_info (item_pid,date_released)"
    " select f.pid,e.date_released from f join i.item_extra e on e.item_pid=f.pid"
    "  where f.kind=64 and e.date_released<>0 order by 1;"

    "insert into l.base_location values (1,'iPod_Control/Music');"
    "insert into l.location (item_pid,sub_id,base_location_id,location_type,location,"
    "  extension,kind_id,date_created,file_size)"
    " select f.pid,0,1,1179208773,f.nano,f.ext,i.location_kind_id,e.date_created,f.size"
    " from f join i.item i on i.item_pid=f.pid join i.item_extra e on e.item_pid=f.pid"
    " order by f.pid;"

    "insert into d.item_stats (item_pid,has_been_played,date_played,play_count_user,"
    "  play_count_recent,date_skipped,skip_count_user,skip_count_recent,bookmark_time_ms,"
    "  bookmark_time_ms_common,user_rating,user_rating_common,play_count_user_original,"
    "  skip_count_user_original,genius_id)"
    " select f.pid,coalesce(has_been_played,0),coalesce(date_played,0),"
    "  coalesce(play_count_user,0),0,coalesce(date_skipped,0),coalesce(skip_count_user,0),"
    "  0,coalesce(bookmark_time_ms,0),coalesce(bookmark_time_ms,0),"
    "  coalesce(user_rating,0),coalesce(user_rating,0),coalesce(play_count_user,0),"
    "  coalesce(skip_count_user,0),g.genius_id"
    " from f left join i.item_stats t on t.item_pid=f.pid"
    "  join n.item g on g.pid=f.pid order by f.pid;"
    "insert into x.lyrics select l.item_pid,l.checksum,l.lyrics from i.lyrics l"
    "  join f on f.pid=l.item_pid where l.lyrics<>'' order by 1;"
    "insert into x.chapter select c.item_pid,c.chapter_data from i.chapter c"
    "  join f on f.pid=c.item_pid where substr(c.chapter_data,17,4)=x'7365616e'"
    " order by 1;";

static int64_t le64(const uint8_t *p)
{
    uint64_t v = 0;

    for (int i = 7; i >= 0; i--) {
        v = v << 8 | p[i];
    }
    return v;
}

/* Genius: which songs go together, by numbers of its own (item.genius_id).
 * The nano wants to know the version of each piece; iOS only has the one of
 * all of it. */
static void genius(void)
{
    sql("insert into g.genius_config (id,version,default_num_results,"
        "  min_num_results,data) select id,version,default_num_results,"
        "  min_num_results,data from i.genius_config;"
        "insert into g.genius_metadata (genius_id,version,data)"
        "  select genius_id,(select max(version) from i.genius_config),data"
        "  from i.genius_metadata order by 1;"
        "insert into g.genius_similarities (genius_id,version,data)"
        "  select genius_id,(select max(version) from i.genius_config),data"
        "  from i.genius_similarities order by 1;");
    if (verbose && num("select count(*) from i.genius_config")) {
        printf("Genius knows %lld songs, %lld of these\n",
               (long long)num("select count(*) from g.genius_similarities"),
               (long long)num("select count(*) from n.item where genius_id"));
    }
}

/* What a playlist is, to tell whether two are the same. */
typedef struct List {
    int64_t pid;
    char hash[41];                  /* its name and songs, see nano7_lists.c */
    char rest[60];                  /* where it is, and what kind; of the
                                     * nano's own: first the time, see there */
    char *text;                     /* the lines "name .." and "songs .." */
} List;

typedef struct Lists {
    List *l;
    int n, max;
} Lists;

static List *list_of(Lists *a, int64_t pid, bool make)
{
    for (int i = 0; i < a->n; i++) {
        if (a->l[i].pid == pid) {
            return &a->l[i];
        }
    }
    if (!make) {
        return NULL;
    }
    if (a->n == a->max) {
        a->max = 2 * a->max + 64;
        a->l = realloc(a->l, a->max * sizeof(List));
        if (!a->l) {
            die("no memory");
        }
    }
    memset(&a->l[a->n], 0, sizeof(List));
    a->l[a->n].pid = pid;
    return &a->l[a->n++];
}

static void hex(const uint8_t *h, int n, char *to)
{
    for (int i = 0; i < n; i++) {
        sprintf(to + 2 * i, "%02x", h[i]);
    }
}

static void list_rest(List *l, int64_t parent, int folder, int64_t seed,
                      const char *text)
{
    uint8_t h[CC_SHA1_DIGEST_LENGTH];
    char t[9] = "-";

    if (text && *text) {
        CC_SHA1(text, (CC_LONG)strlen(text), h);
        hex(h, 4, t);
    }
    snprintf(l->rest, sizeof(l->rest), "%016llx %d %016llx %s",
             (unsigned long long)parent, folder, (unsigned long long)seed, t);
}

/* the beginning of the next line of a file */
static bool next_line(FILE *f, char *s, size_t n)
{
    int c;

    if (!fgets(s, (int)n, f)) {
        return false;
    }
    if (!strchr(s, '\n')) {
        while ((c = fgetc(f)) != EOF && c != '\n') {
        }
    }
    s[strcspn(s, "\n")] = 0;
    return true;
}

/* DIR/name: "N7LISTS1 <what>", then lines "list <pid> <hash> <rest>"; in that
 * of a library each has its name and its songs behind it, for nano7_lists.c */
static bool lists_read(const char *name, const char *what, Lists *a)
{
    char line[160], hash[41], *p = path("%s/%s", out, name);
    FILE *f = fopen(p, "r");
    unsigned long long pid;
    bool ok;

    free(p);
    ok = f && next_line(f, line, sizeof(line)) &&
         !strncmp(line, "N7LISTS1 ", 9) && !strcmp(line + 9, what);
    while (ok && next_line(f, line, sizeof(line))) {
        int at = 0;

        if (sscanf(line, "list %16llx %40s %n", &pid, hash, &at) == 2 && at) {
            List *l = list_of(a, (int64_t)pid, true);

            strcpy(l->hash, hash);
            snprintf(l->rest, sizeof(l->rest), "%s", line + at);
        }
    }
    if (f) {
        fclose(f);
    }
    return ok;
}

static void lists_write(const char *name, const char *what, const Lists *a,
                        bool text)
{
    size_t n = 100;
    char *t, *p;

    for (int i = 0; i < a->n; i++) {
        n += 140 + (text && a->l[i].text ? strlen(a->l[i].text) : 0);
    }
    p = t = malloc(n);
    if (!t) {
        die("no memory");
    }
    p += sprintf(p, "N7LISTS1 %s\n", what);
    for (int i = 0; i < a->n; i++) {
        p += sprintf(p, "list %016llx %s %s\n%s",
                     (unsigned long long)a->l[i].pid, a->l[i].hash,
                     a->l[i].rest, text && a->l[i].text ? a->l[i].text : "");
    }
    write_whole(name, t);
    free(t);
}

/* the beginning of its text; room for the songs */
static char *list_text(List *l, const char *name, int songs)
{
    char *p;

    free(l->text);
    p = l->text = malloc(strlen(name) + 17 * (size_t)songs + 20);
    if (!p) {
        die("no memory");
    }
    p += sprintf(p, "name ");
    for (; *name; name++) {
        *p++ = (unsigned char)*name < ' ' ? ' ' : *name;
    }
    return p + sprintf(p, "\nsongs\n") - 1;
}

/* Does the nano show iOS's playlists as they are?  It has those of its library,
 * gen-<id>, and lays its own over them.  What iOS has not taken of these yet
 * is no difference. */
static bool lists_alike(Lists *ios, const char *id)
{
    Lists was = { 0 }, own = { 0 }, done = { 0 };
    Lists *const all[] = { ios, &was, &own };
    char *p = path("gen-%s/lists", id);
    bool ok = lists_read(p, "gen", &was);

    free(p);
    lists_read("lists", id, &own);
    lists_read("lists.done", "done", &done);
    for (int k = 0; k < 3; k++) {
        for (int i = 0; i < all[k]->n && ok; i++) {
            int64_t pid = all[k]->l[i].pid;
            const List *n = list_of(ios, pid, false);
            const List *w = list_of(&was, pid, false);
            const List *o = list_of(&own, pid, false);
            const List *d = list_of(&done, pid, false);
            const char *here = n ? n->hash : "-", *then = w ? w->hash : "-";
            const char *there = o && strcmp(o->hash, "gone") ? o->hash : then;
            bool taken = !o || (d && atoll(o->rest) <= atoll(d->rest));

            ok = !(n && w && strcmp(n->rest, w->rest)) &&
                 (!strcmp(here, there) ||
                  (!taken && (!strcmp(here, then) ||
                              (d && !strcmp(here, d->hash)))));
        }
    }
    free(was.l);
    free(own.l);
    free(done.l);
    return ok;
}

/* The playlists.  iOS keeps the songs of each in one piece, 8 bytes a song. */
static int playlists(Lists *all)
{
    sqlite3_stmt *q, *c, *p, *u, *e;
    int64_t master = num("select primary_container_pid from i.db_info");
    char *s;
    int n = 0, order = 1;

    s = sqlite3_mprintf(
        "insert into n.db_info (pid,primary_container_pid) values (%lld,%lld);"
        "insert into n.container (pid,distinguished_kind,date_created,date_modified,name,"
        "  name_order,parent_pid,media_kinds,workout_template_id,is_hidden,smart_is_folder)"
        "  values (%lld,0,0,0,coalesce((select nullif(name,'') from i.container"
        "  where container_pid=%lld),'iPod'),100,0,1,0,1,0);"
        "insert into n.item_to_container (item_pid,container_pid,physical_order)"
        "  select ti.pid,%lld,ti.rowid from ti order by ti.rowid;"
        "insert into d.container_ui values (%lld,1,0,1,0,0,0);",
        DB_PID, MASTER_PID, MASTER_PID, master, MASTER_PID, MASTER_PID);
    sql(s);
    sqlite3_free(s);

    /* one that iOS keeps up to date is kept so by the nano as well */
    c = prep("insert into n.container (pid,distinguished_kind,date_created,"
             " date_modified,name,name_order,parent_pid,media_kinds,"
             " workout_template_id,is_hidden,smart_is_folder,description,"
             " smart_is_genius,smart_is_dynamic,smart_is_filtered,"
             " smart_enabled_only,smart_is_limited,smart_limit_kind,"
             " smart_limit_order,smart_limit_value,smart_reverse_limit_order,"
             " smart_evaluation_order,smart_criteria)"
             " select container_pid,0,date_created,date_modified,name,100*?2,"
             " ?3,1,0,0,smart_is_folder,description,?4,s,"
             " case when s then smart_is_filtered end,"
             " case when s then smart_enabled_only end,"
             " case when s then smart_is_limited end,"
             " case when s then smart_limit_kind end,"
             " case when s then smart_limit_order end,"
             " case when s then smart_limit_value end,"
             " case when s then smart_reverse_limit_order end,"
             " case when s then ?2 end,case when s then smart_criteria end"
             " from (select *,smart_is_dynamic and smart_criteria is not null s"
             "  from i.container where container_pid=?1)");
    p = prep("insert into n.item_to_container (item_pid,container_pid,physical_order)"
             " select pid,?2,?3 from f where pid=?1");
    u = prep("insert into d.container_ui values (?,1,0,1,?,?,0)");
    e = prep("insert into n.container_seed (container_pid,item_pid,seed_order)"
             " values (?,?,0)");
    q = prep("select c.container_pid,date_created,date_modified,name,parent_pid,"
             " smart_is_folder,description,repeat_mode,shuffle_items,smart_is_genius,"
             " (select item_pid_data from i.container_items t"
             "   where t.container_pid=c.container_pid),"
             " coalesce((select item_pid from i.container_seed s join f"
             "   on f.pid=s.item_pid where s.container_pid=c.container_pid"
             "   order by seed_order limit 1),0),"
             " smart_is_dynamic,smart_criteria from i.container c where is_hidden=0 and distinguished_kind=0"
             "  and container_pid<>(select primary_container_pid from i.db_info)"
             " order by name_order,name,container_pid");
    while (row(q)) {
        int64_t pid = sqlite3_column_int64(q, 0);
        const uint8_t *b = sqlite3_column_blob(q, 10);
        const char *name = (const char *)sqlite3_column_text(q, 3);
        int len = sqlite3_column_bytes(q, 10), at = 0;
        int64_t parent = sqlite3_column_int64(q, 4);
        int64_t seed = sqlite3_column_int(q, 9) ? sqlite3_column_int64(q, 11) : 0;
        bool smart = sqlite3_column_int(q, 12) && sqlite3_column_bytes(q, 13);
        uint8_t h[CC_SHA1_DIGEST_LENGTH];
        CC_SHA1_CTX sum;
        List *l;
        char *t;

        if (pid == MASTER_PID || (sqlite3_column_int(q, 9) && !len)) {
            continue;
        }
        parent = parent == master ? 0 : parent;
        CC_SHA1_Init(&sum);
        CC_SHA1_Update(&sum, name ? name : "",
                       name ? (CC_LONG)strlen(name) + 1 : 1);
        if (smart) {
            CC_SHA1_Update(&sum, sqlite3_column_blob(q, 13),
                           (CC_LONG)sqlite3_column_bytes(q, 13));
        }
        sqlite3_bind_int64(c, 1, pid);
        sqlite3_bind_int(c, 2, ++order);
        sqlite3_bind_int64(c, 3, parent);
        sqlite3_bind_int(c, 4, seed != 0);
        run(c);
        if (seed) {
            sqlite3_bind_int64(e, 1, pid);
            sqlite3_bind_int64(e, 2, seed);
            run(e);
        }
        sqlite3_bind_int64(u, 1, pid);
        sqlite3_bind_int(u, 2, sqlite3_column_int(q, 7));
        sqlite3_bind_int(u, 3, sqlite3_column_int(q, 8));
        run(u);
        l = list_of(all, pid, true);
        t = list_text(l, name ? name : "", len / 8);
        for (int i = 0; i + 8 <= len; i += 8) {
            sqlite3_bind_int64(p, 1, le64(b + i));
            sqlite3_bind_int64(p, 2, pid);
            sqlite3_bind_int(p, 3, ++at);
            run(p);
            if (sqlite3_changes(db) && !smart) {    /* the nano has it */
                CC_SHA1_Update(&sum, b + i, 8);
                t += sprintf(t, " %016llx\n",
                             (unsigned long long)le64(b + i)) - 1;
            }
        }
        CC_SHA1_Final(h, &sum);
        hex(h, sizeof(h), l->hash);
        list_rest(l, parent, sqlite3_column_int(q, 5), seed,
                  (const char *)sqlite3_column_text(q, 6));
        n++;
    }
    sqlite3_finalize(q);
    sqlite3_finalize(c);
    sqlite3_finalize(p);
    sqlite3_finalize(u);
    sqlite3_finalize(e);
    if (verbose) {
        printf("%d playlists, %lld songs in them\n", n,
               (long long)num("select count(*) from n.item_to_container") -
               num("select count(*) from f"));
    }
    return n;
}

/* ------------------------------------------------------------ the covers */
static char *art_dir;
static int art_n, art_used, art_new, art_none;
static FILE *art_index;
static int art_fd[ART_SIZES];

/* table a: which picture has which frame */
static void art_open(void)
{
    char *p, line[256];
    int k = 0;
    DIR *d = opendir(out);
    struct dirent *e;

    while (d && (e = readdir(d))) {
        if (!strncmp(e->d_name, "art-", 4) && atoi(e->d_name + 4) > k) {
            k = atoi(e->d_name + 4);
        }
    }
    if (d) {
        closedir(d);
    }
    sql("create temp table if not exists a (key text primary key, slot integer, used integer);"
        "delete from a");
    art_dir = path("%s/art-%d", out, k ? k : 1);
    mkdir(art_dir, 0755);
    p = path("%s/index", art_dir);
    art_index = fopen(p, "a+");
    free(p);
    if (!art_index) {
        die("%s: %s", art_dir, strerror(errno));
    }
    rewind(art_index);
    art_n = 0;
    while (fgets(line, sizeof(line), art_index)) {
        char *nl = strchr(line, '\n'), *s;

        if (!nl) {                      /* cut short: its frame is not used */
            ftruncate(fileno(art_index), ftello(art_index) - strlen(line));
            break;
        }
        *nl = 0;
        s = sqlite3_mprintf("insert or ignore into a values (%Q,%d,0)", line,
                            art_n++);
        sql(s);
        sqlite3_free(s);
    }
    fseeko(art_index, 0, SEEK_END);
    for (int i = 0; i < ART_SIZES; i++) {
        p = path("%s/F%d_1.ithmb", art_dir, art_size[i].id);
        art_fd[i] = open(p, O_RDWR | O_CREAT, 0644);
        if (art_fd[i] < 0) {
            die("%s: %s", p, strerror(errno));
        }
        free(p);
    }
}

static int art_slot(const char *key)
{
    static sqlite3_stmt *q, *u;
    int r;

    if (!q) {
        q = prep("select slot from a where key=?");
        u = prep("update a set used=1 where key=?");
    }
    sqlite3_bind_text(q, 1, key, -1, SQLITE_TRANSIENT);
    r = row(q) ? sqlite3_column_int(q, 0) : -1;
    sqlite3_reset(q);
    if (r >= 0) {
        sqlite3_bind_text(u, 1, key, -1, SQLITE_TRANSIENT);
        run(u);
    }
    return r;
}

static int art_add(const char *key, const void *img, size_t len)
{
    static uint8_t px[ART_BYTES];
    const uint8_t *p = px;
    char *s;

    if (art_render(img, len, px)) {
        return -1;
    }
    for (int i = 0; i < ART_SIZES; i++) {
        if (pwrite(art_fd[i], p, art_size[i].bytes,
                   (off_t)art_n * art_size[i].bytes) != art_size[i].bytes) {
            die("covers: %s", strerror(errno));
        }
        p += art_size[i].bytes;
    }
    fprintf(art_index, "%s\n", key);
    if (fflush(art_index)) {
        die("covers: %s", strerror(errno));
    }
    s = sqlite3_mprintf("insert into a values (%Q,%d,1)", key, art_n);
    sql(s);
    sqlite3_free(s);
    art_new++;
    return art_n++;
}

static void *slurp(const char *p, size_t *len)
{
    FILE *f = fopen(p, "rb");
    struct stat st;
    void *b = NULL;

    if (f && !fstat(fileno(f), &st) && st.st_size && (b = malloc(st.st_size))) {
        *len = st.st_size;
        if (fread(b, *len, 1, f) != 1) {
            free(b);
            b = NULL;
        }
    }
    if (f) {
        fclose(f);
    }
    return b;
}

/*
 * iOS's covers are JPEG files, ??/<hash>_<size id>.jpg.  The hash is not in
 * the library, but the lengths of the three sizes are: table w, files by
 * lengths; one that is not unique is not used.
 */
static void art_files(void)
{
    char *top = path("%s/" ITUNES "/Artwork", media);
    DIR *d = opendir(top), *e;
    struct dirent *x, *y;
    sqlite3_stmt *in;

    sql("create temp table wf (hash text, size integer, len integer, file text)");
    in = prep("insert into wf values (?,?,?,?)");
    while (d && (x = readdir(d))) {
        char *sub = path("%s/%s", top, x->d_name);

        e = x->d_name[0] == '.' ? NULL : opendir(sub);
        while (e && (y = readdir(e))) {
            char *us = strchr(y->d_name, '_'), *f, *key;
            struct stat st;

            if (!us || !strstr(us, ".jpg")) {
                continue;
            }
            f = path("%s/%s", sub, y->d_name);
            key = path("%s/%.*s", x->d_name, (int)(us - y->d_name), y->d_name);
            if (!stat(f, &st)) {
                sqlite3_bind_text(in, 1, key, -1, SQLITE_TRANSIENT);
                sqlite3_bind_int64(in, 2, atoll(us + 1));
                sqlite3_bind_int64(in, 3, st.st_size);
                sqlite3_bind_text(in, 4, f, -1, SQLITE_TRANSIENT);
                run(in);
            }
            free(f);
            free(key);
        }
        if (e) {
            closedir(e);
        }
        free(sub);
    }
    if (d) {
        closedir(d);
    }
    free(top);
    sqlite3_finalize(in);
    /* all sizes of a cover agree in their lengths */
    sql("create temp table wa as select cache_id c, group_concat(k,' ') lens, max(l) from"
        "  (select cache_id, format_id||':'||length k, length l from i.artwork_info"
        "   where length>0 order by cache_id, format_id) group by cache_id;"
        "create temp table wh as select hash, group_concat(k,' ') lens, max(l), f from"
        "  (select hash, size||':'||len k, len l, file f from wf order by hash, size)"
        "  group by hash;"
        "create temp table w as select cast(wa.c as integer) c, wh.hash hash,"
        "  (select file from wf where wf.hash=wh.hash order by len desc limit 1) file"
        "  from wa join wh using (lens) group by wa.c having count(*)=1;"
        "create index temp.w1 on w (c)");
}

static void covers(const char *gen)
{
    int n = num("select count(*) from f"), k = 0, from_file = 0;
    int64_t *song = calloc(n + 1, 8);
    int *slot = calloc(n + 1, sizeof(int));
    sqlite3_stmt *q, *u;
    char *p;
    FILE *f;

    u = prep("update n.item set artwork_status=1, artwork_cache_id=?2 where pid=?1");
    q = prep("select f.pid, f.host, f.size, f.mtime, w.hash, w.file from f"
             " join i.item_extra e on e.item_pid=f.pid"
             " left join w on w.c=e.artwork_cache_id and e.artwork_cache_id<>0"
             " order by f.pid");
    from_file = art_none = 0;
    while (row(q)) {
        const char *hash = (const char *)sqlite3_column_text(q, 4);
        size_t len = 0;
        void *b = NULL;
        char *key;
        int s = -1;

        if (hash) {
            s = art_slot(hash);
            if (s < 0 && (b = slurp((char *)sqlite3_column_text(q, 5), &len))) {
                s = art_add(hash, b, len);
            }
            free(b);
        }
        if (s < 0) {                    /* the one inside the song */
            b = art_from_m4a((char *)sqlite3_column_text(q, 1), &len);
            if (b) {
                uint8_t h[CC_SHA1_DIGEST_LENGTH];

                CC_SHA1(b, (CC_LONG)len, h);
                key = path("in/%02x%02x%02x%02x%02x%02x%02x%02x", h[0], h[1],
                           h[2], h[3], h[4], h[5], h[6], h[7]);
                s = art_slot(key);
                if (s < 0) {
                    s = art_add(key, b, len);
                }
                from_file += s >= 0;
                free(key);
                free(b);
            }
        }
        if (s < 0) {
            art_none++;
            continue;
        }
        song[k] = sqlite3_column_int64(q, 0);
        slot[k] = s;
        sqlite3_bind_int64(u, 1, song[k]);
        sqlite3_bind_int(u, 2, ART_FIRST + k);
        run(u);
        k++;
    }
    sqlite3_finalize(q);
    sqlite3_finalize(u);
    p = path("%s/ArtworkDB", gen);
    f = fopen(p, "wb");
    if (!f || art_db(f, k, song, slot) || fclose(f)) {
        die("%s: %s", p, strerror(errno));
    }
    free(p);
    free(song);
    free(slot);
    /* an album shows the cover of its first song that has one */
    sql("create temp table af as select album_pid, pid from n.item where artwork_status=1"
        "  order by disc_number desc, track_number desc, pid;"
        "create temp table ag as select album_pid, max(rowid) r from af group by album_pid;"
        "update n.album set artwork_item_pid=coalesce((select af.pid from ag join af"
        "  on af.rowid=ag.r where ag.album_pid=n.album.pid),0);"
        "update n.artist set artwork_album_pid=coalesce((select pid from n.album b"
        "  where b.artist_pid=n.artist.pid and artwork_item_pid<>0"
        "  order by b.sort_order limit 1),0)");
    art_used = num("select count(*) from a where used");
    printf("%d songs with a cover (%d from the song file), %d without; "
           "%d pictures, %d new\n", k, from_file, art_none, art_used, art_new);
}

/* ---------------------------------------------------------- the photos */
/*
 * iOS's photo library is a database too.  The pictures stay where they are:
 * the nano gets "Photo Database", a small picture of each (in art-<n>/, as the
 * covers), and "photos", the list that the emulator makes the large ones from
 * when the nano looks at them.  Nothing that is wrong with the photos is a
 * reason to go without music: here nobody dies, there are just no photos.
 */
static struct {
    Photo *p;
    char **key;                     /* "<size>.<time> <file below -m>" */
    int64_t *pk;                    /* iOS's number */
    int n;
    PhotoAlbum *a;
    int albums;
    int slots;                      /* small pictures in art_dir */
    int most;                       /* so many new ones now */
    bool more;                      /* and there are others */
    bool known;                     /* iOS's photo library was read */
} pho;

static int photo_of(int64_t pk)
{
    for (int i = 0; i < pho.n; i++) {
        if (pho.pk[i] == pk) {
            return i;
        }
    }
    return -1;
}

static PhotoAlbum *photo_album(const char *name)
{
    PhotoAlbum *a;

    pho.a = realloc(pho.a, (pho.albums + 1) * sizeof(*pho.a));
    a = &pho.a[pho.albums++];
    a->name = path("%s", name);
    a->photo = calloc(pho.n + 1, sizeof(int));
    a->n = 0;
    return a;
}

/* What there is, out of a copy of the database; hash: of all of it */
static bool photo_rows(const char *file, char hash[41])
{
    uint8_t h[CC_SHA1_DIGEST_LENGTH];
    char *join = NULL, *ja = NULL, *jp = NULL, *jo = NULL, *s;
    sqlite3_stmt *q = NULL;
    PhotoAlbum *a = NULL;
    int64_t last = 0;
    int room = 0, camera = 0, r = SQLITE_ERROR;
    CC_SHA1_CTX c;
    sqlite3 *d;

    if (sqlite3_open(file, &d) == SQLITE_OK) {
        r = sqlite3_prepare_v2(d, "select Z_PK, ZDIRECTORY||'/'||ZFILENAME,"
            " cast(ZDATECREATED as integer) from ZGENERICASSET where ZKIND=0"
            " and ZCOMPLETE=1 and ZDIRECTORY not like 'PhotoStreamsData%'"
            " order by ZSORTTOKEN, Z_PK", -1, &q, NULL);
    }
    if (r != SQLITE_OK) {
        fprintf(stderr, "pixosync: photos: %s\n", sqlite3_errmsg(d));
        sqlite3_close(d);
        return false;
    }
    while (sqlite3_step(q) == SQLITE_ROW) {
        const char *f = (const char *)sqlite3_column_text(q, 1);
        char *host = path("%s/%s", media, f ? f : "");
        struct stat st;

        if (!f || strchr(f, '\n') || strchr(f, '\t') || stat(host, &st) ||
            !S_ISREG(st.st_mode) || !st.st_size) {
            free(host);
            continue;
        }
        if (pho.n == room) {
            room = 2 * room + 64;
            pho.p = realloc(pho.p, room * sizeof(*pho.p));
            pho.pk = realloc(pho.pk, room * sizeof(*pho.pk));
            pho.key = realloc(pho.key, room * sizeof(*pho.key));
        }
        pho.pk[pho.n] = sqlite3_column_int64(q, 0);
        pho.key[pho.n] = path("%lld.%ld %s", (long long)st.st_size,
                              (long)st.st_mtimespec.tv_sec, f);
        pho.p[pho.n++] = (Photo) {
            .path = host, .date = sqlite3_column_int64(q, 2) + 978307200,
        };
    }
    sqlite3_finalize(q);
    if (pho.n > PHOTO_MAX) {            /* the newest ones */
        int k = pho.n - PHOTO_MAX;

        memmove(pho.p, pho.p + k, PHOTO_MAX * sizeof(*pho.p));
        memmove(pho.pk, pho.pk + k, PHOTO_MAX * sizeof(*pho.pk));
        memmove(pho.key, pho.key + k, PHOTO_MAX * sizeof(*pho.key));
        pho.n = PHOTO_MAX;
    }

    /* the camera's, if a computer has put others beside them */
    for (int i = 0; i < pho.n; i++) {
        camera += strstr(pho.key[i], " DCIM/") != NULL;
    }
    if (camera && camera < pho.n) {
        a = photo_album("Camera Roll");
        for (int i = 0; i < pho.n; i++) {
            if (strstr(pho.key[i], " DCIM/")) {
                a->photo[a->n++] = i;
            }
        }
    }
    /* albums with a name; the table that says what is in them has numbers in
     * its names (Z_6ASSETS: Z_6ALBUMS, Z_11ASSETS, Z_FOK_11ASSETS) */
    if (sqlite3_prepare_v2(d, "select name from sqlite_master where"
                           " type='table' and name glob 'Z_[0-9]*ASSETS'", -1,
                           &q, NULL) == SQLITE_OK &&
        sqlite3_step(q) == SQLITE_ROW) {
        join = path("%s", (const char *)sqlite3_column_text(q, 0));
    }
    sqlite3_finalize(q);
    q = NULL;
    s = path("pragma table_info(%s)", join ? join : "x");
    if (sqlite3_prepare_v2(d, s, -1, &q, NULL) == SQLITE_OK) {
        while (sqlite3_step(q) == SQLITE_ROW) {
            const char *n = (const char *)sqlite3_column_text(q, 1);
            char **to = strstr(n, "ALBUMS") ? &ja : strstr(n, "FOK") ? &jo :
                        &jp;

            free(*to);
            *to = path("%s", n);
        }
    }
    sqlite3_finalize(q);
    q = NULL;
    free(s);
    if (ja && jp && jo) {               /* 3571..: a copy under way */
        s = path("select g.Z_PK, g.ZTITLE, j.%s from ZGENERICALBUM g join %s j"
                 " on j.%s=g.Z_PK where g.ZTITLE<>'' and g.ZKIND not between"
                 " 3571 and 3573 order by g.Z_PK, j.%s", jp, join, ja, jo);
        if (sqlite3_prepare_v2(d, s, -1, &q, NULL) != SQLITE_OK) {
            fprintf(stderr, "pixosync: albums: %s\n", sqlite3_errmsg(d));
            q = NULL;
        }
        free(s);
        while (q && sqlite3_step(q) == SQLITE_ROW) {
            int i = photo_of(sqlite3_column_int64(q, 2));

            if (i < 0) {
                continue;
            }
            if (sqlite3_column_int64(q, 0) != last || !last) {
                last = sqlite3_column_int64(q, 0);
                a = photo_album((const char *)sqlite3_column_text(q, 1));
            }
            if (a->n < pho.n) {
                a->photo[a->n++] = i;
            }
        }
        sqlite3_finalize(q);
    }
    free(join);
    free(ja);
    free(jp);
    free(jo);
    sqlite3_close(d);

    CC_SHA1_Init(&c);
    for (int i = 0; i < pho.n; i++) {
        CC_SHA1_Update(&c, pho.key[i], (CC_LONG)strlen(pho.key[i]) + 1);
        CC_SHA1_Update(&c, &pho.p[i].date, sizeof(pho.p[i].date));
    }
    for (int k = 0; k < pho.albums; k++) {
        CC_SHA1_Update(&c, pho.a[k].name, (CC_LONG)strlen(pho.a[k].name) + 1);
        CC_SHA1_Update(&c, pho.a[k].photo, pho.a[k].n * sizeof(int));
    }
    CC_SHA1_Final(h, &c);
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) {
        sprintf(hash + 2 * i, "%02x", h[i]);
    }
    return pho.known = true;
}

/*
 * The small pictures: art_dir/F1005_1.ithmb and, in "photos", what is in it:
 *   T <key>                    about to be made
 *   P <slot> <w> <h> <key>     made
 * A T without its P is a picture that cannot be made, or one that took this
 * program with it: it is left out from then on (-f: tried again).
 */
static bool photo_small(void)
{
    char *p = path("%s/photos", art_dir), line[1200];
    static uint8_t px[PHOTO_SMALL];
    FILE *x = fopen(p, "a+");
    sqlite3_stmt *q, *in;
    int fd, tried = 0, made = 0, k = 0, albums = 0;
    int *to = calloc(pho.n + 1, sizeof(int));
    struct stat st;

    free(p);
    p = path("%s/F1005_1.ithmb", art_dir);
    fd = open(p, O_RDWR | O_CREAT, 0644);
    free(p);
    if (!x || fd < 0 || fstat(fd, &st)) {
        fprintf(stderr, "pixosync: photos: %s\n", strerror(errno));
        return false;
    }
    pho.slots = (int)((st.st_size + PHOTO_SMALL - 1) / PHOTO_SMALL);
    sql("create temp table ps (key text primary key, slot integer, w integer,"
        " h integer)");
    in = prep("insert or replace into ps values (?,?,?,?)");
    rewind(x);
    while (fgets(line, sizeof(line), x)) {
        int slot = -1, w = 0, h = 0, at = 2;
        char *nl = strchr(line, '\n');

        if (!nl) {
            fseeko(x, 0, SEEK_END);     /* cut short */
            fputc('\n', x);
            break;
        }
        *nl = 0;
        if (*line == 'P' && sscanf(line, "P %d %d %d %n", &slot, &w, &h, &at) < 3) {
            continue;
        }
        if (slot < pho.slots) {
            sqlite3_bind_text(in, 1, line + at, -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(in, 2, slot);
            sqlite3_bind_int(in, 3, w);
            sqlite3_bind_int(in, 4, h);
            run(in);
        }
    }
    sqlite3_finalize(in);
    fseeko(x, 0, SEEK_END);
    q = prep("select slot, w, h from ps where key=?");
    for (int i = 0; i < pho.n; i++) {
        Photo *f = &pho.p[i];

        sqlite3_bind_text(q, 1, pho.key[i], -1, SQLITE_TRANSIENT);
        f->slot = -2;
        if (row(q)) {
            f->slot = sqlite3_column_int(q, 0);
            f->w = sqlite3_column_int(q, 1);
            f->h = sqlite3_column_int(q, 2);
        }
        sqlite3_reset(q);
        if ((f->slot == -2 || (f->slot < 0 && force)) && tried >= pho.most) {
            f->slot = -1;
            pho.more = true;
        } else if (f->slot == -2 || (f->slot < 0 && force)) {
            f->slot = -1;
            tried++;
            fprintf(x, "T %s\n", pho.key[i]);
            fflush(x);
            if (!photo_render(f->path, &f->w, &f->h, px)) {
                if (pwrite(fd, px, sizeof(px), (off_t)pho.slots * PHOTO_SMALL) !=
                    sizeof(px)) {
                    fprintf(stderr, "pixosync: photos: %s\n", strerror(errno));
                    break;
                }
                f->slot = pho.slots++;
                fprintf(x, "P %d %d %d %s\n", f->slot, f->w, f->h, pho.key[i]);
                made++;
            }
        }
        to[i] = f->slot < 0 ? -1 : k;
        if (f->slot >= 0) {
            pho.p[k++] = *f;            /* the others close ranks */
        }
    }
    sqlite3_finalize(q);
    for (int j = 0; j < pho.albums; j++) {
        PhotoAlbum *a = &pho.a[j];
        int n = 0;

        for (int i = 0; i < a->n; i++) {
            if (to[a->photo[i]] >= 0) {
                a->photo[n++] = to[a->photo[i]];
            }
        }
        a->n = n;
        if (n) {
            pho.a[albums++] = *a;       /* none without photos */
        }
    }
    pho.albums = albums;
    free(to);
    printf("%d photos, %d albums; %d small pictures new, %d %s\n", k, pho.albums,
           made, pho.n - k, pho.more ? "not in yet" : "cannot be made");
    pho.n = k;
    k = fflush(x) || fsync(fileno(x)) || fsync(fd);
    fclose(x);
    close(fd);
    return !k;
}

static void photos(const char *gen)
{
    char *p = path("%s/Photo Database", gen), *l = path("%s/photos", gen);
    FILE *f = NULL;
    bool ok = pho.known && photo_small() && (f = fopen(p, "wb"));

    if (ok) {
        ok = !photo_db(f, pho.n, pho.p, pho.albums, pho.a);
        ok = !fclose(f) && ok && (f = fopen(l, "w"));
    }
    if (ok) {
        fprintf(f, "N7PHOTO1\n");
        for (int i = 0; i < pho.n; i++) {
            fprintf(f, "%d %d\t%s\n", pho.p[i].w, pho.p[i].h, pho.p[i].path);
        }
        ok = !ferror(f);
        ok = !fclose(f) && ok;
    }
    if (!ok) {
        unlink(p);
        unlink(l);
        pho.known = false;
    }
    free(p);
    free(l);
}

/*
 * -b: copies of the photos that take long to read, first of all pictures of
 * the screen: 480 x 720 as a JPEG takes a third of the time.  They are made
 * after everything else, the newest first, and with three times as long a
 * break after each; an empty file means that there is none.  The nano gets on
 * without them.
 */
#define BIG_BYTES   (64ll << 20)    /* all of them together */
#define BIG_FREE    (150ll << 20)   /* so much stays free on the disk */

static void read_line(const char *name, char *s, size_t n);

static char *big_name(const char *file)
{
    uint8_t h[CC_SHA1_DIGEST_LENGTH];
    char *key, hex[41];
    struct stat st;

    if (stat(file, &st)) {
        return NULL;
    }
    key = path("%lld.%ld %s", (long long)st.st_size,
               (long)st.st_mtimespec.tv_sec, file);
    CC_SHA1(key, (CC_LONG)strlen(key), h);
    free(key);
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) {
        sprintf(hex + 2 * i, "%02x", h[i]);
    }
    return path("%s/big/%s.jpg", out, hex);
}

static int copies(void)
{
    char line[1200], *nl, *dir = path("%s/big", out), *p, **l = NULL, **name;
    pid_t parent = getppid();
    int n = 0, made = 0, fd;
    long long all = 0;
    struct statfs fs;
    struct dirent *e;
    struct stat st;
    FILE *f;
    DIR *d;

    read_line("manifest", line, sizeof(line));
    p = path("%s/gen-%s/photos", out, strlen(line) > 9 ? line + 9 : "");
    f = fopen(p, "r");
    free(p);
    mkdir(dir, 0755);
    p = path("%s/lock", dir);
    fd = open(p, O_RDWR | O_CREAT, 0644);
    free(p);
    if (!f || fd < 0 || flock(fd, LOCK_EX | LOCK_NB)) {
        return 0;
    }
    while (fgets(line, sizeof(line), f) && (nl = strchr(line, '\n'))) {
        *nl = 0;
        if (strchr(line, '\t')) {
            if (!(n & 63)) {
                l = realloc(l, (n + 64) * sizeof(*l));
            }
            l[n++] = path("%s", line);
        }
    }
    fclose(f);
    name = calloc(n + 1, sizeof(*name));
    for (int i = n - 1; i >= 0; i--) {
        char *file = strchr(l[i], '\t') + 1, *t;
        double t0 = now();
        int w, h, r;

        name[i] = big_name(file);
        if (!name[i] || !stat(name[i], &st)) {
            all += name[i] ? st.st_size : 0;
            continue;
        }
        if (all > BIG_BYTES || statfs(dir, &fs) ||
            (long long)fs.f_bavail * fs.f_bsize < BIG_FREE ||
            sscanf(l[i], "%d %d", &w, &h) != 2) {
            continue;
        }
        /* first the empty one: should this picture bring it down */
        close(open(name[i], O_WRONLY | O_CREAT, 0644));
        t = path("%s.new", name[i]);
        r = photo_copy(file, w, h, t);
        if (!r && !stat(t, &st) && !rename(t, name[i])) {
            all += st.st_size;
            made++;
        } else {
            unlink(t);
        }
        free(t);
        if (getppid() != parent) {
            return 0;                       /* the emulator is gone */
        }
        usleep((useconds_t)((now() - t0) * 3e6));
    }
    d = opendir(dir);
    while (d && (e = readdir(d))) {         /* photos that are gone */
        bool used = *e->d_name == '.' || !strcmp(e->d_name, "lock");

        for (int i = 0; i < n && !used; i++) {
            used = name[i] && !strcmp(strrchr(name[i], '/') + 1, e->d_name);
        }
        if (!used) {
            p = path("%s/%s", dir, e->d_name);
            unlink(p);
            free(p);
        }
    }
    if (d) {
        closedir(d);
    }
    printf("%d copies made, all %lld KB\n", made, all >> 10);
    return 0;
}

/* -r: the large pictures, for the emulator (nano7_photo.c).  In: the lines of
 * the list, "+" before one that somebody waits for; out: PHOTO_BYTES for
 * each. */
static int frames(void)
{
    static uint8_t px[PHOTO_BYTES];
    const char *e = getenv("NANO7_MEDIA");
    char line[1200], *nl, *l, *copy;
    struct stat st;
    int w, h, at;

    out = e ? e : out;
    /* the first picture takes longer: before anybody waits for one */
    photo_frame(NULL, 1, 1, px);
    while (fgets(line, sizeof(line), stdin) && (nl = strchr(line, '\n'))) {
        struct sched_param sp = { .sched_priority = *line == '+' ? 31 : 20 };

        pthread_setschedparam(pthread_self(), SCHED_OTHER, &sp);
        l = line + (*line == '+');
        *nl = at = 0;
        if (sscanf(l, "%d %d%n", &w, &h, &at) < 2 || l[at] != '\t') {
            w = h = 0;
        }
        copy = big_name(l + at + 1);
        if (!copy || stat(copy, &st) || !st.st_size ||
            photo_frame(copy, w, h, px)) {
            photo_frame(l + at + 1, w, h, px);
        }
        free(copy);
        if (fwrite(px, sizeof(px), 1, stdout) != 1 || fflush(stdout)) {
            return 1;
        }
    }
    return 0;
}

/* ---------------------------------------- the voice memos, the workouts */
/* The nano has them as files "YYYYMMDD HHMMSS[ <label>].m4a" and needs nothing
 * else.  The date and the time (the key) tell which is which on both sides.
 * A workout is one, too, "YYYY-MM-DD HH;MM;SS.xml", on both sides the same. */
#define KEY     15
#define RUN_KEY 19

typedef struct Memo {
    char *name;                     /* or only the key: deleted */
    char *rest;                     /* "<size> <mtime>\t<iOS's file>" */
} Memo;

typedef struct Memos {
    Memo *m;
    int n;
} Memos;

/* iOS's labels as the nano calls them; 7 is one of the user's own, which the
 * nano shows as "Memo" */
static const char *const memo_label[] = { "", "Podcast", "Interview",
                                          "Lecture", "Idea", "Meeting",
                                          "Memo" };

/* how much of the name is the key; 0: it has none */
static int memo_key(const char *s)
{
    static const char *const form[] = { "00000000 000000",
                                        "0000-00-00 00;00;00" };
    int i;

    for (int k = 0; k < 2; k++) {
        for (i = 0; form[k][i] &&
             (form[k][i] == '0' ? s[i] >= '0' && s[i] <= '9' :
                                  s[i] == form[k][i]); i++) {
        }
        if (!form[k][i]) {
            return i;
        }
    }
    return 0;
}

static Memo *memo_of(const Memos *a, const char *key)
{
    int n = memo_key(key);

    for (int i = 0; i < a->n; i++) {
        if (!strncmp(a->m[i].name, key, n)) {
            return &a->m[i];
        }
    }
    return NULL;
}

static void memo_add(Memos *a, const char *name, const char *rest)
{
    a->m = realloc(a->m, (a->n + 1) * sizeof(Memo));
    if (!a->m) {
        die("no memory");
    }
    a->m[a->n].name = path("%s", name);
    a->m[a->n++].rest = path("%s", rest);
}

/* "N7MEMOS1 <what>", then "memo <name>\t<rest>" or "gone <key>\t<rest>"; of
 * those the nano or iOS's side wrote rest is the time, see nano7_lists.c */
static bool memos_read(const char *name, const char *what, Memos *a)
{
    char line[PATH_MAX + 512], *p = path("%s/%s", out, name);
    FILE *f = fopen(p, "r");
    bool ok;

    free(p);
    ok = f && next_line(f, line, sizeof(line)) &&
         !strncmp(line, "N7MEMOS1 ", 9) && !strcmp(line + 9, what);
    while (ok && next_line(f, line, sizeof(line))) {
        if ((!strncmp(line, "memo ", 5) || !strncmp(line, "gone ", 5)) &&
            memo_key(line + 5)) {
            char *rest = strchr(line, '\t');

            if (rest) {
                *rest++ = 0;
            }
            memo_add(a, line + 5, rest ? rest : "");
        }
    }
    if (f) {
        fclose(f);
    }
    return ok;
}

static void memos_write(const char *name, const char *what, const Memos *a)
{
    char *t = path("N7MEMOS1 %s\n", what), *n;

    for (int i = 0; i < a->n; i++) {
        n = path("%smemo %s\t%s\n", t, a->m[i].name, a->m[i].rest);
        free(t);
        t = n;
    }
    write_whole(name, t);
    free(t);
}

/* a label for a file's name on the nano's disk */
static char *memo_text(const char *s)
{
    char *t = path("%.100s", s);
    size_t n = strlen(t);

    while (n && strlen(s) > n && (s[n] & 0xc0) == 0x80) {   /* half a letter */
        n--;
    }
    for (size_t i = 0; i < n; i++) {
        if ((unsigned char)t[i] < ' ' || strchr("\"*/:<>?\\|", t[i])) {
            t[i] = ' ';
        }
    }
    while (n && (t[n - 1] == ' ' || t[n - 1] == '.')) {
        n--;
    }
    t[n] = 0;
    return t;
}

/* iOS's recordings as they are now */
static void memos(Memos *a)
{
    char *file = path("%s/memos.db", out), s[STAMP], key[KEY + 1];
    char *p = path("%s/%s", media, memo_file);
    bool there = !access(p, F_OK);
    sqlite3_stmt *q = NULL;
    sqlite3 *d = NULL;

    free(p);
    if (!take(memo_file, file, s, 5) || sqlite3_open(file, &d) != SQLITE_OK ||
        sqlite3_prepare_v2(d, "select ZPATH,ZLABELPRESET,ZCUSTOMLABEL,"
                           " cast(ZDATE as integer)+978307200 from ZRECORDING"
                           " where ZPATH like '%.m4a' order by ZDATE,Z_PK", -1,
                           &q, NULL) != SQLITE_OK) {
        if (there) {                    /* as they were */
            memos_read("memos.ios", "ios", a);
            while (a->n && memo_key(a->m[a->n - 1].name) == RUN_KEY) {
                a->n--;                 /* workouts() looks after these */
            }
        }
    }
    while (q && sqlite3_step(q) == SQLITE_ROW) {
        const char *f = (const char *)sqlite3_column_text(q, 0), *b;
        const char *own = (const char *)sqlite3_column_text(q, 2);
        char *host = *f == '/' ? path("%s", f) :
                                 path("%s/Recordings/%s", media, f);
        char *label, *name, *rest;
        int kind = sqlite3_column_int(q, 1);
        time_t t = (time_t)sqlite3_column_int64(q, 3);
        struct stat st;

        b = strrchr(host, '/') + 1;
        if (strpbrk(host, "\t\n") || stat(host, &st) || !S_ISREG(st.st_mode) ||
            !st.st_size) {
            free(host);
            continue;
        }
        if (memo_key(b) == KEY) {
            memcpy(key, b, KEY);
            key[KEY] = 0;
        } else {
            strftime(key, sizeof(key), "%Y%m%d %H%M%S", localtime(&t));
        }
        while (memo_of(a, key)) {       /* a part of another one */
            struct tm m = { .tm_isdst = -1 };

            strptime(key, "%Y%m%d %H%M%S", &m);
            t = mktime(&m) + 1;
            strftime(key, sizeof(key), "%Y%m%d %H%M%S", localtime(&t));
        }
        label = memo_text(kind == 7 && own ? own :
                          kind > 0 && kind < 7 ? memo_label[kind] : "");
        name = path("%s%s%s.m4a", key, *label ? " " : "", label);
        rest = path("%lld %ld\t%s", (long long)st.st_size,
                    (long)st.st_mtimespec.tv_sec, host);
        memo_add(a, name, rest);
        free(host);
        free(label);
        free(name);
        free(rest);
    }
    sqlite3_finalize(q);
    sqlite3_close(d);
    untake(file);
    free(file);
}

static int by_name(const void *a, const void *b)
{
    return strcmp(((const Memo *)a)->name, ((const Memo *)b)->name);
}

/* ios/memos.m has not been through with this one of the nano's: iOS's folder
 * may have its file, and iOS not know of it yet */
static bool on_its_way(const Memos *ours, const char *name)
{
    char *p = path("%s/rec/%s", out, name);
    bool yes = !memo_of(ours, name) && !access(p, F_OK);

    free(p);
    return yes;
}

/* iOS's workouts, one folder for each sensor or nano they are from */
static void workouts(Memos *a)
{
    static const char *const sub[] = { "latest", "synched" };
    char *top = path("%s/" TRAINER "Workouts/Empeds", media);
    DIR *d = opendir(top), *f;
    struct dirent *e, *r;
    Memos ours = { 0 };
    int from = a->n;

    memos_read("memos.own", "own", &ours);
    while (d && (e = readdir(d))) {
        for (int i = 0; i < 2 && *e->d_name != '.'; i++) {
            char *dir = path("%s/%s/%s", top, e->d_name, sub[i]);

            f = strpbrk(dir, "\t\n") ? NULL : opendir(dir);
            while (f && (r = readdir(f))) {
                char *p = path("%s/%s", dir, r->d_name), *rest;
                struct stat st;

                if (memo_key(r->d_name) == RUN_KEY &&
                    !strcmp(r->d_name + RUN_KEY, ".xml") &&
                    !memo_of(a, r->d_name) && !stat(p, &st) &&
                    S_ISREG(st.st_mode) && st.st_size &&
                    !on_its_way(&ours, r->d_name)) {
                    rest = path("%lld %ld\t%s", (long long)st.st_size,
                                (long)st.st_mtimespec.tv_sec, p);
                    memo_add(a, r->d_name, rest);
                    free(rest);
                }
                free(p);
            }
            if (f) {
                closedir(f);
            }
            free(dir);
        }
    }
    if (d) {
        closedir(d);
    }
    free(top);
    if (a->n > from) {                  /* a folder has no order */
        qsort(a->m + from, a->n - from, sizeof(Memo), by_name);
    }
}

/* the nano has two folders for its workouts: this one is for steps */
static const char *run_dir(const char *file)
{
    char b[256] = "";
    FILE *f = fopen(file, "r");

    if (f) {
        fread(b, 1, sizeof(b) - 1, f);
        fclose(f);
    }
    return strstr(b, "<sportsData type=\"pedometer\"") ? "pedometer" :
                                                         "nikeinternal";
}

/* their lines in the manifest; the emulator knows where /Workouts is */
static char *memo_lines(const Memos *a)
{
    char *t = path("drop /Recordings\n"), *n;

    for (int i = 0; i < a->n; i++) {
        const char *rest = a->m[i].rest, *tab = strchr(rest, '\t');

        bool run = memo_key(a->m[i].name) == RUN_KEY;

        n = path("%sfile %.*s /%s%s/%s%s\n", t, (int)(tab - rest), rest,
                 run ? "Workouts/" : "Recordings", run ? run_dir(tab + 1) : "",
                 a->m[i].name, tab);
        free(t);
        t = n;
    }
    return t;
}

/* What was done to them on the nano, and by iOS after it, does not make another
 * library.  A nano without this one shall get them as they are now, though. */
static void memos_renew(const Memos *a)
{
    char *p = path("%s/manifest", out), *t = NULL, *n = memo_lines(a);
    FILE *f = fopen(p, "r");
    char *from, *to;
    struct stat st;

    free(p);
    if (f && !fstat(fileno(f), &st) && (t = calloc(1, st.st_size + 1)) &&
        fread(t, 1, st.st_size, f) == (size_t)st.st_size &&
        (from = strstr(t, "\ndrop /Recordings\n")) &&
        (to = strstr(++from, "\nend\n")) &&
        ((size_t)(++to - from) != strlen(n) || memcmp(from, n, to - from))) {
        p = path("%.*s%s%s", (int)(from - t), t, n, to);
        write_whole("manifest", p);
        free(p);
    }
    if (f) {
        fclose(f);
    }
    free(t);
    free(n);
}

static bool same_memo(const Memo *a, const Memo *b)
{
    return a && b ? !strcmp(a->name, b->name) : a == b;
}

/* Does the nano have iOS's recordings as they are?  Those of its library,
 * gen-<id>, and those that iOS has from it (memos.own, ios/memos.m), with what
 * was done to them there; while iOS has not decided on that yet it is no
 * difference. */
static bool memos_alike(const Memos *ios, const char *id)
{
    Memos was = { 0 }, own = { 0 }, done = { 0 }, ours = { 0 };
    const Memos *const all[] = { ios, &was, &ours };
    char *p = path("gen-%s/memos", id);
    bool ok = memos_read(p, "gen", &was) || !ios->n, now;

    free(p);
    now = memos_read("memos", id, &own);
    memos_read("memos.done", "done", &done);
    memos_read("memos.own", "own", &ours);
    for (int k = 0; k < 3; k++) {
        for (int i = 0; i < all[k]->n && ok; i++) {
            const char *key = all[k]->m[i].name;
            const Memo *n = memo_of(ios, key), *w = memo_of(&was, key);
            const Memo *from = w ? NULL : memo_of(&ours, key);
            const Memo *o = now ? memo_of(&own, key) : w;
            const Memo *d = memo_of(&done, key);
            bool new = now && o && atoll(o->rest) > (d ? atoll(d->rest) : 0);
            const char *time = from ? strchr(from->rest, ' ') : NULL;

            if (!n && time && !strncmp(time, " 0\t", 3)) {
                continue;           /* iOS cannot read it: the nano has it */
            }
            o = o && o->name[memo_key(o->name)] ? o : NULL; /* deleted there */
            ok = !(n && w && strcmp(n->rest, w->rest)) &&
                 !(n && from && strncmp(n->rest, from->rest,
                                        strcspn(n->rest, "\t") + 1)) &&
                 (same_memo(n, o) ||
                  (new && (same_memo(n, w ? w : from) ||
                           (d && same_memo(n, d)))));
        }
    }
    return ok;
}

/* ----------------------------------------------------------- the result */
static void hash_file(CC_SHA1_CTX *c, const char *p)
{
    static char b[1 << 16];
    int fd = open(p, O_RDONLY);
    ssize_t n;

    if (fd < 0) {
        die("%s: %s", p, strerror(errno));
    }
    while ((n = read(fd, b, sizeof(b))) > 0) {
        CC_SHA1_Update(c, b, (CC_LONG)n);
    }
    close(fd);
}

static void read_line(const char *name, char *s, size_t n)
{
    char *p = path("%s/%s", out, name);
    FILE *f = fopen(p, "r");

    s[0] = 0;
    if (f) {
        if (!fgets(s, (int)n, f)) {
            s[0] = 0;
        }
        fclose(f);
        s[strcspn(s, "\n")] = 0;
    }
    free(p);
}

static void write_whole(const char *name, const char *text)
{
    char *p = path("%s/%s", out, name), *t = path("%s.new", p);
    FILE *f = fopen(t, "w");

    if (!f || fputs(text, f) < 0 || fflush(f) || fsync(fileno(f)) ||
        fclose(f) || rename(t, p)) {
        die("%s: %s", p, strerror(errno));
    }
    free(p);
    free(t);
}

/* DIR/ids: the songs' persistent ids, in order, 8 bytes each.  The emulator
 * lets the nano play only these: another id makes its OS fall over. */
static void put_ids(const char *dir)
{
    char *p = path("%s/ids", dir), *t = path("%s.new", p);
    FILE *f = fopen(t, "wb");
    uint64_t last = 0;
    sqlite3_stmt *q = prep("select pid from n.item order by pid<0, pid");

    while (f && row(q)) {
        last = (uint64_t)sqlite3_column_int64(q, 0);
        fwrite(&last, 8, 1, f);
    }
    sqlite3_finalize(q);
    if (!f || ferror(f) || fflush(f) || fsync(fileno(f)) || fclose(f) ||
        rename(t, p)) {
        die("%s: %s", p, strerror(errno));
    }
    free(p);
    free(t);
}

static void manifest(const char *id, const char *gen, const Memos *rec)
{
    static const char *const dbs[] = { "Library", "Locations", "Dynamic",
                                       "Extras", "Genius" };
    char *p = path("%s/manifest", out), *t = path("%s.new", p), *h;
    FILE *f = fopen(t, "w");
    struct stat st;
    sqlite3_stmt *q;
    Lists done = { 0 };

    if (!f) {
        die("%s: %s", t, strerror(errno));
    }
    /* time 0: do not compare it.  A gen folder never changes under its name,
     * but iOS sets the times of its files some seconds late. */
    fprintf(f, "N7MEDIA1 %s\ndrop " N7("Music") "\ndrop " N7("Artwork")
            "\ndrop " N7("iTunes/iTunes Library.itlp") "\n", id);
    for (int i = 0; i < 5; i++) {
        h = path("%s/%s.itdb", gen, dbs[i]);
        if (stat(h, &st)) {
            die("%s: %s", h, strerror(errno));
        }
        fprintf(f, "file %lld 0 " N7("iTunes/iTunes Library.itlp/%s.itdb")
                "\t%s\n", (long long)st.st_size, dbs[i], h);
        if (i == 1) {
            fprintf(f, "sign " N7("iTunes/iTunes Library.itlp/%s.itdb.cbk")
                    "\t%s\n", dbs[i], h);
        }
        free(h);
    }
    h = path("%s/ArtworkDB", gen);
    if (stat(h, &st)) {
        die("%s: %s", h, strerror(errno));
    }
    fprintf(f, "file %lld 0 " N7("Artwork/ArtworkDB") "\t%s\n",
            (long long)st.st_size, h);
    free(h);
    for (int i = 0; i < ART_SIZES && art_n; i++) {      /* these may grow */
        fprintf(f, "file %lld 0 " N7("Artwork/F%d_1.ithmb")
                "\t%s/F%d_1.ithmb\n", (long long)art_n * art_size[i].bytes,
                art_size[i].id, art_dir, art_size[i].id);
    }
    fprintf(f, "drop /Photos\n");
    h = path("%s/Photo Database", gen);
    if (pho.known && pho.n && !stat(h, &st)) {
        fprintf(f, "file %lld 0 /Photos/Photo Database\t%s\n"
                "file %lld 0 /Photos/Thumbs/F1005_1.ithmb\t%s/F1005_1.ithmb\n"
                "photos %lld 0 /Photos/Thumbs/F1007_1.ithmb\t%s/photos\n",
                (long long)st.st_size, h, (long long)pho.slots * PHOTO_SMALL,
                art_dir, (long long)pho.n * PHOTO_STEP, gen);
    }
    free(h);
    q = prep("select size,mtime,nano,host from f order by nano");
    while (row(q)) {
        fprintf(f, "file %lld %lld " N7("Music/%s") "\t%s\n",
                (long long)sqlite3_column_int64(q, 0),
                (long long)sqlite3_column_int64(q, 1),
                (char *)sqlite3_column_text(q, 2),
                (char *)sqlite3_column_text(q, 3));
    }
    sqlite3_finalize(q);
    h = memo_lines(rec);                /* these come last: memos_renew() */
    fprintf(f, "%send\n", h);
    free(h);
    /* those of the nano's own playlists that iOS has taken: the files can go.
     * Behind the end, because older emulators do not know this line. */
    lists_read("lists.done", "done", &done);
    for (int i = 0; i < done.n; i++) {
        fprintf(f, "list %lld " N7("iTunes/Playlist_%llX.plist") "\n",
                atoll(done.l[i].rest), (unsigned long long)done.l[i].pid);
    }
    free(done.l);
    if (fflush(f) || fsync(fileno(f)) || fclose(f) || rename(t, p)) {
        die("%s: %s", p, strerror(errno));
    }
    free(p);
    free(t);
}

/* Take away what no manifest and no saved state of the emulator needs */
static void prune(const char *id, const char *before)
{
    char use[512] = "", *p = path("%s/inuse", out);
    FILE *f = fopen(p, "r");
    DIR *d;
    struct dirent *e;
    size_t n;

    free(p);
    if (f) {
        n = fread(use, 1, sizeof(use) - 1, f);
        use[n] = 0;
        fclose(f);
    }
    d = opendir(out);
    while (d && (e = readdir(d))) {
        if (!strncmp(e->d_name, "gen-", 4) && strcmp(e->d_name + 4, id) &&
            strcmp(e->d_name + 4, before) && !strstr(use, e->d_name + 4)) {
            p = path("%s/%s", out, e->d_name);
            remove_tree(p);
            free(p);
        }
    }
    if (d) {
        rewinddir(d);
    }
    while (d && (e = readdir(d))) {     /* gen-<id>/art names its folder */
        bool used = false;
        DIR *g = opendir(out);
        struct dirent *x;

        while (!strncmp(e->d_name, "art-", 4) && g && (x = readdir(g))) {
            char a[64];

            if (!strncmp(x->d_name, "gen-", 4)) {
                p = path("%s/art", x->d_name);
                read_line(p, a, sizeof(a));
                free(p);
                used |= !strcmp(a, e->d_name);
            }
        }
        if (!strncmp(e->d_name, "art-", 4) && !used) {
            p = path("%s/%s", out, e->d_name);
            remove_tree(p);
            free(p);
        }
        if (g) {
            closedir(g);
        }
    }
    if (d) {
        closedir(d);
    }
}

extern char **environ;

/* Each time in a process of its own: that gives all the memory back.  Spawned,
 * not only forked: on iOS 5 a forked child has lost the floating-point
 * registers that its caller counts on. */
static void follow(pid_t with, char **argv)
{
    static const char *const own[] = { "lists", "memos" };
    char s[6 * STAMP], last[6 * STAMP] = "", done[6 * STAMP] = "";
    char *big[] = { argv[0], (char *)"-o", (char *)out, (char *)"-b", NULL };
    pid_t copier = 0;
    bool copy = false;
    int still = 0;

    while (!kill(with, 0) || errno == EPERM) {
        stamp(music_db, s);
        stamp(photo_file, s + strlen(s));
        stamp(memo_file, s + strlen(s));
        stamp(run_file, s + strlen(s));
        for (int i = 0; i < 2; i++) {
            char *p = path("%s/%s", out, own[i]);

            look(p, s + strlen(s), STAMP);
            free(p);
        }
        still = strcmp(s, last) ? 0 : still + 1;
        strcpy(last, s);
        /* at once at the start, later when it held still for 6 s */
        if (strcmp(s, done) && (!done[0] || still >= 3)) {
            pid_t p;
            int st = 0, again = 0;

            /* once more after a picture that brought it down (photo_small),
             * or if there are photos left for later */
            do {
                st = 0;
                if (!posix_spawn(&p, argv[0], NULL, NULL, argv, environ)) {
                    waitpid(p, &st, 0);
                }
            } while ((WIFSIGNALED(st) || (WIFEXITED(st) &&
                      WEXITSTATUS(st) == MORE)) && ++again < 20);
            strcpy(done, s);
            copy = true;
        }
        if (copier && waitpid(copier, NULL, WNOHANG)) {
            copier = 0;
        }
        if (copy && !copier &&
            !posix_spawn(&copier, argv[0], NULL, NULL, big, environ)) {
            copy = false;
        }
        sleep(2);
    }
    exit(0);
}

/* the ids at the beginning of the lines of a file, into table mk */
static void mark_ids(const char *name, sqlite3_stmt *in)
{
    char line[128], *p = path("%s/%s", out, name);
    FILE *f = fopen(p, "r");
    unsigned long long pid;

    free(p);
    while (f && fgets(line, sizeof(line), f)) {
        if (strlen(line) > 17 && line[16] == ' ' &&
            sscanf(line, "%llx", &pid) == 1) {
            sqlite3_bind_int64(in, 1, (sqlite3_int64)pid);
            run(in);
        }
    }
    if (f) {
        fclose(f);
    }
}

/*
 * DIR/marks: what is in iOS's library now (tmp), of the items that are not so
 * in gen-<id>, that were in the list before, or that the nano has changed
 * itself (DIR/told, by ios/stats.m).  An item that was in it once stays:
 * otherwise nobody would see that it is as in gen-<id> again.
 */
static void marks(const char *tmp, const char *id)
{
    char *p = path("%s/%s/Dynamic.itdb", out, id), *t, line[64];
    sqlite3_stmt *q;
    FILE *f, *g;
    int a, b;

    if (access(p, F_OK)) {
        free(p);
        return;
    }
    attach(p, "o");
    free(p);
    p = path("%s/Dynamic.itdb", tmp);
    attach(p, "d");
    free(p);
    p = path("%s/Library.itdb", tmp);
    attach(p, "n");
    free(p);
    sql("create temp table mk (pid integer primary key)");
    q = prep("insert or ignore into mk values (?)");
    read_line("marks", line, sizeof(line));
    if (!strncmp(line, "N7MARKS1 ", 9) && !strcmp(line + 9, id + 4)) {
        mark_ids("marks", q);
    }
    mark_ids("told", q);
    sqlite3_finalize(q);
    sql("insert or ignore into mk select t.item_pid from d.item_stats t"
        "  join o.item_stats b on b.item_pid=t.item_pid"
        "  join n.item i on i.pid=t.item_pid"
        " where t.user_rating<>b.user_rating"
        "  or (i.media_kind not in (1,32)"
        "   and t.has_been_played<>b.has_been_played)"
        "  or (i.remember_bookmark and t.bookmark_time_ms<>b.bookmark_time_ms)");

    p = path("%s/marks", out);
    t = path("%s.new", p);
    f = fopen(t, "w+");
    if (!f) {
        die("%s: %s", t, strerror(errno));
    }
    fprintf(f, "N7MARKS1 %s\n", id + 4);
    q = prep("select mk.pid,"
             " t.user_rating,case when k then t.has_been_played end,"
             " case when r then cast(t.bookmark_time_ms as integer) end,"
             " b.user_rating,case when k then b.has_been_played end,"
             " case when r then cast(b.bookmark_time_ms as integer) end"
             " from mk join d.item_stats t on t.item_pid=mk.pid"
             " join o.item_stats b on b.item_pid=mk.pid"
             " join (select pid,media_kind not in (1,32) k,remember_bookmark r"
             "  from n.item)"
             " i on i.pid=mk.pid order by 1");
    while (row(q)) {
        fprintf(f, "%016llx", (unsigned long long)sqlite3_column_int64(q, 0));
        for (int i = 1; i <= 6; i++) {
            if (sqlite3_column_type(q, i) == SQLITE_NULL) {
                fprintf(f, " -");
            } else {
                fprintf(f, " %d", sqlite3_column_int(q, i));
            }
        }
        fprintf(f, "\n");
    }
    sqlite3_finalize(q);
    fprintf(f, "end\n");
    sql("detach o; detach d; detach n");
    /* the old one stays if this one says the same */
    g = fopen(p, "r");
    rewind(f);
    do {
        a = fgetc(f);
        b = g ? fgetc(g) : 0;
    } while (a == b && a != EOF);
    if (g) {
        fclose(g);
    }
    if (ferror(f) | fclose(f) || (a == b ? unlink(t) : rename(t, p))) {
        die("%s: %s", t, strerror(errno));
    }
    free(p);
    free(t);
    p = path("%s/told", out);
    unlink(p);
    free(p);
}

int main(int argc, char **argv)
{
    static const char *const hashed[] = { "Library.itdb", "Locations.itdb",
                                          "Extras.itdb", "Genius.itdb",
                                          "ArtworkDB" };
    char s[STAMP], ph[STAMP], old[3 * STAMP], state[3 * STAMP], line[128];
    char was[64], base[33], id[33], hash[41] = "-", *tmp, *gen, *p;
    char *db_music, *db_photo;
    uint8_t h[CC_SHA1_DIGEST_LENGTH];
    Lists ios = { 0 }, now_ios = { 0 };
    Memos rec = { 0 };
    bool same;
    CC_SHA1_CTX c;
    sqlite3_stmt *q;
    double t0 = now();
    pid_t with = 0;
    int o, lock;

    while ((o = getopt(argc, argv, "m:o:fvp:rb6:")) != -1) {
        switch (o) {
        case '6':
            sixPage = atoi(optarg);
            if (sixPage < 1) die("invalid page");
            force = true;
            break;
        case 'r': return frames();
        case 'b': return copies();
        case 'm': media = optarg; break;
        case 'o': out = optarg; break;
        case 'f': force = true; break;
        case 'v': verbose = true; break;
        case 'p': with = atoi(optarg); break;
        default:
            die("usage: pixosync [-m MEDIA] [-o DIR] [-f] [-v] [-p PID] | -r"
                " | -o DIR -b");
        }
    }
    if (with) {
        /* the emulator goes first, on the processor and on the disk */
        setpriority(PRIO_PROCESS, 0, 15);
        setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_THROTTLE);
        /* the same command without -p PID (its last two words) */
        if (argc < 3 || strcmp(argv[argc - 2], "-p")) {
            die("-p PID comes last");
        }
        argv[argc - 2] = NULL;
        follow(with, argv);
    }
    mkdir(out, 0755);
    p = path("%s/lock", out);
    lock = open(p, O_RDWR | O_CREAT, 0644);
    free(p);
    if (lock < 0 || flock(lock, LOCK_EX)) {
        die("%s: %s", out, strerror(errno));
    }
    /* state: STATE, the stamps of the two databases, the hash of the photos */
    stamp(music_db, s);
    stamp(photo_file, ph);
    snprintf(state, sizeof(state), STATE " %s %s ", s, ph);
    read_line("state", old, sizeof(old));
    read_line("manifest", line, sizeof(line));
    if (!strncmp(line, "N7MEDIA1 ", 9)) {
        memmove(line, line + 9, strlen(line + 9) + 1);
    }
    /* does the nano have the playlists as iOS had them at the last look, and
     * the voice memos and workouts as they are? */
    memos(&rec);
    workouts(&rec);
    same = !force && line[0] && lists_read("lists.ios", "ios", &ios) &&
           lists_alike(&ios, line) && memos_alike(&rec, line);
    if (same) {
        memos_renew(&rec);
    }
    if (same && !strncmp(state, old, strlen(state))) {
        printf("nothing new\n");
        return 0;
    }
    tmp = path("%s/tmp", out);
    remove_tree(tmp);
    if (mkdir(tmp, 0755)) {
        die("%s: %s", tmp, strerror(errno));
    }
    db_photo = path("%s/photos.db", tmp);
    if (sixPage || !take(photo_file, db_photo, ph, 5) || !photo_rows(db_photo, hash)) {
        strcpy(hash, "-");
    }
    untake(db_photo);
    /* iOS touches that database often; are the photos the same? */
    snprintf(state, sizeof(state), STATE " %s ", s);
    pho.most = force || !strncmp(state, old, strlen(state)) ? INT_MAX : SOME;
    p = strrchr(old, ' ');
    if (same && !strncmp(state, old, strlen(state)) && p &&
        !strcmp(p + 1, hash)) {
        snprintf(state, sizeof(state), STATE " %s %s %s", s, ph, hash);
        write_whole("state", state);
        remove_tree(tmp);
        printf("the same photos\n");
        return 0;
    }
    db_music = path("%s/ios.db", tmp);
    if (!take(music_db, db_music, s, 30)) {
        die("iOS's library is not there, or does not hold still");
    }

    make_db(tmp, "Library", 4096, 26, schema_library);
    make_db(tmp, "Locations", 1024, 0, schema_locations);
    make_db(tmp, "Dynamic", 4096, 0, schema_dynamic);
    make_db(tmp, "Extras", 4096, 0, schema_extras);
    make_db(tmp, "Genius", 4096, 0, schema_genius);
    if (sqlite3_open(":memory:", &db) != SQLITE_OK) {
        die("sqlite");
    }
    attach(db_music, "i");
    for (int i = 0; i < 5; i++) {
        static const char *const n[] = { "Library", "n", "Locations", "l",
                                         "Dynamic", "d", "Extras", "x",
                                         "Genius", "g" };

        p = path("%s/%s.itdb", tmp, n[2 * i]);
        attach(p, n[2 * i + 1]);
        free(p);
        p = path("pragma %s.journal_mode=memory; pragma %s.synchronous=off",
                 n[2 * i + 1], n[2 * i + 1]);
        sql(p);
        free(p);
    }
    sql("begin");
    songs();
    sql(library);
    if (num("select (select count(*) from f)-(select count(*) from n.item)")) {
        die("some songs were lost on the way");
    }
    genius();
    art_open();
    art_files();
    covers(tmp);
    if (art_n - art_used > 200 && art_n > 2 * art_used) {
        /* mostly pictures of songs that are gone: begin a new folder */
        p = path("%s/art-%d", out, atoi(strrchr(art_dir, '-') + 1) + 1);
        mkdir(p, 0755);
        free(p);
        art_open();
        sql("drop table af; drop table ag");
        covers(tmp);
    }
    if (fsync(fileno(art_index))) {
        die("covers: %s", strerror(errno));
    }
    for (int i = 0; i < ART_SIZES; i++) {
        fsync(art_fd[i]);
    }
    photos(tmp);
    if (verbose) {
        printf("%lld albums, %lld artists, %lld composers, %lld genres, %lld lyrics\n",
               (long long)num("select count(*) from n.album"),
               (long long)num("select count(*) from n.artist"),
               (long long)num("select count(*)-1 from n.composer"),
               (long long)num("select count(*) from n.genre_map"),
               (long long)num("select count(*) from x.lyrics"));
    }
    sql("commit");

    /* base: all this without the playlists */
    write_whole("tmp/art", strrchr(art_dir, '/') + 1);
    CC_SHA1_Init(&c);
    for (int i = 0; i < 5; i++) {
        p = path("%s/%s", tmp, hashed[i]);
        hash_file(&c, p);
        free(p);
    }
    if (pho.known) {
        p = path("%s/Photo Database", tmp);
        hash_file(&c, p);
        free(p);
        p = path("%s/photos", tmp);
        hash_file(&c, p);
        free(p);
    }
    CC_SHA1_Update(&c, art_dir, (CC_LONG)strlen(art_dir));
    CC_SHA1_Update(&c, STATE, 1);
    q = prep("select size,mtime from f order by nano");
    while (row(q)) {                    /* the emulator looks at these, too */
        int64_t v[2] = { sqlite3_column_int64(q, 0), sqlite3_column_int64(q, 1) };

        CC_SHA1_Update(&c, v, sizeof(v));
    }
    sqlite3_finalize(q);
    CC_SHA1_Final(h, &c);
    hex(h, 16, base);
    write_whole("tmp/base", base);
    sql("begin");
    playlists(&now_ios);
    sql("commit");
    lists_write("tmp/lists", "gen", &now_ios, true);
    lists_write("lists.ios", "ios", &now_ios, false);
    memos_write("tmp/memos", "gen", &rec);
    memos_write("memos.ios", "ios", &rec);
    put_ids(tmp);
    sql("detach i");
    sql("detach n");
    sql("detach l");
    sql("detach d");
    sql("detach x");
    sql("detach g");
    untake(db_music);

    p = path("gen-%s/base", line);
    read_line(p, was, sizeof(was));
    free(p);
    if (line[0] && !strcmp(was, base) && lists_alike(&now_ios, line) &&
        memos_alike(&rec, line)) {
        strcpy(id, line);               /* the nano has it all */
        p = path("gen-%s", line);
        marks(tmp, p);
        free(p);
    } else {
        CC_SHA1_Init(&c);
        CC_SHA1_Update(&c, base, 32);
        for (int i = 0; i < (rec.n ? 2 : 1); i++) {
            p = path("%s/tmp/%s", out, i ? "memos" : "lists");
            hash_file(&c, p);
            free(p);
        }
        CC_SHA1_Final(h, &c);
        hex(h, 16, id);
        if (!strcmp(id, line)) {        /* it has changed them, iOS not */
            id[31] = id[31] == '0' ? '1' : '0';
        }
    }
    gen = path("%s/gen-%s", out, id);
    if (!strcmp(line, id)) {
        char *a = path("%s/ids", tmp), *b = path("%s/ids", gen);

        if (rename(a, b)) {
            die("%s: %s", b, strerror(errno));
        }
        free(a);
        free(b);
        remove_tree(tmp);
        memos_renew(&rec);
        printf("the same library as before");
    } else {
        remove_tree(gen);
        if (rename(tmp, gen)) {
            die("%s: %s", gen, strerror(errno));
        }
        manifest(id, gen, &rec);
        printf("another library");
    }
    prune(id, line);
    snprintf(state, sizeof(state), STATE " %s %s %s", s, pho.more ? "- -" : ph,
             pho.more ? "-" : hash);
    write_whole("state", state);
    printf(", %.1f s\n", now() - t0);
    return pho.more ? MORE : 0;
}
