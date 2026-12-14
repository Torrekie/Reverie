#import "SGMetadataConnection.h"
#import "../Shared/SGMethodArguments.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

#if defined(__arm64__)
// The public factory's signature says nothing about an empty array. Follow
// that case only, with an ordinary metadata output and no preview layer.
typedef enum {
    SGFactory, SGInitialize, SGPorts, SGOutput, SGPreview, SGFront, SGSetup, SGDispose,
    SGLabel, SGMethodCount = SGLabel
} SGConnectionOperation;

// These dispatches are in AVFCore. Capture owns the wrapper, never its target.
enum {
    SGWeakZone = SGMethodCount, SGWeakInit, SGWeakRead, SGWeakDispose, SGDispatchCount
};

static struct {
    const char *name, *encoding;
    SEL selector;
    IMP implementation;
    Class owner;
} SGConnectionMethods[SGDispatchCount] = {
    [SGFactory] = {"connectionWithInputPorts:output:", "@32@0:8@16@24"},
    [SGInitialize] = {"initWithInputPorts:output:", "@32@0:8@16@24"},
    [SGPorts] = {"inputPorts", "@16@0:8"},
    [SGOutput] = {"output", "@16@0:8"},
    [SGPreview] = {"videoPreviewLayer", "@16@0:8"},
    [SGFront] = {"sourcesFromFrontFacingCamera", "B16@0:8"},
    [SGSetup] = {"setupInternalStorage", "v16@0:8"},
    [SGDispose] = {"dealloc", "v16@0:8"},
    [SGWeakZone] = {"allocWithZone:", "@24@0:8^{_NSZone=}16"},
    [SGWeakInit] = {"initWithReferencedObject:", "@24@0:8@16"},
    [SGWeakRead] = {"referencedObject", "@16@0:8"},
    [SGWeakDispose] = {"dealloc", "v16@0:8"}
};

enum {
    SGInstance = 1, SGEmptyArray, SGMetadata, SGStorage, SGArrayAllocation, SGOwnedPorts,
    SGWeakAllocation, SGWeakOutput, SGStringAllocation, SGClassName, SGTime, SGLabelText,
    SGOwnedLabel, SGOwnedConnection, SGConnectionResult, SGRetainedPorts, SGReturnedPorts,
    SGGuard, SGScalar, SGMirroringArray
};

typedef struct {
    const struct mach_header_64 *image;
    SGFunctionRange methods[SGMethodCount];
    uintptr_t guard;
    size_t internal, size, ports, weakOutput, weakPreview, sourceDevice, label, active, enabled;
} SGConnectionLayout;

typedef struct {
    size_t offset, width;
    SGMethodValue value;
} SGConnectionWrite;

typedef struct {
    SGConnectionWrite writes[40];
    unsigned count;
} SGConnectionStorage;

typedef struct {
    const SGConnectionLayout *layout;
    SGConnectionStorage *storage;
    SGConnectionOperation operation;
    BOOL landscape, allocationFailed, initialized, setup, releasedInstance, releasedStorage, superDisposed;
    unsigned enumerations, releases;
} SGConnectionPath;

static SGMethodValue SGObjectValue(uintptr_t object) {
    return (SGMethodValue){SGValueReturn, object};
}

static SGMethodValue SGNumber(uintptr_t n) {
    return (SGMethodValue){SGValueNumber, n};
}

static BOOL SGIsObject(SGMethodValue v, uintptr_t object) {
    return v.kind == SGValueReturn && v.value == object;
}

static BOOL SGIsClass(SGMethodValue v, Class cls) {
    return v.kind == SGValueClassReference && v.value == (uintptr_t)(__bridge void *)cls;
}

static BOOL SGIsZero(SGMethodValue v) {
    return v.kind == SGValueNumber && !v.value;
}

static BOOL SGConnectionString(const SGConnectionLayout *layout, uintptr_t value) {
    return SGMethodSectionContains(layout->image, "__AUTH_CONST", "__cfstring", value, 32) ||
        SGMethodSectionContains(layout->image, "__DATA_CONST", "__cfstring", value, 32);
}

