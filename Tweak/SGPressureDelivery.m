#import "SGPressureDelivery.h"
#import "../Shared/SGMethodArguments.h"
#import <dlfcn.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

#if defined(__arm64__)
// Values below describe provenance, not addresses or the contents of objects.
typedef enum {
    SGPressureManager, SGPressureStorage, SGPressureIncomingQueue, SGPressureIncomingHandler,
    SGPressureRetainedQueue, SGPressureCopiedHandler, SGPressureRegisteredQueue,
    SGPressureRegisteredHandler, SGPressureAllocatedSample, SGPressureSample,
    SGPressureOperation, SGPressureInvokeSlot, SGPressureInvokeEntry
} SGPressureOrigin;

typedef struct {
    const SGDirectPressureSample *sample;
    size_t storage, queue, handler;
    BOOL savedQueue, savedHandler;
    uintptr_t enqueue;
} SGPressureDelivery;

static SGMethodValue SGPressureValue(SGPressureOrigin origin) {
    return (SGMethodValue){SGValueInput, origin};
}

static BOOL SGPressureFrom(SGMethodValue value, SGPressureOrigin origin) {
    return value.kind == SGValueInput && value.value == origin;
}

static BOOL SGPressureSelector(SGMethodValue value, SEL selector) {
    return value.kind == SGValueNumber && (SEL)value.value == selector;
}

// The Blocks ABI declares the invoke field. Resolve both captured arguments
// from the stores constructing the system operation, not from a live block.
typedef struct {
    const void *isa;
    uint32_t flags, reserved;
    const void *invoke, *descriptor;
} SGPressureBlockHeader;

static BOOL SGPressureInvoke(const struct mach_header_64 *image, const SGMethodValue *literal,
                             size_t bytes, SGFunctionRange function) {
    if (function.end - function.begin > 256 || (function.end - function.begin) % 4) return NO;
    SGMethodArguments state = {0};
    SGMethodValue *x = state.x;
    x[0] = SGPressureValue(SGPressureOperation);
    for (uintptr_t pc = function.begin; pc < function.end; pc += 4) {
        uint32_t op = *(const uint32_t *)pc;
        unsigned dst = op & 31, base = (op >> 5) & 31;
        if (SGPressureFrom(x[base], SGPressureOperation) &&
            ((op & 0xffc00000) == 0xa9400000 || (op & 0xffc00000) == 0xf9400000)) {
            BOOL pair = (op & 0xffc00000) == 0xa9400000;
            size_t offset = (pair ? ((op >> 15) & 127) : ((op >> 10) & 4095)) * 8;
            unsigned other = (op >> 10) & 31;
            if (dst == 31 || (pair && (other == 31 || other == dst)) ||
                offset < sizeof(SGPressureBlockHeader) || offset + (pair ? 16 : 8) > bytes) return NO;
            x[dst] = literal[offset / 8];
            if (pair) x[other] = literal[offset / 8 + 1];
        } else if (SGPressureFrom(x[base], SGPressureRegisteredHandler) &&
                   ((op & 0xffe00c00) == 0xf8400c00 || (op & 0xffc00000) == 0xf9400000)) {
            BOOL update = (op & 0xffe00c00) == 0xf8400c00;
            size_t offset = update ? (op >> 12) & 511 : ((op >> 10) & 4095) * 8;
            if (dst == 31 || (update && base == dst) || offset != offsetof(SGPressureBlockHeader, invoke)) return NO;
            if (update) x[base] = SGPressureValue(SGPressureInvokeSlot);
            x[dst] = SGPressureValue(SGPressureInvokeEntry);
        } else if ((op & 0xfffffc00) == 0xd71f0800 || (op & 0xfffffc1f) == 0xd61f0000) { // BRAA or BR
            if ((op & 0xfffffc00) == 0xd71f0800 && !SGPressureFrom(x[dst], SGPressureInvokeSlot)) return NO;
            return !state.frameSize && SGPressureFrom(x[base], SGPressureInvokeEntry) &&
                SGPressureFrom(x[0], SGPressureRegisteredHandler) && SGPressureFrom(x[1], SGPressureSample) &&
                x[2].kind == SGValueNumber && !x[2].value;
        } else if (!SGMethodMoveArgument(&state, image, pc, op)) return NO;
    }
    return NO;
}

