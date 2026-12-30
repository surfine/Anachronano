// SPDX-License-Identifier: MIT
#import <Foundation/Foundation.h>
typedef enum { UIApplicationStateActive } UIApplicationState;
@interface UIApplication : NSObject
+ (UIApplication *)sharedApplication;
- (UIApplicationState)applicationState;
@end