static SGMethodValue SGConnectionRead(const SGConnectionStorage *storage, size_t offset, size_t width) {
    for (unsigned i = storage->count; i; i--) {
        const SGConnectionWrite *write = &storage->writes[i - 1];
        if (write->offset == offset && write->width == width) return write->value;
        if (write->offset < offset + width && offset < write->offset + write->width) return (SGMethodValue){0};
    }
    // The internal object inherits NSObject's initializer.
    return SGNumber(0);
}

static BOOL SGConnectionStore(SGConnectionPath *path, size_t offset, size_t width, SGMethodValue value) {
    const SGConnectionLayout *layout = path->layout;
    SGConnectionStorage *storage = path->storage;
    if (storage->count == sizeof(storage->writes) / sizeof(*storage->writes) ||
        offset < class_getInstanceSize(NSObject.class) || offset > layout->size || width > layout->size - offset)
        return NO;
    if (path->operation == SGInitialize) {
        if (width != 8 || !SGIsZero(SGConnectionRead(storage, offset, width)) ||
            !((offset == layout->ports && SGIsObject(value, SGOwnedPorts)) ||
              (offset == layout->weakOutput && SGIsObject(value, SGWeakOutput)))) return NO;
    } else if (path->operation == SGSetup) {
        if (offset == layout->label) {
            if (width != 8 || !SGIsObject(value, SGOwnedLabel) ||
                !SGIsZero(SGConnectionRead(storage, offset, width))) return NO;
        } else if (width == 8 && value.kind == SGValueNumber &&
                   SGMethodSectionContains(layout->image, "__AUTH", "__objc_arrayobj", value.value, 8)) {
            value = SGObjectValue(SGMirroringArray);
        } else if (value.kind != SGValueNumber && !SGIsObject(value, SGScalar)) return NO;
    } else return NO;
    storage->writes[storage->count++] = (SGConnectionWrite){offset, width, value};
    return YES;
}

static BOOL SGConnectionAccess(SGConnectionPath *path, SGMethodValue *x, uint32_t op) {
    const SGConnectionLayout *layout = path->layout;
    unsigned dst = op & 31, base = (op >> 5) & 31;
    BOOL read = op & (1u << 22);
    BOOL vector = (op & 0x04000000) != 0;
    size_t width = vector ? 16 : 1u << (op >> 30);
    size_t offset = ((op >> 10) & 4095) * width;
    if ((op & 0xffe00c00) == 0x3c800000) offset = (int32_t)(op << 11) >> 23; // STUR Q
    else if ((op & 0x3f800000) != 0x39000000 && (op & 0xff800000) != 0x3d800000) return NO;
    if (SGIsObject(x[base], SGInstance) && width == 8 && offset == layout->internal) {
        if (!read) {
            if (path->operation != SGInitialize || path->initialized || !SGIsObject(x[dst], SGStorage)) return NO;
            path->initialized = YES;
        } else {
            if (!path->initialized || dst == 31 || path->releasedStorage) return NO;
            x[dst] = SGObjectValue(SGStorage);
        }
        return YES;
    }
    if (SGIsObject(x[base], SGStorage)) {
        if (offset >= layout->size || width > layout->size - offset || path->releasedStorage) return NO;
        if (read) {
            if (vector || dst == 31) return NO;
            x[dst] = SGConnectionRead(path->storage, offset, width);
            return x[dst].kind != SGValueUnknown;
        }
        return SGConnectionStore(path, offset, width, vector ? SGObjectValue(SGScalar) :
                                 dst == 31 ? SGNumber(0) : x[dst]);
    }
    if (!read || x[base].kind != SGValueNumber || dst == 31) return NO;
    if (x[base].value == layout->guard && layout->guard && !offset && width == 8) x[dst] = SGObjectValue(SGGuard);
    else if (x[base].value == (uintptr_t)&kCMTimeInvalid && offset + width <= sizeof(CMTime)) {
        if (!vector) x[dst] = SGObjectValue(SGScalar);
    } else return NO;
    return YES;
}

static BOOL SGConnectionTrace(SGConnectionPath *path, SGFunctionRange range);

