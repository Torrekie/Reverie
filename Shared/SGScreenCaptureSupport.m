#import "SGScreenCaptureSupport.h"
#import "SGMethodArguments.h"
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#include <stdlib.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static void SGScreenCaptureFindClass(const char *name, Class __unsafe_unretained *result) {
    // Retaining a class can start its initialization. Avoid ARC's ownership
    // handoff for a Class return while inspecting the other class's metadata.
    __unsafe_unretained Class cls = objc_lookUpClass(name);
    const char *image = cls ? class_getImageName(cls) : NULL;
    *result = image && !strcmp(image, SGScreenCaptureImage) ? cls : Nil;
}

static const void *SGScreenCaptureMethodAddress(Method method) {
    const void *address = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    return address;
}

static const struct mach_header_64 *SGScreenCaptureMethodImage(Method method) {
    if (!method) return NULL;
    const void *address = SGScreenCaptureMethodAddress(method);
    Dl_info info = {0};
    return dladdr(address, &info) && info.dli_fname && !strcmp(info.dli_fname, SGScreenCaptureImage) ? info.dli_fbase : NULL;
}

static BOOL SGScreenCaptureSignature(Method method, const char *returnType, unsigned arguments,
                                     const char *const *argumentTypes) {
    if (!SGScreenCaptureMethodImage(method) || method_getNumberOfArguments(method) != arguments) return NO;
    char *actual = method_copyReturnType(method);
    BOOL matches = actual && !strcmp(actual, returnType);
    free(actual);
    for (unsigned index = 0; matches && index < arguments; index++) {
        actual = method_copyArgumentType(method, index);
        const char *expected = argumentTypes[index];
        const char *type = actual ? actual + strspn(actual, "rnNoORV") : NULL;
        matches = type && (!strcmp(type, expected) ||
            (index >= 2 && !strcmp(expected, @encode(id)) && type[0] == '@' && type[1] != '?'));
        free(actual);
    }
    return matches;
}

// A missing optional selector must not send +resolveInstanceMethod: while
// either class is initializing. Inspect method lists in normal lookup order.
static Method SGScreenCaptureFindMethod(__unsafe_unretained Class cls, const char *name) {
    SEL selector = sel_registerName(name);
    for (; cls; cls = class_getSuperclass(cls)) {
        unsigned count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        Method found = NULL;
        for (unsigned i = 0; i < count; i++) {
            if (method_getName(methods[i]) == selector) { found = methods[i]; break; }
        }
        free(methods);
        if (found) return found;
    }
    return NULL;
}

static BOOL SGScreenCaptureHasMethod(__unsafe_unretained Class cls, const char *name, const char *returnType,
                                     unsigned arguments, const char *const *argumentTypes) {
    return SGScreenCaptureSignature(SGScreenCaptureFindMethod(cls, name), returnType, arguments, argumentTypes);
}

#if defined(__arm64__)
// The native update can log a configuration and immediately acknowledge it.
// Check both log paths, with and without a caller's completion.
typedef struct {
    SGMethodArguments args;
    unsigned retained;
    BOOL completed;
} SGScreenCaptureUpdatePath;

static BOOL SGScreenCaptureValue(SGMethodValue value, SGMethodValueKind kind, uintptr_t origin) {
    return value.kind == kind && value.value == origin;
}

// ARC's register-specific entry points take their object in the named register.
static unsigned SGScreenCaptureARCRegister(const char *name, const char *operation) {
    size_t length = strlen(operation);
    if (strncmp(name, operation, length)) return 32;
    const char *suffix = name + length;
    if (!*suffix) return 0;
    if (strncmp(suffix, "_x", 2) || suffix[2] < '1' || suffix[2] > '9') return 32;
    unsigned reg = suffix[2] - '0';
    if (!suffix[3]) return reg;
    if (suffix[3] < '0' || suffix[3] > '9' || suffix[4]) return 32;
    reg = reg * 10 + suffix[3] - '0';
    return reg < 31 ? reg : 32;
}

