// SPDX-License-Identifier: MIT
/* Build, export, sign, or populate compact FAT32 volumes for iPod nano 6G
 * without modifying the factory NAND. */
#include "nanolib.h"
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#ifdef __APPLE__
#include <AudioToolbox/AudioToolbox.h>
#include <CoreFoundation/CoreFoundation.h>
#include <sqlite3.h>
#include "nano7_schema.h"
#endif

static int parse_guid(const char *hex, uint8_t out[8])
{
    if (strlen(hex) != 16) return -1;
    for (int i = 0; i < 8; i++) {
        unsigned v = 0;
        char b[3] = { hex[i * 2], hex[i * 2 + 1], 0 };
        if (!isxdigit((unsigned char)b[0]) || !isxdigit((unsigned char)b[1])) return -1;
        sscanf(b, "%x", &v);
        out[i] = (uint8_t)v;
    }
    return 0;
}

#ifdef __APPLE__
typedef struct {
    int64_t pid;
    char *title, *artist, *album, *genre;
    char rel[64];
    int64_t track, disc, ms, rate, ch, bytes;
    int is_mp3;
} TrackInfo;

static char *cf_str_dup(CFDictionaryRef dict, const char *key, const char *fallback)
{
    if (dict) {
        CFStringRef k = CFStringCreateWithCString(NULL, key, kCFStringEncodingUTF8);
        if (k) {
            CFTypeRef v = CFDictionaryGetValue(dict, k);
            CFRelease(k);
            if (v && CFGetTypeID(v) == CFStringGetTypeID()) {
                CFIndex maxl = CFStringGetMaximumSizeForEncoding(CFStringGetLength((CFStringRef)v),
                                                                 kCFStringEncodingUTF8) + 1;
                char *buf = malloc((size_t)maxl);
                if (buf && CFStringGetCString((CFStringRef)v, buf, maxl, kCFStringEncodingUTF8) && buf[0]) {
                    return buf;
                }
                free(buf);
            }
        }
    }
    return strdup(fallback ? fallback : "");
}

static int64_t cf_int(CFDictionaryRef dict, const char *key, int64_t def)
{
    char *s = cf_str_dup(dict, key, "");
    int64_t v = def;
    if (s && s[0]) {
        char *end = NULL;
        long long n = strtoll(s, &end, 10);
        if (end != s && n > 0) v = n;
    }
    free(s);
    return v;
}

static int copy_file(const char *src, const char *dst)
{
    int in = open(src, O_RDONLY);
    if (in < 0) return -1;
    int out = open(dst, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (out < 0) { close(in); return -1; }
    uint8_t buf[65536];
    ssize_t n;
    int rc = 0;
    while ((n = read(in, buf, sizeof buf)) > 0) {
        ssize_t off = 0;
        while (off < n) {
            ssize_t w = write(out, buf + off, (size_t)(n - off));
            if (w <= 0) { rc = -1; break; }
            off += w;
        }
        if (rc) break;
    }
    if (n < 0) rc = -1;
    close(in);
    if (close(out) < 0) rc = -1;
    return rc;
}

static int has_ext(const char *name, const char *ext)
{
    size_t nl = strlen(name), el = strlen(ext);
    if (nl <= el) return 0;
    return strcasecmp(name + nl - el, ext) == 0;
}

static void rm_rf(const char *path)
{
    struct stat st;
    if (lstat(path, &st) < 0) return;
    if (S_ISDIR(st.st_mode)) {
        DIR *d = opendir(path);
        if (d) {
            struct dirent *de;
            while ((de = readdir(d))) {
                if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..")) continue;
                char child[PATH_MAX];
                snprintf(child, sizeof child, "%s/%s", path, de->d_name);
                rm_rf(child);
            }
            closedir(d);
        }
        rmdir(path);
    } else {
        unlink(path);
    }
}

static int mkdir_p(const char *path)
{
    char tmp[PATH_MAX];
    snprintf(tmp, sizeof tmp, "%s", path);
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = 0;
            if (mkdir(tmp, 0755) < 0 && errno != EEXIST) return -1;
            *p = '/';
        }
    }
    return (mkdir(tmp, 0755) < 0 && errno != EEXIST) ? -1 : 0;
}