static BOOL SGConnectionSuper(SGMethodArguments *state, Class cls) {
    SGMethodValue receiver = state->x[0];
    if (receiver.kind != SGValueFrame || receiver.value % 8 || receiver.value > state->frameSize - 16) return NO;
    SGMethodValue *pair = state->stack + receiver.value / 8;
    return SGIsObject(pair[0], SGInstance) && pair[1].kind == SGValueSuperClass &&
        pair[1].value == (uintptr_t)(__bridge void *)cls;
}

static BOOL SGConnectionEnumerate(SGMethodArguments *state) {
    SGMethodValue *x = state->x;
    if (x[2].kind != SGValueFrame || x[2].value % 8 || x[2].value > state->frameSize - sizeof(NSFastEnumerationState) ||
        x[3].kind != SGValueFrame || x[3].value % 8 || x[3].value > state->frameSize ||
        x[4].kind != SGValueNumber || !x[4].value || x[4].value > (state->frameSize - x[3].value) / sizeof(id)) return NO;
    SGMethodValue *slots = state->stack + x[2].value / 8;
    for (unsigned i = 0; i < sizeof(NSFastEnumerationState) / 8; i++) {
        if (!SGIsZero(slots[i])) return NO;
        slots[i] = (SGMethodValue){0};
    }
    return YES;
}

static BOOL SGConnectionMessage(SGConnectionPath *path, SGMethodArguments *state, SGMethodValue *result) {
    SGMethodValue *x = state->x;
    if (x[1].kind != SGValueNumber) return NO;
    SEL selector = (SEL)x[1].value;
    switch (path->operation) {
        case SGFactory:
            if (selector != SGConnectionMethods[SGInitialize].selector || !SGIsObject(x[0], SGInstance) ||
                !SGIsObject(x[2], SGEmptyArray) || !SGIsObject(x[3], SGMetadata)) return NO;
            *result = SGObjectValue(SGOwnedConnection);
            return YES;
        case SGInitialize:
            if (selector == @selector(initWithArray:) && SGIsObject(x[0], SGArrayAllocation) && SGIsObject(x[2], SGEmptyArray)) {
                *result = SGObjectValue(SGOwnedPorts);
            } else if (selector == SGConnectionMethods[SGWeakInit].selector && SGIsObject(x[0], SGWeakAllocation) &&
                       SGIsObject(x[2], SGMetadata)) {
                *result = SGObjectValue(SGWeakOutput);
            } else if (selector == SGConnectionMethods[SGSetup].selector && SGIsObject(x[0], SGInstance)) {
                const SGConnectionLayout *layout = path->layout;
                if (path->setup || !SGIsObject(SGConnectionRead(path->storage, layout->ports, 8), SGOwnedPorts) ||
                    !SGIsObject(SGConnectionRead(path->storage, layout->weakOutput, 8), SGWeakOutput)) return NO;
                path->setup = YES;
            } else return NO;
            return YES;
        case SGOutput:
        case SGPreview:
            if (selector != SGConnectionMethods[SGWeakRead].selector) return NO;
            if (path->operation == SGOutput && SGIsObject(x[0], SGWeakOutput)) *result = SGObjectValue(SGMetadata);
            else if (path->operation == SGPreview && SGIsZero(x[0])) *result = SGNumber(0);
            else return NO;
            return YES;
        case SGFront:
            if (selector != @selector(position) || !SGIsZero(x[0])) return NO;
            *result = SGNumber(0);
            return YES;
        case SGSetup:
            if (selector == @selector(countByEnumeratingWithState:objects:count:) && SGIsObject(x[0], SGOwnedPorts)) {
                if (!SGConnectionEnumerate(state)) return NO;
                path->enumerations++;
                *result = SGNumber(0);
            } else if (SGIsObject(x[0], SGInstance)) {
                if (selector == SGConnectionMethods[SGPorts].selector) *result = SGObjectValue(SGOwnedPorts);
                else if (selector == SGConnectionMethods[SGOutput].selector) *result = SGObjectValue(SGMetadata);
                else if (selector == SGConnectionMethods[SGPreview].selector) *result = SGNumber(0);
                else if (selector == SGConnectionMethods[SGFront].selector) *result = SGObjectValue(SGScalar);
                else return NO;
            } else return NO;
            return YES;
        case SGLabel: {
            uintptr_t sp = x[31].value;
            if (selector != @selector(initWithFormat:) || !SGIsObject(x[0], SGStringAllocation) ||
                x[2].kind != SGValueNumber || !SGConnectionString(path->layout, x[2].value) ||
                sp > state->frameSize - 24) return NO;
            SGMethodValue *args = state->stack + sp / 8;
            if (!SGIsObject(args[0], SGClassName) || !SGIsObject(args[1], SGInstance) || !SGIsObject(args[2], SGTime)) return NO;
            *result = SGObjectValue(SGOwnedLabel);
            return YES;
        }
        default: return NO;
    }
}

