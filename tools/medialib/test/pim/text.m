// SPDX-License-Identifier: MIT
/*
 * text.m -- random tests of ios/pimtext.m: a text of iOS's, the text area of
 * an app on the nano that shows it in ASCII, and changes of both.
 *
 *   text.run FROM TO SIZE MAX     the seeds FROM..TO, texts of about SIZE
 *                                 words, and the app writes MAX bytes at most
 *
 * What is typed on the nano are capitals that stand nowhere else, iOS adds
 * digits and #%&@: so each one's own can be told from the other's.
 */
#import "pimtext.h"

#define TYPED   "QXJKVWYFGHN"
#define ADDED   "#%&@23456789"
#define BIG     100000              /* a MAX that is never reached */

static unsigned seed_now;
static int bad, checks;

static int rnd(int n)
{
    seed_now = seed_now * 1103515245u + 12345u;
    return (int)((seed_now >> 8) % (unsigned)n);
}

static NSString *text_of(NSData *d)
{
    return [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding]
            autorelease];
}

static void same(NSString *a, NSString *b, NSString *where, NSString *what)
{
    checks++;
    if (![a isEqualToString:b] && bad++ < 6) {
        printf("WRONG %s\n%s\n is   %s\n want %s\n", [what UTF8String],
               [where UTF8String], [a UTF8String], [b UTF8String]);
    }
}

static void number(int a, int b, NSString *where, NSString *what)
{
    same([NSString stringWithFormat:@"%d", a],
         [NSString stringWithFormat:@"%d", b], where, what);
}

static BOOL one_of(unichar c, const char *s)
{
    return c && c < 128 && strchr(s, c);
}

enum { HIS_TYPING, IOS_CHANGE, IOS_OLD, NOT_TYPED, ALL_LETTERS };

static NSString *only(NSString *s, int what)
{
    NSMutableString *o = [NSMutableString string];

    for (NSUInteger i = 0; i < [s length]; i++) {
        unichar c = [s characterAtIndex:i];
        BOOL t = one_of(c, TYPED), space = c == ' ' || c == '\n';

        if (what == HIS_TYPING ? t : what == IOS_CHANGE ? one_of(c, ADDED) :
            what == IOS_OLD ? !t && c != ' ' : what == NOT_TYPED ?
            !t && !space : !space) {
            [o appendFormat:@"%C", c];
        }
    }
    return o;
}

static NSString *some_text(int words)
{
    static NSString *const w[] = { @"tea ", @"茶", @"Zürich ", @"a b ",
        @"王小明", @"x", @"\n", @"。", @"😀", @"é", @"long word ", @"，",
        @"\n\n", @"東京 ", @"Привет ", @"1", @" " };
    NSMutableString *s = [NSMutableString string];

    while (words-- > 0) {
        [s appendString:w[rnd(sizeof(w) / sizeof(*w))]];
    }
    return s;
}

static NSString *some_typing(void)
{
    char s[4];
    int n = 1 + rnd(3);

    for (int i = 0; i < n; i++) {
        s[i] = TYPED[rnd(sizeof(TYPED) - 1)];
    }
    s[n] = 0;
    if (n == 3 && !rnd(3)) {
        s[1] = ' ';
    }
    return [NSString stringWithUTF8String:s];
}

/* Not in the middle of a word: a letter typed into "xiao" replaces the
 * character, as it should. */
static BOOL between(NSString *s, int at)
{
    unichar c = at ? [s characterAtIndex:at - 1] : ' ';

    return at == (int)[s length] || c == ' ' || c == '\n' ||
           one_of(c, TYPED);
}

/* the nano's app, and what this knows of it */
static struct {
    NSMutableString *area;
    NSData *was;                    /* what it has read or written */
    View v;
    NSString *middle;               /* what "[...]" stands for */
    int mark;                       /* its length */
} app;

