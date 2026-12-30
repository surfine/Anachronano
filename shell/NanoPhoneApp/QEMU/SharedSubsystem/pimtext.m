/*
 * pimtext.m -- a text of iOS as the nano can show it, and what was changed in
 * it.
 *
 * The nano's apps have only the letters of ASCII, and little room.  A text of
 * iOS is shown there without accents, Chinese as pinyin, and cut if it is too
 * long.  So a changed text is never taken over as it is: only what is different
 * goes into iOS's own text, and all around it stays what it was.
 *
 * To know the place, each byte of what the nano has is followed: from what it
 * was to what it is now (match()), to its place in what iOS had then (View),
 * from there to what iOS has now, and in the end to the character that it was
 * made of (nano_splice()).
 *
 * MRC, iOS 5.1 APIs.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#import "pimtext.h"

#define S(x)        ((const char *)[(x).s bytes])
#define LEN(x)      ((int)[(x).s length])
#define AT(x, i)    (((const uint32_t *)[(x).at bytes])[i] & ~FILL)
#define FILLS(x, i) (((const uint32_t *)[(x).at bytes])[i] >> 31)
#define INTS(d)     ((const int32_t *)[(d) bytes])

#define DIFF_MAX    1200            /* bytes; more: all that is in between */
#define SURE        32              /* so much the same is no accident */

/* a long note: how it begins and how it ends, and there is room to write (the
 * app has 4,095 bytes) */
#define NOTE_FULL   3500
#define NOTE_HEAD   2400
#define NOTE_TAIL   1000

/* ---- a text as the nano can show it ------------------------------------ */

static BOOL is_han(uint32_t c)
{
    return (c >= 0x3400 && c < 0xa000) || (c >= 0xf900 && c < 0xfb00) ||
           (c >= 0x20000 && c < 0x30000);
}

/* one character (with its accents) in ASCII */
static NSString *ascii(NSString *c)
{
    static NSMutableDictionary *had;
    static NSDictionary *signs;
    NSMutableString *t;
    NSString *s;

    if (!had) {
        had = [[NSMutableDictionary alloc] init];
        signs = [[NSDictionary alloc] initWithObjectsAndKeys:
            @"\"", @"\u201c", @"\"", @"\u201d", @"\"", @"\u201e",
            @"\"", @"\u00ab", @"\"", @"\u00bb", @"\"", @"\u300c",
            @"\"", @"\u300d", @"\"", @"\u300e", @"\"", @"\u300f",
            @"\"", @"\u300a", @"\"", @"\u300b",
            @"'", @"\u2018", @"'", @"\u2019", @"'", @"\u201a",
            @"-", @"\u2013", @"-", @"\u2014", @"-", @"\u2011",
            @"-", @"\u2010", @"-", @"\u2212", @"-", @"\u00b7",
            @"-", @"\u30fb", @"*", @"\u2022", @"x", @"\u00d7",
            @"...", @"\u2026", @" ", @"\u00a0", @" ", @"\u3000",
            @", ", @"\uff0c", @", ", @"\u3001", @". ", @"\u3002",
            @"! ", @"\uff01", @"? ", @"\uff1f", @": ", @"\uff1a",
            @"; ", @"\uff1b", @" (", @"\uff08", @") ", @"\uff09",
            @"EUR", @"\u20ac", @"GBP", @"\u00a3", @"Y", @"\u00a5",
            @"Y", @"\uffe5", @"o", @"\u00b0", @"ss", @"\u00df",
            @"<-", @"\u2190", @"->", @"\u2192",
            @"\n", @"\u2028", @"\n", @"\u2029", @"o", @"\u00f8",
            @"O", @"\u00d8", @"ae", @"\u00e6", @"AE", @"\u00c6",
            @"oe", @"\u0153", @"OE", @"\u0152", @"l", @"\u0142",
            @"L", @"\u0141", @"d", @"\u0111", @"D", @"\u0110",
            @"d", @"\u00f0", @"th", @"\u00fe", @"i", @"\u0131", nil];
    }
    s = [signs objectForKey:c];
    if (s || (s = [had objectForKey:c])) {
        return s;
    }
    t = [[c mutableCopy] autorelease];
    CFStringTransform((CFMutableStringRef)t, NULL, kCFStringTransformToLatin,
                      false);
    CFStringTransform((CFMutableStringRef)t, NULL,
                      kCFStringTransformStripCombiningMarks, false);
    CFStringTransform((CFMutableStringRef)t, NULL,
                      kCFStringTransformFullwidthHalfwidth, false);
    for (NSUInteger i = [t length]; i-- > 0;) {
        unichar x = [t characterAtIndex:i];

        if (x < 0x20 || x > 0x7e) {
            [t deleteCharactersInRange:NSMakeRange(i, 1)];
        }
    }
    [had setObject:t forKey:c];
    return t;
}

/* and most of them are one character */
static const char *ascii_of(NSString *text, NSRange g, unichar c)
{
    static const char **page[256];
    const char **p = page[c >> 8];

    if (g.length > 1) {
        return [ascii([text substringWithRange:g]) UTF8String];
    }
    if (!p) {
        p = page[c >> 8] = calloc(256, sizeof(*p));
    }
    if (!p[c & 255]) {
        p[c & 255] = strdup([ascii([text substringWithRange:g]) UTF8String]);
    }
    return p[c & 255];
}