static BOOL SGConnectionRelease(SGConnectionPath *path, SGMethodValue receiver) {
    enum { WeakOutput = 1, Ports = 2, Label = 4 };
    if (path->operation == SGInitialize && path->allocationFailed && SGIsObject(receiver, SGInstance)) {
        if (path->releasedInstance) return NO;
        path->releasedInstance = YES;
        return YES;
    }
    if (path->operation != SGDispose || path->releasedStorage) return NO;
    if (SGIsZero(receiver) || SGIsObject(receiver, SGMirroringArray)) return YES;
    if (SGIsObject(receiver, SGStorage)) {
        path->releasedStorage = YES;
        return path->releases == (WeakOutput | Ports | Label);
    }
    unsigned bit = SGIsObject(receiver, SGWeakOutput) ? WeakOutput :
        SGIsObject(receiver, SGOwnedPorts) ? Ports : SGIsObject(receiver, SGOwnedLabel) ? Label : 0;
    if (!bit || (path->releases & bit)) return NO;
    path->releases |= bit;
    return YES;
}

static BOOL SGConnectionCall(SGConnectionPath *path, SGMethodArguments *state, uintptr_t pc, uint32_t op,
                              SGMethodValue *result) {
    const char *name = SGMethodRuntimeCall(pc, op);
    SGMethodValue *x = state->x;
    Class cls = AVCaptureConnection.class;
    if (name) {
        if (!strcmp(name, "objc_msgSend")) return SGConnectionMessage(path, state, result);
        if (!strcmp(name, "objc_msgSendSuper2")) {
            if (!SGConnectionSuper(state, cls) || x[1].kind != SGValueNumber) return NO;
            if (path->operation == SGInitialize && (SEL)x[1].value == @selector(init))
                *result = SGObjectValue(SGInstance);
            else if (path->operation == SGDispose && path->releasedStorage &&
                     (SEL)x[1].value == sel_registerName("dealloc")) path->superDisposed = YES;
            else return NO;
        } else if (!strcmp(name, "objc_alloc_init") && path->operation == SGInitialize &&
                   SGIsClass(x[0], objc_lookUpClass("AVCaptureConnectionInternal"))) {
            *result = SGObjectValue(SGStorage);
        } else if (!strcmp(name, "objc_alloc")) {
            if (path->operation == SGFactory && SGIsClass(x[0], cls)) *result = SGObjectValue(SGInstance);
            else if (path->operation == SGInitialize && SGIsClass(x[0], NSMutableArray.class))
                *result = SGObjectValue(SGArrayAllocation);
            else if (path->operation == SGInitialize && SGIsClass(x[0], objc_lookUpClass("AVWeakReference")))
                *result = SGObjectValue(SGWeakAllocation);
            else if (path->operation == SGLabel && SGIsClass(x[0], NSString.class)) *result = SGObjectValue(SGStringAllocation);
            else return NO;
        } else if (!strcmp(name, "objc_opt_class")) {
            if (x[0].kind == SGValueClassReference) *result = x[0];
            else if (path->operation == SGLabel && SGIsObject(x[0], SGInstance))
                *result = (SGMethodValue){SGValueClassReference, (uintptr_t)(__bridge void *)cls};
            else return NO;
        } else if (!strcmp(name, "objc_opt_isKindOfClass") && path->operation == SGSetup) {
            if (!SGIsObject(x[0], SGMetadata) || x[1].kind != SGValueClassReference || !x[1].value) return NO;
            Class parent = AVCaptureMetadataOutput.class;
            while (parent && !SGIsClass(x[1], parent)) parent = class_getSuperclass(parent);
            *result = SGNumber(parent != Nil);
        } else if (!strcmp(name, "objc_retain")) {
            if (SGIsObject(x[0], SGLabelText)) *result = SGObjectValue(SGOwnedLabel);
            else if (path->operation == SGPorts && SGIsObject(x[0], SGOwnedPorts)) *result = SGObjectValue(SGRetainedPorts);
            else if (SGIsZero(x[0])) *result = x[0];
            else return NO;
        } else if (!strcmp(name, "objc_autorelease")) {
            if (path->operation == SGLabel && SGIsObject(x[0], SGOwnedLabel)) *result = SGObjectValue(SGLabelText);
            else if (path->operation == SGPorts && SGIsObject(x[0], SGRetainedPorts))
                *result = SGObjectValue(SGReturnedPorts);
            else if (path->operation == SGFactory && SGIsObject(x[0], SGOwnedConnection))
                *result = SGObjectValue(SGConnectionResult);
            else return NO;
        } else if (!strcmp(name, "objc_release")) return SGConnectionRelease(path, x[0]);
        else return NO;
        return YES;
    }
    if (path->operation == SGLabel) {
        if (SGIsClass(x[0], cls)) {
            name = SGMethodCallInImage(pc, op, "/System/Library/Frameworks/Foundation.framework/Foundation");
            if (!name || strcmp(name, "NSStringFromClass")) return NO;
            *result = SGObjectValue(SGClassName);
        } else {
            name = SGMethodCallInImage(pc, op, "/System/Library/Frameworks/CoreMedia.framework/CoreMedia");
            if (!name || strcmp(name, "FigGetUpTime")) return NO;
            *result = SGObjectValue(SGTime);
        }
        return YES;
    }
    if (path->operation != SGSetup) return NO;
    name = SGMethodCallInImage(pc, op, "/System/Library/PrivateFrameworks/CMCapture.framework/CMCapture");
    if (name && !strcmp(name, "FigCapturePlatformMountsCamerasInLandscapeOrientation")) {
        *result = SGNumber(path->landscape);
        return YES;
    }
    // The local diagnostic label helper may be unnamed. It can only format
    // the connection's class, identity and uptime, without reading any port.
    const void *target = (const void *)(pc + ((int32_t)(op << 6) >> 4));
    SGFunctionRange function;
    SGConnectionPath label = {.operation=SGLabel, .layout=path->layout};
    if (!SGIsObject(x[0], SGInstance) || !SGResolveFunctionRanges(path->layout->image, &target, &function, 1) ||
        !SGConnectionTrace(&label, function)) return NO;
    *result = SGObjectValue(SGLabelText);
    return YES;
}