typedef struct {
    TrackInfo *items;
    size_t count, cap;
    const char *music_dir;
} ScanCtx;

static void scan_dir(const char *dir, ScanCtx *ctx)
{
    DIR *d = opendir(dir);
    if (!d) return;
    struct dirent *de;
    while ((de = readdir(d))) {
        if (de->d_name[0] == '.') continue;
        char full[PATH_MAX];
        snprintf(full, sizeof full, "%s/%s", dir, de->d_name);
        struct stat st;
        if (stat(full, &st) < 0) continue;
        if (S_ISDIR(st.st_mode)) {
            scan_dir(full, ctx);
            continue;
        }
        if (!S_ISREG(st.st_mode) || st.st_size <= 0 || st.st_size > UINT32_MAX) continue;
        int is_m4a = has_ext(de->d_name, ".m4a");
        int is_mp3 = has_ext(de->d_name, ".mp3");
        if (!is_m4a && !is_mp3) continue;

        CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)full,
                                                               (CFIndex)strlen(full), false);
        if (!url) continue;
        AudioFileID af = NULL;
        if (AudioFileOpenURL(url, kAudioFileReadPermission, 0, &af) != noErr) {
            CFRelease(url);
            continue;
        }
        CFRelease(url);
        AudioStreamBasicDescription fmt = {0};
        UInt32 sz = sizeof fmt;
        double dur = 0;
        UInt32 dsz = sizeof dur;
        OSStatus r1 = AudioFileGetProperty(af, kAudioFilePropertyDataFormat, &sz, &fmt);
        OSStatus r2 = AudioFileGetProperty(af, kAudioFilePropertyEstimatedDuration, &dsz, &dur);
        CFDictionaryRef info = NULL;
        UInt32 isz = sizeof info;
        if (AudioFileGetProperty(af, kAudioFilePropertyInfoDictionary, &isz, &info) != noErr) info = NULL;
        AudioFileClose(af);

        int ok_fmt = (r1 == noErr && fmt.mSampleRate > 0 && fmt.mSampleRate <= 48000 &&
                      fmt.mChannelsPerFrame >= 1 && fmt.mChannelsPerFrame <= 2 &&
                      ((!is_mp3 && fmt.mFormatID == kAudioFormatMPEG4AAC) ||
                       (is_mp3 && fmt.mFormatID == kAudioFormatMPEGLayer3)));
        if (!ok_fmt) {
            if (info) CFRelease(info);
            continue;
        }

        if (ctx->count == ctx->cap) {
            ctx->cap = ctx->cap ? ctx->cap * 2 : 32;
            ctx->items = realloc(ctx->items, ctx->cap * sizeof(*ctx->items));
        }
        TrackInfo *t = &ctx->items[ctx->count];
        memset(t, 0, sizeof *t);
        t->pid = (int64_t)(0x1000000000000001ULL + ctx->count);
        t->is_mp3 = is_mp3;
        char stem[256];
        snprintf(stem, sizeof stem, "%s", de->d_name);
        char *dot = strrchr(stem, '.');
        if (dot) *dot = 0;
        t->title  = cf_str_dup(info, "title", stem);
        t->artist = cf_str_dup(info, "artist", "");
        t->album  = cf_str_dup(info, "album", "");
        t->genre  = cf_str_dup(info, "genre", "");
        t->track  = cf_int(info, "track number", (int64_t)(ctx->count + 1));
        t->disc   = cf_int(info, "disc number", 1);
        if (info) CFRelease(info);
        t->ms    = (r2 == noErr && dur > 0.5) ? (int64_t)(dur * 1000.0 + 0.5) : 1000;
        t->rate  = (int64_t)fmt.mSampleRate;
        t->ch    = (int64_t)fmt.mChannelsPerFrame;
        t->bytes = (int64_t)st.st_size;

        char fname[48], dst[PATH_MAX];
        snprintf(fname, sizeof fname, "%016llX.%s", (unsigned long long)t->pid, is_mp3 ? "mp3" : "m4a");
        snprintf(t->rel, sizeof t->rel, "F99/%s", fname);
        snprintf(dst, sizeof dst, "%s/%s", ctx->music_dir, fname);
        if (copy_file(full, dst) == 0) {
            ctx->count++;
        } else {
            free(t->title); free(t->artist); free(t->album); free(t->genre);
        }
    }
    closedir(d);
}

