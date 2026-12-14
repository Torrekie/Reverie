#import "SGRuntime.h"
#import "SGNetworkDescription.h"
#import "../Shared/SGFunctionRange.h"
#import "../Shared/SGNetworkReadingImage.h"
#import <Network/Network.h>
#import <dlfcn.h>
#import <execinfo.h>
#import <mach-o/dyld.h>
#import <objc/runtime.h>
#include <errno.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <ifaddrs.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <unistd.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

typedef bool (^SGNetworkInterfaceVisitor)(nw_interface_t interface);
static bool (*SGPathUsesInterfaceTypeOriginal)(nw_path_t, nw_interface_type_t);
static void (*SGPathEnumerateInterfacesOriginal)(nw_path_t, SGNetworkInterfaceVisitor);
static void (*SGPathMonitorSetUpdateHandlerOriginal)(nw_path_monitor_t, nw_path_monitor_update_handler_t);
static void (*SGConnectionSetPathChangedHandlerOriginal)(nw_connection_t, nw_connection_path_event_handler_t);
static nw_path_status_t (*SGPathGetStatus)(nw_path_t);
static _Atomic(IMP) SGPathDescriptionPredecessor;
static char *(*SGPathCopyDescriptionOriginal)(nw_path_t);
static int (*SGGetIfAddrsOriginal)(struct ifaddrs **);
static void (*SGFreeIfAddrsNative)(struct ifaddrs *);
static struct if_nameindex *(*SGIfNameIndexOriginal)(void);
static void (*SGIfFreeNameIndexNative)(struct if_nameindex *);
static int (*SGNetworkSysctlOriginal)(int *, u_int, void *, size_t *, void *, size_t);
static Class SGNetworkPathClass;
static Class SGNetworkSingleArrayClass;
static _Atomic(IMP) SGNetworkDefaultArrayDescriptionPredecessor;
static _Atomic(IMP) SGNetworkArrayDescriptionPredecessor;
static _Atomic(IMP) SGNetworkArrayIndentedDescriptionPredecessor;
typedef NSString *(*SGNetworkStringInitializer)(id __attribute__((ns_consumed)), SEL,
    NSString *, id, va_list) __attribute__((ns_returns_retained));
static _Atomic(IMP) SGNetworkStringInitializerPredecessor;
static Class SGNetworkStringPlaceholderClass;
static Class SGNetworkStringLiteralClass;
static SGFunctionRange SGNetworkStringFactoryRanges[3];
static SGFunctionRange SGNetworkStringInitializerRange, SGNetworkStringWrapperRange;
static const struct mach_header_64 *SGNetworkStringInitializerImage;
typedef CFStringRef (*SGNetworkCopyFormattingDescription)(void *, const void *);
typedef CFStringRef (*SGNetworkContextFormattingDescription)(void *, const void *, const void *, bool, bool *);
static CFStringRef (*SGNetworkCreateWithFormatOriginal)(CFAllocatorRef, SGNetworkCopyFormattingDescription,
    SGNetworkContextFormattingDescription, CFDictionaryRef, CFStringRef, va_list);
static void (*SGNetworkAppendWithFormatOriginal)(CFMutableStringRef, SGNetworkCopyFormattingDescription,
    SGNetworkContextFormattingDescription, CFDictionaryRef, CFStringRef, va_list);
static SGFunctionRange SGNetworkStringAppendRange;
static const struct mach_header_64 *SGNetworkStringAppendImage;
static _Atomic(uintptr_t) SGNetworkStringCreateCallback, SGNetworkStringAppendCallback;

typedef struct SGNetworkStringFormattingScope {
    __unsafe_unretained NSString *format;
    __unsafe_unretained id locale;
    BOOL applicationRequest;
    struct SGNetworkStringFormattingScope *previous;
} SGNetworkStringFormattingScope;
static _Thread_local SGNetworkStringFormattingScope *SGNetworkStringFormatting;

typedef struct SGNetworkStringDescriptionScope {
    SGNetworkCopyFormattingDescription copyDescription;
    struct SGNetworkStringDescriptionScope *previous;
} SGNetworkStringDescriptionScope;
static _Thread_local SGNetworkStringDescriptionScope *SGNetworkStringDescription;

typedef struct SGNetworkArrayFormattingScope {
    __unsafe_unretained id path;
    struct SGNetworkArrayFormattingScope *previous;
} SGNetworkArrayFormattingScope;
static _Thread_local SGNetworkArrayFormattingScope *SGNetworkArrayFormatting;

typedef struct SGNetworkInterfaceListScope {
    struct SGNetworkInterfaceListScope *previous;
    BOOL handledHiddenResponse;
} SGNetworkInterfaceListScope;
static _Thread_local SGNetworkInterfaceListScope *SGNetworkInterfaceList;

typedef struct SGNetworkPathUpdateScope {
    __unsafe_unretained nw_path_t path;
    struct SGNetworkPathUpdateScope *previous;
} SGNetworkPathUpdateScope;
static _Thread_local SGNetworkPathUpdateScope *SGNetworkPathUpdate;

static const struct mach_header *SGNetworkMainImage;
static const char *SGNetworkBundlePath;
static size_t SGNetworkBundlePathLength;
static bool (*SGNetworkMemoryIsImmutable)(const void *, size_t);
static _Atomic(uintptr_t) SGNetworkImmutableCallers[128];
typedef NS_ENUM(NSUInteger, SGNetworkRead) {
    SGNetworkUsesInterface,
    SGNetworkEnumeratesInterfaces,
    SGNetworkDescribesPath,
};
static const char SGNetworkCoreFoundationPath[] = "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation";
static const char SGNetworkFoundationPath[] = "/System/Library/Frameworks/Foundation.framework/Foundation";
static const char SGNetworkSwiftOverlayPath[] = "/usr/lib/swift/libswiftNetwork.dylib";
static const char SGNetworkFrameworkPath[] = "/System/Library/Frameworks/Network.framework/Network";
static _Atomic(uintptr_t) SGNetworkArrayElementCaller;
static uintptr_t SGNetworkObservedStringFormatter;
static _Atomic(uintptr_t) SGNetworkObservedStringDescription;

static const void *SGNetworkCodeAddress(const void *address) {
#if __has_feature(ptrauth_calls)
    return ptrauth_strip(address, ptrauth_key_function_pointer);
#else
    return address;
#endif
}

static uintptr_t SGNetworkReturnAddress(const void *address) {
#if __has_feature(ptrauth_calls)
    return (uintptr_t)ptrauth_strip(address, ptrauth_key_return_address);
#else
    return (uintptr_t)address;
#endif
}

static BOOL SGNetworkAppImage(const Dl_info *image) {
    return image->dli_fbase == SGNetworkMainImage ||
        (SGNetworkBundlePath && !strncmp(image->dli_fname, SGNetworkBundlePath, SGNetworkBundlePathLength));
}

static BOOL SGNetworkDirectAppCaller(const void *address) {
    uintptr_t caller = SGNetworkReturnAddress(address);
    if (!caller) return NO;
    const uintptr_t applicationBit = 1;
    size_t slot = ((caller >> 2) ^ (caller >> 11)) % (sizeof(SGNetworkImmutableCallers) / sizeof(*SGNetworkImmutableCallers));
    uintptr_t cached = atomic_load_explicit(&SGNetworkImmutableCallers[slot], memory_order_relaxed);
    if (caller == (cached & ~applicationBit)) return (cached & applicationBit) != 0;
    Dl_info image = {0};
    if (!dladdr((const void *)caller, &image) || !image.dli_fname || !image.dli_fbase) return NO;
    BOOL application = SGNetworkAppImage(&image);
    // Keep the aligned PC and its classification in one atomic value.
    if (!(caller & applicationBit) && SGNetworkMemoryIsImmutable && SGNetworkMemoryIsImmutable((const void *)caller, 1))
        atomic_store_explicit(&SGNetworkImmutableCallers[slot], caller | (application ? applicationBit : 0), memory_order_relaxed);
    return application;
}

static BOOL SGNetworkOverlayCaller(const void *address) {
    uintptr_t caller = SGNetworkReturnAddress(address);
    Dl_info image = {0};
    return caller && dladdr((const void *)caller, &image) && image.dli_fname && image.dli_fbase &&
        (!strcmp(image.dli_fname, SGNetworkSwiftOverlayPath) || !strcmp(image.dli_fname, SGNetworkFrameworkPath));
}

static id SGNetworkArrayFormattingPath(NSArray *array, id locale, const void *caller) {
    if (locale || object_getClass(array) != SGNetworkSingleArrayClass || array.count != 1) return nil;
    id path = [array objectAtIndex:0];
    return object_getClass(path) == SGNetworkPathClass && SGNetworkDirectAppCaller(caller) ? path : nil;
}

