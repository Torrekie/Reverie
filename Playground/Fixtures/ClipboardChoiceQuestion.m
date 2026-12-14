/*
 * Independent presentation step for the two named-board Choice.app rounds.
 * Run as mobile in the private directory created by the fixture controller.
 * After validating its test key and sequence number, the waiting reader's
 * fixture creates waiting-2 or waiting-3 and consumes answer-2 or answer-3.
 *
 * Build this file with Shared/SGClipboardQuestion.m, ARC, Foundation and
 * CoreFoundation. Keep the executable and the two ClipboardQuestion.strings
 * localizations in a resource bundle. The controller passes that bundle's
 * path and the installed reader path from "uicache -i" for the pinned ID.
 *
 * Arguments: round (2 or 3), policy (each or first), installed Choice.app,
 * resources. The controller must keep
 * a private pipe open on stdin while this request is live; close it on
 * withdrawal, reader loss or controller shutdown. Nothing listens for
 * incoming requests or accepts caller-supplied display names.
 */
#import "SGClipboardQuestion.h"
#import <fcntl.h>
#import <poll.h>
#import <sys/stat.h>
#import <unistd.h>

static BOOL SGControlClosed(void) {
    struct pollfd state = {.fd = STDIN_FILENO, .events = POLLIN};
    int result;
    do { result = poll(&state, 1, 0); } while (result < 0 && errno == EINTR);
    return result != 0;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 5 || (strcmp(argv[1], "2") && strcmp(argv[1], "3"))) return 2;
        SGClipboardPolicy policy;
        if (!strcmp(argv[2], "first")) policy = SGClipboardPolicyAskOnFirstUse;
        else if (!strcmp(argv[2], "each")) policy = SGClipboardPolicyAskEveryTime;
        else return 2;

        struct stat directory, control;
        if (stat(".", &directory) || directory.st_uid != geteuid() || (directory.st_mode & 077) ||
            fstat(STDIN_FILENO, &control) || (!S_ISFIFO(control.st_mode) && !S_ISSOCK(control.st_mode))) return 2;
        NSString *round = @(argv[1]);
        NSString *waiting = [@"waiting-" stringByAppendingString:round];
        NSString *answerPath = [@"answer-" stringByAppendingString:round];
        NSString *claim = [@"presenting-" stringByAppendingString:round];
        struct stat marker;
        if (lstat(waiting.fileSystemRepresentation, &marker) || !S_ISREG(marker.st_mode) ||
            marker.st_uid != directory.st_uid || access(answerPath.fileSystemRepresentation, F_OK) == 0) return 2;
        int fd = open(claim.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL, 0600);
        if (fd < 0) return 2;
        close(fd);

        NSBundle *reader = [NSBundle bundleWithPath:@(argv[3])];
        NSBundle *resources = [NSBundle bundleWithPath:@(argv[4])];
        __block SGClipboardConsentAnswer answer = SGClipboardConsentCancelled;
        if ([reader.bundleIdentifier isEqual:@"dev.torrekie.reverie.check.pbchoice14"] &&
            [resources pathForResource:@"ClipboardQuestion" ofType:@"strings"] && !SGControlClosed()) {
            dispatch_queue_t queue = dispatch_queue_create("dev.torrekie.reverie.clipboard-choice", DISPATCH_QUEUE_SERIAL);
            dispatch_source_t closed = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, STDIN_FILENO, 0, queue);
            dispatch_semaphore_t finished = dispatch_semaphore_create(0);
            __block dispatch_block_t withdraw;
            dispatch_sync(queue, ^{
                dispatch_source_set_event_handler(closed, ^{
                    dispatch_source_cancel(closed);
                    if (withdraw) withdraw();
                });
                dispatch_resume(closed);
                withdraw = SGPresentClipboardQuestion(reader, policy, resources, ^(SGClipboardConsentAnswer received) {
                    dispatch_async(queue, ^{
                        dispatch_source_cancel(closed);
                        withdraw = nil;
                        answer = SGControlClosed() ? SGClipboardConsentCancelled : received;
                        dispatch_semaphore_signal(finished);
                    });
                });
            });
            dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
        }
        NSString *letter = @"?";
        if (answer == SGClipboardConsentAllowed) letter = @"Y";
        if (answer == SGClipboardConsentDenied) letter = @"N";
        NSData *receipt = [letter dataUsingEncoding:NSASCIIStringEncoding];
        return [receipt writeToFile:answerPath atomically:YES] ? 0 : 1;
    }
}