static BOOL SGConnectionReturns(const SGConnectionPath *path, SGMethodValue value) {
    switch (path->operation) {
        case SGFactory: return SGIsObject(value, SGConnectionResult);
        case SGInitialize:
            return path->allocationFailed ? path->releasedInstance && SGIsZero(value) :
                path->initialized && path->setup && SGIsObject(value, SGInstance);
        case SGPorts: return SGIsObject(value, SGReturnedPorts);
        case SGOutput: return SGIsObject(value, SGMetadata);
        case SGPreview: return SGIsZero(value);
        case SGFront: return SGIsObject(value, SGScalar);
        case SGLabel: return SGIsObject(value, SGLabelText);
        case SGDispose: return path->superDisposed;
        case SGSetup: {
            const SGConnectionLayout *layout = path->layout;
            SGConnectionStorage *s = path->storage;
            SGMethodValue active = SGConnectionRead(s, layout->active, 1);
            SGMethodValue enabled = SGConnectionRead(s, layout->enabled, 1);
            return path->enumerations && active.kind == SGValueNumber && active.value == 1 &&
                enabled.kind == SGValueNumber && enabled.value == 1 &&
                SGIsObject(SGConnectionRead(s, layout->ports, 8), SGOwnedPorts) &&
                SGIsObject(SGConnectionRead(s, layout->weakOutput, 8), SGWeakOutput) &&
                SGIsZero(SGConnectionRead(s, layout->weakPreview, 8)) &&
                SGIsZero(SGConnectionRead(s, layout->sourceDevice, 8)) &&
                SGIsObject(SGConnectionRead(s, layout->label, 8), SGOwnedLabel);
        }
    }
    return NO;
}

