/*
 * pimtext.h -- a text of iOS as the nano can show it, and what was changed in
 * it.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef PIMTEXT_H
#define PIMTEXT_H

#import <Foundation/Foundation.h>

enum { WORDS, NAME, LINES };        /* NAME: 王小明 is Wang Xiao Ming */

/* Byte s[i] comes from the character of iOS's text at at[i].  FILL: it is
 * only there to part two characters, as in "xiao ming".  at[] has one more, the
 * place where the text was cut off. */
typedef struct Shown {
    NSMutableData *s, *at;
} Shown;

#define FILL        0x80000000u

/* no more than max bytes, and whole characters.  contact: '|' is a new line */
Shown nano_show(NSString *text, int max, int how, BOOL contact);
NSString *nano_shown(NSString *text, int max, int how, BOOL contact);

/* How a text that the nano has lies in iOS's.  It may lack what iOS has added
 * since, or the middle of a long note. */
typedef struct View {
    NSData *c;                      /* iOS's then, as it is shown: all of it */
    NSData *to;                     /* int32_t: the place there of each of the
                                     * nano's bytes; -1: it has none.  More of
                                     * them: the app has them, but what it
                                     * writes is cut off before */
    int m0, m1;                     /* the nano's "[...]" */
} View;

View nano_view_same(NSData *c);     /* it is all there */
View nano_view_long(NSData *c, NSData **shown); /* without its middle */
BOOL nano_view_is_same(View v, NSData *shown);
BOOL nano_view_whole(View v);       /* the nano shows all, or that there is
                                     * more */

typedef struct Merged {
    NSData *text;
    NSData *cur, *now;              /* int32_t: where their bytes are in it (of
                                     * now also what is cut off) */
    int n;                          /* the length of now */
    int m0, m1;                     /* the "[...]" in it */
} Merged;

/* The nano made `now` of `was`, which lay in iOS's text as v says; and iOS has
 * `cur` by now.  Both changes; NO: they are at the same place.  max: so long
 * is the most that the app writes, what is behind that is not lost. */
BOOL nano_merge(NSData *was, NSData *now, View v, NSData *cur, int max,
                Merged *m);
View nano_view_after(Merged m, NSData *c);

/* `was` is what is shown of `text`, and became `now`: the same, done to the
 * text itself.  to: where the bytes of `was` are in `now`. */
NSString *nano_splice(NSString *text, Shown was, NSData *now, NSData *to,
                      BOOL contact);
/* the same for a field; if `now` is max long, more of it may be there still */
NSString *nano_change(NSString *text, Shown was, NSData *now, int max,
                      BOOL contact);

/* text has more of a than of b */
BOOL nano_nearer(NSString *text, NSString *a, NSString *b);

/* a contact's lines are parted by '|' on the nano */
NSString *nano_typed(NSString *s, BOOL contact);

/* A name or an address, `was`, is made of parts.  The parts of `now`, going by
 * the words that are still there; when nothing says it, the part `main` has
 * what is too much for the others.  nil: `was` is not made of them. */
NSArray *nano_parts(NSArray *parts, NSString *was, NSString *now, int main);

#endif
