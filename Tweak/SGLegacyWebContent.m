#import "SGLegacyWebContent.h"
#import "SGRuntime.h"
#import <dlfcn.h>
#import <mach-o/loader.h>
#import <mach/mach.h>
#import <os/lock.h>
#include <limits.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

// The inspected libxpc uses ARC-managed OS objects. Keep their private
// concrete types out of the loader and check the entitlement's XPC type.
typedef id (*SGXPCCopyEntitlement)(id, const char *) __attribute__((ns_returns_retained));
static SGXPCCopyEntitlement SGCopyPeerEntitlement;
static const char *(*SGXPCDictionaryString)(id, const char *);
static const char *(*SGXPCStringValue)(id);
static const void *(*SGXPCType)(id);
static pid_t (*SGXPCPeerPID)(id);
static int (*SGProcessPath)(int, void *, uint32_t);
static const void *SGXPCStringType;
static id (*SGXPCDictionaryValue)(id, const char *);
static mach_port_t (*SGXPCCopySendRight)(id, const char *);
static int (*SGXPCDuplicateFD)(id, const char *);
static const void *SGXPCDictionaryType, *SGXPCMachSendType;
static const void *SGXPCConnectionType;
static id (*SGXPCRemoteConnection)(id);
static void (*SGOriginalXPCSetHandler)(id, void (^)(id));
static mach_port_t (*SGOriginalXPCCopySendRight)(id, const char *);
static os_unfair_lock SGWebEventLock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSValue *, NSArray *> *SGWebBootstrapEvents;
static _Atomic(BOOL) SGWebTypedBootstrap;
static SGWebContentSensors SGWebContentScope;
static void (^SGWebContentOwnerReady)(NSString *, SGWebContentSensors, const SGWebMediaPage *);

static const void *SGWebContentCodeAddress(const void *address) {
#if __has_feature(ptrauth_calls)
    return ptrauth_strip(address, ptrauth_key_function_pointer);
#else
    return address;
#endif
}

static void *SGWebContentXPCSymbol(const void **base, const char *name, BOOL function) {
    void *symbol = dlsym(RTLD_DEFAULT, name);
    const void *address = function ? SGWebContentCodeAddress(symbol) : symbol;
    Dl_info image = {0};
    if (!address || !dladdr(address, &image) || !image.dli_fbase) return NULL;
    if (!*base) {
        if (!image.dli_fname || strcmp(image.dli_fname, "/usr/lib/system/libxpc.dylib")) return NULL;
        *base = image.dli_fbase;
    }
    return image.dli_fbase == *base ? symbol : NULL;
}

static BOOL SGWebKitTextContainsOffset(const struct segment_command_64 *segment, uintptr_t offset) {
    if (strncmp(segment->segname, "__TEXT", sizeof(segment->segname)) || !(segment->initprot & VM_PROT_EXECUTE) ||
        segment->nsects > (segment->cmdsize - sizeof(*segment)) / sizeof(struct section_64)) return NO;
    const struct section_64 *sections = (const struct section_64 *)(segment + 1);
    for (uint32_t i = 0; i < segment->nsects; i++) {
        const struct section_64 *section = &sections[i];
        if (strncmp(section->sectname, "__text", sizeof(section->sectname)) || section->addr < segment->vmaddr) continue;
        uint64_t start = section->addr - segment->vmaddr;
        return offset >= start && offset - start < section->size;
    }
    return NO;
}