static BOOL SGScreenCaptureUpdateCall(SGScreenCaptureUpdatePath *path, const struct mach_header_64 *image,
                                      uintptr_t pc, uint32_t op) {
    SGMethodValue *x = path->args.x, result = {0};
    const char *name = SGMethodRuntimeCall(pc, op);
    if (name) {
        unsigned reg = SGScreenCaptureARCRegister(name, "objc_retain");
        BOOL retain = reg != 32;
        if (!retain) reg = SGScreenCaptureARCRegister(name, "objc_release");
        if (reg == 32 || x[reg].kind != SGValueInput || (x[reg].value != 2 && x[reg].value != 3)) return NO;
        unsigned bit = 1u << x[reg].value;
        if (retain == !!(path->retained & bit)) return NO;
        path->retained ^= bit;
        if (retain) result = x[reg];
    } else {
        name = SGMethodCallInImage(pc, op, "/usr/lib/system/libsystem_trace.dylib");
        if (!name) return NO;
        if (!strcmp(name, "_os_log_impl")) {
            if (!SGScreenCaptureValue(x[0], SGValueNumber, (uintptr_t)image) ||
                x[3].kind != SGValueNumber || !SGMethodSectionContains(image, "__TEXT", "__oslogstring", x[3].value, 1) ||
                x[4].kind != SGValueFrame || x[4].value < x[31].value || x[4].value >= path->args.frameSize ||
                x[5].kind != SGValueNumber || x[5].value > path->args.frameSize - x[4].value) return NO;
        } else if (strcmp(name, "os_log_type_enabled")) return NO;
    }
    SGMethodClearVolatileArguments(&path->args);
    x[0] = result;
    return YES;
}

// Packed log records include unaligned stores. Only allow them within the
// current frame, invalidating every saved value that the store overlaps.
static BOOL SGScreenCaptureLogStore(SGMethodArguments *args, uint32_t op) {
    unsigned base = (op >> 5) & 31;
    if (args->x[base].kind != SGValueFrame) return NO;
    size_t size = 1u << (op >> 30);
    uintptr_t offset = args->x[base].value;
    if ((op & 0x3bc00000) == 0x39000000) offset += ((op >> 10) & 4095) * size;
    else if ((op & 0x3be00c00) == 0x38000000) offset += (int32_t)(op << 11) >> 23;
    else return NO;
    if (offset < args->x[31].value || offset > args->frameSize - size) return NO;
    for (size_t i = offset / 8; i <= (offset + size - 1) / 8; i++) args->stack[i] = (SGMethodValue){0};
    return YES;
}

