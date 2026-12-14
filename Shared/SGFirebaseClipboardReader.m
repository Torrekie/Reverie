#import "SGFirebaseClipboardReader.h"
#import <dlfcn.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

typedef id _Nullable (^SGFirebaseCreationBlock)(id container, BOOL *cacheable);

@protocol SGFirebaseComponent
- (Protocol *)protocol;
@end

static Class SGFirebaseDynamicLinksClass;
static Class SGFirebaseComponentClass;
static Class SGFirebaseRetrievalClass;
static Class SGFirebaseExecutorClass;
static Ivar SGFirebaseExecutorIvar;
static atomic_bool SGFirebaseReady;
static char SGFirebaseComponentOrigin;
static char SGFirebaseFactoryOrigin;
static char SGFirebaseBodyOrigin;
static _Thread_local BOOL SGFirebaseCreating;
static _Thread_local BOOL SGFirebaseChecking;
static _Thread_local BOOL SGFirebaseReading;
static _Thread_local __unsafe_unretained id SGFirebaseOperationReceiver;

static _Atomic(IMP) SGFirebaseComponentsPredecessor;
static _Atomic(IMP) SGFirebaseCreationPredecessor;
static _Atomic(IMP) SGFirebaseCheckPredecessor;
static _Atomic(IMP) SGFirebaseFactoryPredecessor;
static _Atomic(IMP) SGFirebaseStartPredecessor;
static _Atomic(IMP) SGFirebaseSuccessPredecessor;
static _Atomic(IMP) SGFirebaseFailurePredecessor;
static _Atomic(IMP) SGFirebaseBodyPredecessor;