static BOOL SGWebKitOwnsCode(const void *address, BOOL allowServiceEntry) {
    Dl_info image = {0};
    const void *code = SGWebContentCodeAddress(address);
    if (!code || !dladdr(code, &image) || !image.dli_fname) return NO;
    const struct mach_header_64 *header = image.dli_fbase;
    if (!header || header->magic != MH_MAGIC_64 || (uintptr_t)code < (uintptr_t)header) return NO;
    // The legacy service can register the handler in its executable before
    // entering WebKit. Only the framework sends bootstrap or takes its port.
    if (strcmp(image.dli_fname, "/System/Library/Frameworks/WebKit.framework/WebKit") &&
        !(allowServiceEntry && header->filetype == MH_EXECUTE &&
          !strcmp(image.dli_fname, SGWebContentExecutablePath))) return NO;
    const uint8_t *cursor = (const uint8_t *)(header + 1), *end = cursor + header->sizeofcmds;
    for (uint32_t i = 0; i < header->ncmds; i++) {
        if ((size_t)(end - cursor) < sizeof(struct load_command)) return NO;
        const struct load_command *command = (const struct load_command *)cursor;
        if (command->cmdsize < sizeof(*command) || command->cmdsize > (size_t)(end - cursor)) return NO;
        if (command->cmd == LC_SEGMENT_64 && command->cmdsize >= sizeof(struct segment_command_64) &&
            SGWebKitTextContainsOffset((const struct segment_command_64 *)command, (uintptr_t)code - (uintptr_t)header)) return YES;
        cursor += command->cmdsize;
    }
    return NO;
}

BOOL SGWebKitSupportsWebMedia(const void *address) {
    return SGWebKitOwnsCode(address, NO);
}

static NSDictionary *SGWebContentApplicationInfo(id message, const char *path) {
    int descriptor = SGXPCDuplicateFD(message, SGWebHostInfoMessageKey);
    if (descriptor < 0) return nil;
    struct stat before, after;
    NSMutableData *data = nil;
    // This fallback reads only a small, flat application Info.plist. Existing
    // NSBundle verification remains available for other bundle layouts.
    if (SGWebApplicationInfoDescriptorMatches(descriptor, path, &before) && before.st_size > 0 && before.st_size <= 1024 * 1024) {
        data = [NSMutableData dataWithLength:(NSUInteger)before.st_size];
        size_t offset = 0;
        while (offset < data.length) {
            ssize_t count = pread(descriptor, (uint8_t *)data.mutableBytes + offset, data.length - offset, (off_t)offset);
            if (count < 0 && errno == EINTR) continue;
            if (count <= 0) break;
            offset += (size_t)count;
        }
        if (offset != data.length || !SGWebApplicationInfoDescriptorMatches(descriptor, path, &after) ||
            before.st_dev != after.st_dev || before.st_ino != after.st_ino || before.st_size != after.st_size ||
            before.st_mtimespec.tv_sec != after.st_mtimespec.tv_sec || before.st_mtimespec.tv_nsec != after.st_mtimespec.tv_nsec ||
            before.st_ctimespec.tv_sec != after.st_ctimespec.tv_sec || before.st_ctimespec.tv_nsec != after.st_ctimespec.tv_nsec) data = nil;
    }
    close(descriptor);
    if (!data) return nil;
    id info = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:NULL];
    if (![info isKindOfClass:NSDictionary.class]) return nil;
    for (id key in info) {
        if (![key isKindOfClass:NSString.class]) return nil;
        for (NSString *field in @[@"CFBundlePackageType", @"CFBundleIdentifier", @"CFBundleExecutable"]) {
            if ([key hasPrefix:[field stringByAppendingString:@"-"]] || [key hasPrefix:[field stringByAppendingString:@"~"]]) return nil;
        }
    }
    return info;
}

