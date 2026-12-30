// SPDX-License-Identifier: MIT
/*
 * iconrender.m -- let iOS itself turn a flat icon into a home-screen icon.
 *
 * Runs on the touch 4 (iOS 5.1).  SpringBoard treats apps in /Applications
 * as having prerendered icons and adds neither the rounded corners nor the
 * highlight.  This tool calls UIKit's own icon renderer (the private
 * -[UIImage _applicationIconImageForFormat:precomposed:scale:] that
 * SpringBoard uses for App Store apps) with precomposed:NO and saves the
 * result, so the corners and highlight are Apple's, not a copy.
 *
 *   iconrender IN.png OUTDIR
 * writes OUTDIR/fmtF-sS.png for each format F and scale S that UIKit renders.
 */
#import <UIKit/UIKit.h>

@interface UIImage (IconPrivate)
- (UIImage *)_applicationIconImageForFormat:(int)format precomposed:(BOOL)pre scale:(CGFloat)scale;
- (UIImage *)_applicationIconImageForFormat:(int)format precomposed:(BOOL)pre;
@end

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc != 3) {
            fprintf(stderr, "usage: iconrender IN.png OUTDIR\n");
            return 2;
        }
        NSString *in = [NSString stringWithUTF8String:argv[1]];
        NSString *dir = [NSString stringWithUTF8String:argv[2]];
        UIImage *src = [UIImage imageWithContentsOfFile:in];
        if (!src) {
            fprintf(stderr, "cannot read %s\n", argv[1]);
            return 1;
        }
        fprintf(stderr, "source %gx%g scale %g\n", src.size.width, src.size.height, src.scale);
        BOOL hasScale = [src respondsToSelector:@selector(_applicationIconImageForFormat:precomposed:scale:)];
        for (int f = 0; f <= 4; f++) {
            for (int sc = 1; sc <= 2; sc++) {
                UIImage *o = hasScale
                    ? [src _applicationIconImageForFormat:f precomposed:NO scale:sc]
                    : (sc == 1 ? [src _applicationIconImageForFormat:f precomposed:NO] : nil);
                if (!o) {
                    continue;
                }
                NSString *p = [dir stringByAppendingPathComponent:
                               [NSString stringWithFormat:@"fmt%d-s%d.png", f, sc]];
                [UIImagePNGRepresentation(o) writeToFile:p atomically:YES];
                fprintf(stderr, "format %d scale %d -> %gx%g @%g %s\n", f, sc,
                        o.size.width, o.size.height, o.scale, p.UTF8String);
            }
        }
    }
    return 0;
}