static BOOL SGConnectionTrace(SGConnectionPath *path, SGFunctionRange range) {
    const struct mach_header_64 *image = path->layout->image;
    SGMethodArguments state = {0};
    SGMethodValue *x = state.x;
    SGMethodEnterFrame(&state);
    x[0] = path->operation == SGFactory ?
        (SGMethodValue){SGValueClassReference, (uintptr_t)(__bridge void *)AVCaptureConnection.class} :
        SGObjectValue(SGInstance);
    if (path->operation == SGFactory || path->operation == SGInitialize) {
        x[2] = SGObjectValue(SGEmptyArray);
        x[3] = SGObjectValue(SGMetadata);
    } else path->initialized = path->operation != SGLabel;
    BOOL comparedGuard = NO;
    uintptr_t pc = range.begin;
    for (unsigned steps = 0; steps < 320 && pc >= range.begin && pc < range.end; steps++) {
        uint32_t op = *(const uint32_t *)pc;
        uintptr_t next = pc + 4;
        unsigned dst = op & 31, base = (op >> 5) & 31, other = (op >> 16) & 31;
        if (op == 0xd65f03c0 || op == 0xd65f0bff || op == 0xd65f0fff)
            return SGMethodFrameRestored(&state) && SGConnectionReturns(path, x[0]);
        if ((op & 0x7c000000) == 0x14000000) {
            BOOL tail = !(op >> 31);
            uintptr_t target = pc + ((int32_t)(op << 6) >> 4);
            if (tail && target >= range.begin && target < range.end) {
                next = target;
            } else {
                SGMethodValue result = {0};
                if (!SGConnectionCall(path, &state, pc, op | (1u << 31), &result)) return NO;
                if (tail) return SGMethodFrameRestored(&state) && SGConnectionReturns(path, result);
                SGMethodClearVolatileArguments(&state);
                x[0] = result;
            }
        } else if ((op & 0x7e000000) == 0x34000000) { // CBZ / CBNZ
            BOOL zero;
            if (x[dst].kind == SGValueNumber) zero = SGIsZero(x[dst]);
            else if (SGIsObject(x[dst], SGStorage)) zero = path->allocationFailed;
            else if (SGIsObject(x[dst], SGEmptyArray) || SGIsObject(x[dst], SGMetadata) ||
                     SGIsObject(x[dst], SGInstance)) zero = NO;
            else return NO;
            if (zero != !!(op & (1u << 24))) next = pc + SGMethodConditionalOffset(op);
        } else if ((op & 0x7e000000) == 0x36000000) { // TBZ / TBNZ
            if (next < range.end && (*(const uint32_t *)next & 0xffe0001f) == 0xd4200000) {
                next = pc + SGMethodConditionalOffset(op);
            } else {
                if (x[dst].kind != SGValueNumber) return NO;
                unsigned bit = ((op >> 26) & 32) | ((op >> 19) & 31);
                if (((x[dst].value >> bit) & 1) == ((op >> 24) & 1)) next = pc + SGMethodConditionalOffset(op);
            }
        } else if ((op & 0xffe0fc1f) == 0xeb00001f) {
            if (!SGIsObject(x[base], SGGuard) || !SGIsObject(x[other], SGGuard)) return NO;
            comparedGuard = YES;
        } else if ((op & 0xff00001f) == 0x54000001) {
            if (!comparedGuard || !SGMethodGuardFailure(pc + SGMethodConditionalOffset(op), range)) return NO;
            comparedGuard = NO;
        } else if ((op & 0xffffffe0) == 0x6f00e400) { // MOVI vector zero
            state.d[dst] = SGNumber(0);
        } else if ((op & 0xffc00000) == 0xad000000 && x[base].kind == SGValueFrame) {
            // STP Qn,Qm initializes an NSFastEnumerationState.
            size_t offset = x[base].value + ((int32_t)(op << 10) >> 25) * 16;
            if (offset > state.frameSize - 32 || offset % 8 || !SGIsZero(state.d[dst]) ||
                !SGIsZero(state.d[(op >> 10) & 31])) return NO;
            for (unsigned i = 0; i < 4; i++) state.stack[offset / 8 + i] = SGNumber(0);
        } else if ((op & 0x7f00001f) == 0x7100001f) {
            comparedGuard = NO; // CMP immediate for a scalar select.
        } else if (((op & 0x7fe00000) == 0x1a800000 || (op & 0x7f000000) == 0x12000000 ||
                    (op & 0xff200000) == 0x2a000000) && dst < 31) {
            // Orientation and mirroring flags can be stored but cannot
            // become a branch condition, object receiver or address.
            x[dst] = SGObjectValue(SGScalar);
        } else if (!SGMethodMoveInFrame(&state, image, pc, op) && !SGConnectionAccess(path, x, op)) return NO;
        pc = next;
    }
    return NO;
}