static BOOL SGPressureEnqueue(SGPressureDelivery *delivery, const SGMethodArguments *state, uintptr_t pc) {
    const SGMethodValue *x = state->x;
    if (!SGPressureFrom(x[0], SGPressureRegisteredQueue) || x[2].kind != SGValueFrame ||
        x[2].value % 8 || x[2].value >= state->frameSize || (delivery->enqueue && delivery->enqueue != pc)) return NO;
    const SGMethodValue *literal = state->stack + x[2].value / 8;
    size_t size = 0;
    SGFunctionRange invoke;
    if (!SGMethodStackBlock(delivery->sample->image, literal, state->frameSize - x[2].value,
                            "v8@?0", &size, &invoke) ||
        size != sizeof(SGPressureBlockHeader) + 2 * sizeof(void *) || !(literal[1].value & (1u << 25)) ||
        !SGPressureInvoke(delivery->sample->image, literal, size, invoke)) return NO;
    delivery->enqueue = pc;
    return YES;
}

// Keep only paths reaching a registration store or a message send. Sensor
// subscription, logging and stack-check epilogues are not call signatures.
typedef struct {
    const char *callee;
    unsigned next, other;
    BOOL relevant, done;
    unsigned incoming;
    SGMethodArguments *saved;
} SGPressureInstruction;

static BOOL SGPressurePlan(SGPressureDelivery *delivery, SGFunctionRange function, BOOL registration,
                           SGPressureInstruction *code, unsigned count) {
    for (unsigned i = 0; i < count; i++) {
        uintptr_t pc = function.begin + i * 4;
        uint32_t op = *(const uint32_t *)pc;
        SGPressureInstruction *ins = &code[i];
        ins->next = i + 1;
        ins->other = count;
        if ((op & 0x7e000000) == 0x34000000 || (op & 0xff000010) == 0x54000000) {
            unsigned target = i + ((int32_t)(op << 8) >> 13);
            if (target >= count) return NO;
            ins->other = target;
        } else if ((op & 0xfc000000) == 0x14000000) {
            unsigned target = i + ((int32_t)(op << 6) >> 6);
            ins->next = target < count ? target : count;
        } else if (op == 0xd65f03c0 || op == 0xd65f0bff || op == 0xd65f0fff) {
            ins->next = count;
        } else if ((op & 0xfc000000) == 0x94000000) {
            ins->callee = SGMethodRuntimeCall(pc, op);
            ins->relevant = !registration && ins->callee && !strcmp(ins->callee, "objc_msgSend");
        } else if (registration && (op & 0xffc00000) == 0xf9000000) {
            size_t offset = ((op >> 10) & 4095) * 8;
            ins->relevant = offset == delivery->queue || offset == delivery->handler;
        }
    }
    BOOL changed;
    do {
        changed = NO;
        for (unsigned i = count; i-- > 0;) {
            SGPressureInstruction *ins = &code[i];
            if (!ins->relevant && (code[ins->next].relevant || code[ins->other].relevant))
                ins->relevant = changed = YES;
        }
    } while (changed);
    return code[0].relevant;
}

static BOOL SGPressureCall(SGPressureDelivery *delivery, SGMethodArguments *state, const char *name, uintptr_t pc) {
    SGMethodValue *x = state->x;
    SGMethodValue result = {0};
    if (name && !strcmp(name, "objc_msgSend")) {
        if (SGPressureSelector(x[1], sel_registerName("addOperationWithBlock:"))) {
            if (!SGPressureEnqueue(delivery, state, pc)) return NO;
        } else if (SGPressureSelector(x[1], delivery->sample->initializer)) {
            if (!SGPressureFrom(x[0], SGPressureAllocatedSample)) return NO;
            result = SGPressureValue(SGPressureSample);
        } else if (SGPressureSelector(x[1], @selector(copy))) {
            if (!SGPressureFrom(x[0], SGPressureIncomingHandler)) return NO;
            result = SGPressureValue(SGPressureCopiedHandler);
        } else if (!SGPressureFrom(x[0], SGPressureManager) ||
                   !SGPressureSelector(x[1], sel_registerName("isAmbientPressureAvailable"))) return NO;
    } else if (name && !strcmp(name, "objc_alloc") && x[0].kind == SGValueClassReference &&
               x[0].value == (uintptr_t)(__bridge void *)delivery->sample->sampleClass) {
        result = SGPressureValue(SGPressureAllocatedSample);
    } else if (name && !strcmp(name, "objc_retain") && SGPressureFrom(x[0], SGPressureIncomingQueue)) {
        result = SGPressureValue(SGPressureRetainedQueue);
    }
    // A call can consume a local passed by address. Only trust stores made
    // after that call and the values preserved by the calling convention.
    memset(state->stack, 0, sizeof(state->stack));
    SGMethodClearVolatileArguments(state);
    x[0] = result;
    return YES;
}

