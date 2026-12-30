// SPDX-License-Identifier: MIT
/*
 * notehtml.m -- iOS's notes are HTML, the nano's are a plain text.
 *
 * iOS 5 has contentAsPlainTextPreservingNewlines, but that loses empty lines
 * and writes the items of a list in one word; a note that goes to the nano and
 * back would not be the same.  So this reads the HTML itself, and remembers
 * for each character of the text where in the HTML it is: a change of the text
 * is then done at that place, and everything around it stays.
 *
 * What iOS's Notes writes is what WebKit makes while one types: the first line
 * as it is, each other line in a <div>, an empty one as <div><br></div>.  A
 * <br> at the end of a block is not a line of its own.
 *
 * Nothing but Foundation here: tools/medialib/test/pim runs it on the Mac.
 * MRC, iOS 5.1 APIs.
 */
#include <ctype.h>
#import "notehtml.h"

enum { TEXT, BR, BLOCK };           /* where a character comes from; BLOCK: a
                                     * new line without anything written */
typedef struct At {
    uint32_t from, to;              /* in the HTML */
    uint32_t kind;
} At;

typedef struct Parsed {
    NSString *text;
    NSData *at;                     /* At, for each character */
    NSMutableData *empty;           /* {place in the text, in the HTML}: the
                                     * <br> of an empty line */
    NSMutableData *more;            /* {place in the text, from, to}: a space
                                     * goes on behind a tag */
    BOOL plain;                     /* nothing but lines */
    /* while it is read */
    unichar *c;                     /* the text and `at`: not longer than the */
    At *a;                          /* HTML, what makes a new line is a tag */
    NSUInteger n;
    At owed;                        /* a new line, if something follows */
    BOOL owes, begun, line;         /* line: there is something in this one */
    At space;                       /* the same with a space */
    BOOL gap;
} Parsed;

static void put(Parsed *p, unichar c, At a)
{
    p->c[p->n] = c;
    p->a[p->n++] = a;
}

static void new_line(Parsed *p)
{
    if (p->owes) {
        put(p, '\n', p->owed);
        p->owes = NO;
    }
    p->line = NO;
    p->gap = NO;
}

static void character(Parsed *p, unichar c, At a, BOOL blank)
{
    if (blank) {                    /* counts only between two others */
        if (p->gap && p->space.to != a.from) {
            uint32_t m[3] = { (uint32_t)p->n, a.from, a.to };

            [p->more appendBytes:m length:sizeof(m)];
        } else if (p->gap) {
            p->space.to = a.to;
        } else if (p->line && !p->owes) {
            p->space = a;
            p->gap = YES;
        }
        return;
    }
    if (p->owes) {
        new_line(p);
    }
    if (p->gap) {
        put(p, ' ', p->space);
        p->gap = NO;
    }
    put(p, c, a);
    p->line = p->begun = YES;
}

static void block(Parsed *p)
{
    if (p->begun) {
        p->owes = YES;
        p->owed = (At){ 0, 0, BLOCK };
    }
    p->gap = NO;
}

static void br(Parsed *p, At a)
{
    if (p->owes) {
        new_line(p);
    }
    if (!p->line) {
        uint32_t e[2] = { (uint32_t)p->n, a.from };

        [p->empty appendBytes:e length:sizeof(e)];
    }
    p->owes = p->begun = YES;
    p->owed = a;
    p->line = p->gap = NO;
}

static const char *one_of(const char *name, const char *list)
{
    char s[24];

    snprintf(s, sizeof(s), " %s ", name);
    return strstr(list, s);
}

/* &...; at s: how long it is, 0: that is no such thing, -1: not one of those
 * here */