Shown nano_show(NSString *text, int max, int how, BOOL contact)
{
    Shown r = { [NSMutableData data], [NSMutableData data] };
    NSUInteger len = [text length], i = 0;
    BOOL word = NO, han = NO;       /* the last one was a letter; was Chinese */
    unichar *s = malloc((len + 1) * sizeof(*s));
    char out[256];                  /* what is not in r yet */
    uint32_t from[256], end;
    int k = 0, all = 0;

    [text getCharacters:s range:NSMakeRange(0, len)];
    s[len] = 0;
    while (i < len) {
        unichar c = s[i], next = s[i + 1];
        /* one that no mark can follow */
        NSRange g = (c < 0x300 || is_han(c)) &&
                    (next < 0x300 || is_han(next)) ? NSMakeRange(i, 1) :
                    [text rangeOfComposedCharacterSequenceAtIndex:i];
        char one[2] = { (char)c, 0 }, b[80] = "";
        BOOL part;                  /* a space before it */
        int n;

        if (c < 0x80 && g.length == 1) {
            if (c == '\r' && next == '\n') {
                i++;
                continue;
            }
            if (c == '\n' || c == '\r') {
                one[0] = how == LINES ? '\n' : contact ? '|' : ' ';
            } else if (c < 0x20 || c == 0x7f) {
                one[0] = ' ';
            } else if (c == '|' && contact) {
                one[0] = '/';       /* the app would make a new line of it */
            }
            part = han && isalnum(one[0]);
            strlcat(b, part ? " " : "", sizeof(b));
            strlcat(b, one, sizeof(b));
            han = NO;
        } else {
            const char *t = ascii_of(text, g, c);
            uint32_t u = CFStringIsSurrogateHighCharacter(c) && g.length > 1 ?
                         CFStringGetLongCharacterForSurrogatePair(c, next) : c;
            BOOL now = is_han(u) && *t;

            if (now && how == NAME) {
                t = [[[NSString stringWithUTF8String:t] capitalizedString]
                     UTF8String];
            }
            part = now ? word : han && isalnum(*t);
            strlcat(b, part ? " " : "", sizeof(b));
            strlcat(b, t, sizeof(b));
            if (how != LINES) {
                for (char *q = b; *q; q++) {
                    *q = *q == '\n' ? contact ? '|' : ' ' : *q;
                }
            }
            if (*t) {
                han = now;
            }
        }
        n = (int)strlen(b);
        if (n > max - all) {
            break;
        }
        all += n;
        if (k + n > (int)sizeof(out)) {
            [r.s appendBytes:out length:k];
            [r.at appendBytes:from length:k * 4];
            k = 0;
        }
        for (int j = 0; j < n; j++) {
            out[k] = b[j];
            from[k++] = (uint32_t)i | (part && !j ? FILL : 0);
        }
        if (n) {
            word = isalnum(b[n - 1]) != 0;
        }
        i = NSMaxRange(g);
    }
    free(s);
    end = (uint32_t)i;              /* where it was cut */
    [r.s appendBytes:out length:k];
    [r.at appendBytes:from length:k * 4];
    [r.at appendBytes:&end length:4];
    return r;
}

NSString *nano_shown(NSString *text, int max, int how, BOOL contact)
{
    return [[[NSString alloc] initWithData:nano_show(text, max, how, contact).s
                encoding:NSASCIIStringEncoding] autorelease];
}

NSString *nano_typed(NSString *s, BOOL contact)
{
    return contact ? [s stringByReplacingOccurrencesOfString:@"|"
                                                  withString:@"\n"] : s;
}

/* ---- what was changed in a text ---------------------------------------- */

static NSMutableData *none(int n)   /* n times -1 */
{
    NSMutableData *d = [NSMutableData dataWithLength:n * sizeof(int32_t)];

    memset([d mutableBytes], -1, [d length]);
    return d;
}

typedef struct Line {
    const char *s;
    int at, len, to;                /* to: the same one, of the others */
    int run, last;
} Line;

static int by_text(const void *p, const void *q)
{
    const Line *x = *(Line *const *)p, *y = *(Line *const *)q;

    return x->len != y->len ? x->len - y->len : memcmp(x->s, y->s, x->len);
}

/* the lines of s[at..end), and in *sorted by what they say */
static NSMutableData *lines_of(const char *s, int at, int end, Line ***sorted,
                               int *n)
{
    NSMutableData *d = [NSMutableData data];

    while (at < end) {
        const char *e = memchr(s + at, '\n', end - at);
        Line l = { s + at, at, e ? (int)(e - s) + 1 - at : end - at, -1, 0, 0 };

        [d appendBytes:&l length:sizeof(l)];
        at += l.len;
    }
    *n = (int)([d length] / sizeof(Line));
    *sorted = malloc((*n + 1) * sizeof(**sorted));
    for (int i = 0; i < *n; i++) {
        (*sorted)[i] = (Line *)[d mutableBytes] + i;
    }
    qsort(*sorted, *n, sizeof(**sorted), by_text);
    return d;
}

static NSMutableData *match(NSData *from, NSData *into, BOOL open, int *end);

/* from[h..na) and into[h..nb): the lines that are in both, once in each, and
 * in the same order part them; what is between two of these is matched for
 * itself.  Going by the letters alone, much that is gone at one place and much
 * that is new at another look alike, more than what is between them.  NO: there
 * are no such lines. */
