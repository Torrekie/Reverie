#pragma once
#import "SGFunctionRange.h"

#if defined(__arm64__)
// For B.cond, CBZ/CBNZ and TBZ/TBNZ, bits 0..4 select a condition or
// register. Discard them before scaling the signed instruction distance.
static inline intptr_t SGMethodConditionalOffset(uint32_t op) {
    intptr_t words = (op & 0x7e000000) == 0x36000000 ?
        (int32_t)(op << 13) >> 18 : (int32_t)(op << 8) >> 13;
    return words * 4;
}

// Read-only register and stack model for system method declarations and
// argument origins. It never executes a call.
typedef enum {
    SGValueUnknown, SGValueNumber, SGValueInput, SGValueFrame, SGValueSignedPointer,
    SGValueSuperClass, SGValueClassReference, SGValueReturn, SGValueLazySlot, SGValueReferenceSlot
} SGMethodValueKind;

typedef struct {
    SGMethodValueKind kind;
    uintptr_t value;
} SGMethodValue;

typedef struct {
    // Keep a scalar first so Clang 10 accepts the shared {0} initializer.
    size_t frameSize;
    SGMethodValue x[32], d[32], stack[72];
} SGMethodArguments;

// For functions with multiple reservations, track saved registers relative
// to the incoming SP. The caller provides a zeroed argument state.
static inline void SGMethodEnterFrame(SGMethodArguments *state) {
    state->frameSize = sizeof(state->stack) / sizeof(*state->stack) * 8;
    state->x[31] = (SGMethodValue){SGValueFrame, state->frameSize};
    state->x[30] = (SGMethodValue){SGValueInput, 30};
}

static inline BOOL SGMethodFrameRestored(const SGMethodArguments *state) {
    return state->x[31].value == state->frameSize &&
        state->x[30].kind == SGValueInput && state->x[30].value == 30;
}

__attribute__((visibility("hidden")))
BOOL SGMethodMoveInFrame(SGMethodArguments *state, const struct mach_header_64 *image, uintptr_t pc, uint32_t op);
__attribute__((visibility("hidden")))
BOOL SGMethodGuardFailure(uintptr_t target, SGFunctionRange range);

__attribute__((visibility("hidden")))
BOOL SGMethodSectionContains(const struct mach_header_64 *image, const char *segment, const char *section,
                             uintptr_t address, size_t length);
__attribute__((visibility("hidden")))
BOOL SGMethodMoveArgument(SGMethodArguments *args, const struct mach_header_64 *image, uintptr_t pc, uint32_t op);
__attribute__((visibility("hidden")))
const char *SGMethodRuntimeCall(uintptr_t pc, uint32_t op);
// For consumers that need the effective selector, including when a shared
// dispatch stub supplies it. Only compare the result to a known selector.
__attribute__((visibility("hidden")))
SEL SGMethodMessageSelector(uintptr_t pc, uint32_t op, SGMethodValue supplied);
__attribute__((visibility("hidden")))
BOOL SGMethodReferencesClass(SGMethodValue value, Class cls);

// Keep an unclassified literal load symbolic. It cannot supply an address
// for another load and is only resolved when checking a class receiver.
static inline SGMethodValue SGMethodReferenceSlot(SGMethodValue base, uint32_t op) {
    uintptr_t offset = ((op >> 10) & 4095) * 8;
    if (base.kind != SGValueNumber || base.value % 8 || base.value > UINTPTR_MAX - offset)
        return (SGMethodValue){0};
    return (SGMethodValue){SGValueReferenceSlot, base.value + offset};
}

static inline BOOL SGMethodSignsReturnPC(SGFunctionRange range, uintptr_t pc, uint32_t op) {
    return pc == range.begin && op == 0xdac1a7fe; // PACIBSPPC signs LR using the entry PC and SP.
}
__attribute__((visibility("hidden")))
const char *SGMethodCallInImage(uintptr_t pc, uint32_t op, const char *path);
__attribute__((visibility("hidden")))
void SGMethodClearVolatileArguments(SGMethodArguments *args);
__attribute__((visibility("hidden")))
BOOL SGMethodStackBlock(const struct mach_header_64 *image, const SGMethodValue *stack, size_t bytes,
                        const char *signature, size_t *blockSize, SGFunctionRange *function);
#endif
