#import "SGWebMedia.h"
#import "SGRuntime.h"
#import <dlfcn.h>
#import <mach/mach.h>
#import <notify.h>
#import <os/lock.h>
#include <string.h>
#include <fcntl.h>
#include <limits.h>
#include <unistd.h>
#include <stdlib.h>
#include <stdio.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

typedef id (*SGCopyXPCObject)(id) __attribute__((ns_returns_retained));
typedef id (*SGCreateXPCFD)(int) __attribute__((ns_returns_retained));
static SGCopyXPCObject SGWebCopyMessage;
static SGCreateXPCFD SGWebCreateFD;
static void (*SGWebSetDictionaryValue)(id, const char *, id);
static id (*SGWebGetDictionaryValue)(id, const char *);
static const void *(*SGWebXPCType)(id);
static const char *(*SGWebDictionaryString)(id, const char *);
static const char *(*SGWebConnectionName)(id);
static void (*SGWebSetMachSend)(id, const char *, mach_port_t);
static void (*SGWebSendOriginal)(id, id, dispatch_queue_t, void (^)(id));
static const void *SGWebDictionaryType, *SGWebConnectionType;
static const void *SGWebMachSendType;
static BOOL SGWebLegacyInfoReady;
static const char SGWebContentServiceName[] = "com.apple.WebKit.WebContent";

static os_unfair_lock SGWebPageLock = OS_UNFAIR_LOCK_INIT;
static uint32_t SGWebPendingModes = SGWebMediaPairedModes;
static SGWebMediaPage *SGWebModePage;
static mach_port_t SGWebModeRight;

static void *SGWebHostXPCSymbol(const void **base, const char *name, BOOL function) {
    void *symbol = dlsym(RTLD_DEFAULT, name);
    const void *address = symbol;
#if __has_feature(ptrauth_calls)
    if (function) address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    if (!address || !dladdr(address, &image) || !image.dli_fbase) return NULL;
    if (!*base) {
        if (!image.dli_fname || strcmp(image.dli_fname, "/usr/lib/system/libxpc.dylib")) return NULL;
        *base = image.dli_fbase;
    }
    return image.dli_fbase == *base ? symbol : NULL;
}

static BOOL SGWebIsBootstrapConnection(id connection) {
    if (!connection || SGWebXPCType(connection) != SGWebConnectionType) return NO;
    const char *name = SGWebConnectionName(connection);
    return name && !strcmp(name, SGWebContentServiceName);
}

BOOL SGWebApplicationInfoDescriptorMatches(int descriptor, const char *path, struct stat *attributes) {
    if (descriptor < 0 || path[0] != '/' || fstat(descriptor, attributes) || !S_ISREG(attributes->st_mode)) return NO;
    int flags = fcntl(descriptor, F_GETFL);
    char actual[PATH_MAX] = {0};
    if (flags < 0 || (flags & O_ACCMODE) != O_RDONLY) return NO;
    if (fcntl(descriptor, F_GETPATH, actual)) return NO;
    return !strcmp(actual, path);
}

static id SGWebApplicationInfoDescriptor(void) {
    if (!SGWebCreateFD || !SGWebSetDictionaryValue) return nil;
    NSBundle *bundle = NSBundle.mainBundle;
    NSURL *application = bundle.bundleURL.URLByResolvingSymlinksInPath;
    if (!SGIsApplicationBundle(bundle) || ![application.pathExtension isEqualToString:@"app"]) return nil;
    char directory[PATH_MAX];
    if (!realpath(application.path.fileSystemRepresentation, directory)) return nil;
    char path[PATH_MAX];
    int length = snprintf(path, sizeof(path), "%s/Info.plist", directory);
    if (length < 0 || (size_t)length >= sizeof(path)) return nil;
    int descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (descriptor < 0) return nil;
    struct stat attributes;
    id object = SGWebApplicationInfoDescriptorMatches(descriptor, path, &attributes) ? SGWebCreateFD(descriptor) : nil;
    close(descriptor);
    return object;
}

static id SGWebLegacyHostMessage(id message) {
    // The receiver verifies its legacy service declaration. Here only the
    // native bootstrap with a genuinely absent service name can carry this FD.
    if (!SGWebLegacyInfoReady || SGWebGetDictionaryValue(message, "service-name")) return nil;
    const char *client = SGWebDictionaryString(message, "client-identifier");
    if (!client || !*client || ![NSBundle.mainBundle.bundleIdentifier isEqualToString:@(client)]) return nil;
    id port = SGWebGetDictionaryValue(message, "server-port");
    if (!port || SGWebXPCType(port) != SGWebMachSendType) return nil;
    id info = SGWebApplicationInfoDescriptor();
    if (!info) return nil;
    id copy = SGWebCopyMessage(message);
    if (!copy || copy == message) return nil;
    SGWebSetDictionaryValue(copy, SGWebHostInfoMessageKey, info);
    return copy;
}

void SGPublishWebMediaModes(SGMode camera, SGMode microphone) {
    uint32_t modes = SGWebMediaPairedModes | ((uint32_t)camera << SGWebMediaCameraShift) | (uint32_t)microphone;
    BOOL changed = NO;
    os_unfair_lock_lock(&SGWebPageLock);
    if (SGWebPendingModes != modes) {
        SGWebPendingModes = modes;
        if (SGWebModePage) {
            atomic_store_explicit(&SGWebModePage->microphoneMode, (uint32_t)microphone, memory_order_release);
            atomic_store_explicit(&SGWebModePage->modes, modes, memory_order_release);
            changed = YES;
        }
    }
    os_unfair_lock_unlock(&SGWebPageLock);
    if (changed) notify_post(SGWebMediaNotification);
}