static int entity(const unichar *s, NSUInteger n, uint32_t *c)
{
    static const struct { const char *name; uint32_t c; } names[] = {
        { "amp", '&' }, { "lt", '<' }, { "gt", '>' }, { "quot", '"' },
        { "apos", '\'' }, { "OElig", 0x152 }, { "oelig", 0x153 },
        { "Scaron", 0x160 }, { "scaron", 0x161 }, { "Yuml", 0x178 },
        { "circ", 0x2c6 }, { "tilde", 0x2dc }, { "ndash", 0x2013 },
        { "mdash", 0x2014 }, { "lsquo", 0x2018 }, { "rsquo", 0x2019 },
        { "sbquo", 0x201a }, { "ldquo", 0x201c }, { "rdquo", 0x201d },
        { "bdquo", 0x201e }, { "dagger", 0x2020 }, { "bull", 0x2022 },
        { "hellip", 0x2026 }, { "permil", 0x2030 }, { "lsaquo", 0x2039 },
        { "rsaquo", 0x203a }, { "euro", 0x20ac }, { "trade", 0x2122 },
        { "larr", 0x2190 }, { "uarr", 0x2191 }, { "rarr", 0x2192 },
        { "darr", 0x2193 },
    };
    static const char latin[] =         /* from U+00A0 on */
        " nbsp iexcl cent pound curren yen brvbar sect uml copy ordf laquo not "
        "shy reg macr deg plusmn sup2 sup3 acute micro para middot cedil sup1 "
        "ordm raquo frac14 frac12 frac34 iquest Agrave Aacute Acirc Atilde "
        "Auml Aring AElig Ccedil Egrave Eacute Ecirc Euml Igrave Iacute Icirc "
        "Iuml ETH Ntilde Ograve Oacute Ocirc Otilde Ouml times Oslash Ugrave "
        "Uacute Ucirc Uuml Yacute THORN szlig agrave aacute acirc atilde auml "
        "aring aelig ccedil egrave eacute ecirc euml igrave iacute icirc iuml "
        "eth ntilde ograve oacute ocirc otilde ouml divide oslash ugrave "
        "uacute ucirc uuml yacute thorn yuml ";
    const char *p;
    char b[12];
    int i = 1, k = 0;

    while (i < (int)n && k < 11 && s[i] < 0x80 && (isalnum(s[i]) ||
                                                   s[i] == '#')) {
        b[k++] = (char)s[i++];
    }
    b[k] = 0;
    if (!k || i >= (int)n || s[i] != ';') {
        return 0;
    }
    if (b[0] == '#') {
        BOOL hex = b[1] == 'x' || b[1] == 'X';
        uint32_t v = (uint32_t)strtoul(b + 1 + hex, NULL, hex ? 16 : 10);

        *c = v && v < 0x110000 ? v : *c;
        return v && v < 0x110000 ? i + 1 : 0;
    }
    for (k = 0; k < (int)(sizeof(names) / sizeof(names[0])); k++) {
        if (!strcmp(names[k].name, b)) {
            *c = names[k].c;
            return i + 1;
        }
    }
    if ((p = one_of(b, latin))) {
        for (*c = 0xa0; p > latin; p--) {
            *c += *p == ' ';
        }
        return i + 1;
    }
    return -1;
}