static NSString *SGNetworkDefaultArrayDescription(NSArray *array, SEL selector) {
    NSString *(*original)(NSArray *, SEL) = (NSString *(*)(NSArray *, SEL))
        atomic_load_explicit(&SGNetworkDefaultArrayDescriptionPredecessor, memory_order_acquire);
    __attribute__((objc_precise_lifetime)) id path =
        SGNetworkArrayFormattingPath(array, nil, __builtin_return_address(0));
    if (!path) return original(array, selector);
    __attribute__((objc_precise_lifetime)) NSArray *retainedArray = array;
    SGNetworkArrayFormattingScope scope = {path, SGNetworkArrayFormatting};
    SGNetworkArrayFormatting = &scope;
    @try { return original(retainedArray, selector); }
    @finally { SGNetworkArrayFormatting = scope.previous; }
}

static NSString *SGNetworkArrayDescription(NSArray *array, SEL selector, id locale) {
    NSString *(*original)(NSArray *, SEL, id) = (NSString *(*)(NSArray *, SEL, id))
        atomic_load_explicit(&SGNetworkArrayDescriptionPredecessor, memory_order_acquire);
    __attribute__((objc_precise_lifetime)) id path =
        SGNetworkArrayFormattingPath(array, locale, __builtin_return_address(0));
    if (!path) return original(array, selector, locale);
    __attribute__((objc_precise_lifetime)) NSArray *retainedArray = array;
    SGNetworkArrayFormattingScope scope = {path, SGNetworkArrayFormatting};
    SGNetworkArrayFormatting = &scope;
    @try { return original(retainedArray, selector, locale); }
    @finally { SGNetworkArrayFormatting = scope.previous; }
}

static NSString *SGNetworkArrayIndentedDescription(NSArray *array, SEL selector, id locale, NSUInteger level) {
    NSString *(*original)(NSArray *, SEL, id, NSUInteger) = (NSString *(*)(NSArray *, SEL, id, NSUInteger))
        atomic_load_explicit(&SGNetworkArrayIndentedDescriptionPredecessor, memory_order_acquire);
    __attribute__((objc_precise_lifetime)) id path =
        SGNetworkArrayFormattingPath(array, locale, __builtin_return_address(0));
    if (!path) return original(array, selector, locale, level);
    __attribute__((objc_precise_lifetime)) NSArray *retainedArray = array;
    SGNetworkArrayFormattingScope scope = {path, SGNetworkArrayFormatting};
    SGNetworkArrayFormatting = &scope;
    @try { return original(retainedArray, selector, locale, level); }
    @finally { SGNetworkArrayFormatting = scope.previous; }
}

// Swift's conformance ABI describes this witness without exposing NWPath's
// value layout or requiring a call through the Swift calling convention.
typedef struct {
    int32_t protocol, type, witnessTable;
    uint32_t flags;
} SGNetworkSwiftConformance;

typedef struct {
    int32_t requirement, implementation;
} SGNetworkSwiftResilientWitness;

static const void *SGNetworkSwiftRelativeReference(const int32_t *field, BOOL indirectable) {
    int32_t offset = *field;
    if (!offset) return NULL;
    BOOL indirect = indirectable && (offset & 1);
    const void *address = (const void *)((uintptr_t)field + (intptr_t)(indirect ? offset & ~1 : offset));
    if (!indirect) return address;
    const void *value;
    memcpy(&value, address, sizeof(value));
#if __has_feature(ptrauth_calls)
    value = ptrauth_strip(value, ptrauth_key_process_independent_data);
#endif
    return value;
}

static BOOL SGNetworkSwiftDescriptionWitnessRange(void *handle, const Dl_info *image, SGFunctionRange *range) {
    const SGNetworkSwiftConformance *conformance = dlsym(handle, "$s7Network6NWPathVs28CustomDebugStringConvertibleAAMc");
    const void *type = dlsym(handle, "$s7Network6NWPathVMn");
    const void *protocol = dlsym(RTLD_DEFAULT, "$ss28CustomDebugStringConvertibleMp");
    const void *requirement = dlsym(RTLD_DEFAULT, "$ss28CustomDebugStringConvertibleP16debugDescriptionSSvgTq");
    Dl_info actual = {0}, protocolImage = {0};
    if (!conformance || !type || !protocol || !requirement ||
        !dladdr(conformance, &actual) || actual.dli_fbase != image->dli_fbase ||
        !dladdr(type, &actual) || actual.dli_fbase != image->dli_fbase ||
        !dladdr(protocol, &protocolImage) || !protocolImage.dli_fname ||
        strcmp(protocolImage.dli_fname, "/usr/lib/swift/libswiftCore.dylib") ||
        !dladdr(requirement, &actual) || actual.dli_fbase != protocolImage.dli_fbase) return NO;

    // Direct nominal type, no retroactive/conditional prefix, with resilient
    // witnesses. A generic witness-table tail does not change their location.
    const uint32_t resilient = 1u << 16, genericTable = 1u << 17;
    if (!(conformance->flags & resilient) || (conformance->flags & ~(resilient | genericTable)) ||
        SGNetworkSwiftRelativeReference(&conformance->protocol, YES) != protocol ||
        SGNetworkSwiftRelativeReference(&conformance->type, NO) != type) return NO;
    const uint32_t *count = (const void *)(conformance + 1);
    // CustomDebugStringConvertible has exactly one requirement. Match that
    // requirement's exported identity, not a guessed witness-table slot.
    if (*count != 1) return NO;
    const SGNetworkSwiftResilientWitness *witness = (const void *)(count + 1);
    if (SGNetworkSwiftRelativeReference(&witness->requirement, YES) != requirement) return NO;
    const void *start = SGNetworkSwiftRelativeReference(&witness->implementation, NO);
    return start && dladdr(start, &actual) && actual.dli_fbase == image->dli_fbase &&
        SGResolveFunctionRanges(image->dli_fbase, &start, range, 1);
}

static BOOL SGNetworkSwiftPublicQuery(const Dl_info *image, uintptr_t caller, SGNetworkRead read) {
    BOOL framework = !strcmp(image->dli_fname, SGNetworkFrameworkPath);
    if (!framework && strcmp(image->dli_fname, SGNetworkSwiftOverlayPath)) return NO;

    // Resolve only the public accessor that may have made this native call.
    // The availableInterfaces getter instead returns an array stored at creation.
    static SGFunctionRange ranges[2][3];
    static dispatch_once_t once[2][2];
    NSUInteger owner = framework ? 1 : 0;
    NSUInteger query = read == SGNetworkDescribesPath ? 1 : 0;
    dispatch_once(&once[owner][query], ^{
        void *handle = dlopen(image->dli_fname, RTLD_LAZY | RTLD_NOLOAD | RTLD_LOCAL | RTLD_FIRST);
        if (!handle) return;
        const char *name = read == SGNetworkDescribesPath ? "$s7Network6NWPathV16debugDescriptionSSvg" :
                                                            "$s7Network6NWPathV17usesInterfaceTypeySbAA11NWInterfaceV0dE0OF";
        const void *start = SGNetworkCodeAddress(dlsym(handle, name));
        SGFunctionRange range;
        if (start && SGResolveFunctionRanges(image->dli_fbase, &start, &range, 1))
            ranges[owner][query] = range;
        if (read == SGNetworkDescribesPath && SGNetworkSwiftDescriptionWitnessRange(handle, image, &range))
            ranges[owner][2] = range;
        dlclose(handle);
    });
    SGFunctionRange range = ranges[owner][query];
    if (caller > range.begin && caller <= range.end) return YES;
    if (read != SGNetworkDescribesPath) return NO;
    range = ranges[owner][2];
    return caller > range.begin && caller <= range.end;
}

