// SPDX-License-Identifier: MIT
#import <UIKit/UIKit.h>

int nano_backlight_helper(int argc, char **argv);

/* A window sees touches on the glass, controls and guest alike. */
@interface NanoWindow : UIWindow {
    UIView *_shade;
    NSTimer *_poll;
    double _lastInput, _darkSince;
    CGFloat _brightness;
    int _guard;
    BOOL _timerOver, _video, _swallow;
    NSInteger _limit;
}
- (void)activateScreen;
- (void)releaseScreen;
@end
