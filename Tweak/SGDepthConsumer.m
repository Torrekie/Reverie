#import "SGDepthConsumer.h"
#import "../Shared/SGMethodArguments.h"
#import <AVFoundation/AVDepthData.h>
#import <objc/runtime.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

#if defined(__arm64__)
enum {
    SGDepthDictionaryOwner = 1,
    SGDepthCopiedValue,
    SGDepthAllocation
};

static BOOL SGDepthValueIs(SGMethodValue value, SGMethodValueKind kind, uintptr_t identity) {
    return value.kind == kind && value.value == identity;
}

// Follow the successful path of the public consumer. The conversion and
// dictionary methods both release their own copy after passing it on.
// No object or buffer in the inspected method is read or constructed.
static BOOL SGDepthConsumerReleasesCopy(Class depth, const struct mach_header_64 *image,
                                        SGFunctionRange range, BOOL metadata) {
    if (!range.begin || (range.end - range.begin) % 4 || range.end - range.begin > 4096) return NO;
    SEL copy = metadata ? sel_registerName("copyAuxiliaryMetadata") :
        sel_registerName("_copyPixelBufferRepresentationWithPixelFormatType:");
    SEL consume = metadata ? sel_registerName("setObject:forKeyedSubscript:") :
        sel_registerName("initWithPixelBuffer:depthMetadataDictionary:");
    SGMethodArguments args = {0};
    SGMethodValue *x = args.x;
    x[0] = (SGMethodValue){SGValueInput, 0};
    x[2] = (SGMethodValue){SGValueInput, 2};
    BOOL copied = NO, consumed = NO;
    uintptr_t limit = range.end;
    for (uintptr_t pc = range.begin; pc < limit; pc += 4) {
        uint32_t op = *(const uint32_t *)pc;
        if (SGMethodSignsReturnPC(range, pc, op) || SGMethodMoveArgument(&args, image, pc, op)) continue;
        unsigned dst = op & 31;
        // A load through a data pointer (e.g. an ImageIO dictionary key)
        // overwrites its destination. Never follow it into the live heap.
        if ((op & 0xffc00000) == 0xf9400000 && dst != 31) {
            x[dst] = SGMethodReferenceSlot(x[(op >> 5) & 31], op);
            continue;
        }
        if (!copied && ((op & 0x7f00001f) == 0x7100001f || (op & 0x7fe00c10) == 0x7a400800))
            continue; // CMP / CCMP
        if (!copied && (op & 0xffe0fc00) == 0x9b007c00 && dst != 31) { // MUL
            x[dst] = (SGMethodValue){0};
            continue;
        }
        // Earlier validation failures must branch past the entire handoff.
        // Once copied, only a NULL metadata result can skip its release.
        BOOL testBit = (op & 0x7e000000) == 0x36000000;
        if (testBit || (op & 0x7e000000) == 0x34000000 || (op & 0xff000010) == 0x54000000) {
            if (copied && (!metadata || consumed || (op & 0xff000000) != 0xb4000000 ||
                !SGDepthValueIs(x[dst], SGValueReturn, SGDepthCopiedValue))) return NO;
            intptr_t skip = SGMethodConditionalOffset(op);
            if (skip <= 0 || (uintptr_t)skip >= range.end - pc) return NO;
            if (pc + skip < limit) limit = pc + skip;
            continue;
        }
        if ((op & 0xfc000000) != 0x94000000) return NO;
        if (consumed) {
            if (!SGDepthValueIs(x[0], SGValueReturn, SGDepthCopiedValue)) return NO;
            const char *release = SGMethodCallInImage(pc, op, metadata ?
                "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation" :
                "/System/Library/Frameworks/CoreVideo.framework/CoreVideo");
            return release && !strcmp(release, metadata ? "CFRelease" : "CVPixelBufferRelease");
        }

        SGMethodValue result = {0};
        SEL message = SGMethodMessageSelector(pc, op, x[1]);
        if (copied || message == copy || (metadata && message == @selector(dictionary))) {
            if (!message) {
                const char *name = SGMethodRuntimeCall(pc, op);
                if (metadata || !copied || !name || strcmp(name, "objc_alloc") ||
                    !SGMethodReferencesClass(x[0], depth)) return NO;
                result = (SGMethodValue){SGValueReturn, SGDepthAllocation};
            } else if (copied) {
                if (message != consume || !SGDepthValueIs(x[2], SGValueReturn, SGDepthCopiedValue)) return NO;
                if (metadata) {
                    if (!SGDepthValueIs(x[0], SGValueReturn, SGDepthDictionaryOwner)) return NO;
                } else if (!SGDepthValueIs(x[0], SGValueReturn, SGDepthAllocation) ||
                           !SGDepthValueIs(x[3], SGValueNumber, 0)) return NO;
                consumed = YES;
            } else if (message == copy) {
                if (!SGDepthValueIs(x[0], SGValueInput, 0) ||
                    (!metadata && !SGDepthValueIs(x[2], SGValueInput, 2))) return NO;
                result = (SGMethodValue){SGValueReturn, SGDepthCopiedValue};
                copied = YES;
            } else if (SGMethodReferencesClass(x[0], NSMutableDictionary.class)) {
                result = (SGMethodValue){SGValueReturn, SGDepthDictionaryOwner};
            }
        }
        SGMethodClearVolatileArguments(&args);
        x[0] = result;
    }
    return NO;
}
#endif

BOOL SGDepthConsumersTransferOwnership(Class depth, const struct mach_header_64 *image) {
#if defined(__arm64__)
    const SEL selectors[] = {@selector(depthDataByConvertingToDepthDataType:),
                             @selector(dictionaryRepresentationForAuxiliaryDataType:)};
    const void *starts[2];
    SGFunctionRange ranges[2];
    for (unsigned i = 0; i < 2; i++) {
        Method method = class_getInstanceMethod(depth, selectors[i]);
        if (!method) return NO;
        starts[i] = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
        starts[i] = ptrauth_strip(starts[i], ptrauth_key_function_pointer);
#endif
    }
    return SGResolveFunctionRanges(image, starts, ranges, 2) &&
        SGDepthConsumerReleasesCopy(depth, image, ranges[0], NO) &&
        SGDepthConsumerReleasesCopy(depth, image, ranges[1], YES);
#else
    return NO;
#endif
}
