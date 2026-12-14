#import "SGNetworkDescription.h"
#import "../Shared/SGMethodArguments.h"
#import <objc/runtime.h>
#include <mach-o/getsect.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif
#include <dlfcn.h>
#include <string.h>

#if defined(__arm64__)
// A typed -description supplies self and _cmd. Verify that only self reaches
// the C export's first ordinary objc_retain. At that call the ABI ends the
// lifetime of unsaved argument registers, including the incidental _cmd.
// Neither prologue may consume other incoming arguments or spill them.
static uintptr_t SGNetworkDescriptionEntry(const struct mach_header_64 *image, SGFunctionRange range,
                                            SGMethodArguments *state, uintptr_t guard) {
    SGMethodEnterFrame(state);
    SGMethodValue *x = state->x;
    x[0] = (SGMethodValue){SGValueInput, 0};
    for (unsigned i = 19; i <= 29; i++) x[i] = (SGMethodValue){SGValueInput, i};
    for (uintptr_t pc = range.begin; pc < range.end && pc - range.begin < 256; pc += 4) {
        uint32_t op = *(const uint32_t *)pc;
        if ((op & 0xfc000000) == 0x94000000) {
            if (x[0].kind != SGValueInput || x[0].value != 0) return 0;
            return pc;
        }
        unsigned dst = op & 31, base = (op >> 5) & 31;
        if (op == 0xd503201f || op == 0xd503233f || op == 0xd503237f) continue;
        if ((op & 0xffc00000) == 0xa9800000 || (op & 0xffc00000) == 0xa9000000) {
            unsigned other = (op >> 10) & 31;
            if (base != 31 || dst < 19 || dst == 31 || other < 19 || other == 31 ||
                x[dst].kind != SGValueInput || x[other].kind != SGValueInput) return 0;
        } else if ((op & 0xbf800000) == 0x91000000) {
            if (x[base].kind != SGValueFrame || dst < 19) return 0;
        } else if (guard && (op & 0x1f000000) == 0x10000000) {
            if (!dst || dst >= 19) return 0;
        } else if (guard && (op & 0xffc00000) == 0xf9400000) {
            if (!dst || dst >= 19 || x[base].kind != SGValueNumber) return 0;
            if (x[base].value == guard && !((op >> 10) & 4095)) {
                x[dst] = (SGMethodValue){SGValueReturn, guard};
                continue;
            }
        } else if (guard && ((op & 0xffe00c00) == 0xf8000000 || (op & 0xffc00000) == 0xf9000000)) {
            if (x[dst].kind != SGValueReturn || x[dst].value != guard || x[base].kind != SGValueFrame) return 0;
        } else return 0;
        if (!SGMethodMoveInFrame(state, image, pc, op)) return 0;
    }
    return 0;
}

static BOOL SGNetworkPathInput(const struct mach_header_64 *image, SGFunctionRange range) {
    SGMethodArguments state = {0};
    uintptr_t guard = (uintptr_t)dlsym(RTLD_DEFAULT, "__stack_chk_guard");
    uintptr_t pc = SGNetworkDescriptionEntry(image, range, &state, guard);
    if (!pc) return NO;
    const char *name = SGMethodRuntimeCall(pc, *(const uint32_t *)pc);
    return name && !strcmp(name, "objc_retain");
}

enum { SGPathBuffer = 1, SGPathAllocator, SGPathContentsAllocator, SGPathString };

static BOOL SGNetworkDescriptionLoad(SGMethodValue *x, uint32_t op) {
    unsigned dst = op & 31, base = (op >> 5) & 31;
    if (dst == 31) return NO;
    if ((op & 0xff800000) == 0x72800000) { // MOVK W constructs the encoding argument
        if (x[dst].kind != SGValueNumber || (op & (1u << 22))) return NO;
        unsigned shift = ((op >> 21) & 1) * 16;
        uint32_t mask = 0xffffu << shift;
        x[dst].value = (x[dst].value & ~mask) | (((op >> 5) & 65535) << shift);
        return YES;
    }
    if ((op & 0xffc00000) != 0xf9400000 || x[base].kind != SGValueNumber) return NO;
    uintptr_t location = x[base].value + ((op >> 10) & 4095) * 8;
    if (location == (uintptr_t)&kCFAllocatorDefault || location == (uintptr_t)&kCFAllocatorSystemDefault)
        x[dst] = (SGMethodValue){SGValueReturn, SGPathAllocator};
    else if (location == (uintptr_t)&kCFAllocatorMalloc)
        x[dst] = (SGMethodValue){SGValueReturn, SGPathContentsAllocator};
    else return NO;
    return YES;
}