static int exec_sql(sqlite3 *db, const char *sql)
{
    return sqlite3_exec(db, sql, NULL, NULL, NULL) == SQLITE_OK ? 0 : -1;
}

static int build_music_volume(const char *src_folder, const char *out_vol, char *err, size_t errlen)
{
    char tmpl[PATH_MAX];
    const char *tmp = getenv("TMPDIR");
    snprintf(tmpl, sizeof tmpl, "%s/nano6-music.XXXXXX", (tmp && *tmp) ? tmp : "/tmp");
    if (!mkdtemp(tmpl)) {
        snprintf(err, errlen, "cannot create temp folder: %s", strerror(errno));
        return -1;
    }
    char music_dir[PATH_MAX], itlp_dir[PATH_MAX];
    snprintf(music_dir, sizeof music_dir, "%s/iPod_Control/Music/F99", tmpl);
    snprintf(itlp_dir, sizeof itlp_dir, "%s/iPod_Control/iTunes/iTunes Library.itlp", tmpl);
    int rc = -1;
    ScanCtx ctx = {0};
    ctx.music_dir = music_dir;

    if (mkdir_p(music_dir) < 0 || mkdir_p(itlp_dir) < 0) {
        snprintf(err, errlen, "cannot create staging folders");
        goto done;
    }
    scan_dir(src_folder, &ctx);
    if (!ctx.count) {
        snprintf(err, errlen, "no supported .m4a (AAC) or .mp3 files found in %s", src_folder);
        goto done;
    }

    const char *names[5] = { "Library", "Locations", "Dynamic", "Extras", "Genius" };
    const char *schemas[5] = { schema_library, schema_locations, schema_dynamic, schema_extras, schema_genius };
    sqlite3 *db = NULL;
    for (int i = 0; i < 5; i++) {
        char p[PATH_MAX];
        snprintf(p, sizeof p, "%s/%s.itdb", itlp_dir, names[i]);
        int ok = sqlite3_open(p, &db) == SQLITE_OK &&
                 exec_sql(db, i == 1 ? "pragma page_size=1024" : "pragma page_size=4096") == 0 &&
                 (i != 0 || exec_sql(db, "pragma user_version=26") == 0) &&
                 exec_sql(db, schemas[i]) == 0;
        if (sqlite3_close(db) != SQLITE_OK || !ok) {
            snprintf(err, errlen, "failed creating %s.itdb", names[i]);
            goto done;
        }
    }

    char libp[PATH_MAX], locp[PATH_MAX], dynp[PATH_MAX], cbkp[PATH_MAX];
    snprintf(libp, sizeof libp, "%s/Library.itdb", itlp_dir);
    snprintf(locp, sizeof locp, "%s/Locations.itdb", itlp_dir);
    snprintf(dynp, sizeof dynp, "%s/Dynamic.itdb", itlp_dir);
    snprintf(cbkp, sizeof cbkp, "%s/Locations.itdb.cbk", itlp_dir);

    if (sqlite3_open(libp, &db) != SQLITE_OK) {
        sqlite3_close(db);
        snprintf(err, errlen, "cannot open Library.itdb");
        goto done;
    }
    char *att = sqlite3_mprintf("attach %Q as l; attach %Q as d;", locp, dynp);
    int ok = att && exec_sql(db, att) == 0 &&
             exec_sql(db, "create temp table tracks(pid integer primary key,title,artist,album,genre,"
                          "track,ms,rate,channels,bytes,location,disc,fmt,ext,kind)") == 0;
    sqlite3_free(att);

    sqlite3_stmt *q = NULL;
    if (ok && sqlite3_prepare_v2(db, "insert into tracks values(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)", -1, &q, NULL) == SQLITE_OK) {
        for (size_t i = 0; ok && i < ctx.count; i++) {
            TrackInfo *t = &ctx.items[i];
            sqlite3_reset(q);
            sqlite3_bind_int64(q, 1, t->pid);
            sqlite3_bind_text(q, 2, t->title, -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(q, 3, t->artist, -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(q, 4, t->album, -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(q, 5, t->genre, -1, SQLITE_TRANSIENT);
            sqlite3_bind_int64(q, 6, t->track);
            sqlite3_bind_int64(q, 7, t->ms);
            sqlite3_bind_int64(q, 8, t->rate);
            sqlite3_bind_int64(q, 9, t->ch);
            sqlite3_bind_int64(q, 10, t->bytes);
            sqlite3_bind_text(q, 11, t->rel, -1, SQLITE_TRANSIENT);
            sqlite3_bind_int64(q, 12, t->disc);
            sqlite3_bind_int64(q, 13, t->is_mp3 ? 301 : 502);
            sqlite3_bind_int64(q, 14, t->is_mp3 ? 1297101600 : 1295270176);
            sqlite3_bind_int64(q, 15, t->is_mp3 ? 1 : 7);
            if (sqlite3_step(q) != SQLITE_DONE) ok = 0;
        }
        sqlite3_finalize(q);
    } else {
        ok = 0;
    }

    static const char populate_sql[] =
        "begin;"
        "create temp table r as select *,"
        "row_number() over(order by pid) phys,"
        "row_number() over(order by title collate nocase,pid) ti,"
        "dense_rank() over(order by artist) ar,"
        "dense_rank() over(order by album,artist) al,"
        "dense_rank() over(order by genre) ge from tracks;"
        "insert into version_info values(1,1,117,0,0,1109,1);"
        "insert into db_info(pid,primary_container_pid) values(157777808517414330,8017845573367250220);"
        "insert into container(pid,distinguished_kind,date_created,date_modified,name,name_order,parent_pid,"
        "media_kinds,workout_template_id,is_hidden,smart_is_folder)"
        " values(8017845573367250220,0,0,0,'iPod',100,0,1,0,1,0);"
        "insert into item_to_container(item_pid,container_pid,physical_order) select pid,8017845573367250220,ti from r;"
        "insert into d.container_ui values(8017845573367250220,1,0,1,0,0,0);"
        "insert into location_kind_map values(1,'MPEG audio file'),(7,'AAC audio file');"
        "insert into track_size_calc select 1,'audio',sum(bytes) from r;"
        "insert into track_size_calc values(2,'video',0),(3,'music_video',0);"
        "insert into item(pid,media_kind,is_song,total_time_ms,track_number,disc_number,genre_id,album_pid,"
        "artist_pid,composer_pid,title,artist,album,album_artist,sort_title,sort_artist,sort_album,sort_album_artist,"
        "title_order,artist_order,album_order,genre_order,composer_order,album_artist_order,album_by_artist_order,"
        "series_name_order,track_artist_pid,physical_order)"
        " select pid,1,1,ms,track,disc,ge,al,ar,1,title,artist,album,artist,title,artist,album,artist,"
        " ti*100,ar*100,al*100,ge*100,4294967295,ar*100,al*100,100,ar,phys from r order by phys;"
        "insert into avformat_info(item_pid,sub_id,audio_format,bit_rate,channels,sample_rate,duration)"
        " select pid,0,fmt,bytes*8/ms,channels,rate,rate*ms/1000 from r;"
        "insert into artist select ar,2,0,0,artist,ar*100,artist,artist='',1,0,1,count(distinct al) from r group by ar;"
        "insert into track_artist select ar,artist,ar*100,artist,1,0,1,artist='',count(distinct al) from r group by ar;"
        "insert into composer values(1,'Unknown Composer',4294967295,'Unknown Composer',1,1);"
        "insert into genre_map select ge,genre,ge*100,genre='',1,count(distinct ar),count(distinct al),0,"
        " count(distinct ar) from r group by ge;"
        "insert into album(pid,kind,artwork_status,artwork_item_pid,artist_pid,user_rating,name,name_order,"
        "all_compilations,season_number,is_unknown,has_songs,sort_order,artist_order,has_any_compilations,"
        "sort_name,artist_count_calc,item_count,min_volume_normalization_energy,has_music_videos,has_movies)"
        " select al,2,0,0,ar,0,album,al*100,0,0,album='',1,al*100,ar*100,0,album,1,count(*),0,0,0 from r group by al;"
        "insert into l.base_location values(1,'iPod_Control/Music');"
        "insert into l.location(item_pid,sub_id,base_location_id,location_type,location,extension,kind_id,"
        "date_created,file_size) select pid,0,1,1179208773,location,ext,kind,0,bytes from r;"
        "insert into d.item_stats(item_pid,has_been_played,play_count_user,user_rating,user_rating_common,"
        "play_count_user_original) select pid,0,0,0,0,0 from r;"
        "commit;";

    ok = ok && exec_sql(db, populate_sql) == 0;
    if (sqlite3_close(db) != SQLITE_OK || !ok) {
        snprintf(err, errlen, "SQLite library build failed");
        goto done;
    }

    uint8_t zero8[8] = {0};
    if (nanolib_sign_cbk(locp, cbkp, zero8, err, errlen)) goto done;
    if (nanolib_nano6_volume(tmpl, out_vol, err, errlen)) goto done;
    rc = 0;

done:
    for (size_t i = 0; i < ctx.count; i++) {
        free(ctx.items[i].title); free(ctx.items[i].artist);
        free(ctx.items[i].album); free(ctx.items[i].genre);
    }
    free(ctx.items);
    rm_rf(tmpl);
    return rc;
}
#endif

int main(int argc, char **argv)
{
    char error[512] = {0};
    if ((argc == 4 || argc == 5) && !strcmp(argv[1], "export")) {
        if (!nanolib_nano6_export(argv[2], argc == 5 ? argv[4] : NULL, argv[3], error, sizeof error)) return 0;
        fprintf(stderr, "%s\n", error);
        return 1;
    }
    if ((argc == 4 || argc == 5) && !strcmp(argv[1], "sign")) {
        uint8_t guid[8] = {0};
        if (argc == 5 && parse_guid(argv[4], guid)) {
            fprintf(stderr, "invalid 16-hex GUID: %s\n", argv[4]);
            return 2;
        }
        if (!nanolib_sign_cbk(argv[2], argv[3], guid, error, sizeof error)) return 0;
        fprintf(stderr, "%s\n", error);
        return 1;
    }
#ifdef __APPLE__
    if (argc == 4 && !strcmp(argv[1], "music")) {
        if (!build_music_volume(argv[2], argv[3], error, sizeof error)) return 0;
        fprintf(stderr, "%s\n", error);
        return 1;
    }
#endif
    if (argc != 3) {
        fprintf(stderr,
                "usage:\n"
                "  %s folder volume.fat\n"
                "  %s music folder volume.fat\n"
                "  %s sign Locations.itdb Locations.itdb.cbk [16-hex-guid]\n"
                "  %s export volume.fat dest [overlay.n6ov]\n",
                argv[0], argv[0], argv[0], argv[0]);
        return 2;
    }
    if (nanolib_nano6_volume(argv[1], argv[2], error, sizeof error)) {
        fprintf(stderr, "%s\n", error);
        return 1;
    }
    return 0;
}