static BOOL SGNetworkSwiftMessagePathRange(void *handle, const Dl_info *image, SGFunctionRange *range) {
    const void *type = dlsym(handle, "$s7Network17NWConnectionGroupC7MessageCN");
    const void *context = dlsym(handle, "$s7Network17NWConnectionGroupC7MessageCMn");
    const void *method = dlsym(handle, "$s7Network17NWConnectionGroupC7MessageC4pathAA6NWPathVSgvgTq");
    Class (*initializeClass)(Class) = dlsym(RTLD_DEFAULT, "swift_getInitializedObjCClass");
    void *(*lookup)(const void *, const void *, const void *) = dlsym(RTLD_DEFAULT, "swift_lookUpClassMethod");
    Dl_info actual = {0}, runtime = {0};
    if (!type || !context || !method || !initializeClass || !lookup ||
        !dladdr(type, &actual) || actual.dli_fbase != image->dli_fbase ||
        !dladdr(context, &actual) || actual.dli_fbase != image->dli_fbase ||
        !dladdr(method, &actual) || actual.dli_fbase != image->dli_fbase ||
        !dladdr(SGNetworkCodeAddress((const void *)initializeClass), &runtime) || !runtime.dli_fname ||
        strcmp(runtime.dli_fname, "/usr/lib/swift/libswiftCore.dylib") ||
        !dladdr(SGNetworkCodeAddress((const void *)lookup), &actual) || actual.dli_fbase != runtime.dli_fbase) return NO;
    // The legacy nested class name is understood by Swift's ObjC class hook,
    // which requests complete metadata. A dotted nested name is not equivalent.
    Class cls = NSClassFromString(@"_TtCC7Network17NWConnectionGroup7Message");
    if (!cls) return NO;
    cls = initializeClass(cls);
    if ((__bridge const void *)cls != type) return NO;
    // Both runtime entry points use C calling convention. Let Swift interpret
    // its opaque method descriptor and authenticate the native vtable entry.
    const void *start = SGNetworkCodeAddress(lookup((__bridge const void *)cls, method, context));
    return start && dladdr(start, &actual) && actual.dli_fbase == image->dli_fbase &&
        SGResolveFunctionRanges(image->dli_fbase, &start, range, 1);
}

static BOOL SGNetworkSwiftSnapshotFrame(const Dl_info *image, uintptr_t caller) {
    BOOL framework = !strcmp(image->dli_fname, SGNetworkFrameworkPath);
    if (!framework && strcmp(image->dli_fname, SGNetworkSwiftOverlayPath)) return NO;
    static SGFunctionRange ranges[2][2];
    static dispatch_once_t once[2];
    NSUInteger owner = framework ? 1 : 0;
    dispatch_once(&once[owner], ^{
        void *handle = dlopen(image->dli_fname, RTLD_LAZY | RTLD_NOLOAD | RTLD_LOCAL | RTLD_FIRST);
        if (!handle) return;
        const void *start = SGNetworkCodeAddress(dlsym(handle, "$s7Network12NWConnectionC11currentPathAA6NWPathVSgvg"));
        Dl_info actual = {0};
        SGFunctionRange range;
        if (start && dladdr(start, &actual) && actual.dli_fbase == image->dli_fbase &&
            SGResolveFunctionRanges(image->dli_fbase, &start, &range, 1)) ranges[owner][0] = range;
        if (SGNetworkSwiftMessagePathRange(handle, image, &range)) ranges[owner][1] = range;
        dlclose(handle);
    });
    for (NSUInteger i = 0; i < 2; i++)
        if (caller > ranges[owner][i].begin && caller <= ranges[owner][i].end) return YES;
    return NO;
}

static BOOL SGNetworkSwiftSnapshotCaller(uintptr_t caller) {
    void *frames[24];
    int count = backtrace(frames, sizeof(frames) / sizeof(*frames));
    for (int i = 0; i < count; i++) {
        if (SGNetworkReturnAddress(frames[i]) != caller) continue;
        // Only the uninterrupted native snapshot construction is a read scope.
        // Never cross an App/other subsystem to find a deeper, unrelated getter.
        for (; i < count; i++) {
            uintptr_t frame = SGNetworkReturnAddress(frames[i]);
            Dl_info image = {0};
            if (!dladdr((const void *)frame, &image) || !image.dli_fname || !image.dli_fbase ||
                (strcmp(image.dli_fname, SGNetworkSwiftOverlayPath) && strcmp(image.dli_fname, SGNetworkFrameworkPath))) return NO;
            if (SGNetworkSwiftSnapshotFrame(&image, frame)) return YES;
        }
        return NO;
    }
    return NO;
}

static BOOL SGNetworkDisclosureCaller(const void *address, SGNetworkRead read) {
    uintptr_t caller = SGNetworkReturnAddress(address);
    Dl_info image = {0};
    if (!caller || !dladdr((const void *)caller, &image) || !image.dli_fname || !image.dli_fbase) return NO;
    if (SGNetworkAppImage(&image)) return YES;
    if (read != SGNetworkEnumeratesInterfaces) return SGNetworkSwiftPublicQuery(&image, caller, read);
    if (strcmp(image.dli_fname, SGNetworkSwiftOverlayPath) && strcmp(image.dli_fname, SGNetworkFrameworkPath)) return NO;
    return SGNetworkSwiftSnapshotCaller(caller);
}

static BOOL SGNetworkFormattingCaller(const void *address) {
    uintptr_t caller = SGNetworkReturnAddress(address);
    if (!caller) return NO;
    BOOL array = caller == atomic_load_explicit(&SGNetworkArrayElementCaller, memory_order_acquire);
    BOOL observedString = caller == atomic_load_explicit(&SGNetworkObservedStringDescription, memory_order_acquire);
    if (!array && !observedString) return NO;

    // Follow only the verified formatting chain until it returns to the app or
    // another subsystem. An app frame deeper in a system logging stack is insufficient.
    void *frames[16];
    int count = backtrace(frames, sizeof(frames) / sizeof(*frames)), i = 0;
    while (i < count && SGNetworkReturnAddress(frames[i]) != caller) i++;
    if (++i >= count) return NO;
    // The two observed return addresses must belong to the same callback.
    if (!array && SGNetworkReturnAddress(frames[i++]) != SGNetworkObservedStringFormatter) return NO;
    for (; i < count; i++) {
        Dl_info image = {0};
        if (!dladdr((const void *)SGNetworkReturnAddress(frames[i]), &image) || !image.dli_fname || !image.dli_fbase)
            return NO;
        if (SGNetworkAppImage(&image)) return YES;
        if (strcmp(image.dli_fname, SGNetworkCoreFoundationPath) && strcmp(image.dli_fname, SGNetworkFoundationPath))
            return NO;
    }
    return NO;
}

static BOOL SGNetworkHideInterfaceType(void) {
    return SGCurrentMode(@"networkPath") == SGModeUnavailable;
}

static BOOL SGIsCanonicalUTUNName(const char *name) {
    if (strncmp(name, "utun", 4)) return NO;
    const char *number = name + 4;
    size_t digits = strspn(number, "0123456789");
    return digits && !number[digits] && (digits == 1 || number[0] != '0');
}

static BOOL SGConfirmUTUNInterface(int descriptor, const char *name) {
    // XNU's SIOCGIFTYPE returns ifr_type in the request union. The public SDK exposes that union as ifr_addr.
    _Static_assert(sizeof(struct ifreq) == 32 && offsetof(struct ifreq, ifr_addr) == 16, "Unexpected SIOCGIFTYPE request layout");
    struct ifreq request;
    memset(&request, 0, sizeof(request));
    if (strlcpy(request.ifr_name, name, sizeof(request.ifr_name)) >= sizeof(request.ifr_name) ||
        ioctl(descriptor, _IOWR('i', 159, struct ifreq), &request) != 0) return NO;
    struct {
        uint32_t type;
        uint32_t family;
        uint32_t subfamily;
    } interfaceType;
    memcpy(&interfaceType, &request.ifr_addr, sizeof(interfaceType));
    return interfaceType.family == 17; // IFRTYPE_FAMILY_UTUN
}

// The SDK omits net/route.h. These wire constants are from Apple's
// xnu/bsd/net/route.h; the message and link-address layouts come from public headers.
// https://github.com/apple-oss-distributions/xnu/blob/xnu-7195.101.1/bsd/net/route.h
enum {
    SGNetworkRouteVersion = 5,     // RTM_VERSION
    SGNetworkRouteNewAddress = 12, // RTM_NEWADDR
    SGNetworkRouteInterface = 14,  // RTM_IFINFO
    SGNetworkRouteInterfaceAddress = 0x10, // RTA_IFP
};

