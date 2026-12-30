/* ns_util.c — ids, sort keys, small string helpers. Must match nanodb.py exactly
 * where it matters (pids, sort order), so the two tools produce the same library. */
#include "ns.h"
#include "ns_sha1.h"
#include <string.h>
#include <stdarg.h>

int64_t ns_pid(const char *a, const char *b, const char *c)
{
    ns_sha1 s; ns_sha1_init(&s);
    ns_sha1_update(&s, a, strlen(a));
    ns_sha1_update(&s, "\x1f", 1);
    ns_sha1_update(&s, b, strlen(b));
    if (c) { ns_sha1_update(&s, "\x1f", 1); ns_sha1_update(&s, c, strlen(c)); }
    uint8_t d[20]; ns_sha1_final(&s, d);
    uint64_t v = 0;
    for (int i = 7; i >= 0; i--) v = (v << 8) | d[i];      /* little-endian int64, like struct '<q' */
    int64_t r = (int64_t)v;
    return r ? r : 1;
}
int64_t ns_pid2(const char *a, const char *b) { return ns_pid(a, b, NULL); }

/* Casefold ASCII, strip a few combining-accent forms of Latin-1 (NFKD-ish for the common
 * cases), and drop leading articles — mirrors nanodb.sort_key() closely enough that the
 * resulting ranks agree for Latin-script libraries. */
static const struct { const char *from; char to; } s_fold[] = {
    {"\xc3\xa0",'a'},{"\xc3\xa1",'a'},{"\xc3\xa2",'a'},{"\xc3\xa3",'a'},{"\xc3\xa4",'a'},{"\xc3\xa5",'a'},
    {"\xc3\x80",'a'},{"\xc3\x81",'a'},{"\xc3\x82",'a'},{"\xc3\x83",'a'},{"\xc3\x84",'a'},{"\xc3\x85",'a'},
    {"\xc3\xa8",'e'},{"\xc3\xa9",'e'},{"\xc3\xaa",'e'},{"\xc3\xab",'e'},{"\xc3\x88",'e'},{"\xc3\x89",'e'},{"\xc3\x8a",'e'},{"\xc3\x8b",'e'},
    {"\xc3\xac",'i'},{"\xc3\xad",'i'},{"\xc3\xae",'i'},{"\xc3\xaf",'i'},{"\xc3\x8c",'i'},{"\xc3\x8d",'i'},{"\xc3\x8e",'i'},{"\xc3\x8f",'i'},
    {"\xc3\xb2",'o'},{"\xc3\xb3",'o'},{"\xc3\xb4",'o'},{"\xc3\xb5",'o'},{"\xc3\xb6",'o'},{"\xc3\x92",'o'},{"\xc3\x93",'o'},{"\xc3\x94",'o'},{"\xc3\x95",'o'},{"\xc3\x96",'o'},
    {"\xc3\xb9",'u'},{"\xc3\xba",'u'},{"\xc3\xbb",'u'},{"\xc3\xbc",'u'},{"\xc3\x99",'u'},{"\xc3\x9a",'u'},{"\xc3\x9b",'u'},{"\xc3\x9c",'u'},
    {"\xc3\xb1",'n'},{"\xc3\x91",'n'},{"\xc3\xa7",'c'},{"\xc3\x87",'c'},{"\xc3\xbd",'y'},{"\xc3\xbf",'y'},
};

void ns_sort_key(const char *s, char *out, size_t cap)
{
    size_t o = 0;
    while (*s && o + 1 < cap) {
        bool done = false;
        if ((unsigned char)*s >= 0x80) {
            for (size_t i = 0; i < sizeof s_fold / sizeof s_fold[0]; i++) {
                size_t l = strlen(s_fold[i].from);
                if (strncmp(s, s_fold[i].from, l) == 0) { out[o++] = s_fold[i].to; s += l; done = true; break; }
            }
        }
        if (!done) {
            char c = *s++;
            if (c >= 'A' && c <= 'Z') c = (char)(c + 32);
            out[o++] = c;
        }
    }
    out[o] = 0;
    static const char *arts[] = {"the ", "a ", "an ", "el ", "la ", "los ", "las "};
    for (size_t i = 0; i < sizeof arts / sizeof arts[0]; i++) {
        size_t l = strlen(arts[i]);
        if (strncmp(out, arts[i], l) == 0) { memmove(out, out + l, strlen(out + l) + 1); break; }
    }
}

