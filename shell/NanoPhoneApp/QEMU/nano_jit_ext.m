// Starts the built-in JIT helper extension (NanoJITHelper) through NSExtension.
// Self-use app only.
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import "nano_jit.h"

@interface NSObject (NanoJITExtension)
+ (id)extensionWithIdentifier:(NSString *)identifier error:(NSError **)error;
- (void)beginExtensionRequestWithInputItems:(NSArray *)items completion:(void (^)(NSUUID *))completion;
- (void)setRequestCompletionBlock:(void (^)(NSUUID *, NSArray *))block;
- (void)setRequestCancellationBlock:(void (^)(NSUUID *, NSError *))block;
- (void)setRequestInterruptionBlock:(void (^)(NSUUID *))block;
@end

static id g_ext;
static void (^g_done)(BOOL, NSString *, NSString *);

static void finish(id ext, BOOL ok, NSString *message, NSString *log)
{
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_done || (ext && ext != g_ext)) return;
        void (^done)(BOOL, NSString *, NSString *) = g_done;
        g_done = nil;
        g_ext = nil;
        done(ok, message ?: @"", log ?: @"");
    });
}

void nano_jit_helper(NSString *identifier, NSString *action, NSData *pairing,
                     void (^done)(BOOL ok, NSString *message, NSString *log))
{
    if (g_done) { done(NO, @"busy", @""); return; }
    g_done = [done copy];
    if (!NSClassFromString(@"NSExtension"))
        dlopen("/System/Library/Frameworks/ExtensionFoundation.framework/ExtensionFoundation", RTLD_NOW);
    Class cls = NSClassFromString(@"NSExtension");
    if (![cls respondsToSelector:@selector(extensionWithIdentifier:error:)]) { finish(nil, NO, @"unavailable", nil); return; }
    NSError *err = nil;
    id ext = [cls extensionWithIdentifier:identifier error:&err];
    if (!ext) { finish(nil, NO, err.localizedDescription ?: @"unavailable", nil); return; }
    g_ext = ext;
    __weak id weak = ext;
    [ext setRequestCompletionBlock:^(NSUUID *u, NSArray *items) {
        NSDictionary *info = [items.firstObject isKindOfClass:NSExtensionItem.class] ? [items.firstObject userInfo] : nil;
        finish(weak, [info[@"ok"] boolValue], info[@"message"], info[@"log"]);
    }];
    [ext setRequestCancellationBlock:^(NSUUID *u, NSError *e) { finish(weak, NO, e.localizedDescription, nil); }];
    [ext setRequestInterruptionBlock:^(NSUUID *u) { finish(weak, NO, @"interrupted", nil); }];
    NSExtensionItem *item = [NSExtensionItem new];
    item.userInfo = @{ @"action": action, @"pid": @(getpid()), @"pairing": pairing ?: [NSData data] };
    [ext beginExtensionRequestWithInputItems:@[item] completion:^(NSUUID *u) {
        if (!u) finish(weak, NO, @"unavailable", nil);
    }];
}

void nano_jit_helper_abandon(void)
{
    g_done = nil;
    g_ext = nil;
}