static BOOL by_lines(NSData *from, NSData *into, int h, int na, int nb,
                     BOOL open, int32_t *to, int *end)
{
    int n, m, best = -1, pa = h, pb = h, e;
    Line **p, **q, *x, *y;
    NSMutableData *a = lines_of([from bytes], h, na, &p, &n),
                  *b = lines_of([into bytes], h, nb, &q, &m);
    NSMutableArray *way = [NSMutableArray array];

    x = [a mutableBytes];
    y = [b mutableBytes];
#define ONCE(v, i, n) ((!(i) || by_text(&v[i], &v[(i) - 1])) && \
                       ((i) + 1 == (n) || by_text(&v[i], &v[(i) + 1])))
    for (int i = 0, j = 0; i < n && j < m;) {
        int c = by_text(&p[i], &q[j]);

        if (!c && p[i]->len > 1 && ONCE(p, i, n) && ONCE(q, j, m)) {
            p[i]->to = (int)(q[j] - y);
        }
        i += c <= 0;
        j += c >= 0;
    }
#undef ONCE
    free(p);
    free(q);
    for (int i = 0; i < n; i++) {   /* the longest row of them */
        x[i].last = -1;
        for (int k = 0; k < i && x[i].to >= 0; k++) {
            if (x[k].to >= 0 && x[k].to < x[i].to && x[k].run > x[i].run) {
                x[i].run = x[k].run;
                x[i].last = k;
            }
        }
        x[i].run += x[i].to >= 0;
        if (x[i].to >= 0 && (best < 0 || x[i].run > x[best].run)) {
            best = i;
        }
    }
    if (best < 0) {
        return NO;
    }
    for (; best >= 0; best = x[best].last) {
        [way insertObject:[NSNumber numberWithInt:best] atIndex:0];
    }
    for (NSUInteger i = 0; i <= [way count]; i++) {
        const Line *l = i < [way count] ?
                        x + [[way objectAtIndex:i] intValue] : NULL;
        int ea = l ? l->at : na, eb = l ? y[l->to].at : nb;
        NSData *d = match([from subdataWithRange:NSMakeRange(pa, ea - pa)],
                          [into subdataWithRange:NSMakeRange(pb, eb - pb)],
                          open && !l, &e);

        for (int k = 0; k < ea - pa; k++) {
            int32_t is = ((const int32_t *)[d bytes])[k];

            to[pa + k] = is < 0 ? -1 : pb + is;
        }
        for (int k = 0; l && k < l->len; k++) {
            to[ea + k] = eb + k;
        }
        *end = open && !l ? pa + e : *end;
        pa = ea + (l ? l->len : 0);
        pb = eb + (l ? l->len : 0);
    }
    return YES;
}

/* For each byte of a its place in b, -1: it is gone; with the fewest changes
 * (Myers 1986), if they are not very many.  open: b was full and cut off, so
 * what a has from *end on may be there still.  Else that is a's end. */
static NSMutableData *match(NSData *from, NSData *into, BOOL open, int *end)
{
    const char *a = [from bytes], *b = [into bytes];
    int na = (int)[from length], nb = (int)[into length];
    int h = 0, t = 0, n, k, max;
    NSMutableData *map = none(na);
    int32_t *to = [map mutableBytes], *v, **had;

    *end = na;
    for (; h < na && h < nb && a[h] == b[h]; h++) {
        to[h] = h;
    }
    /* something was typed there, and has pushed out the end */
    for (int i = h; open && nb - i >= SURE; i++) {
        if (nb - i <= na - h && !memcmp(a + h, b + i, nb - i)) {
            for (int x = 0; i + x < nb; x++) {
                to[h + x] = i + x;
            }
            *end = h + nb - i;
            return map;
        }
    }
    for (; !open && t < na - h && t < nb - h &&
         a[na - 1 - t] == b[nb - 1 - t]; t++) {
        to[na - 1 - t] = nb - 1 - t;
    }
    n = na - h - t;
    k = nb - h - t;
    if (open) {
        *end = k ? na : h;
    }
    if (!n || !k || by_lines(from, into, h, na - t, nb - t, open, to, end)) {
        return map;
    }
    a += h;
    b += h;
    to += h;
    max = MIN(n + k, DIFF_MAX);
    v = calloc(2 * max + 3, sizeof(*v));
    had = calloc(max + 1, sizeof(*had));
    v += max + 1;                   /* v[g]: how far one comes in a with d
                                     * changes, g more of them gone than new */
    if (open) {
        *end = h;                   /* too much: nothing is thrown away that
                                     * may be there still */
    }
    for (int d = 0; d <= max; d++) {
        int g, x = 0;

        for (g = -d; g <= d; g += 2) {
            int y;

            x = g == -d || (g != d && v[g - 1] < v[g + 1]) ? v[g + 1] :
                v[g - 1] + 1;
            for (y = x - g; x < n && y < k && a[x] == b[y]; x++, y++) {
            }
            v[g] = x;
            if (y >= k && (open ? x <= n : x >= n)) {
                break;
            }
        }
        if (g > d) {
            had[d] = malloc((d + 1) * sizeof(*v));
            for (int i = 0; i <= d; i++) {
                had[d][i] = v[2 * i - d];
            }
            continue;
        }
        *end = open ? h + x : na;
        for (;; d--) {              /* and back */
            const int32_t *p = d ? had[d - 1] : NULL;
            BOOL gone = d && g != -d &&
                        (g == d || p[(g + d) / 2 - 1] >= p[(g + d) / 2]);
            int at = !d ? 0 : gone ? p[(g + d) / 2 - 1] + 1 : p[(g + d) / 2];

            while (x > at) {
                x--;
                to[x] = h + x - g;
            }
            if (!d) {
                break;
            }
            x -= gone;
            g += gone ? -1 : 1;
        }
        break;
    }
    for (int i = 0; i <= max; i++) {
        free(had[i]);
    }
    free(had);
    free(v - max - 1);
    return map;
}