static BOOL SGNetworkDescriptionReturns(SGMethodValue value, BOOL hasBuffer) {
    return hasBuffer ? value.kind == SGValueReturn && value.value == SGPathString :
        value.kind == SGValueNumber && !value.value;
}

// Follow both results through the native consumer. A successful export
// transfers the same buffer to CoreFoundation with the malloc deallocator.
static BOOL SGNetworkPathHandoff(const struct mach_header_64 *image, SGFunctionRange range,
                                 SGMethodArguments state, uintptr_t call, BOOL hasBuffer) {
    SGMethodClearVolatileArguments(&state);
    SGMethodValue *x = state.x;
    x[0] = hasBuffer ? (SGMethodValue){SGValueReturn, SGPathBuffer} : (SGMethodValue){SGValueNumber, 0};
    BOOL handedOff = NO;
    uintptr_t pc = call + 4;
    for (unsigned steps = 0; steps < 80 && pc >= range.begin && pc < range.end; steps++) {
        uint32_t op = *(const uint32_t *)pc;
        uintptr_t next = pc + 4;
        if ((op & 0xfe000000) == 0xb4000000) {
            SGMethodValue v = x[op & 31];
            if (handedOff || (hasBuffer ? v.kind != SGValueReturn || v.value != SGPathBuffer :
                              v.kind != SGValueNumber || v.value)) return NO;
            if (hasBuffer == !!(op & (1u << 24))) next = pc + SGMethodConditionalOffset(op);
        } else if ((op & 0xfc000000) == 0x94000000) {
            if (!hasBuffer || handedOff || x[0].kind != SGValueReturn || x[0].value != SGPathAllocator ||
                x[1].kind != SGValueReturn || x[1].value != SGPathBuffer ||
                x[2].kind != SGValueNumber || x[2].value != kCFStringEncodingUTF8 ||
                x[3].kind != SGValueReturn || x[3].value != SGPathContentsAllocator) return NO;
            const char *name = SGMethodCallInImage(pc, op, "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation");
            if (!name || strcmp(name, "CFStringCreateWithCStringNoCopy")) return NO;
            SGMethodClearVolatileArguments(&state);
            x[0] = (SGMethodValue){SGValueReturn, SGPathString};
            handedOff = YES;
        } else if ((op & 0xfc000000) == 0x14000000) {
            next = pc + ((int32_t)(op << 6) >> 4);
            if (next < range.begin || next >= range.end) {
                const char *name = SGMethodRuntimeCall(pc, op | (1u << 31));
                return name && !strcmp(name, "objc_autoreleaseReturnValue") &&
                    SGMethodFrameRestored(&state) && SGNetworkDescriptionReturns(x[0], hasBuffer);
            }
        } else if ((op & 0x7e000000) == 0x36000000) {
            if (next >= range.end || (*(const uint32_t *)next & 0xffe0001f) != 0xd4200000) return NO;
            next = pc + SGMethodConditionalOffset(op);
        } else if (op == 0xd65f03c0 || op == 0xd65f0bff || op == 0xd65f0fff) {
            return SGMethodFrameRestored(&state) && SGNetworkDescriptionReturns(x[0], hasBuffer);
        } else if (!SGMethodMoveInFrame(&state, image, pc, op) && !SGNetworkDescriptionLoad(x, op)) return NO;
        pc = next;
    }
    return NO;
}

// A listener is an independent typed consumer. Its non-null path field
// supplies the argument after an intervening call, and the same return
// value is used as a %s argument and then freed. Only one use is needed
// to establish the C ABI, not every possible listener description.
enum {
    SGListener = SGPathString + 1, SGListenerPath, SGListenerField, SGListenerState, SGListenerTemporary
};

static BOOL SGNetworkPathBuffer(SGMethodValue value) {
    return value.kind == SGValueReturn && value.value == SGPathBuffer;
}