static NSString *SGWebContentDirectHost(id peer, id message, SGWebContentSensors scope) {
    if (scope == SGWebContentSensorsMedia && (!message || SGXPCType(message) != SGXPCDictionaryType)) return nil;
    const char *kind = SGXPCDictionaryString(message, "message-name");
    if (!kind || strcmp(kind, "bootstrap")) return nil;
    if (scope == SGWebContentSensorsMedia) {
        const char *service = SGXPCDictionaryString(message, "service-name");
        if (!service || strcmp(service, "com.apple.WebKit.WebContent")) return nil;
    }
    const char *client = SGXPCDictionaryString(message, "client-identifier");
    if (!client || !*client) return nil;
    id entitlement = SGCopyPeerEntitlement(peer, "application-identifier");
    if (!entitlement || SGXPCType(entitlement) != SGXPCStringType) return nil;
    const char *signedIdentifier = SGXPCStringValue(entitlement);
    if (!signedIdentifier) return nil;
    // Locally signed bundles can carry the bare identifier; a provisioning
    // prefix, when present, can differ from the team identifier.
    const char *separator = strchr(signedIdentifier, '.');
    if (strcmp(signedIdentifier, client) &&
        (!separator || separator == signedIdentifier || strcmp(separator + 1, client))) return nil;

    pid_t pid = SGXPCPeerPID(peer);
    char path[4 * PATH_MAX] = {0};
    if (pid <= 0 || SGProcessPath(pid, path, sizeof(path)) <= 0) return nil;
    NSURL *executable = [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil].URLByResolvingSymlinksInPath;
    NSURL *applicationURL = executable.URLByDeletingLastPathComponent;
    NSBundle *application = [NSBundle bundleWithURL:applicationURL];
    NSString *identifier = application.bundleIdentifier;
    if ([applicationURL.pathExtension isEqualToString:@"app"] && SGIsApplicationBundle(application) &&
        [application.executableURL.URLByResolvingSymlinksInPath.path isEqual:executable.path] &&
        [identifier isEqualToString:@(client)]) return identifier;

    if (!SGXPCDuplicateFD ||
        (scope == SGWebContentSensorsMotion && SGXPCDictionaryValue(message, "service-name"))) return nil;
    // Preserve the kernel's path bytes when deriving the descriptor's path.
    // Resolving aliases here can change them or need directory access.
    const char *nameStart = strrchr(path, '/');
    if (!nameStart || nameStart - path < 4 || memcmp(nameStart - 4, ".app", 4)) return nil;
    size_t directoryLength = (size_t)(nameStart - path);
    char infoPath[sizeof(path)];
    if (directoryLength + sizeof("/Info.plist") > sizeof(infoPath)) return nil;
    memcpy(infoPath, path, directoryLength);
    memcpy(infoPath + directoryLength, "/Info.plist", sizeof("/Info.plist"));
    NSDictionary *info = SGWebContentApplicationInfo(message, infoPath);
    id packageType = info[@"CFBundlePackageType"], name = info[@"CFBundleExecutable"];
    identifier = info[@"CFBundleIdentifier"];
    if ((packageType && ![packageType isEqual:@"APPL"]) || ![identifier isKindOfClass:NSString.class] ||
        ![identifier isEqualToString:@(client)] || ![name isKindOfClass:NSString.class] || ![name length] ||
        ![[name lastPathComponent] isEqual:name] || [name isEqual:@"."] || [name isEqual:@".."]) return nil;
    return !strcmp(nameStart + 1, [name fileSystemRepresentation]) ? identifier : nil;
}

static const SGWebMediaPage *SGWebContentReadMediaPage(id message) {
    id descriptor = SGXPCDictionaryValue(message, SGWebMediaMessageKey);
    if (!descriptor || SGXPCType(descriptor) != SGXPCMachSendType || vm_page_size < sizeof(SGWebMediaPage)) return NULL;
    mach_port_t entry = SGXPCCopySendRight(message, SGWebMediaMessageKey);
    if (!MACH_PORT_VALID(entry)) return NULL;

    vm_address_t address = 0;
    mach_port_t task = mach_task_self();
    kern_return_t result = vm_map(task, &address, vm_page_size, 0, VM_FLAGS_ANYWHERE, entry, 0, FALSE,
        VM_PROT_READ, VM_PROT_READ, VM_INHERIT_NONE);
    mach_port_deallocate(task, entry);
    if (result != KERN_SUCCESS) return NULL;

    const SGWebMediaPage *page = (const SGWebMediaPage *)(uintptr_t)address;
    if (page->signature != SGWebMediaPageSignature) {
        vm_deallocate(task, address, vm_page_size);
        return NULL;
    }
    return page;
}