static BOOL SGFilterNetworkRouteMessages(void *buffer, size_t *length) {
    uint8_t hidden[(UINT16_MAX + 1u) / 8] = {0};
    uint8_t *bytes = buffer;
    int descriptor = -1;
    BOOL socketUnavailable = NO;
    unsigned short currentIndex = 0;
    // Validate before moving any bytes. Native getifaddrs counts and then builds
    // objects from this same response, including each interface's address records.
    for (size_t offset = 0; offset < *length;) {
        size_t remaining = *length - offset;
        unsigned short messageLength;
        if (remaining < 4) goto invalid;
        memcpy(&messageLength, bytes + offset, sizeof(messageLength));
        if (messageLength < 4 || messageLength > remaining ||
            bytes[offset + 2] != SGNetworkRouteVersion) goto invalid;
        if (bytes[offset + 3] == SGNetworkRouteInterface) {
            struct if_msghdr message;
            if (messageLength < sizeof(message)) goto invalid;
            memcpy(&message, bytes + offset, sizeof(message));
            if (!message.ifm_index || message.ifm_addrs != SGNetworkRouteInterfaceAddress) goto invalid;
            currentIndex = message.ifm_index;
            size_t prefix = offsetof(struct sockaddr_dl, sdl_data);
            if (messageLength - sizeof(message) < prefix) goto invalid;
            struct sockaddr_dl link;
            memcpy(&link, bytes + offset + sizeof(message), prefix);
            if (link.sdl_family != AF_LINK || link.sdl_index != currentIndex ||
                link.sdl_len < prefix + link.sdl_nlen + link.sdl_alen + link.sdl_slen ||
                link.sdl_len > messageLength - sizeof(message) || link.sdl_nlen >= IFNAMSIZ) goto invalid;
            char name[IFNAMSIZ];
            memcpy(name, bytes + offset + sizeof(message) + prefix, link.sdl_nlen);
            name[link.sdl_nlen] = '\0';
            if (SGIsCanonicalUTUNName(name) && !socketUnavailable) {
                if (descriptor < 0) {
                    descriptor = socket(AF_INET, SOCK_DGRAM, 0);
                    socketUnavailable = descriptor < 0;
                }
                // As before, a failed type query leaves that interface native.
                if (descriptor >= 0 && SGConfirmUTUNInterface(descriptor, name))
                    hidden[currentIndex / 8] |= (uint8_t)(1u << (currentIndex % 8));
            }
        } else if (bytes[offset + 3] == SGNetworkRouteNewAddress) {
            struct ifa_msghdr message;
            if (messageLength < sizeof(message)) goto invalid;
            memcpy(&message, bytes + offset, sizeof(message));
            if (!currentIndex || message.ifam_index != currentIndex) goto invalid;
        } else {
            goto invalid;
        }
        offset += messageLength;
    }
    if (descriptor >= 0) close(descriptor);

    // Protection may have been disabled during an interface type query.
    if (!SGNetworkHideInterfaceType()) return NO;

    size_t visible = 0;
    for (size_t offset = 0; offset < *length;) {
        unsigned short messageLength, index;
        memcpy(&messageLength, bytes + offset, sizeof(messageLength));
        size_t indexOffset = bytes[offset + 3] == SGNetworkRouteInterface ?
            offsetof(struct if_msghdr, ifm_index) : offsetof(struct ifa_msghdr, ifam_index);
        memcpy(&index, bytes + offset + indexOffset, sizeof(index));
        if (!(hidden[index / 8] & (uint8_t)(1u << (index % 8)))) {
            memmove(bytes + visible, bytes + offset, messageLength);
            visible += messageLength;
        }
        offset += messageLength;
    }
    *length = visible;
    return YES;

invalid:
    if (descriptor >= 0) close(descriptor);
    return NO;
}

static int SGNetworkSysctl(int *name, u_int nameLength, void *output, size_t *outputLength,
                           void *input, size_t inputLength) {
    SGNetworkInterfaceListScope *scope = SGNetworkInterfaceList;
    BOOL response = scope && name && nameLength == 6 && name[0] == CTL_NET && name[1] == PF_ROUTE &&
        name[2] == 0 && name[3] == 0 && name[4] == NET_RT_IFLIST && name[5] == 0 &&
        output && outputLength && !input && inputLength == 0;
    size_t capacity = response ? *outputLength : 0;
    int result = SGNetworkSysctlOriginal(name, nameLength, output, outputLength, input, inputLength);
    if (result != 0 || !response) return result;
    int savedError = errno;
    scope->handledHiddenResponse = NO;
    if (SGNetworkHideInterfaceType())
        scope->handledHiddenResponse = *outputLength <= capacity && SGFilterNetworkRouteMessages(output, outputLength);
    // A response we cannot filter stays untouched for the native constructor.
    // The outer getter rejects its result if protection still requires hiding;
    // manufacturing a sysctl error here would trigger Libinfo's own read retries.
    errno = savedError;
    return result;
}

static int SGGetIfAddrs(struct ifaddrs **addresses) {
    int entryError = errno;
    BOOL direct = SGNetworkDirectAppCaller(__builtin_return_address(0));
    errno = entryError;
    // if_nameindex's native getifaddrs call inherits its outer scope.
    if (!direct) return SGGetIfAddrsOriginal(addresses);
    SGNetworkInterfaceListScope scope = {SGNetworkInterfaceList, NO};
    SGNetworkInterfaceList = &scope;
    int result;
    @try { result = SGGetIfAddrsOriginal(addresses); }
    @finally { SGNetworkInterfaceList = scope.previous; }
    if (result != 0) return result;
    int savedError = errno;
    if (SGNetworkHideInterfaceType() && !scope.handledHiddenResponse) {
        SGFreeIfAddrsNative(*addresses);
        *addresses = NULL;
        errno = EAGAIN;
        return -1;
    }
    errno = savedError;
    return result;
}

static struct if_nameindex *SGIfNameIndex(void) {
    int entryError = errno;
    BOOL direct = SGNetworkDirectAppCaller(__builtin_return_address(0));
    errno = entryError;
    if (!direct) return SGIfNameIndexOriginal();
    SGNetworkInterfaceListScope scope = {SGNetworkInterfaceList, NO};
    SGNetworkInterfaceList = &scope;
    struct if_nameindex *indices;
    @try { indices = SGIfNameIndexOriginal(); }
    @finally { SGNetworkInterfaceList = scope.previous; }
    if (!indices) return NULL;
    int savedError = errno;
    if (SGNetworkHideInterfaceType() && !scope.handledHiddenResponse) {
        SGIfFreeNameIndexNative(indices);
        errno = EAGAIN;
        return NULL;
    }
    errno = savedError;
    return indices;
}

static bool SGPathUsesInterfaceType(nw_path_t path, nw_interface_type_t type) {
    if (!path || !SGNetworkDisclosureCaller(__builtin_return_address(0), SGNetworkUsesInterface))
        return SGPathUsesInterfaceTypeOriginal(path, type);
    if (SGNetworkHideInterfaceType()) return false;
    return SGPathUsesInterfaceTypeOriginal(path, type) && !SGNetworkHideInterfaceType();
}

static nw_path_monitor_update_handler_t SGNetworkPathUpdateHandler(nw_path_monitor_update_handler_t handler) {
    // The native setter owns the wrapper; ARC keeps the original handler alive.
    // Borrow only this callback's path, without retaining its monitor or moving queues.
    return ^(nw_path_t path) {
        SGNetworkPathUpdateScope scope = {path, SGNetworkPathUpdate};
        SGNetworkPathUpdate = &scope;
        @try { handler(path); }
        @finally { SGNetworkPathUpdate = scope.previous; }
    };
}

static void SGPathMonitorSetUpdateHandler(nw_path_monitor_t monitor, nw_path_monitor_update_handler_t handler) {
    const void *caller = __builtin_return_address(0);
    BOOL direct = SGNetworkDirectAppCaller(caller) || SGNetworkOverlayCaller(caller);
    SGPathMonitorSetUpdateHandlerOriginal(monitor, handler && direct ? SGNetworkPathUpdateHandler(handler) : handler);
}

static void SGConnectionSetPathChangedHandler(nw_connection_t connection, nw_connection_path_event_handler_t handler) {
    const void *caller = __builtin_return_address(0);
    BOOL direct = SGNetworkDirectAppCaller(caller) || SGNetworkOverlayCaller(caller);
    SGConnectionSetPathChangedHandlerOriginal(connection, handler && direct ? SGNetworkPathUpdateHandler(handler) : handler);
}

static void SGPathEnumerateInterfaces(nw_path_t path, SGNetworkInterfaceVisitor visitor) {
    const void *caller = __builtin_return_address(0);
    BOOL observedPath = path && SGNetworkPathUpdate && path == SGNetworkPathUpdate->path &&
        SGNetworkOverlayCaller(caller);
    if (!path || !visitor || (!observedPath && !SGNetworkDisclosureCaller(caller, SGNetworkEnumeratesInterfaces))) {
        SGPathEnumerateInterfacesOriginal(path, visitor);
        return;
    }
    if (SGNetworkHideInterfaceType()) return;
    SGPathEnumerateInterfacesOriginal(path, ^bool(nw_interface_t interface) {
        return !SGNetworkHideInterfaceType() && visitor(interface);
    });
}

static const char *SGNetworkPathStatusDescription(nw_path_t path) {
    switch (SGPathGetStatus(path)) {
        case nw_path_status_satisfied: return "<Network path: satisfied>";
        case nw_path_status_unsatisfied: return "<Network path: unsatisfied>";
        case nw_path_status_satisfiable: return "<Network path: connection required>";
        default: return "<Network path>";
    }
}