static void app_open(NSString *ios)
{
    app.v = nano_view_long(nano_show(ios, INT_MAX, LINES, NO).s, &app.was);
    app.area = [NSMutableString stringWithString:text_of(app.was)];
    app.mark = app.v.m1 - app.v.m0;
    app.middle = !app.mark ? nil : text_of([app.v.c subdataWithRange:
        NSMakeRange(app.v.m0, ((int *)[app.v.to bytes])[app.v.m1] -
                    app.v.m0)]);
}

/* letters of iOS's text that the nano has not */
static int hidden(View v)
{
    int nc = (int)[v.c length], h = 0;
    char *has = calloc(nc + 1, 1);

    for (int i = 0; i < (int)([v.to length] / 4); i++) {
        if (((int *)[v.to bytes])[i] >= 0) {
            has[((int *)[v.to bytes])[i]] = 1;
        }
    }
    for (int i = 0; i < nc; i++) {
        h += !has[i] && !isspace(((char *)[v.c bytes])[i]);
    }
    free(has);
    return h;
}

/* the places of the nano's bytes: in order, the same letter, and all of them */
static void check_view(View v, NSData *now, BOOL ios_too, NSString *where)
{
    const int32_t *p = [v.to bytes];
    const char *n = [now bytes], *c = [v.c bytes];
    int last = -1, without = 0;

    if ([v.to length] / 4 < [now length]) {
        same(@"short", @"", where, @"the places");
        return;
    }
    for (int i = 0; i < (int)[now length]; i++) {
        if (p[i] < 0) {
            without += (i < v.m0 || i >= v.m1) && n[i] != ' ';
            continue;
        }
        checks++;
        if (p[i] <= last || n[i] != c[p[i]]) {
            same(@"not in order", @"", where, @"the places");
            return;
        }
        last = p[i];
    }
    if (!ios_too) {
        number(without, 0, where, @"letters of the nano's without a place");
    }
}

/* one letter or a few, or some deleted; what was typed is added to `typed` */
static int app_change(int max, NSMutableArray *typed)
{
    int len = (int)[app.area length], at = rnd(3) ? rnd(len + 1) : len, n;
    NSString *t = some_typing();

    while (at && !between(app.area, at)) {
        at--;
    }
    if (at + 7 > max && len + 3 > max) {
        at = 0;                     /* what is behind it would be out of sight,
                                     * and what was typed not to be told */
    }
    if (rnd(4)) {
        [app.area insertString:t atIndex:at];
        [typed addObject:t];
        return 0;
    }
    n = MIN(at, 1 + rnd(6));
    [app.area deleteCharactersInRange:NSMakeRange(at - n, n)];
    return n;
}

static NSString *ios_change(NSString *s, NSString **new)
{
    static NSString *const w[] = { @"#2", @"%", @"&34", @"@@", @"\n567",
                                   @" 8 9 " };
    int n = (int)[s length], at = !n || !rnd(3) ? n :
            (int)[s rangeOfComposedCharacterSequenceAtIndex:rnd(n)].location;

    *new = w[rnd(sizeof(w) / sizeof(*w))];
    return [NSString stringWithFormat:@"%@%@%@", [s substringToIndex:at], *new,
            [s substringFromIndex:at]];
}

