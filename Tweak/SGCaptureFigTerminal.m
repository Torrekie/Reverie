#import "SGCaptureFigTerminal.h"
#import "../Shared/SGMethodArguments.h"
#import <AVFoundation/AVCaptureDevice.h>
#include <dlfcn.h>
#include <string.h>

#if defined(__arm64__)
enum {
    SGFigEvent = 1, SGFigOther, SGFigKey, SGFigSubjectName, SGFigGuard,
    SGFigMatches, SGFigMisses, SGFigCenter, SGFigValue, SGFigAdjusting
};

static BOOL SGFigIs(SGMethodValue value, SGMethodValueKind kind, uintptr_t origin) {
    return value.kind == kind && value.value == origin;
}

static BOOL SGFigSelector(SGMethodValue value, SEL selector) {
    return value.kind == SGValueNumber && (SEL)value.value == selector;
}

static BOOL SGFigConstant(SGMethodValue *value, uintptr_t address, CFStringRef event,
                          CFStringRef key, uintptr_t guard) {
    if (address == guard && guard) {
        *value = (SGMethodValue){SGValueReturn, SGFigGuard};
        return YES;
    }
    if (address == (uintptr_t)&AVCaptureDeviceSubjectAreaDidChangeNotification) {
        *value = (SGMethodValue){SGValueReturn, SGFigSubjectName};
        return YES;
    }

    // Follow the missed comparisons only for actual source constants. A
    // different slot with a CFEqual alias cannot be treated as a miss.
    Dl_info info = {0};
    if (address % 8 || !dladdr((const void *)address, &info) || !info.dli_fname ||
        strcmp(info.dli_fname, "/System/Library/PrivateFrameworks/CMCapture.framework/CMCapture") ||
        !SGMethodSectionContains(info.dli_fbase, "__DATA_CONST", "__const", address, 8)) return NO;
    CFStringRef string = *(CFStringRef const *)address;
    if (!SGMethodSectionContains(info.dli_fbase, "__AUTH_CONST", "__cfstring", (uintptr_t)string, 32) &&
        !SGMethodSectionContains(info.dli_fbase, "__DATA_CONST", "__cfstring", (uintptr_t)string, 32)) return NO;
    if (string != event && CFEqual(event, string)) return NO;
    *value = (SGMethodValue){SGValueReturn, string == event ? SGFigEvent : string == key ? SGFigKey : SGFigOther};
    return YES;
}

#endif