/* l[c..e) belongs together: the letters of one character, or the "[...]".
 * When something new in the middle of it can just as well be before or behind
 * it, "c-hac-ha", it is. */
static void together(const char *l, const char *n, int32_t *to, int c, int e)
{
    int k = c, a, b;

    while (k + 1 < e && to[k] >= 0 && to[k + 1] == to[k] + 1) {
        k++;
    }
    a = k + 1 - c;
    b = e - k - 1;
    if (!b || to[k] < 0 || to[k + 1] < 0 || to[e - 1] != to[k + 1] + b - 1) {
        return;
    }
    if (!memcmp(n + to[k] + 1, l + k + 1, b)) {
        for (int i = 1; i <= b; i++) {
            to[k + i] = to[k] + i;
        }
    } else if (!memcmp(n + to[k + 1] - a, l + c, a)) {
        for (int i = 0; i < a; i++) {
            to[c + i] = to[k + 1] - a + i;
        }
    }
}

typedef struct Piece {              /* a[a0..a1) is b[b0..b1) now */
    int a0, a1, b0, b1;
    int e0, e1;                     /* with the others of the same change */
} Piece;

#define PIECES(d)   ((const Piece *)[(d) bytes])
#define COUNT(d)    ((int)([(d) length] / sizeof(Piece)))

/* What is different.  A few letters between two of them that happen to be the
 * same do not make two changes of one. */
static NSMutableData *pieces(NSData *map, int na, int nb)
{
    const int32_t *to = INTS(map);
    NSMutableData *all = [NSMutableData data];
    Piece *p;
    int n;

    for (int i = 0, j = 0; i < na || j < nb;) {
        Piece q = { i, i, j, j, 0, 0 };

        if (i < na && to[i] == j) {
            i++;
            j++;
            continue;
        }
        while (i < na && to[i] < 0) {
            i++;
        }
        j = i < na ? to[i] : nb;
        q.a1 = i;
        q.b1 = j;
        [all appendBytes:&q length:sizeof(q)];
    }
    p = [all mutableBytes];
    n = COUNT(all);
#define SIZE(p, q)  MAX((q).a1 - (p).a0, (q).b1 - (p).b0)
    for (int k = 0, l; k < n; k = l + 1) {
        for (l = k; l + 1 < n && p[l + 1].a0 - p[l].a1 <=
             MIN(SIZE(p[k], p[l]), SIZE(p[l + 1], p[l + 1])); l++) {
        }
        for (int i = k; i <= l; i++) {
            p[i].e0 = p[k].a0;
            p[i].e1 = p[l].a1;
        }
    }
#undef SIZE
    return all;
}

/* ---- the nano's text and iOS's ----------------------------------------- */

View nano_view_same(NSData *c)
{
    int n = (int)[c length];
    NSMutableData *d = none(n);
    int32_t *to = [d mutableBytes];
    View v = { c, d, 0, 0 };

    for (int i = 0; i < n; i++) {
        to[i] = i;
    }
    return v;
}

BOOL nano_view_is_same(View v, NSData *shown)
{
    return [shown isEqualToData:v.c] &&
           [v.to isEqualToData:nano_view_same(v.c).to];
}

/* a place to cut, not far from i: a line's, else a word's beginning */
static int cut_at(const char *s, int i, int step)
{
    for (int k = i; ABS(k - i) < 300; k += step) {
        if (s[k - 1] == '\n') {
            return k;
        }
    }
    for (int k = i; ABS(k - i) < 60; k += step) {
        if (s[k - 1] == ' ') {
            return k;
        }
    }
    return i;
}

View nano_view_long(NSData *c, NSData **shown)
{
    const char *s = [c bytes];
    int n = (int)[c length], h, t, len;
    NSMutableData *a, *d;
    int32_t *to;
    View v = { c, nil, 0, 0 };

    *shown = c;
    if (n <= NOTE_FULL) {
        return nano_view_same(c);
    }
    h = cut_at(s, NOTE_HEAD, -1);
    t = cut_at(s, n - NOTE_TAIL, 1);
    a = [NSMutableData dataWithBytes:s length:h];
    if (s[h - 1] != '\n') {
        [a appendBytes:"\n" length:1];
    }
    [a appendBytes:"[...]\n" length:6];
    v.m0 = h;
    v.m1 = (int)[a length];
    [a appendBytes:s + t length:n - t];
    len = (int)[a length];
    d = none(len);
    to = [d mutableBytes];
    for (int i = 0; i < len; i++) {
        to[i] = i < h ? i : i < v.m1 ? -1 : i - v.m1 + t;
    }
    v.to = d;
    *shown = a;
    return v;
}