static BOOL SGNetworkStringFormattingCaller(const void *address, const SGFunctionRange *ranges, size_t rangeCount) {
    uintptr_t caller = SGNetworkReturnAddress(address);
    BOOL nativeEntry = NO;
    for (size_t i = 0; i < rangeCount; i++) {
        SGFunctionRange range = ranges[i];
        if (range.begin && caller > range.begin && caller <= range.end) {
            nativeEntry = YES;
            break;
        }
    }
    if (!nativeEntry) return SGNetworkDirectAppCaller(address);

    // Only this formatting entry's immediately enclosing App call establishes the request.
    // The hook supplies its own return address, so that pair is at the top of this stack.
    void *frames[6];
    int count = backtrace(frames, sizeof(frames) / sizeof(*frames));
    for (int i = 0; i + 1 < count; i++)
        if (SGNetworkReturnAddress(frames[i]) == caller)
            return SGNetworkDirectAppCaller(frames[i + 1]);
    return NO;
}

static BOOL SGNetworkStringCallbackMatches(SGNetworkCopyFormattingDescription callback,
    const struct mach_header_64 *expected, _Atomic(uintptr_t) *cached) {
    const void *address = SGNetworkCodeAddress((const void *)callback);
    if (!address) return NO;
    if ((uintptr_t)address == atomic_load_explicit(cached, memory_order_relaxed)) return YES;
    Dl_info image = {0};
    if (!dladdr(address, &image) || image.dli_fbase != expected) return NO;
    atomic_store_explicit(cached, (uintptr_t)address, memory_order_relaxed);
    return YES;
}

static const char *SGNetworkStringLiteralASCII(CFStringRef format) {
    if (!format || object_getClass((__bridge id)format) != SGNetworkStringLiteralClass) return NULL;
    return CFStringGetCStringPtr(format, kCFStringEncodingASCII);
}

static BOOL SGNetworkStringLiteralHasNoObjectConversion(CFStringRef format) {
    const char *characters = SGNetworkStringLiteralASCII(format);
    // Object conversions, including positional and external formats, require '@'.
    // Use the full native length so an embedded NUL cannot hide a conversion.
    return characters && !memchr(characters, '@', (size_t)CFStringGetLength(format));
}

static NSString *SGNetworkStringInitWithFormat(id object __attribute__((ns_consumed)), SEL selector,
    NSString *format, id locale, va_list arguments) __attribute__((ns_returns_retained));
__attribute__((disable_tail_calls))
static NSString *SGNetworkStringInitWithFormat(id object __attribute__((ns_consumed)), SEL selector,
    NSString *format, id locale, va_list arguments) {
    SGNetworkStringInitializer original = (SGNetworkStringInitializer)
        atomic_load_explicit(&SGNetworkStringInitializerPredecessor, memory_order_acquire);
    if (!locale && !SGNetworkStringFormatting && !SGNetworkStringDescription && !SGNetworkArrayFormatting &&
        SGNetworkStringLiteralHasNoObjectConversion((__bridge CFStringRef)format))
        return original(object, selector, format, locale, arguments);
    BOOL applicationRequest = object_getClass(object) == SGNetworkStringPlaceholderClass &&
        SGNetworkStringFormattingCaller(__builtin_return_address(0), SGNetworkStringFactoryRanges,
            sizeof(SGNetworkStringFactoryRanges) / sizeof(*SGNetworkStringFactoryRanges));
    if (!applicationRequest && !SGNetworkStringFormatting)
        return original(object, selector, format, locale, arguments);
    __attribute__((objc_precise_lifetime)) id path = nil;
    if (applicationRequest && !locale) {
        CFStringRef nativeFormat = (__bridge CFStringRef)format;
        const char *literal = SGNetworkStringLiteralASCII(nativeFormat);
        // Only immutable system format bytes establish the argument type before CF parses it.
        if (literal && CFStringGetLength(nativeFormat) == 2 && memcmp(literal, "%@", 2) == 0) {
            va_list observed;
            va_copy(observed, arguments);
            __unsafe_unretained id candidate = va_arg(observed, id);
            va_end(observed);
            if (object_getClass(candidate) == SGNetworkPathClass) path = candidate;
        }
    }
    SGNetworkStringFormattingScope scope = {format, locale, applicationRequest, SGNetworkStringFormatting};
    SGNetworkStringFormatting = &scope;
    NSString *result;
    @try { result = original(object, selector, format, locale, arguments); }
    @finally { SGNetworkStringFormatting = scope.previous; }
    return result && path && SGNetworkHideInterfaceType() ? @(SGNetworkPathStatusDescription(path)) : result;
}

static CFStringRef SGNetworkStringCopyDescription(void *value, const void *formatOptions) {
    SGNetworkCopyFormattingDescription original = SGNetworkStringDescription->copyDescription;
    __unsafe_unretained id candidate = (__bridge id)value;
    BOOL isPath = object_getClass(candidate) == SGNetworkPathClass;
    if (!isPath && (!SGNetworkArrayFormatting || !SGNetworkArrayFormatting->path))
        return original(value, formatOptions);
    // Every callback shadows an outer array/path scope, including non-path values.
    SGNetworkArrayFormattingScope scope = {isPath ? candidate : nil, SGNetworkArrayFormatting};
    SGNetworkArrayFormatting = &scope;
    CFStringRef result;
    @try { result = original(value, formatOptions); }
    @finally { SGNetworkArrayFormatting = scope.previous; }
    // The formatter consumes the original callback's retained CF result.
    return result;
}

static CFStringRef SGNetworkCreateWithFormat(CFAllocatorRef allocator,
    SGNetworkCopyFormattingDescription copyDescription, SGNetworkContextFormattingDescription contextDescription,
    CFDictionaryRef formatOptions, CFStringRef format, va_list arguments) {
    SGNetworkStringFormattingScope *request = SGNetworkStringFormatting;
    if (!request || !request->applicationRequest || (__bridge const void *)request->format != format ||
        (__bridge const void *)request->locale != formatOptions)
        return SGNetworkCreateWithFormatOriginal(allocator, copyDescription, contextDescription, formatOptions, format, arguments);
    uintptr_t caller = SGNetworkReturnAddress(__builtin_return_address(0));
    BOOL nativeCall = caller > SGNetworkStringInitializerRange.begin && caller <= SGNetworkStringInitializerRange.end;
    BOOL tailCall = caller > SGNetworkStringWrapperRange.begin && caller <= SGNetworkStringWrapperRange.end;
    if ((!nativeCall && !tailCall) ||
        !SGNetworkStringCallbackMatches(copyDescription, SGNetworkStringInitializerImage, &SGNetworkStringCreateCallback))
        return SGNetworkCreateWithFormatOriginal(allocator, copyDescription, contextDescription, formatOptions, format, arguments);

    SGNetworkStringDescriptionScope scope = {copyDescription, SGNetworkStringDescription};
    SGNetworkStringDescription = &scope;
    CFStringRef result;
    @try {
        result = SGNetworkCreateWithFormatOriginal(allocator, SGNetworkStringCopyDescription,
            contextDescription, formatOptions, format, arguments);
    } @finally { SGNetworkStringDescription = scope.previous; }
    return result;
}

static void SGNetworkAppendWithFormat(CFMutableStringRef outputString,
    SGNetworkCopyFormattingDescription copyDescription, SGNetworkContextFormattingDescription contextDescription,
    CFDictionaryRef formatOptions, CFStringRef format, va_list arguments) {
    if (formatOptions || !copyDescription ||
        (!contextDescription && !SGNetworkStringFormatting && !SGNetworkStringDescription && !SGNetworkArrayFormatting &&
         SGNetworkStringLiteralHasNoObjectConversion(format)) ||
        !SGNetworkStringFormattingCaller(__builtin_return_address(0), &SGNetworkStringAppendRange, 1) ||
        !SGNetworkStringCallbackMatches(copyDescription, SGNetworkStringAppendImage, &SGNetworkStringAppendCallback)) {
        SGNetworkAppendWithFormatOriginal(outputString, copyDescription, contextDescription, formatOptions, format, arguments);
        return;
    }

    SGNetworkStringDescriptionScope scope = {copyDescription, SGNetworkStringDescription};
    SGNetworkStringDescription = &scope;
    @try {
        SGNetworkAppendWithFormatOriginal(outputString, SGNetworkStringCopyDescription,
            contextDescription, formatOptions, format, arguments);
    } @finally { SGNetworkStringDescription = scope.previous; }
}

