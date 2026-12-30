// SPDX-License-Identifier: MIT
/* shot OUT.png -- save the touch 4's screen (iOS 5, jailbroken; read only).
 * UIGetScreenImage is UIKit's private screen grab; it returns +1. */
#import <UIKit/UIKit.h>
#include <dlfcn.h>
int main(int argc, char **argv)
{
    @autoreleasepool {
        CGImageRef (*grab)(void) = dlsym(RTLD_DEFAULT, "UIGetScreenImage");
        CGImageRef img;
        if (argc < 2 || !grab) { fprintf(stderr, "usage: shot OUT.png (grab %p)\n", grab); return 2; }
        img = grab();
        if (!img) { fprintf(stderr, "no image\n"); return 1; }
        if (![UIImagePNGRepresentation([UIImage imageWithCGImage:img]) writeToFile:
              [NSString stringWithUTF8String:argv[1]] atomically:NO]) return 1;
        printf("%zux%zu\n", CGImageGetWidth(img), CGImageGetHeight(img));
        CGImageRelease(img);
    }
    return 0;
}