static mach_port_t SGWebMediaMemoryRight(void) {
    os_unfair_lock_lock(&SGWebPageLock);
    if (!SGWebModePage) {
        vm_address_t address = 0;
        if (vm_allocate(mach_task_self(), &address, vm_page_size, VM_FLAGS_ANYWHERE) == KERN_SUCCESS) {
            SGWebMediaPage *page = (void *)(uintptr_t)address;
            page->signature = SGWebMediaPageSignature;
            atomic_init(&page->microphoneMode, SGWebPendingModes & SGWebMediaModeMask);
            atomic_init(&page->modes, SGWebPendingModes);
            memory_object_size_t size = vm_page_size;
            mach_port_t right = MACH_PORT_NULL;
            kern_return_t result = mach_make_memory_entry_64(mach_task_self(), &size, address,
                VM_PROT_READ | VM_PROT_IS_MASK | MAP_MEM_VM_SHARE, &right, MACH_PORT_NULL);
            if (result == KERN_SUCCESS && MACH_PORT_VALID(right) && size == vm_page_size) {
                SGWebModePage = page;
                SGWebModeRight = right;
            } else {
                if (MACH_PORT_VALID(right)) mach_port_deallocate(mach_task_self(), right);
                vm_deallocate(mach_task_self(), address, vm_page_size);
            }
        }
    }
    mach_port_t right = SGWebModeRight;
    os_unfair_lock_unlock(&SGWebPageLock);
    return right;
}

static void SGWebSend(id connection, id message, dispatch_queue_t queue, void (^reply)(id)) {
    id copy = nil;
    if (message && SGWebXPCType(message) == SGWebDictionaryType) {
        const char *kind = SGWebDictionaryString(message, "message-name");
        if (kind && !strcmp(kind, "bootstrap")) {
            const char *service = SGWebDictionaryString(message, "service-name");
            const void *caller = __builtin_return_address(0);
#if __has_feature(ptrauth_calls)
            caller = ptrauth_strip(caller, ptrauth_key_return_address);
#endif
            if (SGWebIsBootstrapConnection(connection) && SGWebKitSupportsWebMedia(caller)) {
                if (!service) {
                    copy = SGWebLegacyHostMessage(message);
                } else if (SGWebSetMachSend && !strcmp(service, SGWebContentServiceName)) {
                    mach_port_t right = SGWebMediaMemoryRight();
                    if (MACH_PORT_VALID(right)) copy = SGWebCopyMessage(message);
                    if (copy) {
                        id info = SGWebApplicationInfoDescriptor();
                        if (info) SGWebSetDictionaryValue(copy, SGWebHostInfoMessageKey, info);
                        SGWebSetMachSend(copy, SGWebMediaMessageKey, right);
                    }
                }
            }
        }
    }
    SGWebSendOriginal(connection, copy ?: message, queue, reply);
}

BOOL SGInstallWebMediaHost(void) {
    const void *xpcBase = NULL;
    const char *symbol = "xpc_connection_send_message_with_reply";
    void *send = SGWebHostXPCSymbol(&xpcBase, symbol, YES);
    if (!send) return NO;
    SGWebConnectionName = (const char *(*)(id))SGWebHostXPCSymbol(&xpcBase, "xpc_connection_get_name", YES);
    SGWebConnectionType = SGWebHostXPCSymbol(&xpcBase, "_xpc_type_connection", NO);
    SGWebCopyMessage = (SGCopyXPCObject)SGWebHostXPCSymbol(&xpcBase, "xpc_copy", YES);
    SGWebXPCType = (const void *(*)(id))SGWebHostXPCSymbol(&xpcBase, "xpc_get_type", YES);
    SGWebDictionaryString = (const char *(*)(id, const char *))SGWebHostXPCSymbol(&xpcBase, "xpc_dictionary_get_string", YES);
    SGWebSetMachSend = (void (*)(id, const char *, mach_port_t))SGWebHostXPCSymbol(&xpcBase, "xpc_dictionary_set_mach_send", YES);
    SGWebDictionaryType = SGWebHostXPCSymbol(&xpcBase, "_xpc_type_dictionary", NO);
    if (!SGWebConnectionName || !SGWebConnectionType || !SGWebCopyMessage || !SGWebXPCType ||
        !SGWebDictionaryString || !SGWebDictionaryType) return NO;
    SGWebCreateFD = (SGCreateXPCFD)SGWebHostXPCSymbol(&xpcBase, "xpc_fd_create", YES);
    SGWebSetDictionaryValue = (void (*)(id, const char *, id))SGWebHostXPCSymbol(&xpcBase, "xpc_dictionary_set_value", YES);
    SGWebGetDictionaryValue = (id (*)(id, const char *))SGWebHostXPCSymbol(&xpcBase, "xpc_dictionary_get_value", YES);
    SGWebMachSendType = SGWebHostXPCSymbol(&xpcBase, "_xpc_type_mach_send", NO);
    SGWebLegacyInfoReady = SGWebCreateFD && SGWebSetDictionaryValue && SGWebGetDictionaryValue && SGWebMachSendType;
    if (!SGWebSetMachSend && !SGWebLegacyInfoReady) return NO;
    return SGInstallResolvedFunctionHook(symbol, send, (void *)SGWebSend, (void **)&SGWebSendOriginal);
}