static BOOL SGPressureMove(SGPressureDelivery *delivery, SGMethodArguments *state, uintptr_t pc, uint32_t op) {
    SGMethodValue *x = state->x;
    unsigned dst = op & 31, base = (op >> 5) & 31;
    size_t offset = ((op >> 10) & 4095) * 8;
    if (SGMethodMoveArgument(state, delivery->sample->image, pc, op)) return YES;

    if ((op & 0xffc00000) == 0xf9400000 && dst != 31) {
        SGMethodValue value = {0};
        if (SGPressureFrom(x[base], SGPressureManager) && offset == delivery->storage)
            value = SGPressureValue(SGPressureStorage);
        if (SGPressureFrom(x[base], SGPressureStorage)) {
            if (offset == delivery->queue) value = SGPressureValue(SGPressureRegisteredQueue);
            if (offset == delivery->handler) value = SGPressureValue(SGPressureRegisteredHandler);
        }
        x[dst] = value;
    } else if ((op & 0xffc00000) == 0xf9000000 && SGPressureFrom(x[base], SGPressureStorage)) {
        if (offset == delivery->queue) {
            if (!SGPressureFrom(x[dst], SGPressureRetainedQueue)) return NO;
            delivery->savedQueue = YES;
        } else if (offset == delivery->handler) {
            if (!SGPressureFrom(x[dst], SGPressureCopiedHandler)) return NO;
            delivery->savedHandler = YES;
        }
    } else if ((op & 0xffc003e0) == 0xa98003e0) { // Pre-indexed register saves
        int delta = ((int32_t)(op << 10) >> 25) * 8;
        if (state->frameSize || delta >= 0 || delta % 16 || -delta > (int)sizeof(state->stack) / (int)sizeof(*x) * 8)
            return NO;
        state->frameSize = -delta;
        x[31] = (SGMethodValue){SGValueFrame, 0};
    } else if (((op & 0xbf800000) == 0x91000000 || (op & 0xff800000) == 0x72800000) && dst != 31) {
        x[dst] = (SGMethodValue){0}; // Arithmetic on an opaque value
    } else if ((op & 0xffe0fc1f) == 0xeb00001f || (op & 0xffc0001f) == 0xb100001f) {
        // CMP register / CMN immediate, both arms of the branch are followed.
    } else if ((op & 0xffc00000) == 0x3dc00000 || (op & 0xffc00000) == 0xfd400000 ||
               (op & 0xffc00000) == 0x2d400000 || (op & 0xffe0fc00) == 0x1e602000 ||
               (op & 0xffe0fc00) == 0x1e603800 || (op & 0xffe0fc00) == 0x1e600800) {
        // Sample and interval arithmetic does not produce a pointer.
        memset(state->d, 0, sizeof(state->d));
    } else if ((op & 0xffe00c00) == 0x3c800000 || (op & 0xffc00000) == 0x3d800000 ||
               (op & 0xffe00c00) == 0xf8000000 ||
               (op & 0xffe00c00) == 0xfc000000 || (op & 0xffc00000) == 0xb9000000 ||
               (op & 0xffc00000) == 0x79000000) {
        // Unmodeled data writes cannot provide a stack block.
        memset(state->stack, 0, sizeof(state->stack));
    } else return NO;
    return YES;
}

static void SGPressureMerge(SGMethodValue *to, const SGMethodValue *from, size_t count) {
    for (size_t i = 0; i < count; i++)
        if (to[i].kind != from[i].kind || to[i].value != from[i].value) to[i] = (SGMethodValue){0};
}