void ns_strlcpy(char *dst, const char *src, size_t cap)
{
    if (!cap) return;
    size_t n = strlen(src);
    if (n >= cap) n = cap - 1;
    memcpy(dst, src, n);
    dst[n] = 0;
}
int ns_atoi(const char *s)
{
    int v = 0, neg = 0;
    while (*s == ' ') s++;
    if (*s == '-') { neg = 1; s++; }
    while (*s >= '0' && *s <= '9') v = v * 10 + (*s++ - '0');
    return neg ? -v : v;
}
char *ns_itoa(char *buf, int64_t v)
{
    char t[24]; int n = 0; bool neg = v < 0;
    uint64_t u = neg ? (uint64_t)(-(v + 1)) + 1 : (uint64_t)v;
    do { t[n++] = (char)('0' + u % 10); u /= 10; } while (u);
    char *o = buf;
    if (neg) *o++ = '-';
    while (n) *o++ = t[--n];
    *o = 0;
    return buf;
}
bool ns_ends_with_ci(const char *s, const char *suffix)
{
    size_t n = strlen(s), m = strlen(suffix);
    if (m > n) return false;
    for (size_t i = 0; i < m; i++) {
        char a = s[n - m + i], b = suffix[i];
        if (a >= 'A' && a <= 'Z') a = (char)(a + 32);
        if (b >= 'A' && b <= 'Z') b = (char)(b + 32);
        if (a != b) return false;
    }
    return true;
}

/* ---- tiny printf: %s %d %u %x %c %% and %lld/%llu (no width/precision) ---- */
int ns_vformat(char *out, size_t cap, const char *fmt, va_list ap)
{
    size_t o = 0;
    #define PUTC(ch) do { if (o + 1 < cap) out[o] = (ch); o++; } while (0)
    #define PUTS(str) do { for (const char *q_ = (str); *q_; q_++) PUTC(*q_); } while (0)
    for (const char *p = fmt; *p; p++) {
        if (*p != '%') { PUTC(*p); continue; }
        p++;
        int ll = 0; while (*p == 'l') { ll++; p++; }
        char nb[24];
        switch (*p) {
        case 's': { const char *s = va_arg(ap, const char *); PUTS(s ? s : "(null)"); break; }
        case 'c': PUTC((char)va_arg(ap, int)); break;
        case 'd': PUTS(ns_itoa(nb, ll >= 2 ? va_arg(ap, long long) : (int64_t)va_arg(ap, int))); break;
        case 'u': PUTS(ns_itoa(nb, ll >= 2 ? (int64_t)va_arg(ap, unsigned long long) : (int64_t)va_arg(ap, unsigned))); break;
        case 'x': { unsigned long long v = ll >= 2 ? va_arg(ap, unsigned long long) : va_arg(ap, unsigned); int n = 0; char t[20];
                    do { int d = (int)(v & 15); t[n++] = (char)(d < 10 ? '0' + d : 'a' + d - 10); v >>= 4; } while (v);
                    while (n) PUTC(t[--n]); break; }
        case '%': PUTC('%'); break;
        case 0: p--; break;
        default: PUTC('%'); PUTC(*p); break;
        }
    }
    if (cap) out[o < cap ? o : cap - 1] = 0;
    return (int)o;
    #undef PUTC
    #undef PUTS
}
int ns_hexval(char c) { return c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : c >= 'A' && c <= 'F' ? c - 'A' + 10 : 0; }
