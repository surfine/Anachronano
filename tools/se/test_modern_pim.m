// SPDX-License-Identifier: MIT
// Host test. Only the synthetic Notes directory and in-memory contacts are used.
// clang -fno-objc-arc -Wno-deprecated-declarations tools/se/test_modern_pim.m ios/pim.m ios/pimtext.m -framework Foundation -framework Contacts -framework EventKit -o "$TMPDIR/test-modern-pim"
#define NANO_PIM_HOST_TEST 1
#import "../../ios/modern_pim.m"
#include <assert.h>

static NSString *readText(NSString *path)
{
    return [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
}

int main(void)
{
    @autoreleasepool {
        ModernPim *p = [[[ModernPim alloc] init] autorelease];
        NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSFileManager *fm = NSFileManager.defaultManager;
        p->folder = [[tmp stringByAppendingPathComponent:@"Nano Notes"] copy];
        assert(![p open:PIM_CONTACTS] && ![p open:PIM_EVENTS] && ![p open:PIM_TASKS]);
        p->enabled = 1 << PIM_NOTES;
        assert([p open:PIM_NOTES]);
        NSString *note = [p->folder stringByAppendingPathComponent:@"sample.txt"];
        assert([@"Hello 世界" writeToFile:note atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
        assert(nano_pim_work(tmp,p,p->enabled,YES) == 4);
        NSString *guest = [tmp stringByAppendingPathComponent:@"Data/Notes/note0.txt"];
        assert([readText(guest) isEqual:@"Hello shi jie"]);
        NSString *edits = [tmp stringByAppendingPathComponent:@"Data.edits"];
        assert([fm createDirectoryAtPath:edits withIntermediateDirectories:YES attributes:nil error:NULL]);
        NSString *change = [edits stringByAppendingPathComponent:@"0000000000000001"];
        NSString *edit = @"N7EDIT1 1 w 13 10\nNotes/note0.txt\nHello shi jieHi shi jie";
        assert([edit writeToFile:change atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
        assert(nano_pim_due(tmp,YES) == p->enabled);
        assert(!(nano_pim_work(tmp,p,p->enabled,YES) & 2));
        assert([readText(note) isEqual:@"Hi 世界"]);
        assert(!nano_pim_due(tmp,YES));
        NanoRec *r = [p records:PIM_NOTES list:nil].firstObject;
        assert([@"Concurrent change" writeToFile:note atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
        assert(![p set:PIM_NOTES record:r field:0 to:@"old"]);
        assert(![p remove:PIM_NOTES record:r]);
        assert([readText(note) isEqual:@"Concurrent change"]);
        assert([fm removeItemAtPath:tmp error:NULL]);

        CNMutableContact *c = [[[CNMutableContact alloc] init] autorelease];
        c.familyName = @"Sim";
        c.givenName = @"Sample";
        assert(!setContact(c,0,@"Single"));
        c.emailAddresses = @[ [CNLabeledValue labeledValueWithLabel:CNLabelHome value:@"one@example.com"],
                              [CNLabeledValue labeledValueWithLabel:CNLabelWork value:@"two@example.com"] ];
        assert(setContact(c,2,@"new@example.com"));
        assert([c.emailAddresses[0].value isEqual:@"new@example.com"]);
        assert([c.emailAddresses[1].value isEqual:@"two@example.com"]);
        assert(!setContact(c,4,@"unsupported"));
        puts("PASS opt-in, Files -> Pixo -> Files UTF-8, concurrent changes, contact field preservation");
    }
}