static BOOL SGConnectionField(Class cls, const char *name, const char *type, size_t *offset) {
    Ivar ivar = class_getInstanceVariable(cls, name);
    if (!ivar || !ivar_getTypeEncoding(ivar) || strcmp(ivar_getTypeEncoding(ivar), type)) return NO;
    *offset = ivar_getOffset(ivar);
    return YES;
}

static BOOL SGConnectionDeclarations(SGConnectionLayout *layout) {
    const char *path = "/System/Library/PrivateFrameworks/AVFCapture.framework/AVFCapture";
    const char *weakPath = "/System/Library/PrivateFrameworks/AVFCore.framework/AVFCore";
    Class cls = AVCaptureConnection.class, storage = objc_lookUpClass("AVCaptureConnectionInternal");
    Class weak = objc_lookUpClass("AVWeakReference"), wrapper = objc_lookUpClass("AVRetainReleaseWeakReference");
    if (class_getSuperclass(cls) != NSObject.class || !class_getImageName(cls) || strcmp(class_getImageName(cls), path) ||
        class_getSuperclass(storage) != NSObject.class || !class_getImageName(storage) ||
        strcmp(class_getImageName(storage), path) ||
        class_getInstanceMethod(storage, @selector(init)) != class_getInstanceMethod(NSObject.class, @selector(init)) ||
        !weak || class_getSuperclass(wrapper) != weak || !class_getImageName(weak) || !class_getImageName(wrapper) ||
        strcmp(class_getImageName(weak), weakPath) || strcmp(class_getImageName(wrapper), weakPath) ||
        !class_getInstanceVariable(wrapper, "_weakStorage")) return NO;
    layout->guard = (uintptr_t)dlsym(RTLD_DEFAULT, "__stack_chk_guard");
    layout->size = class_getInstanceSize(storage);
    if (!SGConnectionField(cls, "_internal", "@\"AVCaptureConnectionInternal\"", &layout->internal) ||
        !SGConnectionField(storage, "inputPorts", "@\"NSMutableArray\"", &layout->ports) ||
        !SGConnectionField(storage, "outputWeakReference", "@\"AVWeakReference\"", &layout->weakOutput) ||
        !SGConnectionField(storage, "videoPreviewLayerWeakReference", "@\"AVWeakReference\"", &layout->weakPreview) ||
        !SGConnectionField(storage, "sourceDevice", "@\"AVCaptureDevice\"", &layout->sourceDevice) ||
        !SGConnectionField(storage, "connectionID", "@\"NSString\"", &layout->label) ||
        !SGConnectionField(storage, "active", "B", &layout->active) ||
        !SGConnectionField(storage, "enabled", "B", &layout->enabled)) return NO;

    const void *addresses[SGMethodCount];
    for (unsigned i = 0; i < SGDispatchCount; i++) {
        Class owner = i == SGFactory ? object_getClass(cls) : cls;
        if (i >= SGWeakZone) owner = i == SGWeakZone ? object_getClass(weak) : wrapper;
        SEL selector = sel_registerName(SGConnectionMethods[i].name);
        Method method = class_getInstanceMethod(owner, selector);
        if (!method || method == class_getInstanceMethod(class_getSuperclass(owner), selector) ||
            strcmp(method_getTypeEncoding(method), SGConnectionMethods[i].encoding)) return NO;
        IMP imp = method_getImplementation(method);
        const void *address = (const void *)imp;
#if __has_feature(ptrauth_calls)
        address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
        Dl_info info = {0};
        if (!dladdr(address, &info) || !info.dli_fname ||
            strcmp(info.dli_fname, i < SGMethodCount ? path : weakPath)) return NO;
        if (i < SGMethodCount) {
            if (i && info.dli_fbase != layout->image) return NO;
            layout->image = info.dli_fbase;
            addresses[i] = address;
        }
        SGConnectionMethods[i].selector = selector;
        SGConnectionMethods[i].implementation = imp;
        SGConnectionMethods[i].owner = owner;
    }
    return SGResolveFunctionRanges(layout->image, addresses, layout->methods, SGMethodCount);
}