BOOL nano_view_whole(View v)
{
    int n = (int)([v.to length] / sizeof(int32_t)), nc = (int)[v.c length];
    int a = -1, c = -1;             /* the last one that is there */

    for (int i = 0; i <= n; i++) {
        int at = i < n ? INTS(v.to)[i] : nc;

        if (at < 0) {
            continue;
        }
        for (int k = c + 1; k < at; k++) {
            if (!isspace(((uint8_t *)[v.c bytes])[k]) &&
                !(v.m1 > v.m0 && v.m0 > a && v.m1 <= i)) {
                return NO;
            }
        }
        a = i;
        c = at;
    }
    return YES;
}

/* What the nano has changed, as changes of iOS's text.  kept: where the bytes
 * of `was` are now; place: that of the bytes of `now` in iOS's text. */
static NSMutableData *through(NSData *all, NSData *kept, View v, int32_t *place)
{
    const int32_t *to = INTS(v.to), *k = INTS(kept);
    int na = (int)([v.to length] / sizeof(*to)), nc = (int)[v.c length];
    NSMutableData *out = [NSMutableData data];
    const Piece *p = PIECES(all);
    Piece *o;
    int n = COUNT(all);

    for (int a = 0; a < na; a++) {
        if (k[a] >= 0) {
            place[k[a]] = to[a];
        }
    }
    for (int i = 0; i < n; i++) {
        Piece q = p[i];
        int first = COUNT(out), a = q.a0 - 1, c = -1;

        for (int x = q.a0; x < q.a1;) {
            Piece r = { to[x], to[x], q.b1, q.b1, q.e0, q.e1 };

            if (to[x++] < 0) {
                continue;
            }
            for (r.a1++; x < q.a1 && to[x] == r.a1; x++, r.a1++) {
            }
            r.b0 = COUNT(out) == first ? q.b0 : q.b1;
            [out appendBytes:&r length:sizeof(r)];
        }
        if (COUNT(out) > first || q.b0 == q.b1) {
            continue;
        }
        /* Only something new.  What is right before it and iOS has thrown
         * away, a space at the end, counts now. */
#define MARK(a)     (v.m0 <= (a) && (a) < v.m1)
        for (; a >= 0 && to[a] < 0 && !MARK(a) && k[a] == q.b0 - 1; a--) {
            q.b0--;
        }
        for (; a >= 0 && to[a] < 0 && !MARK(a); a--) {
        }
        if (a >= 0 && to[a] >= 0) {
            c = to[a] + 1;
        } else {                    /* it begins with that, or the "[...]" */
            BOOL mark = a >= 0;

            for (a = q.a1; a < na && to[a] < 0; a++) {
            }
            c = a < na ? to[a] : mark ? nc : 0;
        }
#undef MARK
        q.a0 = q.a1 = c;
        [out appendBytes:&q length:sizeof(q)];
    }
    /* how far a change reaches in iOS's text */
    o = [out mutableBytes];
    n = COUNT(out);
    for (int i = 0, l; i < n; i = l + 1) {
        int e0 = o[i].e0, e1 = o[i].e1;

        for (l = i; l + 1 < n && o[l + 1].e0 == e0 && o[l + 1].e1 == e1; l++) {
        }
        for (int x = i; x <= l; x++) {
            o[x].e0 = o[i].a0;
            o[x].e1 = o[l].a1;
        }
    }
    return out;
}

