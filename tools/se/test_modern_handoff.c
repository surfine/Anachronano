// SPDX-License-Identifier: MIT
// clang -fsanitize=address,undefined tools/se/test_modern_handoff.c -o "$TMPDIR/test-handoff" && "$TMPDIR/test-handoff"
#include "../../ios/modern_handoff.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

int main(void)
{
    uint64_t q[4096], saved[4096];
    unsigned n = 0, at = 0, ms = 7;
    assert(!nano_handoff_insert(q,&n,&at,0,7));
    assert(!nano_handoff_insert(q,&n,&at,4096,0));
    assert(!nano_handoff_insert(q,&n,&at,4096,UINT64_MAX));
    assert(nano_handoff_insert(q,&n,&at,4096,9));
    assert(n==1 && at==0 && q[0]==9);
    n=3; at=1; q[1]=2; q[2]=9;
    assert(nano_handoff_insert(q,&n,&at,3,9) && at==2 && n==3);
    assert(!nano_handoff_insert(q,&n,&at,3,4));
    at=3;
    assert(!nano_handoff_insert(q,&n,&at,4096,5));
    assert(!nano_handoff_position(NAN,60,&ms));
    assert(!nano_handoff_position(-1,60,&ms));
    assert(!nano_handoff_position(60,60,&ms));
    assert(!nano_handoff_position(1,INFINITY,&ms));
    assert(ms==7 && nano_handoff_position(1.125,60,&ms) && ms==1125);
    srand(1028);
    for (int r=0; r<10000; ++r) {
        unsigned original = n = r<4097 ? r : rand()%4097;
        unsigned start = at = n ? rand()%n : 0;
        uint64_t target = rand()%256+1;
        bool found = false;
        for (int i=0;i<n;i++) {
            saved[i] = q[i] = rand()%128+1;
            if (q[i]==target) found = true;
        }
        bool ok = nano_handoff_insert(q,&n,&at,4096,target);
        assert(ok == (found || original<4096));
        if (ok) assert(at<n && q[at]==target);
        if (found || !ok) {
            assert(!memcmp(q,saved,n*sizeof(*q)) && n==original);
        } else {
            assert(n==original+1 && at==(original ? start+1 : 0));
            assert(!memcmp(q,saved,at*sizeof(*q)));
            assert(!memcmp(q+at+1,saved+at,(original-at)*sizeof(*q)));
        }
    }
    puts("PASS 10000 queues, duplicates, full/empty, invalid IDs, position bounds");
}