static void SGWebSetEventHandler(id connection, void (^handler)(id)) {
    const void *caller = __builtin_return_address(0);
    if (!atomic_load_explicit(&SGWebTypedBootstrap, memory_order_acquire) || !handler ||
        !SGWebKitOwnsCode(caller, SGWebContentScope == SGWebContentSensorsMotion)) {
        SGOriginalXPCSetHandler(connection, handler);
        return;
    }
    SGOriginalXPCSetHandler(connection, ^(id event) {
        id peer = nil;
        if (SGXPCType(event) == SGXPCDictionaryType) {
            const char *kind = SGXPCDictionaryString(event, "message-name");
            id serviceValue = SGXPCDictionaryValue(event, "service-name");
            const char *service = SGXPCDictionaryString(event, "service-name");
            BOOL serviceMatches = serviceValue ? service && !strcmp(service, "com.apple.WebKit.WebContent") :
                SGWebContentScope == SGWebContentSensorsMotion;
            if (kind && !strcmp(kind, "bootstrap") && serviceMatches) peer = SGXPCRemoteConnection(event);
        }
        if (!peer || SGXPCType(peer) != SGXPCConnectionType) {
            handler(event);
            return;
        }
        // This record exists only while the native handler owns this exact event.
        // Do not capture the connection in its own stored handler block.
        NSValue *key = [NSValue valueWithPointer:(__bridge const void *)event];
        os_unfair_lock_lock(&SGWebEventLock);
        if (!SGWebBootstrapEvents) SGWebBootstrapEvents = [NSMutableDictionary new];
        NSArray *previous = SGWebBootstrapEvents[key];
        SGWebBootstrapEvents[key] = @[event, peer];
        os_unfair_lock_unlock(&SGWebEventLock);
        @try {
            handler(event);
        } @finally {
            os_unfair_lock_lock(&SGWebEventLock);
            if (previous) SGWebBootstrapEvents[key] = previous;
            else [SGWebBootstrapEvents removeObjectForKey:key];
            os_unfair_lock_unlock(&SGWebEventLock);
        }
    });
}

static mach_port_t SGWebCopySendRight(id message, const char *key) {
    mach_port_t right = SGOriginalXPCCopySendRight(message, key);
    if (!atomic_load_explicit(&SGWebTypedBootstrap, memory_order_acquire) || !NSThread.isMainThread || !SGWebContentOwnerReady ||
        !MACH_PORT_VALID(right) || !key || strcmp(key, "server-port") ||
        !SGWebKitOwnsCode(__builtin_return_address(0), NO)) return right;
    NSValue *eventKey = [NSValue valueWithPointer:(__bridge const void *)message];
    os_unfair_lock_lock(&SGWebEventLock);
    NSArray *event = SGWebBootstrapEvents[eventKey];
    os_unfair_lock_unlock(&SGWebEventLock);
    if (!event) return right;
    SGWebContentSensors scope = SGWebContentScope;
    NSString *host = SGWebContentDirectHost(event[1], message, scope);
    const SGWebMediaPage *media = host && scope == SGWebContentSensorsMedia ? SGWebContentReadMediaPage(message) : NULL;
    void (^ready)(NSString *, SGWebContentSensors, const SGWebMediaPage *) = SGWebContentOwnerReady;
    SGWebContentOwnerReady = nil;
    // Native WebKit has obtained its own server right but has not yet opened
    // this IPC connection. Install synchronously before returning that same right.
    ready(host, scope, media);
    return right;
}

SGWebContentSensors SGWebContentServiceScope(NSBundle *bundle) {
    NSString *service = @SGWebContentServicePath;
    if (![bundle.bundleURL.URLByResolvingSymlinksInPath.path isEqual:service] ||
        ![bundle.bundleIdentifier isEqual:@"com.apple.WebKit.WebContent"] ||
        ![bundle.infoDictionary[@"CFBundlePackageType"] isEqual:@"XPC!"]) return SGWebContentSensorsNone;
    // This declared entry point identifies the legacy bootstrap that omits
    // service-name. Its private function prototype is never called here.
    return [bundle.infoDictionary[@"WebKitEntryPoint"] isEqual:@"WebContentServiceInitializer"] ?
        SGWebContentSensorsMotion : SGWebContentSensorsMedia;
}