BOOL nano_merge(NSData *was, NSData *now, View v, NSData *cur, int max,
                Merged *out)
{
    int nb = (int)[now length], nc = (int)[v.c length], end, all;
    int na = (int)([v.to length] / sizeof(int32_t));
    NSMutableData *area = [NSMutableData dataWithData:was];
    NSMutableData *place = none(nb), *in_now, *in_c = none(nc),
                  *in_cur = none((int)[cur length]), *twin = none(nb),
                  *r = [NSMutableData data];
    NSMutableData *kept;
    NSData *his = match(v.c, cur, NO, &all), *mp,
           *hp = pieces(his, nc, (int)[cur length]);
    const Piece *m, *h = PIECES(hp), *me, *he = h + COUNT(hp);
    const char *c = [v.c bytes];
    int32_t *rn, *rd = [in_cur mutableBytes], *rc = [in_c mutableBytes],
            *tw = [twin mutableBytes];
    int i = 0;
    BOOL here = NO;                 /* iOS has something new right here */

    for (int x = (int)[was length]; x < na; x++) {
        [area appendBytes:c + INTS(v.to)[x] length:1];
    }
    kept = match(area, now, nb >= max, &end);
    if (v.m1 > v.m0) {
        together([area bytes], [now bytes], [kept mutableBytes], v.m0, v.m1);
    }
    mp = through(pieces(kept, end, nb), kept, v, [place mutableBytes]);
    m = PIECES(mp);
    me = m + COUNT(mp);
    in_now = none(nb + na - end);
    rn = [in_now mutableBytes];
    for (;;) {
        const Piece *t = m < me ? m : NULL;
        BOOL mine = h == he;
        int to;

        if (t && h < he) {
            if (m->a0 == h->a0 && m->a1 == h->a1 &&
                m->b1 - m->b0 == h->b1 - h->b0 &&
                !memcmp((char *)[now bytes] + m->b0,
                        (char *)[cur bytes] + h->b0, m->b1 - m->b0)) {
                for (int x = 0; x < m->b1 - m->b0; x++) {
                    tw[m->b0 + x] = h->b0 + x;      /* the same in both */
                }
                m++;
                continue;
            }
            if (m->e0 < h->e1 && h->e0 < m->e1) {
                return NO;
            }
            mine = m->a0 < h->a0 || (m->a0 == h->a0 && m->a0 == m->a1 &&
                                     h->a0 < h->a1);
        }
        t = mine ? t : h;
        for (to = t ? t->a0 : nc; i < to; i++) {
            rc[i] = (int32_t)[r length];
            [r appendBytes:c + i length:1];
            here = NO;
        }
        if (!t) {
            break;
        }
        if (mine) {
            const char *b = (char *)[now bytes] + t->b0;

            /* both at the end of a line: iOS's, then the nano's, a line each */
            if (here && t->a0 == t->a1 && *b != '\n' &&
                (i == nc || c[i] == '\n') &&
                ((char *)[r bytes])[[r length] - 1] != '\n') {
                [r appendBytes:"\n" length:1];
            }
            for (int x = t->b0; x < t->b1; x++) {
                rn[x] = (int32_t)[r length] + x - t->b0;
            }
            [r appendBytes:b length:t->b1 - t->b0];
            here = NO;
            m++;
        } else {
            for (int x = t->b0; x < t->b1; x++) {
                rd[x] = (int32_t)[r length] + x - t->b0;
            }
            [r appendBytes:(char *)[cur bytes] + t->b0 length:t->b1 - t->b0];
            here = t->a0 == t->a1;
            h++;
        }
        i = MAX(i, t->a1);
    }
    for (int x = 0; x < nc; x++) {
        if (INTS(his)[x] >= 0) {
            rd[INTS(his)[x]] = rc[x];
        }
    }
    for (int x = 0; x < nb; x++) {
        int at = INTS(place)[x];

        if (rn[x] < 0) {
            rn[x] = tw[x] >= 0 ? rd[tw[x]] : at >= 0 ? rc[at] : -1;
        }
    }
    for (int x = end; x < na; x++) {
        rn[nb + x - end] = INTS(v.to)[x] < 0 ? -1 : rc[INTS(v.to)[x]];
    }
    out->text = r;
    out->cur = in_cur;
    out->now = in_now;
    out->n = nb;
    out->m0 = out->m1 = 0;
    for (int x = v.m0; x < v.m1; x++) {
        int at = INTS(kept)[x];

        if (at >= 0) {
            out->m0 = out->m1 ? out->m0 : at;
            out->m1 = at + 1;
        }
    }
    return YES;
}

/* the text without its spaces; at: where the bytes are from */
static NSData *letters(NSData *d, NSMutableData *at)
{
    NSMutableData *r = [NSMutableData data];

    for (int32_t i = 0; i < (int32_t)[d length]; i++) {
        if (((char *)[d bytes])[i] != ' ') {
            [r appendBytes:(char *)[d bytes] + i length:1];
            [at appendBytes:&i length:sizeof(i)];
        }
    }
    return r;
}

/* Afterwards, when iOS has made c of it.  Only a space may be another: those
 * between Chinese characters come and go with them, and one at the end may
 * have been thrown away. */
View nano_view_after(Merged m, NSData *c)
{
    int n = (int)([m.now length] / sizeof(int32_t)), nr = (int)[m.text length];
    int nc = (int)[c length], end, last = -1;
    NSMutableData *a0 = [NSMutableData data], *b0 = [NSMutableData data];
    NSData *a = letters(m.text, a0), *b = letters(c, b0),
           *map = match(a, b, NO, &end);
    NSMutableData *to = none(nr);
    int32_t *t = [to mutableBytes];
    NSMutableData *d = [NSMutableData data];
    View v = { c, d, m.m0, m.m1 };

    for (int i = 0; i < (int)[a length]; i++) {
        if (INTS(map)[i] >= 0) {
            t[INTS(a0)[i]] = INTS(b0)[INTS(map)[i]];
        }
    }
    for (int i = 0; i < nr; i++) {
        if (t[i] < 0 && ((char *)[m.text bytes])[i] == ' ' && last + 1 < nc &&
            ((char *)[c bytes])[last + 1] == ' ') {
            t[i] = last + 1;
        }
        last = MAX(last, t[i]);
    }
    for (int i = 0; i < n; i++) {
        int32_t at = INTS(m.now)[i];

        at = at < 0 ? -1 : t[at];
        if (at >= 0 || i < m.n) {
            [d appendBytes:&at length:sizeof(at)];
        }
    }
    return v;
}

/* ---- and iOS's own text ------------------------------------------------ */

static BOOL han_at(NSString *text, NSUInteger i)
{
    unichar c = [text characterAtIndex:i];

    return is_han(CFStringIsSurrogateHighCharacter(c) && i + 1 < [text length] ?
                  CFStringGetLongCharacterForSurrogatePair(c,
                      [text characterAtIndex:i + 1]) : c);
}

/* A character stays if all its letters do, and with it what is behind it and
 * cannot be shown.  end: see match(). */
