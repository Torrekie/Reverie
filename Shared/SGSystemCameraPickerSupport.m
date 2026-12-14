#import "SGSystemCameraPickerSupport.h"
#import "SGMethodArguments.h"
#import <dlfcn.h>
#import <mach-o/loader.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static BOOL SGPickerUIKitPath(const char *path) {
    return path && (!strcmp(path, "/System/Library/Frameworks/UIKit.framework/UIKit") ||
        !strcmp(path, "/System/Library/PrivateFrameworks/UIKitCore.framework/UIKitCore"));
}

static const void *SGPickerUIKitMethodAddress(Method method) {
    const void *address = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    return address;
}

static const struct mach_header_64 *SGPickerUIKitMethodImage(Method method) {
    const void *address = SGPickerUIKitMethodAddress(method);
    Dl_info info = {0};
    return dladdr(address, &info) && SGPickerUIKitPath(info.dli_fname) ? info.dli_fbase : NULL;
}

const char SGPickerChildCompletionSignature[] = "v20@?0@\"UIViewController\"8B16";

#if defined(__arm64__)
static BOOL SGPickerValue(SGMethodValue value, SGMethodValueKind kind, uintptr_t origin) {
    return value.kind == kind && value.value == origin;
}

// Follow only the empty-child return. UIKit must leave the navigation stack
// alone and forward the original outer completion exactly once if supplied.
static BOOL SGPickerEmptyChildReturn(const struct mach_header_64 *image, SGFunctionRange function,
                                     size_t completionOffset, BOOL supplied) {
    enum { Block, Callback, InvokeSlot, Invoke };
    SGMethodArguments state = {0};
    SGMethodEnterFrame(&state);
    SGMethodValue *x = state.x;
    x[0] = (SGMethodValue){SGValueInput, Block};
    x[1] = x[2] = (SGMethodValue){SGValueNumber, 0};
    BOOL called = NO;
    for (uintptr_t pc = function.begin; pc < function.end;) {
        uint32_t op = *(const uint32_t *)pc;
        uintptr_t next = pc + 4;
        unsigned dst = op & 31, base = (op >> 5) & 31;
        if ((op & 0x7c000000) == 0x14000000) {
            BOOL tail = !(op >> 31);
            const char *name = SGMethodRuntimeCall(pc, op | 0x80000000);
            if (!name || !SGPickerValue(x[0], SGValueNumber, 0)) return NO;
            BOOL retain = !strcmp(name, "objc_retain");
            if (!retain && strcmp(name, "objc_release")) return NO;
            if (tail) return !retain && called == supplied && SGMethodFrameRestored(&state);
            SGMethodClearVolatileArguments(&state);
            if (retain) x[0] = (SGMethodValue){SGValueNumber, 0};
        } else if ((op & 0x7e000000) == 0x34000000) { // CBZ / CBNZ
            if (!(op >> 31) || dst == 31) return NO;
            BOOL present = SGPickerValue(x[dst], SGValueInput, Callback);
            if (!present && !SGPickerValue(x[dst], SGValueNumber, 0)) return NO;
            if (present == !!(op & (1u << 24))) next = pc + SGMethodConditionalOffset(op);
        } else if ((op & 0xffc00000) == 0xf9400000 && SGPickerValue(x[base], SGValueInput, Block)) {
            if (dst == 31 || ((op >> 10) & 4095) * 8 != completionOffset) return NO;
            x[dst] = supplied ? (SGMethodValue){SGValueInput, Callback} : (SGMethodValue){SGValueNumber, 0};
        } else if (SGPickerValue(x[base], SGValueInput, Callback) &&
                   ((op & 0xffc00000) == 0xf9400000 || (op & 0xffe00c00) == 0xf8400c00)) {
            // The invoke pointer is the third word of a block. Authenticated
            // calls also carry the address of this slot as their modifier.
            BOOL indexed = (op & 0xffe00c00) == 0xf8400c00;
            size_t offset = indexed ? (op >> 12) & 511 : ((op >> 10) & 4095) * 8;
            if (offset != 2 * sizeof(void *) || dst == 31 || (indexed && dst == base)) return NO;
            if (indexed) x[base] = (SGMethodValue){SGValueReturn, InvokeSlot};
            x[dst] = (SGMethodValue){SGValueReturn, Invoke};
        } else if ((op & 0xfffffc1f) == 0xd63f0000 || (op & 0xfffffc00) == 0xd73f0800) {
            if (!supplied || called || !SGPickerValue(x[0], SGValueInput, Callback) ||
                !SGPickerValue(x[base], SGValueReturn, Invoke) ||
                ((op & (1u << 24)) && !SGPickerValue(x[dst], SGValueReturn, InvokeSlot))) return NO;
            called = YES;
            SGMethodClearVolatileArguments(&state);
        } else if ((op & 0x7e000000) == 0x36000000) {
            if (next >= function.end || (*(const uint32_t *)next & 0xffe0001f) != 0xd4200000) return NO;
            next = pc + SGMethodConditionalOffset(op);
        } else if (op == 0xd65f03c0 || op == 0xd65f0fff || op == 0xd65f0bff) {
            return called == supplied && SGMethodFrameRestored(&state);
        } else if (!SGMethodMoveInFrame(&state, image, pc, op)) return NO;
        if (next <= pc) return NO;
        pc = next;
    }
    return NO;
}