static NSString *SGPathDescription(id object, SEL selector) {
    NSString *(*original)(id, SEL) = (NSString *(*)(id, SEL))
        atomic_load_explicit(&SGPathDescriptionPredecessor, memory_order_acquire);
    const void *caller = __builtin_return_address(0);
    if (object_getClass(object) != SGNetworkPathClass ||
        (!(SGNetworkArrayFormatting && SGNetworkArrayFormatting->path == object) &&
         !SGNetworkDisclosureCaller(caller, SGNetworkDescribesPath) && !SGNetworkFormattingCaller(caller)))
        return original(object, selector);
    if (SGNetworkHideInterfaceType()) return @(SGNetworkPathStatusDescription(object));
    NSString *description = original(object, selector);
    return SGNetworkHideInterfaceType() ? @(SGNetworkPathStatusDescription(object)) : description;
}

static char *SGPathCopyDescription(nw_path_t path) {
    if (!path || object_getClass(path) != SGNetworkPathClass || !SGNetworkDirectAppCaller(__builtin_return_address(0)))
        return SGPathCopyDescriptionOriginal(path);
    if (SGNetworkHideInterfaceType()) return strdup(SGNetworkPathStatusDescription(path));
    char *description = SGPathCopyDescriptionOriginal(path);
    if (!SGNetworkHideInterfaceType()) return description;
    free(description);
    return strdup(SGNetworkPathStatusDescription(path));
}

static const struct mach_header_64 *SGNetworkLibraryImage(const void *function, const char *path) {
    const void *address = SGNetworkCodeAddress(function);
    Dl_info image = {0};
    if (!address || !dladdr(address, &image) || !image.dli_fname || strcmp(image.dli_fname, path)) return NULL;
    return image.dli_fbase;
}

static BOOL SGInstallQualifiedNetworkFunction(SGResolvedFunctionHook installResolvedHook, const char *symbol,
                                               void *address, void *replacement, void **original) {
    if (installResolvedHook) return installResolvedHook(symbol, address, replacement, original);
    return SGInstallFunctionHook(symbol, replacement, original);
}

static BOOL SGInstallNetworkLibraryFunction(SGResolvedFunctionHook installResolvedHook, const char *symbol,
                                            const char *path, void *replacement, void **original) {
    void *address = dlsym(RTLD_DEFAULT, symbol);
    return SGNetworkLibraryImage(address, path) &&
        SGInstallQualifiedNetworkFunction(installResolvedHook, symbol, address, replacement, original);
}

static BOOL SGInstallNetworkDescriptionHook(Class cls, Method method, IMP replacement,
                                            _Atomic(IMP) *predecessor) {
    if (!method) return NO;
    IMP current = method_getImplementation(method);
    if (!current || current == replacement) return NO;
    // The backend can publish the replacement before returning its predecessor.
    atomic_store_explicit(predecessor, current, memory_order_release);
    IMP original = NULL;
    if (!SGInstallInstanceHook(cls, method_getName(method), replacement, &original)) return NO;
    atomic_store_explicit(predecessor, original, memory_order_release);
    return YES;
}

static Method SGNetworkArrayDescriptionMethod(Class cls, SEL selector, const char *encoding) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || strcmp(method_getTypeEncoding(method), encoding)) return NULL;
    Class owner = cls;
    while (class_getSuperclass(owner) && method == class_getInstanceMethod(class_getSuperclass(owner), selector))
        owner = class_getSuperclass(owner);
    const char *path = class_getImageName(owner);
    if (!path || (strcmp(path, SGNetworkFoundationPath) && strcmp(path, SGNetworkCoreFoundationPath))) return NULL;
    // An NSArray category may live in the other Foundation image. Authenticate
    // the defining class and the resolved implementation independently.
    const void *implementation = (const void *)method_getImplementation(method);
    return SGNetworkLibraryImage(implementation, SGNetworkFoundationPath) ||
        SGNetworkLibraryImage(implementation, SGNetworkCoreFoundationPath) ? method : NULL;
}

@interface SGNetworkFormattingSample : NSObject
@property (nonatomic, copy) NSString *text;
@property (nonatomic) uintptr_t caller;
@property (nonatomic) uintptr_t parentCaller;
@property (nonatomic) NSUInteger calls;
@end

@implementation SGNetworkFormattingSample
- (NSString *)description {
    _caller = SGNetworkReturnAddress(__builtin_return_address(0));
    _calls++;
    void *frames[8];
    int count = backtrace(frames, sizeof(frames) / sizeof(*frames));
    for (int i = 0; i + 1 < count; i++) {
        if (SGNetworkReturnAddress(frames[i]) != _caller) continue;
        _parentCaller = SGNetworkReturnAddress(frames[i + 1]);
        break;
    }
    return _text;
}
@end

static BOOL SGNetworkFormattingSamplesMatch(NSString *result, SGNetworkFormattingSample *first,
                                            SGNetworkFormattingSample *second) {
    if (!result || first.calls != 1 || second.calls != 1 || first.caller != second.caller) return NO;
    NSRange firstText = [result rangeOfString:first.text], secondText = [result rangeOfString:second.text];
    return firstText.location != NSNotFound && secondText.location != NSNotFound &&
        NSMaxRange(firstText) <= secondText.location;
}

static void SGResolveNetworkArrayElementCaller(void) {
    SGNetworkFormattingSample *first = [SGNetworkFormattingSample new];
    SGNetworkFormattingSample *second = [SGNetworkFormattingSample new];
    first.text = @"ReverieArrayFirst";
    second.text = @"ReverieArraySecond";
    NSArray *array = @[first, second];

    SEL selector = @selector(descriptionWithLocale:indent:);
    Method method = SGNetworkArrayDescriptionMethod(object_getClass(array), selector, "@32@0:8@16Q24");
    if (!method) return;
    IMP implementation = method_getImplementation(method);
    const void *start = SGNetworkCodeAddress((const void *)implementation);
    Dl_info image = {0};
    SGFunctionRange range = {0};
    if (!dladdr(start, &image) || !SGResolveFunctionRanges(image.dli_fbase, &start, &range, 1)) return;

    // Locate the native element dispatch with owned values before wrapping any array selectors.
    NSString *(*describe)(NSArray *, SEL, id, NSUInteger) = (NSString *(*)(NSArray *, SEL, id, NSUInteger))implementation;
    NSString *result = describe(array, selector, nil, 0);
    if (!SGNetworkFormattingSamplesMatch(result, first, second) ||
        first.caller <= range.begin || first.caller > range.end) return;
    atomic_store_explicit(&SGNetworkArrayElementCaller, first.caller, memory_order_release);
}

static Method SGNetworkStringFormattingMethod(Class cls, SEL selector, const char *encoding,
                                               const struct mach_header_64 **image) {
    const char *classPath = cls ? class_getImageName(cls) : NULL;
    if (!classPath || (strcmp(classPath, SGNetworkFoundationPath) && strcmp(classPath, SGNetworkCoreFoundationPath)))
        return NULL;
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || strcmp(method_getTypeEncoding(method), encoding)) return NULL;
    Class owner = cls;
    while (class_getSuperclass(owner) && method == class_getInstanceMethod(class_getSuperclass(owner), selector))
        owner = class_getSuperclass(owner);
    const char *ownerPath = class_getImageName(owner);
    if (!ownerPath || (strcmp(ownerPath, SGNetworkFoundationPath) && strcmp(ownerPath, SGNetworkCoreFoundationPath)))
        return NULL;
    const void *implementation = (const void *)method_getImplementation(method);
    *image = SGNetworkLibraryImage(implementation, SGNetworkFoundationPath);
    if (!*image) *image = SGNetworkLibraryImage(implementation, SGNetworkCoreFoundationPath);
    return *image ? method : NULL;
}

static void SGResolveNetworkStringDescriptionCallers(void) {
    const void *callback = dlsym(RTLD_DEFAULT, "_NSDescriptionWithLocaleFunc");
    const struct mach_header_64 *image = SGNetworkLibraryImage(callback, SGNetworkFoundationPath);
    const void *start = SGNetworkCodeAddress(callback);
    SGFunctionRange range = {0};
    if (!image || !SGResolveFunctionRanges(image, &start, &range, 1)) return;

    SGNetworkFormattingSample *first = [SGNetworkFormattingSample new];
    SGNetworkFormattingSample *second = [SGNetworkFormattingSample new];
    first.text = @"ReverieFormatFirst";
    second.text = @"ReverieFormatSecond";
    NSString *result = [NSString stringWithFormat:@"%@|%@", first, second];
    if (!SGNetworkFormattingSamplesMatch(result, first, second) ||
        first.caller <= range.begin || first.caller > range.end ||
        !first.parentCaller || first.parentCaller != second.parentCaller) return;
    Dl_info parent = {0};
    if (!dladdr((const void *)first.parentCaller, &parent) || !parent.dli_fname ||
        strcmp(parent.dli_fname, SGNetworkCoreFoundationPath) ||
        !SGResolveContainingFunctionRange(parent.dli_fbase, (const void *)(first.parentCaller - 1), &range)) return;
    // Publish the two observed addresses together before callback matching can use them.
    SGNetworkObservedStringFormatter = first.parentCaller;
    atomic_store_explicit(&SGNetworkObservedStringDescription, first.caller, memory_order_release);
}

