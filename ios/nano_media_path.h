// SPDX-License-Identifier: MIT
/* Canonical media-directory resolver shared by NanoOnSE, NanoLab, and ClioPod.
 * Resolves /var vs /private/var symlinks so strcmp/equality never spuriously
 * rejects the app's own Documents/{nano,NanoQEMU}/media directory on iOS. */
#ifndef NANO_MEDIA_PATH_H
#define NANO_MEDIA_PATH_H

#import <Foundation/Foundation.h>

static inline NSString *nano_canonical_path(NSString *path)
{
    if (!path.length) return @"";
    return [[path stringByStandardizingPath] stringByResolvingSymlinksInPath];
}

static inline NSString *nano_documents_dir(void)
{
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                         NSUserDomainMask, YES).firstObject;
    return docs.length ? docs : [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
}

/* Returns the writable in-container media directory for the active model, or
 * nil if NANO7_MEDIA explicitly points outside this app's Documents folder. */
static inline NSString *nano_resolve_media_dir(BOOL isNano6, BOOL *isExternalOut)
{
    if (isExternalOut) *isExternalOut = NO;
    NSString *docs = nano_documents_dir();
    NSString *canonDocs = nano_canonical_path(docs);
    NSString *docsPrefix = [canonDocs hasSuffix:@"/"] ? canonDocs : [canonDocs stringByAppendingString:@"/"];

    if (isNano6) {
        const char *e6 = getenv("NANO6_MEDIA");
        if (e6 && *e6) {
            NSString *p = [NSString stringWithUTF8String:e6];
            if ([nano_canonical_path(p) hasPrefix:docsPrefix]) return p;
        }
        NSString *clio6 = [docs stringByAppendingPathComponent:@"NanoQEMU6/media"];
        NSString *se6 = [docs stringByAppendingPathComponent:@"nano6/media"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:[docs stringByAppendingPathComponent:@"NanoQEMU6"]])
            return clio6;
        return se6;
    }

    const char *e = getenv("NANO7_MEDIA");
    if (e && *e) {
        NSString *envPath = [NSString stringWithUTF8String:e];
        NSString *canonEnv = nano_canonical_path(envPath);
        if ([canonEnv hasPrefix:docsPrefix]) {
            return envPath;
        }
        /* Reject only if NANO7_MEDIA genuinely points to a different existing
         * folder outside this app's Documents sandbox. */
        BOOL isDir = NO;
        if ([[NSFileManager defaultManager] fileExistsAtPath:envPath isDirectory:&isDir] && isDir) {
            if (isExternalOut) *isExternalOut = YES;
            return nil;
        }
    }
    NSString *clio7 = [docs stringByAppendingPathComponent:@"NanoQEMU/media"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:[docs stringByAppendingPathComponent:@"NanoQEMU"]])
        return clio7;
    return [docs stringByAppendingPathComponent:@"nano/media"];
}

#endif
