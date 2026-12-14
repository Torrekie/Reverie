#include "SGProcessScope.h"
#include <arpa/inet.h>
#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>

// CS_OPS_IDENTITY returns two network-order header words and the signing
// identifier. pid 0 selects self; this reads metadata without a service lookup.
// https://github.com/apple-oss-distributions/xnu/blob/xnu-4903.221.2/bsd/kern/kern_proc.c
extern int csops(pid_t pid, unsigned int operations, void *address, size_t size);

static SGProcessScope SGProcessScopeFailure(int *error, int value) {
    if (error) *error = value;
    return SGProcessScopeUnavailable;
}

SGProcessScope SGReadProcessScope(const char *kernelExecutable, int *error) {
    if (error) *error = 0;
    if (!kernelExecutable || kernelExecutable[0] != '/') return SGProcessScopeFailure(error, EINVAL);
    // Combine the actual system installation location with its signing namespace.
    // A jailbreak can mark third-party processes and files as platform binaries.
    if (strncmp(kernelExecutable, "/System/", 8) && strncmp(kernelExecutable, "/usr/", 5) &&
        strncmp(kernelExecutable, "/bin/", 5) && strncmp(kernelExecutable, "/sbin/", 6))
        return SGProcessScopeOther;

    enum { SGSigningIdentityOperation = 11 };
    uint32_t header[2] = {0};
    if (csops(0, SGSigningIdentityOperation, header, sizeof(header)) != 0 && errno != ERANGE)
        return SGProcessScopeFailure(error, errno);
    size_t size = ntohl(header[1]);
    if (size < sizeof(header) + 1) return SGProcessScopeFailure(error, EBADMSG);
    if (size > sizeof(header) + PATH_MAX) return SGProcessScopeFailure(error, E2BIG);
    char *blob = malloc(size);
    if (!blob) return SGProcessScopeFailure(error, ENOMEM);
    if (csops(0, SGSigningIdentityOperation, blob, size) != 0) {
        int status = errno;
        free(blob);
        return SGProcessScopeFailure(error, status);
    }
    const char *identifier = blob + sizeof(header);
    size_t identifierSize = size - sizeof(header);
    uint32_t receivedSize;
    memcpy(&receivedSize, blob + sizeof(uint32_t), sizeof(receivedSize));
    if (ntohl(receivedSize) != size || identifier[identifierSize - 1] != '\0') {
        free(blob);
        return SGProcessScopeFailure(error, EBADMSG);
    }
    SGProcessScope scope = identifierSize > 11 && !strncmp(identifier, "com.apple.", 10) ?
        SGProcessScopeSystemService : SGProcessScopeOther;
    free(blob);
    return scope;
}