BOOL SGInstallWebContentBootstrap(SGWebContentSensors scope,
    void (^ownerReady)(NSString *, SGWebContentSensors, const SGWebMediaPage *)) {
    const void *xpcBase = NULL;
    SGCopyPeerEntitlement = (SGXPCCopyEntitlement)SGWebContentXPCSymbol(&xpcBase, "xpc_connection_copy_entitlement_value", YES);
    SGXPCDictionaryString = (const char *(*)(id, const char *))SGWebContentXPCSymbol(&xpcBase, "xpc_dictionary_get_string", YES);
    SGXPCStringValue = (const char *(*)(id))SGWebContentXPCSymbol(&xpcBase, "xpc_string_get_string_ptr", YES);
    SGXPCType = (const void *(*)(id))SGWebContentXPCSymbol(&xpcBase, "xpc_get_type", YES);
    SGXPCPeerPID = (pid_t (*)(id))SGWebContentXPCSymbol(&xpcBase, "xpc_connection_get_pid", YES);
    SGXPCStringType = SGWebContentXPCSymbol(&xpcBase, "_xpc_type_string", NO);
    SGProcessPath = (int (*)(int, void *, uint32_t))dlsym(RTLD_DEFAULT, "proc_pidpath");
    if (!SGCopyPeerEntitlement || !SGXPCDictionaryString || !SGXPCStringValue || !SGXPCType ||
        !SGXPCPeerPID || !SGXPCStringType || !SGProcessPath) return NO;
    SGXPCDictionaryValue = (id (*)(id, const char *))SGWebContentXPCSymbol(&xpcBase, "xpc_dictionary_get_value", YES);
    SGXPCCopySendRight = (mach_port_t (*)(id, const char *))SGWebContentXPCSymbol(&xpcBase, "xpc_dictionary_copy_mach_send", YES);
    SGXPCDictionaryType = SGWebContentXPCSymbol(&xpcBase, "_xpc_type_dictionary", NO);
    SGXPCRemoteConnection = (id (*)(id))SGWebContentXPCSymbol(&xpcBase, "xpc_dictionary_get_remote_connection", YES);
    SGXPCConnectionType = SGWebContentXPCSymbol(&xpcBase, "_xpc_type_connection", NO);
    void *setHandler = SGWebContentXPCSymbol(&xpcBase, "xpc_connection_set_event_handler", YES);
    if (!SGXPCDictionaryValue || !SGXPCCopySendRight || !SGXPCDictionaryType ||
        !SGXPCRemoteConnection || !SGXPCConnectionType || !setHandler) return NO;
    SGXPCDuplicateFD = (int (*)(id, const char *))SGWebContentXPCSymbol(&xpcBase, "xpc_dictionary_dup_fd", YES);
    if (scope == SGWebContentSensorsMedia) {
        SGXPCMachSendType = SGWebContentXPCSymbol(&xpcBase, "_xpc_type_mach_send", NO);
        if (!SGXPCMachSendType) return NO;
    }
    SGWebContentOwnerReady = [ownerReady copy];
    if (SGInstallResolvedFunctionHook("xpc_dictionary_copy_mach_send", (void *)SGXPCCopySendRight,
                                      (void *)SGWebCopySendRight, (void **)&SGOriginalXPCCopySendRight) &&
        SGInstallResolvedFunctionHook("xpc_connection_set_event_handler", setHandler,
                                      (void *)SGWebSetEventHandler, (void **)&SGOriginalXPCSetHandler)) {
        SGWebContentScope = scope;
        atomic_store_explicit(&SGWebTypedBootstrap, YES, memory_order_release);
        return YES;
    }
    SGWebContentOwnerReady = nil;
    return NO;
}
