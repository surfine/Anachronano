// SPDX-License-Identifier: MIT
/* sblaunch BUNDLE-ID -- open an app on the touch 4 (SpringBoardServices;
 * needs the com.apple.springboard.launchapplications entitlement). */
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <stdio.h>
int main(int argc, char **argv)
{
    void *h = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_LAZY);
    int (*launch)(CFStringRef, Boolean) = h ? dlsym(h, "SBSLaunchApplicationWithIdentifier") : NULL;
    CFStringRef id;
    int rc;
    if (argc < 2 || !launch) { fprintf(stderr, "usage: sblaunch BUNDLE-ID\n"); return 2; }
    id = CFStringCreateWithCString(NULL, argv[1], kCFStringEncodingUTF8);
    rc = launch(id, false);
    printf("launch %s: %d\n", argv[1], rc);
    return rc != 0;
}