static BOOL SGScreenCaptureAcknowledgement(const struct mach_header_64 *image, uintptr_t pc, uintptr_t end,
                                          SGScreenCaptureUpdatePath path, BOOL supplied, unsigned forks) {
    SGMethodArguments *args = &path.args;
    SGMethodValue *x = args->x;
    enum { Completion = 3, InvokeSlot, Invoke };
    while (pc < end) {
        uint32_t op = *(const uint32_t *)pc;
        uintptr_t next = pc + 4;
        unsigned dst = op & 31, base = (op >> 5) & 31;
        BOOL conditional = (op & 0xff000010) == 0x54000000;
        if (conditional || (op & 0x7e000000) == 0x34000000) {
            uintptr_t target = pc + SGMethodConditionalOffset(op);
            if (target <= pc || target >= end) return NO;
            if (!conditional && (op >> 31) && SGScreenCaptureValue(x[dst], SGValueInput, Completion)) {
                if (supplied == !!(op & (1u << 24))) next = target;
            } else {
                if (!forks) return NO;
                forks--;
                if (!SGScreenCaptureAcknowledgement(image, target, end, path, supplied, forks)) return NO;
            }
        } else if ((op & 0xfc000000) == 0x94000000) {
            if (!SGScreenCaptureUpdateCall(&path, image, pc, op)) return NO;
        } else if (SGScreenCaptureValue(x[base], SGValueInput, Completion) &&
                   ((op & 0xffe00c00) == 0xf8400c00 || (op & 0xffc00000) == 0xf9400000)) {
            // Validate the Blocks ABI invoke field without reading a live block.
            BOOL indexed = (op & 0xffe00c00) == 0xf8400c00;
            size_t offset = indexed ? (op >> 12) & 511 : ((op >> 10) & 4095) * 8;
            if (!supplied || dst == 31 || (indexed && dst == base) || offset != 2 * sizeof(void *)) return NO;
            if (indexed) x[base] = (SGMethodValue){SGValueReturn, InvokeSlot};
            x[dst] = (SGMethodValue){SGValueReturn, Invoke};
        } else if ((op & 0xfffffc1f) == 0xd63f0000 || (op & 0xfffffc00) == 0xd73f0800) {
            if (!supplied || path.completed || !SGScreenCaptureValue(x[base], SGValueReturn, Invoke) ||
                ((op & (1u << 24)) && !SGScreenCaptureValue(x[dst], SGValueReturn, InvokeSlot)) ||
                !SGScreenCaptureValue(x[0], SGValueInput, Completion) ||
                !SGScreenCaptureValue(x[1], SGValueNumber, 0)) return NO;
            path.completed = YES;
            SGMethodClearVolatileArguments(args);
        } else if (op == 0xd65f03c0 || op == 0xd65f0bff || op == 0xd65f0fff ||
                   (op & 0xffc0001f) == 0x5500001f) {
            return path.completed == supplied && !path.retained && SGMethodFrameRestored(args);
        } else if ((op & 0xbfc00000) == 0xb9400000 || (op & 0xffc00000) == 0xfd400000) {
            // The log level, stream identifier and log constants prove nothing
            // about the completion. Discard their provenance without reading them.
            if (dst == 31) return NO;
            if (op & (1u << 26)) args->d[dst] = (SGMethodValue){0};
            else x[dst] = (SGMethodValue){0};
        } else if (op != 0xdac1a7fe && (op & 0x7f80001f) != 0x7100001f &&
                   !SGMethodMoveInFrame(args, image, pc, op) && !SGScreenCaptureLogStore(args, op)) return NO;
        pc = next;
    }
    return NO;
}
#endif

static BOOL SGScreenCaptureUpdateOnlyCompletes(Method method) {
#if defined(__arm64__)
    const struct mach_header_64 *image = SGScreenCaptureMethodImage(method);
    const void *address = SGScreenCaptureMethodAddress(method);
    SGFunctionRange function;
    if (!SGResolveFunctionRanges(image, &address, &function, 1) || (function.end - function.begin) % 4 ||
        function.end - function.begin > 512) return NO;
    SGScreenCaptureUpdatePath path = {.args = {0}};
    SGMethodEnterFrame(&path.args);
    path.args.x[2] = (SGMethodValue){SGValueInput, 2};
    path.args.x[3] = (SGMethodValue){SGValueInput, 3};
    return SGScreenCaptureAcknowledgement(image, function.begin, function.end, path, YES, 3) &&
        SGScreenCaptureAcknowledgement(image, function.begin, function.end, path, NO, 3);
#else
    return NO;
#endif
}

static Method SGScreenCaptureDeclaredMethod(__unsafe_unretained Class cls, const char *name) {
    if (!cls) return NULL;
    unsigned count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    SEL selector = sel_registerName(name);
    Method match = NULL;
    for (unsigned i = 0; i < count; i++) {
        if (method_getName(methods[i]) != selector) continue;
        if (match) { match = NULL; break; }
        match = methods[i];
    }
    free(methods);
    return match;
}