static void SGResolveNetworkStringFactories(void) {
    Class string = NSString.class;
    const struct {
        Class cls;
        SEL selector;
    } methods[] = {
        {object_getClass(string), @selector(stringWithFormat:)},
        {object_getClass(string), @selector(localizedStringWithFormat:)},
        {string, @selector(stringByAppendingFormat:)},
    };
    for (size_t i = 0; i < sizeof(methods) / sizeof(*methods); i++) {
        const struct mach_header_64 *image = NULL;
        Method method = SGNetworkStringFormattingMethod(methods[i].cls, methods[i].selector, "@24@0:8@16", &image);
        if (!method) continue;
        const void *start = SGNetworkCodeAddress((const void *)method_getImplementation(method));
        SGFunctionRange range;
        if (SGResolveFunctionRanges(image, &start, &range, 1)) SGNetworkStringFactoryRanges[i] = range;
    }
}

static void SGInstallNetworkStringFormattingHook(NSMutableArray<NSString *> *entries,
    SGResolvedFunctionHook installResolvedHook, BOOL pathDescriptionReady) {
    if (strcmp(@encode(va_list), "*")) return;
    id placeholder = [NSString alloc];
    Class cls = object_getClass(placeholder);
    if (![cls isSubclassOfClass:NSString.class]) return;
    SEL initializer = sel_registerName("initWithFormat:locale:arguments:");
    const struct mach_header_64 *initializerImage = NULL;
    Method method = SGNetworkStringFormattingMethod(cls, initializer, "@40@0:8@16@24*32", &initializerImage);
    if (!method) return;
    SGFunctionRange initializerRange = {0}, wrapperRange = {0};
    BOOL plainDescription = pathDescriptionReady &&
        !class_getInstanceMethod(SGNetworkPathClass, @selector(descriptionWithLocale:)) &&
        !class_getInstanceMethod(SGNetworkPathClass, @selector(descriptionWithLocale:indent:));
    BOOL descriptionReady = plainDescription;
    if (descriptionReady) {
        const void *nativeStart = SGNetworkCodeAddress((const void *)method_getImplementation(method));
        const void *wrapperStart = SGNetworkCodeAddress((const void *)SGNetworkStringInitWithFormat);
        Dl_info wrapperImage = {0};
        if (!SGResolveFunctionRanges(initializerImage, &nativeStart, &initializerRange, 1) ||
            !dladdr(wrapperStart, &wrapperImage) || !wrapperImage.dli_fbase ||
            !SGResolveFunctionRanges(wrapperImage.dli_fbase, &wrapperStart, &wrapperRange, 1)) descriptionReady = NO;
    }
    SGResolveNetworkStringFactories();
    if (plainDescription && SGNetworkStringFactoryRanges[0].begin) SGResolveNetworkStringDescriptionCallers();
    SGNetworkStringPlaceholderClass = cls;
    if (!SGInstallNetworkDescriptionHook(cls, method, (IMP)SGNetworkStringInitWithFormat,
                                        &SGNetworkStringInitializerPredecessor)) return;
    [entries addObject:@"Direct application formatting of a single path reports only the connection status while hidden"];
    if (!descriptionReady) return;

    const char *symbol = "_CFStringCreateWithFormatAndArgumentsAux2";
    void *auxiliary = dlsym(RTLD_DEFAULT, symbol);
    const struct mach_header_64 *auxiliaryImage = SGNetworkLibraryImage(auxiliary, SGNetworkCoreFoundationPath);
    if (!auxiliaryImage || SGNetworkLibraryImage(dlsym(RTLD_DEFAULT, "CFStringCreateWithFormatAndArguments"),
        SGNetworkCoreFoundationPath) != auxiliaryImage) return;
    SGNetworkStringInitializerRange = initializerRange;
    SGNetworkStringWrapperRange = wrapperRange;
    SGNetworkStringInitializerImage = initializerImage;
    if (SGInstallQualifiedNetworkFunction(installResolvedHook, symbol, auxiliary,
                                          (void *)SGNetworkCreateWithFormat, (void **)&SGNetworkCreateWithFormatOriginal))
        [entries addObject:@"Application string formatting protects path objects in the native description callback"];
}

static void SGInstallNetworkStringAppendingHook(NSMutableArray<NSString *> *entries,
    SGResolvedFunctionHook installResolvedHook, BOOL pathDescriptionReady) {
    if (strcmp(@encode(va_list), "*") || !pathDescriptionReady ||
        class_getInstanceMethod(SGNetworkPathClass, @selector(descriptionWithLocale:)) ||
        class_getInstanceMethod(SGNetworkPathClass, @selector(descriptionWithLocale:indent:))) return;
    id string = [NSMutableString string];
    Class cls = object_getClass(string);
    if (![cls isSubclassOfClass:NSMutableString.class]) return;
    const struct mach_header_64 *methodImage = NULL;
    Method method = SGNetworkStringFormattingMethod(cls, @selector(appendFormat:), "v24@0:8@16", &methodImage);
    if (!method) return;
    const void *start = SGNetworkCodeAddress((const void *)method_getImplementation(method));
    SGFunctionRange range;
    if (!SGResolveFunctionRanges(methodImage, &start, &range, 1)) return;

    const char *symbol = "_CFStringAppendFormatAndArgumentsAux2";
    void *auxiliary = dlsym(RTLD_DEFAULT, symbol);
    const struct mach_header_64 *auxiliaryImage = SGNetworkLibraryImage(auxiliary, SGNetworkCoreFoundationPath);
    if (!auxiliaryImage || SGNetworkLibraryImage(dlsym(RTLD_DEFAULT, "CFStringAppendFormatAndArguments"),
        SGNetworkCoreFoundationPath) != auxiliaryImage) return;
    SGNetworkStringAppendRange = range;
    SGNetworkStringAppendImage = auxiliaryImage;
    if (SGInstallQualifiedNetworkFunction(installResolvedHook, symbol, auxiliary,
                                          (void *)SGNetworkAppendWithFormat, (void **)&SGNetworkAppendWithFormatOriginal))
        [entries addObject:@"Application mutable string formatting protects path objects in the native description callback"];
}

static void SGInstallNetworkArrayDescriptionHooks(void) {
    SGResolveNetworkArrayElementCaller();
    // NSArray falls back to -description only when neither locale selector is
    // implemented by the element. Only qualify the single-element wrappers
    // here. Native collection calls can still be attributed when they occur.
    if (class_getInstanceMethod(SGNetworkPathClass, @selector(descriptionWithLocale:)) ||
        class_getInstanceMethod(SGNetworkPathClass, @selector(descriptionWithLocale:indent:))) return;
    Class cls = object_getClass(@[NSNull.null]);
    const char *path = class_getImageName(cls);
    if (!path || (strcmp(path, SGNetworkFoundationPath) && strcmp(path, SGNetworkCoreFoundationPath))) return;
    SEL plain = @selector(description), description = @selector(descriptionWithLocale:),
        indented = @selector(descriptionWithLocale:indent:);
    Method plainMethod = SGNetworkArrayDescriptionMethod(cls, plain, "@16@0:8");
    Method method = SGNetworkArrayDescriptionMethod(cls, description, "@24@0:8@16");
    Method indentedMethod = SGNetworkArrayDescriptionMethod(cls, indented, "@32@0:8@16Q24");
    SGNetworkSingleArrayClass = cls;
    SGInstallNetworkDescriptionHook(cls, plainMethod, (IMP)SGNetworkDefaultArrayDescription,
                                    &SGNetworkDefaultArrayDescriptionPredecessor);
    SGInstallNetworkDescriptionHook(cls, method, (IMP)SGNetworkArrayDescription,
                                    &SGNetworkArrayDescriptionPredecessor);
    SGInstallNetworkDescriptionHook(cls, indentedMethod, (IMP)SGNetworkArrayIndentedDescription,
                                    &SGNetworkArrayIndentedDescriptionPredecessor);
}

