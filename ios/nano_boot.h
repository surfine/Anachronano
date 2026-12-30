// SPDX-License-Identifier: MIT
#import <Foundation/Foundation.h>
/* QEMU runs once per process. Keep the active firmware separate from next launch. */
static inline NSString *nano6Mode(void)
{
    NSString *name = [[NSUserDefaults standardUserDefaults] stringForKey:@"Nano6Mode"];
    if ([name isEqualToString:@"disk"] || [name isEqualToString:@"diag"]) return name;
    return @"osos";
}
static inline NSString *nano6Loader(void)
{
    return [nano6Mode() isEqualToString:@"diag"] ? @"bootloader-diag.dec" : @"bootloader-fs.dec";
}
static inline NSString *nano6Image(void) { return [nano6Mode() stringByAppendingString:@".dec"]; }
static inline BOOL nano6Service(void) { return ![nano6Mode() isEqualToString:@"osos"]; }
static inline NSString *nano6State(void)
{
    return nano6Service() ? [@"st-" stringByAppendingString:nano6Mode()] : @"st";
}