static BOOL SGConnectionAcceptsEmptyPorts(void) {
    SGConnectionLayout layout = {0};
    if (!SGConnectionDeclarations(&layout)) return NO;
    SGConnectionStorage storage = {.count = 0};
    SGConnectionPath factory = {.layout=&layout, .operation=SGFactory};
    SGConnectionPath init = {.layout=&layout, .operation=SGInitialize, .storage=&storage};
    SGConnectionPath failed = {.layout=&layout, .operation=SGInitialize, .storage=&storage, .allocationFailed=YES};
    if (!SGConnectionTrace(&factory, layout.methods[SGFactory]) ||
        !SGConnectionTrace(&failed, layout.methods[SGInitialize]) ||
        !SGConnectionTrace(&init, layout.methods[SGInitialize])) return NO;
    for (SGConnectionOperation i = SGPorts; i <= SGFront; i++) {
        SGConnectionPath read = {.layout=&layout, .operation=i, .storage=&storage};
        if (!SGConnectionTrace(&read, layout.methods[i])) return NO;
    }
    // The mounting orientation is a runtime choice. Both outcomes must
    // finish setup and release the same ports, weak wrapper and label.
    unsigned initialCount = storage.count;
    for (int landscape = 0; landscape < 2; landscape++) {
        storage.count = initialCount;
        SGConnectionPath setup = {.layout=&layout, .operation=SGSetup, .storage=&storage, .landscape=landscape};
        SGConnectionPath dispose = {.layout=&layout, .operation=SGDispose, .storage=&storage};
        if (!SGConnectionTrace(&setup, layout.methods[SGSetup]) ||
            !SGConnectionTrace(&dispose, layout.methods[SGDispose])) return NO;
    }
    return YES;
}
#endif

BOOL SGMetadataEmptyConnectionAllowed(AVCaptureOutput *output) {
#if defined(__arm64__)
    static dispatch_once_t once;
    static BOOL accepts;
    dispatch_once(&once, ^{ accepts = SGConnectionAcceptsEmptyPorts(); });
    if (!accepts) return NO;
    Class actual = object_getClass(output), cls = actual;
    while (cls && cls != AVCaptureMetadataOutput.class) cls = class_getSuperclass(cls);
    if (!cls || class_getMethodImplementation(actual, @selector(isKindOfClass:)) !=
        class_getMethodImplementation(NSObject.class, @selector(isKindOfClass:))) return NO;
    Class storage = objc_lookUpClass("AVCaptureConnectionInternal");
    if (class_getMethodImplementation(storage, @selector(init)) !=
        class_getMethodImplementation(NSObject.class, @selector(init))) return NO;
    for (unsigned i = 0; i < SGDispatchCount; i++) {
        if (class_getMethodImplementation(SGConnectionMethods[i].owner, SGConnectionMethods[i].selector) !=
            SGConnectionMethods[i].implementation) return NO;
    }
    return YES;
#else
    return NO;
#endif
}