static BOOL SGNetworkPathFormat(const struct mach_header_64 *image, const SGMethodArguments *state) {
    const SGMethodValue *x = state->x;
    if (x[0].kind != SGValueFrame || x[0].value > state->frameSize - 8 || x[1].kind != SGValueNumber ||
        x[31].kind != SGValueFrame || x[31].value % 8) return NO;
    uintptr_t format = x[1].value;
    unsigned long bytes = 0;
    const uint8_t *strings = getsectiondata(image, "__TEXT", "__cstring", &bytes);
    size_t offset = format - (uintptr_t)strings;
    if (!strings || offset >= bytes) return NO;
    size_t index = x[31].value / 8;
    BOOL conversion = NO;
    for (unsigned i = 0; i < 256 && i < bytes - offset; i++) {
        char c = strings[offset + i];
        if (!c) return NO;
        if (conversion) {
            if (c != '%') {
                if ((c != 'd' && c != 's') || index >= state->frameSize / 8) return NO;
                if (SGNetworkPathBuffer(state->stack[index++])) return c == 's';
            }
            conversion = NO;
        } else conversion = c == '%';
    }
    return NO;
}

static BOOL SGNetworkListenerCall(SGMethodArguments *state, const struct mach_header_64 *image, uintptr_t pc,
                                  uintptr_t copyDescription, BOOL *copied, BOOL *formatted, BOOL *freed) {
    uint32_t op = *(const uint32_t *)pc;
    SGMethodValue *x = state->x, result = {SGValueReturn, SGListenerTemporary};
    if (pc + ((int32_t)(op << 6) >> 4) == copyDescription) {
        if (*copied || x[0].kind != SGValueReturn || x[0].value != SGListenerPath) return NO;
        *copied = YES;
        result = (SGMethodValue){SGValueReturn, SGPathBuffer};
    } else if (SGNetworkPathBuffer(x[0])) {
        const char *name = SGMethodCallInImage(pc, op, "/usr/lib/system/libsystem_malloc.dylib");
        if (!*formatted || !name || strcmp(name, "free")) return NO;
        *freed = YES;
    } else if (x[0].kind == SGValueFrame) {
        const char *name = SGMethodCallInImage(pc, op, "/usr/lib/system/libsystem_c.dylib");
        if (!*copied || *formatted || !name || strcmp(name, "asprintf") ||
            !SGNetworkPathFormat(image, state)) return NO;
        *formatted = YES;
    } else {
        const char *name = SGMethodRuntimeCall(pc, op);
        if (name && !strcmp(name, "objc_retain")) {
            if (x[0].kind == SGValueInput && x[0].value == 0) result = (SGMethodValue){SGValueReturn, SGListener};
            else result = x[0];
        }
    }
    SGMethodClearVolatileArguments(state);
    x[0] = result;
    return YES;
}