static NSArray *SGFirebaseComponents(id receiver, SEL selector) {
    NSArray *(*original)(id, SEL) = (NSArray *(*)(id, SEL))
        atomic_load_explicit(&SGFirebaseComponentsPredecessor, memory_order_acquire);
    NSArray *items = original(receiver, selector);
    if (!atomic_load_explicit(&SGFirebaseReady, memory_order_acquire) ||
        receiver != SGFirebaseDynamicLinksClass || ![items isKindOfClass:NSArray.class]) return items;
    Protocol *expected = objc_getProtocol("FIRDynamicLinksInstanceProvider");
    for (id item in items) {
        if (object_getClass(item) == SGFirebaseComponentClass &&
            [(id<SGFirebaseComponent>)item protocol] == expected)
            objc_setAssociatedObject(item, &SGFirebaseComponentOrigin, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return items;
}

static SGFirebaseCreationBlock SGFirebaseCreation(id receiver, SEL selector) {
    SGFirebaseCreationBlock (*implementation)(id, SEL) = (SGFirebaseCreationBlock (*)(id, SEL))
        atomic_load_explicit(&SGFirebaseCreationPredecessor, memory_order_acquire);
    SGFirebaseCreationBlock original = implementation(receiver, selector);
    if (!atomic_load_explicit(&SGFirebaseReady, memory_order_acquire) || !original ||
        !objc_getAssociatedObject(receiver, &SGFirebaseComponentOrigin)) return original;
    // The component's property is readonly. Return a wrapper while retaining its
    // original block and preserving the component's stored value.
    return [^id(id container, BOOL *cacheable) {
        BOOL previous = SGFirebaseCreating;
        SGFirebaseCreating = YES;
        @try {
            return original(container, cacheable);
        } @finally {
            SGFirebaseCreating = previous;
        }
    } copy];
}

static void SGFirebaseCheck(id receiver, SEL selector) {
    void (*original)(id, SEL) = (void (*)(id, SEL))
        atomic_load_explicit(&SGFirebaseCheckPredecessor, memory_order_acquire);
    BOOL previous = SGFirebaseChecking;
    SGFirebaseChecking = atomic_load_explicit(&SGFirebaseReady, memory_order_acquire) &&
        SGFirebaseCreating && object_getClass(receiver) == SGFirebaseDynamicLinksClass;
    @try {
        original(receiver, selector);
    } @finally {
        SGFirebaseChecking = previous;
    }
}

static id SGFirebaseFactory(id receiver, SEL selector) {
    id (*original)(id, SEL) = (id (*)(id, SEL))
        atomic_load_explicit(&SGFirebaseFactoryPredecessor, memory_order_acquire);
    id process = original(receiver, selector);
    if (atomic_load_explicit(&SGFirebaseReady, memory_order_acquire) &&
        object_getClass(process) == SGFirebaseRetrievalClass) {
        @synchronized (process) {
            objc_setAssociatedObject(process, &SGFirebaseFactoryOrigin, SGFirebaseChecking ? @YES : nil,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    return process;
}

static void SGFirebaseStart(id receiver, SEL selector) {
    void (*original)(id, SEL) = (void (*)(id, SEL))
        atomic_load_explicit(&SGFirebaseStartPredecessor, memory_order_acquire);
    BOOL automatic = NO;
    if (atomic_load_explicit(&SGFirebaseReady, memory_order_acquire)) {
        @synchronized (receiver) {
            automatic = SGFirebaseChecking && objc_getAssociatedObject(receiver, &SGFirebaseFactoryOrigin);
            objc_setAssociatedObject(receiver, &SGFirebaseFactoryOrigin, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            // A later explicit start on the same object invalidates the old
            // attribution before either operation can reach the clipboard.
            objc_setAssociatedObject(receiver, &SGFirebaseBodyOrigin, automatic ? @YES : nil,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    __unsafe_unretained id previous = SGFirebaseOperationReceiver;
    SGFirebaseOperationReceiver = automatic ? receiver : nil;
    @try {
        original(receiver, selector);
    } @finally {
        SGFirebaseOperationReceiver = previous;
    }
}

static void SGFirebaseCallback(id receiver, SEL selector, id executor, id value,
                               void (*original)(id, SEL, id, id)) {
    // Construction can deliver an error before the executor ivar is assigned.
    // That callback is already inside the verified start's dynamic scope.
    BOOL automatic = SGFirebaseOperationReceiver == receiver;
    if (!automatic && atomic_load_explicit(&SGFirebaseReady, memory_order_acquire) &&
        executor && object_getClass(executor) == SGFirebaseExecutorClass) {
        @synchronized (receiver) {
            automatic = objc_getAssociatedObject(receiver, &SGFirebaseBodyOrigin) != nil &&
                object_getIvar(receiver, SGFirebaseExecutorIvar) == executor;
        }
    }
    __unsafe_unretained id previous = SGFirebaseOperationReceiver;
    SGFirebaseOperationReceiver = automatic ? receiver : nil;
    @try {
        original(receiver, selector, executor, value);
    } @finally {
        SGFirebaseOperationReceiver = previous;
    }
}

static void SGFirebaseSuccess(id receiver, SEL selector, id executor, id result) {
    void (*original)(id, SEL, id, id) = (void (*)(id, SEL, id, id))
        atomic_load_explicit(&SGFirebaseSuccessPredecessor, memory_order_acquire);
    SGFirebaseCallback(receiver, selector, executor, result, original);
}

static void SGFirebaseFailure(id receiver, SEL selector, id executor, id error) {
    void (*original)(id, SEL, id, id) = (void (*)(id, SEL, id, id))
        atomic_load_explicit(&SGFirebaseFailurePredecessor, memory_order_acquire);
    SGFirebaseCallback(receiver, selector, executor, error, original);
}

static NSString *SGFirebaseBody(id receiver, SEL selector) {
    NSString *(*original)(id, SEL) = (NSString *(*)(id, SEL))
        atomic_load_explicit(&SGFirebaseBodyPredecessor, memory_order_acquire);
    BOOL automatic = NO;
    if (atomic_load_explicit(&SGFirebaseReady, memory_order_acquire) &&
        SGFirebaseOperationReceiver == receiver) {
        @synchronized (receiver) {
            automatic = objc_getAssociatedObject(receiver, &SGFirebaseBodyOrigin) != nil;
            // A direct body call must leave the pending retrieval's tag intact.
            // Consume it only inside this same object's verified operation.
            objc_setAssociatedObject(receiver, &SGFirebaseBodyOrigin, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    BOOL previous = SGFirebaseReading;
    SGFirebaseReading = automatic;
    @try {
        return original(receiver, selector);
    } @finally {
        SGFirebaseReading = previous;
    }
}

static const void *SGFirebaseImage(Class cls) {
    Dl_info info;
    return cls && dladdr((__bridge const void *)cls, &info) ? info.dli_fbase : NULL;
}

static IMP SGFirebaseQualifiedImplementation(Class cls, SEL selector, const char *resultType, const void *image,
                                              unsigned arguments) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || !image || method_getNumberOfArguments(method) != arguments) return NULL;
    char *result = method_copyReturnType(method);
    BOOL matches = result && !strcmp(result, resultType);
    free(result);
    for (unsigned i = 2; matches && i < arguments; i++) {
        char *argument = method_copyArgumentType(method, i);
        matches = argument && argument[0] == '@';
        free(argument);
    }
    IMP implementation = method_getImplementation(method);
    const void *address = (const void *)implementation;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info info;
    return matches && dladdr(address, &info) && info.dli_fbase == image ? implementation : NULL;
}

@implementation SGFirebaseClipboardReader
+ (BOOL)installWithInstanceHook:(SGFirebaseClipboardHookInstaller)install {
    @synchronized (self) {
        if (atomic_load_explicit(&SGFirebaseReady, memory_order_acquire)) return YES;
        static BOOL attempted;
        if (attempted) return NO;
        Class links = objc_lookUpClass("FIRDynamicLinks");
        Class component = objc_lookUpClass("FIRComponent");
        Class factory = objc_lookUpClass("FIRDLRetrievalProcessFactory");
        Class retrieval = objc_lookUpClass("FIRDLDefaultRetrievalProcessV2");
        Class executor = objc_lookUpClass("FIRDLJavaScriptExecutor");
        Protocol *provider = objc_getProtocol("FIRDynamicLinksInstanceProvider");
        const void *image = SGFirebaseImage(links);
        const void *coreImage = SGFirebaseImage(component);
        Ivar executorIvar = class_getInstanceVariable(retrieval, "_jsExecutor");
        const char *executorType = executorIvar ? ivar_getTypeEncoding(executorIvar) : NULL;
        if (!links || !component || !factory || !retrieval || !executor || !provider ||
            !class_conformsToProtocol(links, provider) || SGFirebaseImage(factory) != image ||
            SGFirebaseImage(retrieval) != image || SGFirebaseImage(executor) != image ||
            !executorType || executorType[0] != '@' ||
            !SGFirebaseQualifiedImplementation(component, sel_registerName("protocol"), "@", coreImage, 2) ||
            !SGFirebaseQualifiedImplementation(executor, sel_registerName("initWithDelegate:script:"), "@", image, 4)) return NO;

        struct {
            Class cls;
            const char *selector;
            const char *resultType;
            unsigned arguments;
            const void *image;
            IMP replacement;
            _Atomic(IMP) *predecessor;
        } methods[] = {
            {object_getClass(links), "componentsToRegister", "@", 2, image,
             (IMP)SGFirebaseComponents, &SGFirebaseComponentsPredecessor},
            {component, "creationBlock", "@?", 2, coreImage,
             (IMP)SGFirebaseCreation, &SGFirebaseCreationPredecessor},
            {links, "checkForPendingDynamicLink", "v", 2, image,
             (IMP)SGFirebaseCheck, &SGFirebaseCheckPredecessor},
            {factory, "automaticRetrievalProcess", "@", 2, image,
             (IMP)SGFirebaseFactory, &SGFirebaseFactoryPredecessor},
            {retrieval, "retrievePendingDynamicLink", "v", 2, image,
             (IMP)SGFirebaseStart, &SGFirebaseStartPredecessor},
            {retrieval, "javaScriptExecutor:completedExecutionWithResult:", "v", 4, image,
             (IMP)SGFirebaseSuccess, &SGFirebaseSuccessPredecessor},
            {retrieval, "javaScriptExecutor:failedWithError:", "v", 4, image,
             (IMP)SGFirebaseFailure, &SGFirebaseFailurePredecessor},
            {retrieval, "retrievePasteboardContents", "@", 2, image,
             (IMP)SGFirebaseBody, &SGFirebaseBodyPredecessor},
        };
        IMP qualified[sizeof(methods) / sizeof(methods[0])];
        for (size_t i = 0; i < sizeof(methods) / sizeof(methods[0]); i++) {
            qualified[i] = SGFirebaseQualifiedImplementation(methods[i].cls, sel_registerName(methods[i].selector),
                                                              methods[i].resultType, methods[i].image, methods[i].arguments);
            if (!qualified[i]) return NO;
        }
        SGFirebaseDynamicLinksClass = links;
        SGFirebaseComponentClass = component;
        SGFirebaseRetrievalClass = retrieval;
        SGFirebaseExecutorClass = executor;
        SGFirebaseExecutorIvar = executorIvar;
        // A replacement entered during installation can reenter this method.
        attempted = YES;
        for (size_t i = 0; i < sizeof(methods) / sizeof(methods[0]); i++) {
            // An installed replacement can run before the installer writes its predecessor.
            atomic_store_explicit(methods[i].predecessor, qualified[i], memory_order_release);
            IMP original = NULL;
            BOOL installed = install(methods[i].cls, sel_registerName(methods[i].selector), methods[i].replacement, &original);
            if (original) atomic_store_explicit(methods[i].predecessor, original, memory_order_release);
            if (!installed || !original) {
                // Keep any earlier wrappers transparent if installation stopped.
                return NO;
            }
        }
        atomic_store_explicit(&SGFirebaseReady, YES, memory_order_release);
        return YES;
    }
}
@end

BOOL SGFirebaseClipboardReadIsAutomatic(void) {
    return SGFirebaseReading;
}

static _Thread_local __unsafe_unretained UIPasteboard *SGFirebaseStringBoard;
static _Thread_local BOOL SGFirebaseAutomaticString;

NSString *SGReadFirebaseClipboardStringWithOrigin(UIPasteboard *board, BOOL automatic,
                                                 NSString *(^readString)(void)) {
    __unsafe_unretained UIPasteboard *previousBoard = SGFirebaseStringBoard;
    BOOL previous = SGFirebaseAutomaticString;
    SGFirebaseStringBoard = board;
    SGFirebaseAutomaticString = automatic;
    @try {
        return readString();
    } @finally {
        SGFirebaseStringBoard = previousBoard;
        SGFirebaseAutomaticString = previous;
    }
}

BOOL SGCurrentFirebaseClipboardReadForBoard(UIPasteboard *board) {
    return SGFirebaseStringBoard == board && SGFirebaseAutomaticString;
}