static NSString *splice(NSString *text, Shown was, NSData *now, NSData *map,
                        int end, BOOL contact)
{
    int nl = (int)[now length], j = 0, i, e;
    const char *n = [now bytes];
    int32_t *to = [[[map mutableCopy] autorelease] mutableBytes];
    NSMutableData *a = [NSMutableData dataWithLength:nl + 1],
                  *b = [NSMutableData dataWithLength:LEN(was) + 1];
    char *from = [a mutableBytes];  /* 1 iOS's, 2 a Chinese one, else typed */
    char *stay = [b mutableBytes];  /* the character that begins here */
    NSMutableString *out = [NSMutableString stringWithString:
                            [text substringToIndex:AT(was, 0)]];
    NSRange behind = { 0, 0 };      /* the last one that is gone */
    BOOL any = NO;

    for (i = 0; i < end; i = e) {
        int c = i + (int)FILLS(was, i);

        for (e = i + 1; e < LEN(was) && AT(was, e) == AT(was, i); e++) {
        }
        if (e <= end) {
            together([was.s bytes], n, to, c, e);
        }
        stay[i] = c < end && to[c] >= 0;
        for (e = i + 1; e < LEN(was) && AT(was, e) == AT(was, i); e++) {
            stay[i] = stay[i] && (e <= c ||
                                  (e < end && to[e] == to[e - 1] + 1) ||
                                  (e >= end && to[end - 1] == nl - 1));
        }
        for (; stay[i] && c < MIN(e, end); c++) {
            from[to[c]] = 1 + han_at(text, AT(was, i));
        }
    }
    for (i = 0; ; i = e) {
        int c = i < end ? i + (int)FILLS(was, i) : 0;
        int at = i < end ? to[c] : nl;

        for (e = i + 1; i < end && e < LEN(was) && AT(was, e) == AT(was, i);
             e++) {
        }
        if (i < end && !stay[i]) {
            behind.location = NSMaxRange([text
                rangeOfComposedCharacterSequenceAtIndex:AT(was, i)]);
            behind.length = MAX(AT(was, e), behind.location) - behind.location;
            continue;
        }
        if (at > j) {
            char *s = malloc(at - j);
            int l = 0;
            NSString *t;

            for (; j < at; j++) {
                /* what parts a Chinese character from its neighbour comes by
                 * itself */
                if (n[j] != ' ' || !j || j + 1 == nl ||
                    !((from[j + 1] == 2 && isalnum((uint8_t)n[j - 1])) ||
                      (from[j - 1] == 2 && isalnum((uint8_t)n[j + 1])))) {
                    s[l++] = n[j];
                }
            }
            t = [[NSString alloc] initWithBytes:s length:l
                                       encoding:NSUTF8StringEncoding];
            [out appendString:t ? nano_typed(t, contact) : @""];
            [t release];
            free(s);
        }
        if (behind.length && (i < end || any)) {
            [out appendString:[text substringWithRange:behind]];
        }
        behind.length = 0;
        if (i >= end) {
            break;
        }
        any = YES;
        [out appendString:[text substringWithRange:
            NSMakeRange(AT(was, i), AT(was, e) - AT(was, i))]];
        j = at + MIN(e, end) - c;
    }
    [out appendString:[text substringFromIndex:AT(was, MIN(i, LEN(was)))]];
    return out;
}

NSString *nano_splice(NSString *text, Shown was, NSData *now, NSData *to,
                      BOOL contact)
{
    return splice(text, was, now, to, LEN(was), contact);
}

NSString *nano_change(NSString *text, Shown was, NSData *now, int max,
                      BOOL contact)
{
    int end;
    NSData *to = match(was.s, now, (int)[now length] >= max, &end);

    return splice(text, was, now, to, end, contact);
}

/* how many bytes are in one of them only */
static int unlike(NSString *x, NSString *y)
{
    NSData *a = [x dataUsingEncoding:NSUTF8StringEncoding],
           *b = [y dataUsingEncoding:NSUTF8StringEncoding];
    int end, n = (int)([a length] + [b length]);
    const int32_t *to = [match(a, b, NO, &end) bytes];

    for (int i = 0; i < (int)[a length]; i++) {
        n -= to[i] >= 0 ? 2 : 0;
    }
    return n;
}

BOOL nano_nearer(NSString *text, NSString *a, NSString *b)
{
    return unlike(text, a) < unlike(text, b);
}

/* ---- a text that is made of parts -------------------------------------- */

#define WORDS_MAX   64

typedef struct Word {
    NSRange at;
    int part;                       /* -1: of none */
    unichar gap;                    /* what is before it */
} Word;

/* a Chinese character is one by itself */
static int words_of(NSString *s, Word *w)
{
    NSUInteger i = 0, len = [s length], from;
    unichar gap = 0;
    int n = 0;

    while (i < len) {
        unichar c = [s characterAtIndex:i];

        if (isspace(c & 0xff80 ? 'x' : c)) {
            gap = c == '\n' || gap == '\n' ? '\n' : ' ';
            i++;
            continue;
        }
        if (n == WORDS_MAX) {
            return -1;
        }
        from = i;
        do {
            i += CFStringIsSurrogateHighCharacter([s characterAtIndex:i]) ?
                 2 : 1;
        } while (!han_at(s, from) && i < len && !han_at(s, i) &&
                 !isspace([s characterAtIndex:i] & 0xff80 ? 'x' :
                          [s characterAtIndex:i]));
        i = MIN(i, len);
        w[n].at = NSMakeRange(from, i - from);
        w[n].part = -1;
        w[n++].gap = gap;
        gap = 0;
    }
    return n;
}