BOOL SGCaptureFigTerminal(const struct mach_header_64 *image, SGFunctionRange handler,
                         CFStringRef event, CFStringRef propertyKey, SEL setter) {
#if defined(__arm64__)
    if (!event || (setter && !propertyKey) || !handler.begin || handler.end <= handler.begin ||
        (handler.end - handler.begin) % 4) return NO;
    SGMethodArguments state = {0};
    SGMethodValue *x = state.x;
    SGMethodEnterFrame(&state);
    for (unsigned i = 0; i < 4; i++) x[i] = (SGMethodValue){SGValueInput, i};
    uintptr_t guard = (uintptr_t)dlsym(RTLD_DEFAULT, "__stack_chk_guard");
    BOOL selected = NO, comparedGuard = NO, comparing = NO;
    unsigned sends = 0;
    uintptr_t pc = handler.begin;
    for (unsigned steps = 0; steps < 320 && pc >= handler.begin && pc < handler.end; steps++) {
        uint32_t op = *(const uint32_t *)pc;
        uintptr_t next = pc + 4;
        unsigned dst = op & 31, base = (op >> 5) & 31, other = (op >> 16) & 31;
        if ((op & 0xfc000000) == 0x94000000) {
            SGMethodValue result;
            if (!selected) {
                if (comparing) return NO;
                comparing = YES;
                const char *name = SGMethodCallInImage(pc, op, "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation");
                if (!name || strcmp(name, "CFEqual") || !SGFigIs(x[0], SGValueInput, 2)) return NO;
                if (SGFigIs(x[1], SGValueReturn, SGFigEvent)) result = (SGMethodValue){SGValueReturn, SGFigMatches};
                else if (SGFigIs(x[1], SGValueReturn, SGFigOther)) result = (SGMethodValue){SGValueReturn, SGFigMisses};
                else return NO;
            } else {
                const char *name = SGMethodRuntimeCall(pc, op);
                if (!name || strcmp(name, "objc_msgSend")) return NO;
                if (!setter && !sends && SGFigIs(x[0], SGValueClassReference, (uintptr_t)NSNotificationCenter.class) &&
                    SGFigSelector(x[1], @selector(defaultCenter))) {
                    result = (SGMethodValue){SGValueReturn, SGFigCenter};
                } else if (setter && !sends && SGFigIs(x[0], SGValueInput, 3) &&
                           SGFigSelector(x[1], @selector(objectForKeyedSubscript:)) &&
                           SGFigIs(x[2], SGValueReturn, SGFigKey)) {
                    result = (SGMethodValue){SGValueReturn, SGFigValue};
                } else if (setter && sends == 1 && SGFigIs(x[0], SGValueReturn, SGFigValue) &&
                           SGFigSelector(x[1], @selector(boolValue))) {
                    result = (SGMethodValue){SGValueReturn, SGFigAdjusting};
                } else return NO;
                sends++;
            }
            SGMethodClearVolatileArguments(&state);
            x[0] = result;
        } else if ((op & 0x7e000000) == 0x34000000) { // CBZ / CBNZ on the comparison
            if (!comparing || (op >> 31) || dst == 31) return NO;
            comparing = NO;
            selected = SGFigIs(x[dst], SGValueReturn, SGFigMatches);
            if (!selected && !SGFigIs(x[dst], SGValueReturn, SGFigMisses)) return NO;
            if (selected == !!(op & (1u << 24))) next = pc + SGMethodConditionalOffset(op);
        } else if ((op & 0xfc000000) == 0x14000000) {
            next = pc + ((int32_t)(op << 6) >> 4);
            if (next < handler.begin || next >= handler.end) {
                // A terminal message inherits the caller's LR. A helper with
                // the same return address is not evidence of this dispatch.
                const char *callee = SGMethodRuntimeCall(pc, op | (1u << 31));
                if (!selected || !callee || strcmp(callee, "objc_msgSend") ||
                    !SGMethodFrameRestored(&state)) return NO;
                if (setter) return sends == 2 && SGFigIs(x[0], SGValueInput, 0) &&
                    SGFigSelector(x[1], setter) && SGFigIs(x[2], SGValueReturn, SGFigAdjusting);
                return sends == 1 && SGFigIs(x[0], SGValueReturn, SGFigCenter) &&
                    SGFigSelector(x[1], @selector(postNotificationName:object:)) &&
                    SGFigIs(x[2], SGValueReturn, SGFigSubjectName) && SGFigIs(x[3], SGValueInput, 0);
            }
        } else if ((op & 0xffe0fc1f) == 0xeb00001f) { // CMP of the saved and current stack guard
            if (!SGFigIs(x[base], SGValueReturn, SGFigGuard) || !SGFigIs(x[other], SGValueReturn, SGFigGuard)) return NO;
            comparedGuard = YES;
        } else if ((op & 0xff00001f) == 0x54000001) {
            if (!comparedGuard || !SGMethodGuardFailure(pc + SGMethodConditionalOffset(op), handler)) return NO;
            comparedGuard = NO;
        } else if ((op & 0x7e000000) == 0x36000000) {
            // Only a trapping alternative can be omitted from a normal path.
            if (next >= handler.end || (*(const uint32_t *)next & 0xffe0001f) != 0xd4200000) return NO;
            next = pc + SGMethodConditionalOffset(op);
        } else if (!SGMethodMoveInFrame(&state, image, pc, op)) {
            if ((op & 0xffc00000) != 0xf9400000 || dst == 31 || x[base].kind != SGValueNumber) return NO;
            uintptr_t address = x[base].value + ((op >> 10) & 4095) * 8;
            if (!SGFigConstant(&x[dst], address, event, propertyKey, guard)) return NO;
        }
        pc = next;
    }
#endif
    return NO;
}