// Establish the private block ABI from UIKit's own setup message. The two
// argument encodings for the methods alone only say that a block is passed.
static BOOL SGPickerSetupAllowsEmptyChild(const struct mach_header_64 *image, SGFunctionRange setup, SEL create) {
    if (setup.end - setup.begin > 1024) return NO;
    SGMethodArguments state = {0};
    SGMethodEnterFrame(&state);
    SGMethodValue *x = state.x;
    x[0] = (SGMethodValue){SGValueInput, 0};
    x[2] = (SGMethodValue){SGValueInput, 2};
    for (uintptr_t pc = setup.begin; pc < setup.end; pc += 4) {
        uint32_t op = *(const uint32_t *)pc;
        if (SGMethodMoveInFrame(&state, image, pc, op)) continue;
        const char *name = SGMethodRuntimeCall(pc, op);
        if (!name) return NO;
        if (!strcmp(name, "objc_retain")) {
            SGMethodValue argument = x[0];
            SGMethodClearVolatileArguments(&state);
            x[0] = argument;
            continue;
        }
        if (strcmp(name, "objc_msgSend") || !SGPickerValue(x[0], SGValueInput, 0) ||
            x[1].kind != SGValueNumber || (SEL)x[1].value != create || x[2].kind != SGValueFrame ||
            x[2].value < x[31].value || x[2].value >= state.frameSize || x[2].value % 8) return NO;
        const SGMethodValue *literal = state.stack + x[2].value / 8;
        SGFunctionRange invoke;
        size_t size;
        if (!SGMethodStackBlock(image, literal, state.frameSize - x[2].value, SGPickerChildCompletionSignature,
                                &size, &invoke) || invoke.end - invoke.begin > 1024 || size % 8) return NO;
        size_t completionOffset = 0;
        BOOL capturesPicker = NO;
        for (size_t i = 4; i < size / 8; i++) {
            if (SGPickerValue(literal[i], SGValueInput, 0)) capturesPicker = YES;
            if (SGPickerValue(literal[i], SGValueInput, 2)) completionOffset = i * 8;
        }
        return capturesPicker && completionOffset &&
            SGPickerEmptyChildReturn(image, invoke, completionOffset, NO) &&
            SGPickerEmptyChildReturn(image, invoke, completionOffset, YES);
    }
    return NO;
}
#endif

