#ifndef SG_PROCESS_SCOPE_H
#define SG_PROCESS_SCOPE_H

typedef enum {
    SGProcessScopeUnavailable,
    SGProcessScopeOther,
    SGProcessScopeSystemService
} SGProcessScope;

// Call only after exempting App/extension bundles and the existing service bridges.
// The path must be the current process's kernel-reported executable.
SGProcessScope SGReadProcessScope(const char *kernelExecutable, int *error);

#endif
