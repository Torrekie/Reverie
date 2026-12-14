#import "SGPhotoExportConsumer.h"
#import "../Shared/SGMethodArguments.h"
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

#if defined(__arm64__)
typedef enum {
    SGPhotoExportData = 1,
    SGPhotoExportReason,
    SGPhotoExportMessage
} SGPhotoExportValue;

static BOOL SGPhotoArgumentIs(SGMethodValue value, SGMethodValueKind kind, uintptr_t identity) {
    return value.kind == kind && value.value == identity;
}

static BOOL SGPhotoReturnsExport(SGMethodArguments *state, const struct mach_header_64 *image,
                                 uintptr_t pc, SGFunctionRange range) {
    BOOL signedEntry = SGMethodSignsReturnPC(range, range.begin, *(const uint32_t *)range.begin);
    for (; pc < range.end; pc += 4) {
        uint32_t op = *(const uint32_t *)pc;
        // RETABSPPC carries the backwards distance to its signing PC.
        if (signedEntry && (op & 0xffe0001f) == 0x5520001f) {
            return (pc - range.begin) / 4 == ((op >> 5) & 65535) && !state->frameSize &&
                SGPhotoArgumentIs(state->x[30], SGValueInput, 30) &&
                SGPhotoArgumentIs(state->x[0], SGValueReturn, SGPhotoExportData);
        }
        if (!signedEntry && (op == 0xd65f03c0 || op == 0xd65f0bff || op == 0xd65f0fff))
            return !state->frameSize && SGPhotoArgumentIs(state->x[0], SGValueReturn, SGPhotoExportData);
        if (!SGMethodMoveArgument(state, image, pc, op)) return NO;
    }
    return NO;
}

static BOOL SGPhotoExportUsesLocalReason(const struct mach_header_64 *image, SGFunctionRange range, SEL exporter) {
    if (!range.begin || (range.end - range.begin) % 4 || range.end - range.begin > 2048) return NO;
    SGMethodArguments state = {0};
    SGMethodValue *x = state.x;
    for (unsigned i = 0; i <= 5; i++) x[i] = (SGMethodValue){SGValueInput, i};
    SGMethodArguments noReason;
    BOOL called = NO, formatted = NO, exception = NO;
    uintptr_t success = 0;
    for (uintptr_t pc = range.begin; pc < range.end; pc += 4) {
        uint32_t op = *(const uint32_t *)pc;
        if (pc == success)
            return exception && SGPhotoReturnsExport(&noReason, image, pc, range) &&
                SGPhotoReturnsExport(&state, image, pc, range);
        if (SGMethodSignsReturnPC(range, pc, op)) {
            x[30] = (SGMethodValue){SGValueInput, 30};
            continue;
        }
        if (SGMethodMoveArgument(&state, image, pc, op)) continue;
        unsigned reg = op & 31;
        if ((op & 0xffc00000) == 0xf9400000 && reg != 31) {
            x[reg] = SGMethodReferenceSlot(x[(op >> 5) & 31], op);
            continue;
        }
        if (!called && (op & 0xff20001f) == 0xeb00001f) continue; // CMP Xn, Xm
        if ((!called && (op & 0xff000010) == 0x54000000) ||
            (called && !success && (op & 0xff000000) == 0xb4000000) ||
            (exception && (op & 0xff000000) == 0x35000000)) {
            intptr_t skip = SGMethodConditionalOffset(op);
            if (skip <= 0 || (uintptr_t)skip >= range.end - pc) return NO;
            // The nil branch skips all error construction. The non-nil
            // branch may throw instead of returning the data.
            if (called && !success) {
                if (!SGPhotoArgumentIs(x[reg], SGValueReturn, SGPhotoExportReason)) return NO;
                noReason = state;
                success = pc + skip;
            } else if (exception && pc + skip <= success) return NO;
            continue;
        }
        if ((op & 0xfc000000) != 0x94000000) return NO;

        SGMethodValue result = {0};
        if (!called) {
            if (SGMethodMessageSelector(pc, op, x[1]) == exporter) {
                if (!SGPhotoArgumentIs(x[0], SGValueInput, 0)) return NO;
                for (unsigned i = 2; i <= 5; i++)
                    if (!SGPhotoArgumentIs(x[i], SGValueInput, i)) return NO;
                // The verified ABI has five pointer-sized stack arguments.
                // The last one must point past them to a zeroed local slot.
                SGMethodValue reason = state.stack[4];
                if (reason.kind != SGValueFrame || reason.value < 5 * sizeof(void *) ||
                    reason.value % sizeof(void *) || reason.value >= state.frameSize) return NO;
                SGMethodValue *slot = &state.stack[reason.value / sizeof(void *)];
                if (!SGPhotoArgumentIs(*slot, SGValueNumber, 0)) return NO;
                *slot = (SGMethodValue){SGValueReturn, SGPhotoExportReason};
                result = (SGMethodValue){SGValueReturn, SGPhotoExportData};
                called = YES;
            }
        } else if (!formatted) {
            if (!success || !SGPhotoArgumentIs(x[0], SGValueInput, 0) || !SGPhotoArgumentIs(x[1], SGValueInput, 1) ||
                !SGPhotoArgumentIs(x[2], SGValueReturn, SGPhotoExportReason)) return NO;
            const char *name = SGMethodCallInImage(pc, op, "/System/Library/PrivateFrameworks/AVFCore.framework/AVFCore");
            if (!name || strcmp(name, "AVMethodExceptionReasonWithObjectAndSelector")) return NO;
            result = (SGMethodValue){SGValueReturn, SGPhotoExportMessage};
            formatted = YES;
        } else if (!exception) {
            if (SGMethodMessageSelector(pc, op, x[1]) != @selector(exceptionWithName:reason:userInfo:) ||
                !SGMethodReferencesClass(x[0], NSException.class) ||
                !SGPhotoArgumentIs(x[3], SGValueReturn, SGPhotoExportMessage)) return NO;
            exception = YES;
        } else {
            // The policy and logging calls must not consume either output.
            for (unsigned i = 0; i < 8; i++) if (x[i].kind == SGValueReturn) return NO;
        }
        SGMethodClearVolatileArguments(&state);
        x[0] = result;
    }
    return NO;
}
#endif

BOOL SGPhotoExportBorrowsReason(const struct mach_header_64 *image, Method consumer, SEL exporter) {
#if defined(__arm64__)
    const void *address = (const void *)method_getImplementation(consumer);
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    SGFunctionRange range;
    return SGResolveFunctionRanges(image, &address, &range, 1) &&
        SGPhotoExportUsesLocalReason(image, range, exporter);
#else
    return NO;
#endif
}