static Parsed parse(NSString *html)
{
    static const char blocks[] = " address article blockquote body center dd "
        "div dl dt fieldset footer form h1 h2 h3 h4 h5 h6 header hr html li ol "
        "p pre section table tbody td th thead tr ul ",
        unseen[] = " head script style title ",
        plain[] = " body br div head html meta p span ";
    NSUInteger n = [html length], i = 0;
    unichar *s = malloc((n + 1) * sizeof(*s));
    Parsed p = { .empty = [NSMutableData data], .more = [NSMutableData data],
                 .plain = YES, .c = malloc((n + 1) * sizeof(*p.c)),
                 .a = malloc((n + 1) * sizeof(*p.a)) };

    [html getCharacters:s range:NSMakeRange(0, n)];
    while (i < n) {
        At a = { (uint32_t)i, (uint32_t)i + 1, TEXT };
        uint32_t c = s[i];

        if (c == '<' && i + 1 < n && (s[i + 1] < 0x80) &&
            (isalpha(s[i + 1]) || strchr("/!?", s[i + 1]))) {
            char name[16];
            NSUInteger k = i + 1;
            unichar in = 0;
            BOOL end = s[k] == '/';
            int l = 0;

            if (k + 2 < n && s[k] == '!' && s[k + 1] == '-' &&
                s[k + 2] == '-') {
                NSRange r = [html rangeOfString:@"-->" options:NSLiteralSearch
                                  range:NSMakeRange(k, n - k)];

                i = r.length ? NSMaxRange(r) : n;
                continue;
            }
            for (k += end; k < n && s[k] < 0x80 && isalnum(s[k]); k++) {
                if (l < 15) {
                    name[l++] = (char)tolower(s[k]);
                }
            }
            name[l] = 0;
            for (; k < n && s[k] < 0x80 && isspace(s[k]); k++) {
            }
            if (!one_of(name, plain) || (k < n && s[k] != '>' && s[k] != '/')) {
                p.plain = NO;       /* it says how something looks */
            }
            for (; k < n && (in || s[k] != '>'); k++) {
                if (in ? s[k] == in : s[k] == '"' || s[k] == '\'') {
                    in = in ? 0 : s[k];
                }
            }
            a.to = (uint32_t)MIN(k + 1, n);
            a.kind = BR;
            i = a.to;
            if (!end && one_of(name, unseen)) {
                NSRange r = [html rangeOfString:[NSString stringWithFormat:
                    @"</%s", name] options:NSCaseInsensitiveSearch
                    range:NSMakeRange(i, n - i)];

                i = r.length ? r.location : n;
            } else if (!strcmp(name, "br")) {
                br(&p, a);
            } else if (one_of(name, blocks)) {
                block(&p);
            }
            continue;
        }
        if (c == '&') {
            int l = entity(s + i, n - i, &c);

            a.to = (uint32_t)i + (l > 0 ? l : 1);
            p.plain = p.plain && l >= 0;
        }
        i = a.to;
        if (c >= 0x10000) {
            character(&p, (unichar)(0xd7c0 + (c >> 10)), a, NO);
            c = 0xdc00 | (c & 0x3ff);
        }
        character(&p, c == 0xa0 ? ' ' : (unichar)c, a,
                  c < 0x80 && isspace((int)c));
    }
    p.text = [NSString stringWithCharacters:p.c length:p.n];
    p.at = [NSData dataWithBytes:p.a length:p.n * sizeof(*p.a)];
    free(p.a);
    free(p.c);
    free(s);
    return p;
}

NSString *nano_html_text(NSString *html)
{
    return parse(html).text;
}

/* a piece of a line; out: in the text there is a space or the end of the line
 * before it (1), behind it (2) */
static NSString *escaped(NSString *line, int out)
{
    NSMutableString *s = [NSMutableString string];
    NSUInteger n = [line length];

    for (NSUInteger i = 0; i < n; i++) {
        unichar c = [line characterAtIndex:i],
                next = i + 1 < n ? [line characterAtIndex:i + 1] :
                       out & 2 ? ' ' : 'x';

        if (c == '\n') {
            [s appendString:@"<br>"];
        } else if (c == ' ' && ((i == 0 && out & 1) || next == ' ' ||
                                next == '\n' || (i &&
                                [line characterAtIndex:i - 1] == '\n'))) {
            [s appendString:@"&nbsp;"];     /* one that would not count */
        } else {
            [s appendString:c == '&' ? @"&amp;" : c == '<' ? @"&lt;" :
             c == '>' ? @"&gt;" : [NSString stringWithCharacters:&c length:1]];
        }
    }
    return s;
}

NSString *nano_html_new(NSString *text)
{
    NSMutableString *s = [NSMutableString string];
    BOOL first = YES;

    for (NSString *l in [text componentsSeparatedByString:@"\n"]) {
        if (first && [l length]) {
            [s appendString:escaped(l, 3)];
        } else {
            [s appendFormat:@"<div>%@</div>", [l length] ? escaped(l, 3) :
                                              @"<br>"];
        }
        first = NO;
    }
    return [text length] ? s : @"";
}