static void SGScreenCaptureFindStartProxy(SGScreenCaptureSupport *support) {
    const char *path = "/System/Library/Frameworks/ReplayKit.framework/ReplayKit";
    __unsafe_unretained Class proxy = objc_lookUpClass("RPDaemonProxy");
    const char *owner = proxy ? class_getImageName(proxy) : NULL;
    if (!owner || strcmp(owner, path)) return;
    Method method = SGScreenCaptureDeclaredMethod(proxy, SGScreenCaptureStartRequestName);
    Dl_info image;
    if (!method || !dladdr(SGScreenCaptureMethodAddress(method), &image) ||
        !image.dli_fname || strcmp(image.dli_fname, path)) return;

    // This optional stream request has a different reply from the required
    // in-app recording methods. The short method encoding only describes a block.
    __unsafe_unretained Protocol *protocol = objc_getProtocol("RPDaemonProtocol");
    if (!protocol || !class_conformsToProtocol(proxy, protocol)) return;
    SEL selector = method_getName(method);
    const char *basic = "Vv72@0:8@16@24@32@40@48@56@?64";
    const char *full = "Vv72@0:8@\"NSString\"16@\"NSDictionary\"24@\"NSDictionary\"32@\"NSString\"40"
                       "@\"NSDictionary\"48@\"NSString\"56@?<v@?@\"NSError\">64";
    const char *types = method_getTypeEncoding(method);
    // Only the local implementation may omit the protocol's oneway qualifier.
    if (!types || strcmp(types, types[0] == 'V' ? basic : basic + 1)) return;
    struct objc_method_description declaration = protocol_getMethodDescription(protocol, selector, NO, YES);
    if (declaration.name != selector || !declaration.types || strcmp(declaration.types, basic) ||
        protocol_getMethodDescription(protocol, selector, YES, YES).name) return;
    typedef const char *(*ExtendedTypes)(Protocol *, SEL, BOOL, BOOL);
    ExtendedTypes readTypes = (ExtendedTypes)dlsym(RTLD_DEFAULT, "_protocol_getMethodTypeEncoding");
    const void *address = (const void *)readTypes;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    if (!address || !dladdr(address, &image) || !image.dli_fname || strcmp(image.dli_fname, "/usr/lib/libobjc.A.dylib")) return;
    const char *extended = readTypes(protocol, selector, NO, YES);
    if (!extended || strcmp(extended, full)) return;
    support->startProxy = proxy;
    support->submitStart = method_getImplementation(method);
}

static SGScreenCaptureStreamConfigIMP SGScreenCaptureFindStartConfiguration(__unsafe_unretained Class stream) {
    Method start = SGScreenCaptureDeclaredMethod(stream, "startCaptureWithCompletionHandler:");
    const struct mach_header_64 *image = SGScreenCaptureMethodImage(start);
    if (!image) return NULL;
    const char *startArguments[] = {@encode(id), @encode(SEL), "@?"};
    const char *getterArguments[] = {@encode(id), @encode(SEL)};
    Method configuration = SGScreenCaptureDeclaredMethod(stream, "streamConfig");
    Method serialize = SGScreenCaptureDeclaredMethod(stream, "serializeStreamProperties");
    if (!SGScreenCaptureSignature(start, @encode(void), 3, startArguments) ||
        SGScreenCaptureMethodImage(serialize) != image ||
        !SGScreenCaptureSignature(serialize, @encode(id), 2, getterArguments) ||
        SGScreenCaptureMethodImage(configuration) != image ||
        !SGScreenCaptureSignature(configuration, @encode(id), 2, getterArguments)) return NULL;
    return (SGScreenCaptureStreamConfigIMP)method_getImplementation(configuration);
}