static void SGInstallNetworkPathDescriptionHooks(NSMutableArray<NSString *> *entries, SGResolvedFunctionHook installResolvedHook) {
    const void *status = dlsym(RTLD_DEFAULT, "nw_path_get_status");
    Class pathClass;
    const struct mach_header_64 *image;
    BOOL objectDescription = SGNetworkPathObjectDescriptionCapability(status, &pathClass, &image) == SGCapabilityPresent;
    if (!objectDescription) {
        // The C export reads the native path directly, without calling -description.
        pathClass = objc_lookUpClass("NWConcrete_nw_path");
        const char *classImage = pathClass ? class_getImageName(pathClass) : NULL;
        image = SGNetworkLibraryImage(status, SGNetworkLibraryPath);
        if (!classImage || strcmp(classImage, SGNetworkLibraryPath) || !image) return;
    }
    SGPathGetStatus = (nw_path_status_t (*)(nw_path_t))status;
    SGNetworkPathClass = pathClass;

    // Inspect the native consumer before changing either dispatch. Installation
    // of the C export does not depend on the Objective-C hook succeeding.
    Method method = objectDescription ? class_getInstanceMethod(pathClass, @selector(description)) : NULL;
    const void *consumer = method ? SGNetworkCodeAddress((const void *)method_getImplementation(method)) : NULL;
    const char *symbol = "nw_path_copy_description";
    void *copyDescription = dlsym(RTLD_DEFAULT, symbol);
    BOOL copyReady = SGNetworkLibraryImage(copyDescription, SGNetworkLibraryPath) == image &&
        SGNetworkPathDescriptionContract(image, consumer, SGNetworkCodeAddress(copyDescription));

    if (objectDescription) {
        Class literal = object_getClass(@"%@");
        const char *literalImage = class_getImageName(literal);
        if (literalImage && (!strcmp(literalImage, SGNetworkCoreFoundationPath) || !strcmp(literalImage, SGNetworkFoundationPath)))
            SGNetworkStringLiteralClass = literal;
        BOOL pathDescriptionReady = SGInstallNetworkDescriptionHook(pathClass, method,
            (IMP)SGPathDescription, &SGPathDescriptionPredecessor);
        if (pathDescriptionReady) {
            [entries addObject:@"Objective-C path descriptions report only the connection status while hidden"];
            SGInstallNetworkArrayDescriptionHooks();
        }
        SGInstallNetworkStringFormattingHook(entries, installResolvedHook, pathDescriptionReady);
        SGInstallNetworkStringAppendingHook(entries, installResolvedHook, pathDescriptionReady);
    }

    if (copyReady && SGInstallQualifiedNetworkFunction(installResolvedHook, symbol, copyDescription,
                                                       (void *)SGPathCopyDescription, (void **)&SGPathCopyDescriptionOriginal))
        [entries addObject:@"Direct calls to nw_path_copy_description report only the connection status while hidden"];
}

static BOOL SGInstallNetworkRouteHook(SGResolvedFunctionHook installResolvedHook) {
    if (SGNetworkSysctlOriginal) return YES;
    return SGInstallNetworkLibraryFunction(installResolvedHook, "sysctl", SGNetworkRouteImagePath,
                                           (void *)SGNetworkSysctl, (void **)&SGNetworkSysctlOriginal);
}

static void SGInstallNetworkInterfaceListHook(NSMutableArray<NSString *> *entries, SGResolvedFunctionHook installResolvedHook) {
    const char *symbol = "getifaddrs";
    void *get = dlsym(RTLD_DEFAULT, symbol);
    const void *release = dlsym(RTLD_DEFAULT, "freeifaddrs");
    const struct mach_header_64 *image = SGNetworkLibraryImage(get, SGNetworkInterfaceListImagePath);
    if (!image || SGNetworkLibraryImage(release, SGNetworkInterfaceListImagePath) != image) return;
    if (!SGInstallNetworkRouteHook(installResolvedHook)) return;
    SGFreeIfAddrsNative = (void (*)(struct ifaddrs *))release;
    if (SGInstallQualifiedNetworkFunction(installResolvedHook, symbol, get,
                                          (void *)SGGetIfAddrs, (void **)&SGGetIfAddrsOriginal))
        [entries addObject:@"Direct getifaddrs calls omit confirmed utun interfaces while hidden"];
}

static void SGInstallNetworkInterfaceIndexHook(NSMutableArray<NSString *> *entries, SGResolvedFunctionHook installResolvedHook) {
    const char *symbol = "if_nameindex";
    void *get = dlsym(RTLD_DEFAULT, symbol);
    const void *release = dlsym(RTLD_DEFAULT, "if_freenameindex");
    const struct mach_header_64 *image = SGNetworkLibraryImage(get, SGNetworkInterfaceListImagePath);
    if (!image || SGNetworkLibraryImage(release, SGNetworkInterfaceListImagePath) != image) return;
    if (!SGInstallNetworkRouteHook(installResolvedHook)) return;
    SGIfFreeNameIndexNative = (void (*)(struct if_nameindex *))release;
    if (SGInstallQualifiedNetworkFunction(installResolvedHook, symbol, get,
                                          (void *)SGIfNameIndex, (void **)&SGIfNameIndexOriginal))
        [entries addObject:@"Direct if_nameindex calls omit confirmed utun interfaces while hidden"];
}

void SGInstallNetworkPathHooks(SGResolvedFunctionHook installResolvedHook) {
    // An injected loader can precede the executable in dyld's image list.
    // Match the selected App/process bundle instead of assigning index zero.
    NSString *mainExecutable = NSBundle.mainBundle.executablePath.stringByResolvingSymlinksInPath;
    const char *executable = NULL;
    uint32_t count = _dyld_image_count();
    for (uint32_t index = 0; mainExecutable && index < count; index++) {
        const char *name = _dyld_get_image_name(index);
        if (name && [@(name).stringByResolvingSymlinksInPath isEqual:mainExecutable]) {
            SGNetworkMainImage = _dyld_get_image_header(index);
            executable = name;
            break;
        }
    }
    NSString *bundlePath = executable ? [@(executable) stringByDeletingLastPathComponent] : nil;
    if ([bundlePath.pathExtension isEqual:@"appex"]) {
        NSString *parent = bundlePath.stringByDeletingLastPathComponent;
        if ([@[@"PlugIns", @"Extensions"] containsObject:parent.lastPathComponent] &&
            [parent.stringByDeletingLastPathComponent.pathExtension isEqual:@"app"])
            bundlePath = parent.stringByDeletingLastPathComponent;
    }
    if ([@[@"app", @"appex"] containsObject:bundlePath.pathExtension ?: @""]) {
        SGNetworkBundlePath = strdup([[bundlePath stringByAppendingString:@"/"] fileSystemRepresentation]);
        if (SGNetworkBundlePath) SGNetworkBundlePathLength = strlen(SGNetworkBundlePath);
    }
    SGNetworkMemoryIsImmutable = dlsym(RTLD_DEFAULT, "_dyld_is_memory_immutable");

    NSMutableArray<NSString *> *entries = [NSMutableArray new];
    if (SGInstallNetworkLibraryFunction(installResolvedHook, "nw_path_uses_interface_type", SGNetworkLibraryPath,
                                        (void *)SGPathUsesInterfaceType, (void **)&SGPathUsesInterfaceTypeOriginal))
        [entries addObject:@"Connection type checks report no matching interface while hidden"];
    if (SGInstallNetworkLibraryFunction(installResolvedHook, "nw_path_enumerate_interfaces", SGNetworkLibraryPath,
                                        (void *)SGPathEnumerateInterfaces, (void **)&SGPathEnumerateInterfacesOriginal))
        [entries addObject:@"Interface enumeration reports no entries while hidden"];
    if (SGPathEnumerateInterfacesOriginal &&
        SGInstallNetworkLibraryFunction(installResolvedHook, "nw_path_monitor_set_update_handler", SGNetworkLibraryPath,
                                        (void *)SGPathMonitorSetUpdateHandler, (void **)&SGPathMonitorSetUpdateHandlerOriginal))
        [entries addObject:@"Path monitor interface snapshots follow the current connection-type setting"];
    if (SGPathEnumerateInterfacesOriginal &&
        SGInstallNetworkLibraryFunction(installResolvedHook, "nw_connection_set_path_changed_handler", SGNetworkLibraryPath,
                                        (void *)SGConnectionSetPathChangedHandler, (void **)&SGConnectionSetPathChangedHandlerOriginal))
        [entries addObject:@"Connection path updates follow the current connection-type setting"];
    SGInstallNetworkPathDescriptionHooks(entries, installResolvedHook);
    SGInstallNetworkInterfaceListHook(entries, installResolvedHook);
    SGInstallNetworkInterfaceIndexHook(entries, installResolvedHook);
    SGRegisterModule(@"networkPath", entries.count ? @"partial" : @"unavailable", entries);
}