NSString *nano_html_change(NSString *html, NSString *text)
{
    Parsed p = parse(html);
    const At *at = [p.at bytes];
    const uint32_t (*empty)[2] = [p.empty bytes];
    NSUInteger a = [p.text length], b = [text length], n = MIN(a, b), h = 0,
               t = 0, place = NSNotFound, empties = [p.empty length] / 8;
    const uint32_t (*more)[3] = [p.more bytes];
    NSString *piece, *new;
    unichar c;
    int out = 0;

    if ([p.text isEqualToString:text]) {
        return html;
    }
    if (p.plain || !b) {
        return nano_html_new(text);
    }
    while (h < n && [p.text characterAtIndex:h] == [text characterAtIndex:h]) {
        h++;
    }
    while (t < n - h && [p.text characterAtIndex:a - 1 - t] ==
                        [text characterAtIndex:b - 1 - t]) {
        t++;
    }
    if (h && CFStringIsSurrogateHighCharacter(
                 [p.text characterAtIndex:h - 1])) {
        h--;
    }
    if (t && CFStringIsSurrogateLowCharacter([p.text characterAtIndex:a - t])) {
        t--;
    }
    /* where the new piece goes: where the old one was, behind what is before
     * it, or into the empty line */
    if (h < a - t && at[h].kind != BLOCK) {
        place = at[h].from;
    } else if (h && at[h - 1].kind == TEXT) {
        place = at[h - 1].to;
    }
    for (NSUInteger i = 0; i < empties && place == NSNotFound; i++) {
        place = empty[i][0] == h ? empty[i][1] : place;
    }
    if (place == NSNotFound && h < a && at[h].kind != BLOCK) {
        place = at[h].from;
    } else if (place == NSNotFound && h && at[h - 1].kind == BR) {
        place = at[h - 1].to;
    }
    piece = [text substringWithRange:NSMakeRange(h, b - t - h)];
    if ([piece length] && place == NSNotFound) {
        return nil;
    }
    c = h ? [text characterAtIndex:h - 1] : '\n';
    out |= c == ' ' || c == '\n';
    c = t ? [text characterAtIndex:b - t] : '\n';
    out |= (c == ' ' || c == '\n') * 2;
    /* Two blocks do not become one here, but a block with nothing in it is not
     * a line any more.  A <br> at its end does not count: one more then.  And
     * a space next to one of the HTML's own does not count either.  So this
     * tries, and looks what it is now. */
    for (int k = 0; k < 8; k++) {
        NSMutableString *s = [NSMutableString stringWithString:html];
        NSMutableIndexSet *gone = [NSMutableIndexSet indexSet];

        for (NSUInteger i = h; i < a - t; i++) {
            if (at[i].kind != BLOCK) {
                [gone addIndexesInRange:NSMakeRange(at[i].from,
                                                    at[i].to - at[i].from)];
            }
        }
        for (NSUInteger i = 0; i < [p.more length] / 12; i++) {
            if (more[i][0] >= h && more[i][0] < a - t) {
                [gone addIndexesInRange:NSMakeRange(more[i][1],
                                                more[i][2] - more[i][1])];
            }
        }
        new = escaped(piece, k & 4 ? 3 : out);
        for (NSUInteger i = 0; i < empties && k & 2; i++) {
            if (empty[i][0] >= h && empty[i][0] <= a - t) {
                NSRange r = [html rangeOfString:@">" options:0 range:
                    NSMakeRange(empty[i][1], [html length] - empty[i][1])];

                [gone addIndexesInRange:NSMakeRange(empty[i][1],
                    NSMaxRange(r) - empty[i][1])];
            }
        }
        if ([new length]) {
            [s insertString:k & 1 ? [new stringByAppendingString:@"<br>"] : new
                    atIndex:place];
            [gone shiftIndexesStartingAtIndex:place
                by:(NSInteger)([new length] + (k & 1 ? 4 : 0))];
        }
        [gone enumerateRangesWithOptions:NSEnumerationReverse
            usingBlock:^(NSRange r, BOOL *stop) {
                [s deleteCharactersInRange:r];
            }];
        if ([nano_html_text(s) isEqualToString:text]) {
            return s;
        }
    }
    return nil;
}