static BOOL SGNetworkListenerConsumer(const struct mach_header_64 *image, SGFunctionRange range,
                                      uintptr_t copyDescription, size_t pathOffset) {
    SGMethodArguments state = {0};
    uintptr_t pc = SGNetworkDescriptionEntry(image, range, &state, 0);
    SGMethodValue *x = state.x;
    BOOL copied = NO, formatted = NO, freed = NO;
    SGMethodValue compared = {0};
    for (unsigned steps = 0; steps < 192 && pc >= range.begin && pc < range.end; steps++) {
        uint32_t op = *(const uint32_t *)pc;
        uintptr_t next = pc + 4;
        unsigned dst = op & 31, base = (op >> 5) & 31, other = (op >> 16) & 31;
        if ((op & 0xfc000000) == 0x94000000) {
            if (!SGNetworkListenerCall(&state, image, pc, copyDescription, &copied, &formatted, &freed)) return NO;
            if (freed) return YES;
            compared = (SGMethodValue){0};
        } else if ((op & 0xfc000000) == 0x14000000) {
            next = pc + ((int32_t)(op << 6) >> 4);
        } else if ((op & 0xfe000000) == 0xb4000000) {
            // Trace a listener with a path, without optional service data.
            BOOL exists;
            if (x[dst].kind == SGValueNumber) exists = x[dst].value != 0;
            else if (x[dst].kind == SGValueReturn && (x[dst].value == SGListenerField ||
                     x[dst].value == SGListenerTemporary)) exists = NO;
            else if (x[dst].kind == SGValueReturn && (x[dst].value == SGListener ||
                     x[dst].value == SGListenerPath || x[dst].value == SGPathBuffer)) exists = YES;
            else return NO;
            if (exists == !!(op & (1u << 24))) next = pc + SGMethodConditionalOffset(op);
        } else if (base != 31 && x[base].kind == SGValueReturn && x[base].value == SGListener &&
                   ((op & 0xffc00000) == 0xf9400000 || (op & 0xffc00000) == 0xb9800000) && dst < 31) {
            BOOL word = (op & 0xffc00000) == 0xb9800000;
            BOOL path = !word && ((op >> 10) & 4095) * 8 == pathOffset;
            x[dst] = (SGMethodValue){SGValueReturn, word ? SGListenerState : path ? SGListenerPath : SGListenerField};
        } else if ((op & 0xffc00000) == 0x91000000 && x[base].kind == SGValueReturn &&
                   x[base].value == SGListener && dst < 31) {
            x[dst] = (SGMethodValue){0}; // unrelated listener fields, including its lock
        } else if ((op & 0xfffffc1f) == 0x9100001f && x[base].kind == SGValueFrame) {
            x[31] = x[base];
        } else if ((op & 0x7fc0001f) == 0x7100001f) {
            compared = x[base];
            if (((op >> 10) & 4095) && (compared.kind != SGValueReturn || compared.value != SGListenerState)) return NO;
        } else if ((op & 0xff00001f) == 0x54000008 &&
                   compared.kind == SGValueReturn && compared.value == SGListenerState) {
            next = pc + SGMethodConditionalOffset(op); // default state name instead of a lookup table
        } else if ((op & 0xffe0fc00) == 0x9a800000 && dst < 31) { // CSEL EQ
            if (SGNetworkPathBuffer(compared)) x[dst] = x[other];
            else if (compared.kind == SGValueNumber) x[dst] = compared.value ? x[other] : x[base];
            else return NO;
        } else if (!SGMethodMoveInFrame(&state, image, pc, op)) return NO;
        pc = next;
    }
    return NO;
}

static BOOL SGNetworkListenerContract(const struct mach_header_64 *image, const void *copyDescription) {
    Class cls = objc_lookUpClass("NWConcrete_nw_listener");
    if (!cls) return NO;
    SEL selector = @selector(description);
    Method method = class_getInstanceMethod(cls, selector);
    Ivar path = class_getInstanceVariable(cls, "path");
    if (!method || method == class_getInstanceMethod(class_getSuperclass(cls), selector) ||
        strcmp(method_getTypeEncoding(method), "@16@0:8") || !path || !ivar_getTypeEncoding(path) ||
        strcmp(ivar_getTypeEncoding(path), "@\"NSObject<OS_nw_path>\"")) return NO;
    const void *listener = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    listener = ptrauth_strip(listener, ptrauth_key_function_pointer);
#endif
    Dl_info info = {0};
    if (!dladdr(listener, &info) || info.dli_fbase != image || !info.dli_fname ||
        !class_getImageName(cls) || strcmp(info.dli_fname, class_getImageName(cls))) return NO;
    const void *addresses[] = {listener, copyDescription};
    SGFunctionRange ranges[2];
    return SGResolveFunctionRanges(image, addresses, ranges, 2) &&
        SGNetworkPathInput(image, ranges[1]) &&
        SGNetworkListenerConsumer(image, ranges[0], ranges[1].begin, ivar_getOffset(path));
}
#endif

BOOL SGNetworkPathDescriptionContract(const struct mach_header_64 *image, const void *description,
                                      const void *copyDescription) {
#if defined(__arm64__)
    if (!description) return SGNetworkListenerContract(image, copyDescription);
    const void *addresses[] = {description, copyDescription};
    SGFunctionRange ranges[2];
    if (!SGResolveFunctionRanges(image, addresses, ranges, 2)) return NO;
    SGMethodArguments state = {0};
    uintptr_t pc = SGNetworkDescriptionEntry(image, ranges[0], &state, 0);
    if (!pc || pc + ((int32_t)(*(const uint32_t *)pc << 6) >> 4) != ranges[1].begin) return NO;
    return SGNetworkPathInput(image, ranges[1]) &&
        SGNetworkPathHandoff(image, ranges[0], state, pc, NO) &&
        SGNetworkPathHandoff(image, ranges[0], state, pc, YES);
#else
    return NO;
#endif
}
