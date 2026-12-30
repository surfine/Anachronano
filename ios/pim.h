// SPDX-License-Identifier: MIT
/* pim.h -- contacts, calendar, reminders and notes, on both sides (pim.m) */
#ifndef PIM_H
#define PIM_H

#import <Foundation/Foundation.h>

enum { PIM_CONTACTS, PIM_EVENTS, PIM_TASKS, PIM_NOTES, PIM_KINDS };

#define PIM_EVENTS_MAX 112          /* so many are shown */

@interface NanoRec : NSObject {
@public
    NSString *rid;          /* iOS's name for it; an event's has its day */
    NSArray *field;         /* texts as iOS has them:
                             * name, phone, mail, address, notes
                             * YYYY-MM-DD, HH:MM or -, title
                             * 0 or 1, title
                             * text */
    id obj;
    NSString *line;         /* as the nano has it; the core's */
}
+ (NanoRec *)rec:(NSString *)rid fields:(NSArray *)f obj:(id)o;
@end

/* iOS's side (pimios.m), or a test's */
@protocol NanoPim <NSObject>
- (BOOL)open:(int)kind;
/* reminders: {id, title}, the one for new ones first */
- (NSArray *)lists;
- (NSString *)addList:(NSString *)title;            /* its id */
/* NanoRec, in the order they are shown; nil: it did not work.  Of the events
 * those the nano shows, or with a day, "YYYY-MM-DD", for list all of that. */
- (NSArray *)records:(int)kind list:(NSString *)list;
- (NSString *)add:(int)kind list:(NSString *)list fields:(NSArray *)f;
/* 1 done, 0 it did not work, -1 not without losing how a note looks */
- (int)set:(int)kind record:(NanoRec *)r field:(int)n to:(NSString *)s;
- (BOOL)remove:(int)kind record:(NanoRec *)r;
/* all of it, to keep; *type: "vcf", "txt" */
- (NSString *)copyOf:(int)kind record:(NanoRec *)r type:(NSString **)type;
- (BOOL)save:(int)kind;                             /* what was changed */
- (void)undo:(int)kind;                             /* what is not saved */
/* what did not work just now never will: a calendar that is only to be read */
- (BOOL)refused:(int)kind;
@end

/* What the nano did goes to iOS, then what iOS has (kinds: bits) to the nano.
 * dir: NANO7_MEDIA.  all: also a note that is being written.
 * Bits: 1 something is left for later, 2 something did not work, 4 the nano's
 * texts are others now, 16 there are more notes: it is to be called again */
int nano_pim_work(NSString *dir, id<NanoPim> p, unsigned kinds, BOOL all);

/* the kinds (bits) of which the nano has something to do now */
unsigned nano_pim_due(NSString *dir, BOOL all);

/* ---- pimapp.m */

/* the app, four times a second */
void nano_pim_tick(void);
/* the app leaves the screen: what is left goes to iOS now */
void nano_pim_leave(void);

/* not the main thread: until the helper is through, 2 s at most.  Beside a
 * QEMU that saves it takes ten times as long. */
void nano_pim_wait(void);
/* the process that does the work: this app with --pim; 0: not asked */
int nano_pim_main(int argc, char **argv, int *status);

#endif
