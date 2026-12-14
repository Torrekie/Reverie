#pragma once

// Only a development build reports the dedicated test app's stages.
// Each fixed name marks a completed step and carries no request or answer data.
#if defined(SG_CLIPBOARD_VALIDATE_PROMPT) && SG_CLIPBOARD_VALIDATE_PROMPT
#import <Foundation/Foundation.h>
#include <errno.h>
#include <notify.h>
#include <stdio.h>

static inline void SGPostClipboardProbe(NSString *readerID, const char *name) {
    if ([readerID isEqualToString:@"dev.torrekie.reverie.check.branchsync"])
        (void)notify_post(name);
}
#define SGClipboardProbe(readerID, stage) SGPostClipboardProbe((readerID), "dev.torrekie.reverie.clipboard-probe." stage)

// Capture the failing syscall's errno before any filtering or cleanup. Failed
// comparisons use 0. No paths, process IDs, request data or answers are logged.
static inline void SGLogClipboardFailure(NSString *readerID, const char *operation, int errorNumber) {
    int savedErrno = errno;
    if ([readerID isEqualToString:@"dev.torrekie.reverie.check.branchsync"])
        fprintf(stderr, "reverie-clipboard-check operation=%s errno=%d\n", operation, errorNumber);
    errno = savedErrno;
}
#define SGClipboardFailure(readerID, operation, errorNumber, result) \
    (SGLogClipboardFailure((readerID), (operation), (errorNumber)), (result))
#else
#define SGClipboardProbe(readerID, stage) ((void)0)
#define SGLogClipboardFailure(readerID, operation, errorNumber) ((void)0)
#define SGClipboardFailure(readerID, operation, errorNumber, result) (result)
#endif
