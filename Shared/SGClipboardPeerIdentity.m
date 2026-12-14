#import "SGClipboardPeerIdentity.h"
#import "SGClipboardMach.h"
#import "SGClipboardProbe.h"
#import "SGConfiguration.h"
#import <arpa/inet.h>
#import <dlfcn.h>
#import <limits.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

static int (*SGClipboardSigningInfo)(pid_t, unsigned int, void *, size_t, audit_token_t *);

BOOL SGClipboardReaderExecutablePath(const audit_token_t *token, char *path, uint32_t capacity,
                                     __unused NSString *readerID) {
    static int (*processPath)(audit_token_t *, void *, uint32_t);
    static int (*legacyProcessPath)(pid_t, void *, uint32_t);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        processPath = dlsym(RTLD_DEFAULT, "proc_pidpath_audittoken");
        if (!processPath) legacyProcessPath = dlsym(RTLD_DEFAULT, "proc_pidpath");
        SGClipboardSigningInfo = dlsym(RTLD_DEFAULT, "csops_audittoken");
    });
    if (!processPath && !legacyProcessPath) return SGClipboardFailure(readerID, "proc-path-symbol", 0, NO);
    if (!SGClipboardSigningInfo) return SGClipboardFailure(readerID, "csops-symbol", 0, NO);
    audit_token_t identity = *token;
    pid_t pid = SGClipboardMachPID(identity);
    if (pid <= 0 || SGClipboardMachEUID(identity) != geteuid())
        return SGClipboardFailure(readerID, "peer-token-fields", 0, NO);

    if (processPath) {
        if (processPath(&identity, path, capacity) <= 0)
            return SGClipboardFailure(readerID, "proc-pidpath-audittoken", errno, NO);
        return YES;
    }
    // Check the original exec generation before reading a path by PID.
    // Final verification checks that generation again when reading the signing identity.
    enum { SGClipboardSigningStatus = 0 };
    uint32_t status;
    if (SGClipboardSigningInfo(pid, SGClipboardSigningStatus, &status, sizeof(status), &identity))
        return SGClipboardFailure(readerID, "csops-audittoken-before-path", errno, NO);
    if (legacyProcessPath(pid, path, capacity) <= 0)
        return SGClipboardFailure(readerID, "proc-pidpath", errno, NO);
    return YES;
}

BOOL SGClipboardVerifyReaderToken(const audit_token_t *token, NSBundle *registeredApp) {
    if (!SGIsApplicationBundle(registeredApp))
        return SGClipboardFailure(registeredApp.bundleIdentifier, "peer-app-bundle", 0, NO);
    NSString *expectedPath = registeredApp.executablePath;
    NSString *identifier = registeredApp.bundleIdentifier;
    char expected[PATH_MAX];
    char actual[4 * PATH_MAX] = {0};
    if (!expectedPath.isAbsolutePath) return SGClipboardFailure(identifier, "registered-executable-path", 0, NO);
    if (!realpath(expectedPath.fileSystemRepresentation, expected))
        return SGClipboardFailure(identifier, "realpath-executable", errno, NO);
    audit_token_t identity = *token;
    if (!SGClipboardReaderExecutablePath(&identity, actual, sizeof(actual), identifier)) return NO;
    if (strcmp(actual, expected)) return SGClipboardFailure(identifier, "executable-path-mismatch", 0, NO);

    // CS_OPS_IDENTITY returns two header words followed by the NUL-terminated
    // identifier. A longer identifier cannot fit and the kernel returns ERANGE.
    NSData *name = [identifier dataUsingEncoding:NSUTF8StringEncoding];
    if (!name.length) return SGClipboardFailure(identifier, "signing-identifier-empty", 0, NO);
    NSMutableData *blob = [NSMutableData dataWithLength:2 * sizeof(uint32_t) + name.length + 1];
    enum { SGClipboardSigningIdentity = 11 };
    if (SGClipboardSigningInfo(SGClipboardMachPID(identity), SGClipboardSigningIdentity,
                               blob.mutableBytes, blob.length, &identity))
        return SGClipboardFailure(identifier, "csops-audittoken", errno, NO);
    const uint32_t *header = blob.bytes;
    const char *bytes = (const char *)(header + 2);
    if (ntohl(header[1]) != blob.length || bytes[name.length] != '\0' ||
        memcmp(bytes, name.bytes, name.length))
        return SGClipboardFailure(identifier, "signing-identifier-mismatch", 0, NO);

    return YES;
}