int main(int argc, char **v)
{
    int size = atoi(v[3]), max = atoi(v[4]), merged = 0, not = 0, longs = 0;

    for (int seed = atoi(v[1]); seed < atoi(v[2]); seed++) {
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        NSString *ios;
        BOOL both = seed & 1;       /* iOS changes it too */

        seed_now = seed * 7919 + 1;
        for (int i = 0; i < 9; i++) {
            rnd(2);
        }
        ios = some_text(1 + rnd(size));
        app_open(ios);
        for (int step = 0; step < (max < BIG ? 60 : 12) &&
             [app.was length] <= (NSUInteger)max; step++) {
            NSString *before = ios, *new = nil, *old = [[app.area copy]
                                                        autorelease];
            NSMutableArray *typed = [NSMutableArray array];
            NSString *all, *where, *made;
            NSData *now, *c;
            int gone = 0;
            Merged m;
            Shown s;
            View w;

            for (int k = max < BIG ? 1 : 1 + rnd(3); k-- > 0;) {
                gone += app_change(max, typed);
            }
            if ([app.area length] > (NSUInteger)max &&
                [app.area hasPrefix:text_of(app.was)]) {
                [app.area setString:old];   /* not to be told either */
                continue;
            }
            if (both && !rnd(3)) {
                ios = ios_change(ios, &new);
            }
            now = [[app.area substringToIndex:MIN([app.area length],
                    (NSUInteger)max)] dataUsingEncoding:NSUTF8StringEncoding];
            all = [typed componentsJoinedByString:@""];
            where = [NSString stringWithFormat:@"seed %d, step %d, typed %@:\n"
                     " was  %@\n now  %@\n ios  %@", seed, step, all,
                     text_of(app.was), text_of(now), ios];
            if ([now isEqualToData:app.was]) {
                ios = before;
                continue;
            }
            s = nano_show(ios, INT_MAX, LINES, NO);
            if (!nano_merge(app.was, now, app.v, s.s, max, &m)) {
                not++;
                if (!new) {
                    same(@"no", @"", where, @"only the nano's change");
                }
                ios = before;       /* its alone always goes */
                new = nil;
                s = nano_show(ios, INT_MAX, LINES, NO);
                if (!nano_merge(app.was, now, app.v, app.v.c, max, &m)) {
                    same(@"no", @"", where, @"the nano's change alone");
                }
            }
            merged++;
            made = nano_splice(ios, s, m.text, m.cur, NO);
            where = [where stringByAppendingFormat:@"\n made %@", made];
            if (!gone) {
                same(only(made, new ? NOT_TYPED : IOS_OLD),
                     only(ios, new ? NOT_TYPED : IOS_OLD), where, @"iOS's own");
                number((int)[only(made, HIS_TYPING) length],
                       (int)[only(ios, HIS_TYPING) length] +
                       (int)[only(all, HIS_TYPING) length], where,
                       @"what was typed, once");
                same(only(made, IOS_CHANGE), only(ios, IOS_CHANGE), where,
                     @"iOS's change");
                if (!both && [typed count] == 1 &&
                    [text_of(now) rangeOfString:all].length) {
                    number([nano_shown(made, INT_MAX, LINES, NO)
                            rangeOfString:all].length != 0, 1, where,
                           @"what was typed, in one piece");
                }
            }
            c = nano_show(made, INT_MAX, LINES, NO).s;
            w = nano_view_after(m, c);
            check_view(w, now, new != nil, where);
            if (!both && !app.v.m1) {
                same(only(text_of(c), ALL_LETTERS), only(app.area, ALL_LETTERS),
                     where, @"what the app has");
            }
            if (!both && app.middle && w.m1 - w.m0 == app.mark &&
                [[text_of(now) substringWithRange:NSMakeRange(w.m0, app.mark)]
                 rangeOfString:@"[...]"].length) {
                NSString *n = text_of(now);

                longs++;
                same(only(text_of(c), ALL_LETTERS),
                     only([NSString stringWithFormat:@"%@%@%@",
                           [n substringToIndex:w.m0], app.middle,
                           [n substringFromIndex:w.m1]], ALL_LETTERS),
                     where, @"a long one, with its middle");
            }
            if (!new && hidden(w) > hidden(app.v)) {
                number(hidden(w), hidden(app.v), where,
                       @"letters that the nano has not any more");
            }
            ios = made;
            app.was = now;
            app.v = w;
            if (!rnd(6)) {
                app_open(ios);
            }
        }
        [pool release];
    }
    printf("%d merged, %d of both at one place, %d in long ones, %d checks, "
           "%d wrong\n", merged, not, longs, checks, bad);
    return bad != 0;
}