static SGCapability SGPickerOwnMethodCapability(Class cls, SEL selector, const char *encoding,
    const struct mach_header_64 *image, Method (*lookup)(Class, SEL)) {
    Method method = lookup(cls, selector);
    if (!method || method == lookup(class_getSuperclass(cls), selector)) return SGCapabilityIncompatible;
    const struct mach_header_64 *owner = SGPickerUIKitMethodImage(method);
    if (!owner) return SGCapabilityUnconfirmed;
    return owner == image && !strcmp(method_getTypeEncoding(method), encoding) ?
        SGCapabilityPresent : SGCapabilityIncompatible;
}

SGCapability SGSystemCameraPickerResultCapability(Class picker, Method (*lookup)(Class, SEL)) {
    if (!picker) return SGCapabilityAbsent;
    const char *path = class_getImageName(picker);
    Dl_info image = {0};
    if (!SGPickerUIKitPath(path) || !dladdr((__bridge const void *)picker, &image) ||
        !image.dli_fname || strcmp(path, image.dli_fname)) return SGCapabilityUnconfirmed;
    return SGPickerOwnMethodCapability(picker, sel_registerName("_imagePickerDidCompleteWithInfo:"),
        "v24@0:8@16", image.dli_fbase, lookup);
}

SGCapability SGSystemCameraPickerCancellationCapability(Class picker, Class navigation,
    Method (*lookup)(Class, SEL), BOOL *resultMatches, SGSystemCameraPickerConstruction *construction) {
    if (!picker) return SGCapabilityAbsent;
    if (!SGPickerUIKitPath(class_getImageName(picker))) return SGCapabilityUnconfirmed;
    if (!navigation || class_getSuperclass(picker) != navigation) return SGCapabilityIncompatible;
    const char *create = "_createInitialControllerWithCompletion:";
    Method constructor = lookup(picker, sel_registerName(create));
    if (!constructor) return SGCapabilityIncompatible;
    const struct mach_header_64 *image = SGPickerUIKitMethodImage(constructor);
    if (!image) return SGCapabilityUnconfirmed;

    const struct { const char *name; const char *encoding; } methods[] = {
        {create, "v24@0:8@?16"},
        {"_setupControllersForCurrentSourceTypeWithCompletion:", "v24@0:8@?16"},
        {"_cameraViewController", "@16@0:8"},
        {"_viewControllerPresentationDidInitiate", "v16@0:8"},
        {"_imagePickerDidCancel", "v16@0:8"},
        {"sourceType", "q16@0:8"},
        {"viewDidDisappear:", "v20@0:8B16"},
    };
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(*methods); i++) {
        SGCapability capability = SGPickerOwnMethodCapability(picker, sel_registerName(methods[i].name),
            methods[i].encoding, image, lookup);
        if (capability != SGCapabilityPresent) return capability;
    }
    SEL appear = sel_registerName("viewDidAppear:");
    SGCapability appearance = SGPickerOwnMethodCapability(navigation, appear, "v20@0:8B16", image, lookup);
    if (appearance != SGCapabilityPresent) return appearance;
    if (lookup(picker, appear) != lookup(navigation, appear)) return SGCapabilityIncompatible;

    if (resultMatches)
        *resultMatches = SGPickerOwnMethodCapability(picker, sel_registerName("_imagePickerDidCompleteWithInfo:"),
            "v24@0:8@16", image, lookup) == SGCapabilityPresent;
    Method setup = lookup(picker, sel_registerName("_setupControllersForCurrentSourceTypeWithCompletion:"));
    const void *starts[] = {SGPickerUIKitMethodAddress(setup), SGPickerUIKitMethodAddress(constructor)};
    SGFunctionRange ranges[2];
    if (SGResolveFunctionRanges(image, starts, ranges, 2)) {
        construction->setup = ranges[0];
        construction->create = ranges[1];
#if defined(__arm64__)
        construction->emptyChild = SGPickerSetupAllowsEmptyChild(image, ranges[0], method_getName(constructor));
#endif
    }
    return SGCapabilityPresent;
}