/* a[0..na) has become b[0..nb), all of them other words */
static void share(const Word *a, int na, Word *b, int nb, int before, int after,
                  int main)
{
    int of[WORDS_MAX], count[WORDS_MAX], n = 0, best = 0, rest, k = 0;

    for (int i = 0; i < na; i++) {
        if (a[i].part < 0) {
            continue;
        }
        if (!n || of[n - 1] != a[i].part) {
            of[n] = a[i].part;
            count[n++] = 0;
        }
        count[n - 1]++;
    }
    if (!n) {                       /* something new */
        of[0] = before == main || after == main ? main : before >= 0 ? before :
                after >= 0 ? after : main;
        n = 1;
        count[0] = 0;
    }
    /* one has as many words as it needs, the others as many as before */
    for (int i = 0; i < n; i++) {
        if (of[i] == main || (of[best] != main && count[i] > count[best])) {
            best = i;
        }
    }
    rest = nb;
    for (int i = 0; i < n; i++) {
        rest -= i == best ? 0 : count[i];
    }
    for (int i = 0; i < n; i++) {
        for (int c = rest <= 0 ? i == best ? nb : 0 : i == best ? rest :
             count[i]; c > 0; c--) {
            b[k++].part = of[i];
        }
    }
}

static void align(NSString *was, const Word *a, int na, NSString *now, Word *b,
                  int nb, int main)
{
    static int same[WORDS_MAX + 1][WORDS_MAX + 1];  /* from there on */
    int i, j;

#define SAME(i, j)  [[was substringWithRange:a[i].at] isEqualToString: \
                     [now substringWithRange:b[j].at]]
    memset(same, 0, sizeof(same));
    for (i = na - 1; i >= 0; i--) {
        for (j = nb - 1; j >= 0; j--) {
            same[i][j] = SAME(i, j) ? same[i + 1][j + 1] + 1 :
                         MAX(same[i + 1][j], same[i][j + 1]);
        }
    }
    for (i = j = 0; i < na || j < nb; i++, j++) {
        int i0 = i, j0 = j;

        while (i < na && j < nb && !SAME(i, j)) {
            if (same[i + 1][j] >= same[i][j + 1]) {
                i++;
            } else {
                j++;
            }
        }
        if (i == na || j == nb) {
            i = na;
            j = nb;
        }
        if (j > j0) {
            share(a + i0, i - i0, b + j0, j - j0, i0 ? a[i0 - 1].part : -1,
                  i < na ? a[i].part : -1, main);
        }
        if (i == na) {
            break;
        }
        b[j].part = a[i].part;
    }
#undef SAME
}

NSArray *nano_parts(NSArray *parts, NSString *was, NSString *now, int main)
{
    Word a[WORDS_MAX], b[WORDS_MAX];
    int na = words_of(was, a), nb = words_of(now, b), la = 1, lb = 1;
    NSMutableIndexSet *used = [NSMutableIndexSet indexSet];
    NSMutableArray *left = [NSMutableArray array],
                   *out = [NSMutableArray array];

    if (na < 0 || nb < 0) {
        return nil;
    }
    for (NSUInteger i = 0; i < [parts count]; i++) {
        [left addObject:[NSNumber numberWithInt:(int)i]];
        [out addObject:[NSMutableString string]];
    }
    [left sortUsingComparator:^NSComparisonResult(id x, id y) {
        NSUInteger p = [[parts objectAtIndex:[x intValue]] length],
                   q = [[parts objectAtIndex:[y intValue]] length];

        return p > q ? NSOrderedAscending : p < q ? NSOrderedDescending :
               NSOrderedSame;       /* the longest one first */
    }];
    for (NSNumber *k in left) {
        NSString *s = [parts objectAtIndex:[k intValue]];
        NSRange r = { 0, 0 }, in = { 0, [was length] };

        if (![s length]) {
            break;
        }
        for (;;) {
            r = [was rangeOfString:s options:NSLiteralSearch range:in];
            if (!r.length || ![used intersectsIndexesInRange:r]) {
                break;
            }
            in = NSMakeRange(r.location + 1, [was length] - r.location - 1);
        }
        if (!r.length) {
            return nil;             /* it is not written as it is */
        }
        [used addIndexesInRange:r];
        for (int i = 0; i < na; i++) {
            if (NSIntersectionRange(a[i].at, r).length) {
                a[i].part = [k intValue];
            }
        }
    }
    for (int i = 1; i < na; i++) {
        la += a[i].gap == '\n';
    }
    for (int i = 1; i < nb; i++) {
        lb += b[i].gap == '\n';
    }
    if (la == lb) {                 /* line by line */
        for (int i = 0, j = 0, x, y; i < na || j < nb; i = x, j = y) {
            for (x = i + (i < na); x < na && a[x].gap != '\n'; x++) {
            }
            for (y = j + (j < nb); y < nb && b[y].gap != '\n'; y++) {
            }
            align(was, a + i, x - i, now, b + j, y - j, main);
        }
    } else {
        align(was, a, na, now, b, nb, main);
    }
    for (int i = 0; i < nb; i++) {
        NSMutableString *s = b[i].part < 0 ? nil :
                             [out objectAtIndex:b[i].part];

        if ([s length] && b[i].gap) {
            [s appendFormat:@"%C", b[i].gap];
        }
        [s appendString:[now substringWithRange:b[i].at]];
    }
    return out;
}
