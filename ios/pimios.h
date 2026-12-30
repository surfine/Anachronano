// SPDX-License-Identifier: MIT
/* pimios.h -- iOS's side of pim.m (pimios.m) */
#import "pim.h"

@interface NanoPimIOS : NSObject <NanoPim> {
    NSString *base;             /* nil: the user's own data; else a folder
                                 * with databases for a test */
    void *book;                 /* ABAddressBookRef */
    id store, notes;            /* EKEventStore, NoteContext */
    BOOL never;                 /* iOS does not take the last one at all */
}
- (id)initWithBase:(NSString *)dir;
@end