static BOOL SGPressureTrace(SGPressureDelivery *delivery, SGFunctionRange function, BOOL registration) {
    if ((function.end - function.begin) % 4 || function.end - function.begin > 1024) return NO;
    unsigned count = (unsigned)((function.end - function.begin) / 4);
    SGPressureInstruction *code = calloc(count + 1, sizeof(*code));
    if (!code) return NO;
    BOOL ok = SGPressurePlan(delivery, function, registration, code, count);
    // Compare the argument origins at each join. A value from only one arm
    // must not establish the queue, the callback or the submitted sample.
    for (unsigned i = 0; i < count; i++) {
        if (!code[i].relevant) continue;
        code[code[i].next].incoming++;
        code[code[i].other].incoming++;
    }
    SGMethodArguments state = {0};
    state.x[0] = SGPressureValue(SGPressureManager);
    if (registration) {
        state.x[2] = SGPressureValue(SGPressureIncomingQueue);
        state.x[3] = SGPressureValue(SGPressureIncomingHandler);
    }
    unsigned i = 0, pending = 0;
    for (unsigned steps = 0; ok && steps <= count; steps++) {
        SGPressureInstruction *ins = &code[i];
        if (!ins->relevant || ins->done) { ok = NO; break; }
        uintptr_t pc = function.begin + i * 4;
        uint32_t op = *(const uint32_t *)pc;
        if ((op & 0xfc000000) == 0x94000000) ok = SGPressureCall(delivery, &state, ins->callee, pc);
        else if (ins->other == count && (op & 0xfc000000) != 0x14000000)
            ok = SGPressureMove(delivery, &state, pc, op);
        if (!ok) break;
        ins->done = YES;
        unsigned edges[] = {ins->next, ins->other};
        unsigned next = count;
        for (unsigned j = 0; j < 2; j++) {
            SGPressureInstruction *dest = &code[edges[j]];
            if (!dest->relevant) continue;
            if (dest->saved) {
                if (state.frameSize != dest->saved->frameSize) { ok = NO; break; }
                SGPressureMerge(dest->saved->x, state.x, 32);
                SGPressureMerge(dest->saved->d, state.d, 32);
                SGPressureMerge(dest->saved->stack, state.stack, state.frameSize / 8);
            } else if (dest->incoming > 1 || next != count) {
                if (++pending > 16 || !(dest->saved = malloc(sizeof(state)))) { ok = NO; break; }
                *dest->saved = state;
            }
            if (!--dest->incoming && next == count) next = edges[j];
        }
        if (next == count && pending)
            for (unsigned k = 0; k < count; k++)
                if (code[k].saved && !code[k].incoming) { next = k; break; }
        if (next == count) break;
        i = next;
        if (code[i].saved) {
            state = *code[i].saved;
            free(code[i].saved);
            code[i].saved = NULL;
            pending--;
        }
    }
    for (unsigned k = 0; k < count; k++) {
        if (code[k].relevant && !code[k].done) ok = NO;
        free(code[k].saved);
    }
    free(code);
    return ok;
}

static BOOL SGPressureField(Class cls, const char *name, const char *encoding, size_t *offset) {
    Ivar ivar = class_getInstanceVariable(cls, name);
    if (!ivar || ivar == class_getInstanceVariable(class_getSuperclass(cls), name) ||
        strcmp(ivar_getTypeEncoding(ivar), encoding)) return NO;
    *offset = ivar_getOffset(ivar);
    return *offset % sizeof(void *) == 0 && *offset + sizeof(void *) <= class_getInstanceSize(cls);
}

static const void *SGPressureCodeAddress(Method method) {
    const void *p = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    p = ptrauth_strip(p, ptrauth_key_function_pointer);
#endif
    return p;
}
#endif

BOOL SGPressureDeliveryMatches(Class manager, BOOL compensated, Method registration,
                               const SGDirectPressureSample *sample) {
#if defined(__arm64__)
    Class storage = objc_lookUpClass("CMMotionManagerInternal");
    const char *path = class_getImageName(manager);
    if (!storage || !path || !class_getImageName(storage) || strcmp(path, class_getImageName(storage))) return NO;
    SGPressureDelivery delivery = {.sample = sample};
    if (!SGPressureField(manager, "_internal", "@", &delivery.storage) ||
        !SGPressureField(storage, compensated ? "fCompensatedAmbientPressureQueue" : "fAmbientPressureQueue",
                         "@\"NSOperationQueue\"", &delivery.queue) ||
        !SGPressureField(storage, compensated ? "fCompensatedAmbientPressureHandler" : "fAmbientPressureHandler",
                         "@?", &delivery.handler)) return NO;
    SEL name = sel_registerName(compensated ? "onCompensatedAmbientPressure:" : "onAmbientPressure:");
    Method producer = class_getInstanceMethod(manager, name);
    Method enqueue = class_getInstanceMethod(NSOperationQueue.class, @selector(addOperationWithBlock:));
    Dl_info owner = {0};
    if (!producer || producer == class_getInstanceMethod(class_getSuperclass(manager), name) ||
        strcmp(method_getTypeEncoding(producer), "v24@0:8r^{Sample=d{?=ff}}16") ||
        !enqueue || strcmp(method_getTypeEncoding(enqueue), "v24@0:8@?16") ||
        !dladdr(SGPressureCodeAddress(enqueue), &owner) || !owner.dli_fname ||
        strcmp(owner.dli_fname, "/System/Library/Frameworks/Foundation.framework/Foundation")) return NO;
    const void *starts[] = {SGPressureCodeAddress(registration), SGPressureCodeAddress(producer)};
    SGFunctionRange functions[2];
    return SGResolveFunctionRanges(sample->image, starts, functions, 2) &&
        SGPressureTrace(&delivery, functions[0], YES) && delivery.savedQueue && delivery.savedHandler &&
        SGPressureTrace(&delivery, functions[1], NO) && delivery.enqueue;
#else
    return NO;
#endif
}