void SGReadScreenCaptureSupport(SGScreenCaptureSupport *support) {
    *support = (SGScreenCaptureSupport){0};
    // Inspect the original methods before either class is hooked. This shared
    // step only reads runtime metadata and never waits for +initialize.
    SGScreenCaptureFindClass("SCStreamConfiguration", &support->configuration);
    SGScreenCaptureFindClass("SCStream", &support->stream);
    SGScreenCaptureFindClass("SCClipBufferingOutput", &support->clip);
    __unsafe_unretained Class filter = Nil;
    SGScreenCaptureFindClass("SCContentFilter", &filter);
    const char *getter[] = {@encode(id), @encode(SEL)};
    const char *setter[] = {@encode(id), @encode(SEL), @encode(BOOL)};
    const char *add[] = {@encode(id), @encode(SEL), @encode(id), @encode(NSInteger), @encode(dispatch_queue_t), "^@"};
    const char *remove[] = {@encode(id), @encode(SEL), @encode(id), @encode(NSInteger), "^@"};
    const char *initialize[] = {@encode(id), @encode(SEL), @encode(id), @encode(id), @encode(id)};
    const char *update[] = {@encode(id), @encode(SEL), @encode(id), "@?"};
    support->configurationMicrophone =
        SGScreenCaptureHasMethod(support->configuration, "captureMicrophone", @encode(BOOL), 2, getter) &&
        SGScreenCaptureHasMethod(support->configuration, "setCaptureMicrophone:", @encode(void), 3, setter);
    // The iOS picker can supply the microphone choice through its filter.
    BOOL microphone = support->configurationMicrophone ||
        SGScreenCaptureHasMethod(filter, "isMicrophoneEnabled", @encode(BOOL), 2, getter);
    support->streamOutput = microphone &&
        SGScreenCaptureHasMethod(support->stream, "addStreamOutput:type:sampleHandlerQueue:error:", @encode(BOOL), 6, add) &&
        SGScreenCaptureHasMethod(support->stream, "removeStreamOutput:type:error:", @encode(BOOL), 5, remove);
    support->streamInit = support->configurationMicrophone &&
        SGScreenCaptureHasMethod(support->stream, "initWithFilter:configuration:delegate:", @encode(id), 5, initialize);
    Method configurationUpdate = SGScreenCaptureFindMethod(support->stream, "updateConfiguration:completionHandler:");
    if (support->configurationMicrophone && SGScreenCaptureSignature(configurationUpdate, @encode(void), 4, update)) {
        support->updateOnlyCompletes = SGScreenCaptureUpdateOnlyCompletes(configurationUpdate);
        support->streamUpdate = !support->updateOnlyCompletes;
    }
    if (support->configurationMicrophone)
        support->streamConfiguration = SGScreenCaptureFindStartConfiguration(support->stream);
    if (support->streamConfiguration) {
        SGScreenCaptureFindStartProxy(support);
        const char *file[] = {@encode(id), @encode(SEL), @encode(id), "^@"};
        const char *action[] = {@encode(id), @encode(SEL), "@?"};
        const char *export[] = {@encode(id), @encode(SEL), @encode(id), @encode(NSTimeInterval), "@?"};
        // A missing proxy declaration prevents confirming a muted submission.
        // It must not disable removal of existing file and clip outputs.
        support->fileOutputs =
            SGScreenCaptureHasMethod(support->stream, "addRecordingOutput:error:", @encode(BOOL), 4, file) &&
            SGScreenCaptureHasMethod(support->stream, "removeRecordingOutput:error:", @encode(BOOL), 4, file) &&
            SGScreenCaptureHasMethod(support->stream, "addClipBufferingOutput:error:", @encode(BOOL), 4, file) &&
            SGScreenCaptureHasMethod(support->stream, "removeClipBufferingOutput:error:", @encode(BOOL), 4, file) &&
            SGScreenCaptureHasMethod(support->stream, "stopCaptureWithCompletionHandler:", @encode(void), 3, action) &&
            SGScreenCaptureHasMethod(support->clip, "exportClipToURL:duration:completionHandler:", @encode(void), 5, export);
    }
}
