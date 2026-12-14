#import "SGDocumentCameraSupport.h"
#import "SGMethodArguments.h"
#import <dlfcn.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static const char SGDocumentCameraPath[] = "/System/Library/PrivateFrameworks/DocumentCamera.framework/DocumentCamera";
static const char SGDocumentVisionKitPath[] = "/System/Library/Frameworks/VisionKit.framework/VisionKit";
static const char SGDocumentUIKitCorePath[] = "/System/Library/PrivateFrameworks/UIKitCore.framework/UIKitCore";

static const void *SGDocumentImplementationAddress(IMP implementation) {
    const void *address = (const void *)implementation;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    return address;
}

static BOOL SGDocumentImplementationInfo(IMP implementation, Dl_info *info) {
    return dladdr(SGDocumentImplementationAddress(implementation), info) != 0;
}

const struct mach_header_64 *SGDocumentImplementationImage(IMP implementation) {
    Dl_info image = {0};
    return SGDocumentImplementationInfo(implementation, &image) ? image.dli_fbase : NULL;
}

BOOL SGDocumentClassFromProvider(Class cls, const char *provider) {
    const char *path = cls ? class_getImageName(cls) : NULL;
    return path && provider && !strcmp(path, provider);
}

const struct mach_header_64 *SGDocumentUIKitLifecycleImage(Method method, Method (*lookup)(Class, SEL),
                                                             IMP *implementation) {
    IMP active = method_getImplementation(method);
    if (implementation) *implementation = active;
    Dl_info owner = {0};
    if (!SGDocumentImplementationInfo(active, &owner) || !owner.dli_fname) return NULL;
    if (!strcmp(owner.dli_fname, SGDocumentUIKitCorePath)) return owner.dli_fbase;

    // UIKit accessibility installs its own method on UIViewController and keeps
    // the previous implementation on the safe category's immediate superclass.
    // Qualify that pair, but always let UIKit invoke the active implementation.
    if (strcmp(owner.dli_fname, "/System/Library/AccessibilityBundles/UIKit.axbundle/UIKit")) return NULL;
    SEL selector = method_getName(method);
    const char *encoding = NULL;
    if (selector == sel_registerName("viewDidLoad")) encoding = "v16@0:8";
    else if (selector == sel_registerName("viewDidAppear:") || selector == sel_registerName("viewDidDisappear:"))
        encoding = "v20@0:8B16";
    else return NULL;

    Class category = objc_lookUpClass("UIViewControllerAccessibility");
    Class bridge = class_getSuperclass(category);
    Class base = class_getSuperclass(bridge);
    if (!base || base != objc_lookUpClass("UIAccessibilitySafeCategory") ||
        !SGDocumentClassFromProvider(category, owner.dli_fname) || !SGDocumentClassFromProvider(bridge, owner.dli_fname) ||
        !SGDocumentClassFromProvider(base, "/usr/lib/libAXSafeCategoryBundle.dylib")) return NULL;
    Method wrapper = lookup(category, selector), original = lookup(bridge, selector);
    if (!wrapper || !original || wrapper == original || original == lookup(base, selector) ||
        method_getImplementation(wrapper) != active || strcmp(method_getTypeEncoding(method), encoding) ||
        strcmp(method_getTypeEncoding(wrapper), encoding) || strcmp(method_getTypeEncoding(original), encoding)) return NULL;
    Dl_info previous = {0};
    if (!SGDocumentImplementationInfo(method_getImplementation(original), &previous) || !previous.dli_fname ||
        strcmp(previous.dli_fname, SGDocumentUIKitCorePath)) return NULL;
    return previous.dli_fbase;
}

SGCapability SGDocumentMethodCapability(Class cls, SEL selector, const char *encoding,
    const struct mach_header_64 *image, Method (*lookup)(Class, SEL), Method *resolved) {
    Method method = lookup(cls, selector);
    if (!method || method == lookup(class_getSuperclass(cls), selector)) return SGCapabilityIncompatible;
    if (SGDocumentImplementationImage(method_getImplementation(method)) != image) return SGCapabilityUnconfirmed;
    if (strcmp(method_getTypeEncoding(method), encoding)) return SGCapabilityIncompatible;
    if (resolved) *resolved = method;
    return SGCapabilityPresent;
}

#if defined(__arm64__)
static BOOL SGDocumentNilArgument(SGMethodValue value) {
    return value.kind == SGValueNumber && !value.value;
}

static BOOL SGDocumentExtensionArguments(const SGMethodArguments *args, const struct mach_header_64 *image,
                                         Class extension) {
    const SGMethodValue *x = args->x;
    if (x[0].kind != SGValueClassReference || x[0].value != (uintptr_t)(__bridge void *)extension ||
        x[1].kind != SGValueNumber || (SEL)x[1].value != sel_registerName("extensionWithIdentifier:error:") ||
        x[2].kind != SGValueNumber || x[2].value % sizeof(uintptr_t) ||
        x[3].kind != SGValueFrame || x[3].value % 8 || x[3].value >= args->frameSize ||
        !SGDocumentNilArgument(args->stack[x[3].value / 8])) return NO;
    uintptr_t identifier = x[2].value;
    if (!SGMethodSectionContains(image, "__AUTH_CONST", "__cfstring", identifier, sizeof(uintptr_t)) &&
        !SGMethodSectionContains(image, "__DATA_CONST", "__cfstring", identifier, sizeof(uintptr_t))) return NO;
    NSString *expected = @"com.apple.DocumentCamera.ViewService";
    return object_getClass((__bridge id)(void *)identifier) == object_getClass(expected) &&
        [expected isEqualToString:(__bridge NSString *)(void *)identifier];
}
#endif

// Follow only the empty path. A nil child must leave the superclass result
// intact. For a service load, substitute the same nil extension and unmodified
// nil error as our lookup handler, then require no effects beyond UIKit.
static BOOL SGDocumentOnlyUIKitEffects(Class cls, const struct mach_header_64 *image, SGFunctionRange range,
                                        Class extension) {
#if defined(__arm64__)
    if (!range.begin || (range.end - range.begin) % 4 || range.end - range.begin > 1024) return NO;
    SEL parent = extension ? sel_registerName("viewDidLoad") : sel_registerName("initWithNibName:bundle:");
    SGMethodArguments args = {0};
    SGMethodValue *x = args.x;
    x[0] = (SGMethodValue){SGValueInput, 0};
    if (!extension) x[2] = (SGMethodValue){SGValueNumber, 0};
    for (unsigned i = 18; i <= 30; i++) x[i] = (SGMethodValue){SGValueInput, i};
    BOOL calledParent = NO, lookedUp = NO;
    for (uintptr_t pc = range.begin; pc < range.end; pc += sizeof(uint32_t)) {
        uint32_t op = *(const uint32_t *)pc;
        if (SGMethodMoveArgument(&args, image, pc, op)) continue;
        if ((op & 0xfe000000) == 0xb4000000) { // CBZ / CBNZ on a known input
            SGMethodValue test = x[op & 31];
            if (test.kind != SGValueNumber) return NO;
            if ((test.value != 0) == ((op & (1u << 24)) != 0)) {
                int32_t delta = ((int32_t)(op << 8) >> 13) * 4;
                if (delta <= 0 || (uintptr_t)delta >= range.end - pc) return NO;
                pc += (uintptr_t)delta - sizeof(uint32_t);
            }
            continue;
        }
        if (op == 0xd65f03c0 || op == 0xd65f0bff || op == 0xd65f0fff) { // RET, RETAA, RETAB
            if (!calledParent || args.frameSize || (extension ? !lookedUp : x[0].kind != SGValueReturn)) return NO;
            for (unsigned i = 18; i <= 30; i++)
                if (x[i].kind != SGValueInput || x[i].value != i) return NO;
            return YES;
        }

        const char *callee = SGMethodRuntimeCall(pc, op);
        if (!callee) return NO;
        SGMethodValue result = {0};
        if (!strcmp(callee, "objc_msgSendSuper2")) {
            if (calledParent || x[0].kind != SGValueFrame || x[0].value % 8 ||
                args.frameSize < 16 || x[0].value > args.frameSize - 16 ||
                x[1].kind != SGValueNumber || (SEL)x[1].value != parent) return NO;
            if (!extension && (!SGDocumentNilArgument(x[2]) || !SGDocumentNilArgument(x[3]))) return NO;
            SGMethodValue *pair = args.stack + x[0].value / 8;
            if (pair[0].kind != SGValueInput || pair[0].value ||
                pair[1].kind != SGValueSuperClass || pair[1].value != (uintptr_t)(__bridge void *)cls) return NO;
            calledParent = YES;
            if (!extension) result.kind = SGValueReturn;
        } else if (!strcmp(callee, "objc_msgSend")) {
            if (!extension || !calledParent || lookedUp || !SGDocumentExtensionArguments(&args, image, extension))
                return NO;
            lookedUp = YES;
            result = (SGMethodValue){SGValueNumber, 0};
        } else if (!strcmp(callee, "objc_retain") || !strcmp(callee, "objc_retainAutoreleasedReturnValue")) {
            if (!SGDocumentNilArgument(x[0])) return NO;
            result = x[0];
        } else if (!strcmp(callee, "objc_release")) {
            if (!SGDocumentNilArgument(x[0])) return NO;
        } else return NO;
        SGMethodClearVolatileArguments(&args);
        x[0] = result;
    }
#endif
    return NO;
}

static BOOL SGDocumentEmptyChildUsesUIKit(Class cls, const struct mach_header_64 *image, Method child) {
    const void *start = SGDocumentImplementationAddress(method_getImplementation(child));
    SGFunctionRange range;
    return SGResolveFunctionRanges(image, &start, &range, 1) && SGDocumentOnlyUIKitEffects(cls, image, range, Nil);
}

BOOL SGDocumentEmptyServiceUsesUIKit(Class service, const struct mach_header_64 *image, SGFunctionRange range,
                                      Class extension) {
    return extension && SGDocumentOnlyUIKitEffects(service, image, range, extension);
}

static const char *SGDocumentScanProvider(Class cls) {
    const char *path = class_getImageName(cls);
    if (!path || (strcmp(path, SGDocumentCameraPath) && strcmp(path, SGDocumentVisionKitPath))) return NULL;
    return path;
}

SGCapability SGDocumentCameraPageCapability(Class cls, Method (*lookup)(Class, SEL),
    const struct mach_header_64 **image) {
    if (!cls) return SGCapabilityAbsent;
    const char *path = SGDocumentScanProvider(cls);
    if (!path) return SGCapabilityUnconfirmed;
    SEL countSelector = sel_registerName("pageCount");
    Method count = lookup(cls, countSelector);
    if (!count) return SGCapabilityIncompatible;
    Dl_info info = {0};
    if (!SGDocumentImplementationInfo(method_getImplementation(count), &info) ||
        !info.dli_fname || strcmp(info.dli_fname, path)) return SGCapabilityUnconfirmed;
    const struct mach_header_64 *scanImage = info.dli_fbase;
    SGCapability capability = SGDocumentMethodCapability(cls, countSelector, "Q16@0:8", scanImage, lookup, NULL);
    if (capability != SGCapabilityPresent) return capability;
    capability = SGDocumentMethodCapability(cls, sel_registerName("imageOfPageAtIndex:"),
        "@24@0:8Q16", scanImage, lookup, NULL);
    if (capability == SGCapabilityPresent && image) *image = scanImage;
    return capability;
}

SGCapability SGDocumentCameraSaveCapability(Class cls, Method (*lookup)(Class, SEL)) {
    if (!cls) return SGCapabilityAbsent;
    if (cls != objc_lookUpClass("VNDocumentCameraScan")) return SGCapabilityUnconfirmed;
    const char *path = SGDocumentScanProvider(cls);
    if (!path) return SGCapabilityUnconfirmed;
    SEL selector = sel_registerName("saveToURL:error:");
    Method method = lookup(cls, selector);
    if (!method) return SGCapabilityIncompatible;
    Dl_info image = {0};
    if (!SGDocumentImplementationInfo(method_getImplementation(method), &image) ||
        !image.dli_fname || strcmp(image.dli_fname, path))
        return SGCapabilityUnconfirmed;

    return SGDocumentMethodCapability(cls, selector, "B32@0:8@16^@24", image.dli_fbase, lookup, NULL);
}

Method SGDocumentCameraInFlightDelegate(Class cls, const struct mach_header_64 **image) {
    const char *path = cls ? class_getImageName(cls) : NULL;
    if (!path || strcmp(path, SGDocumentCameraPath)) return NULL;
    SEL selector = sel_registerName("delegate");
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method == class_getInstanceMethod(class_getSuperclass(cls), selector) ||
        strcmp(method_getTypeEncoding(method), "@16@0:8")) return NULL;
    Dl_info info = {0};
    if (!SGDocumentImplementationInfo(method_getImplementation(method), &info) || !info.dli_fname ||
        strcmp(info.dli_fname, path)) return NULL;
    *image = info.dli_fbase;
    return method;
}

static Method SGDocumentUIKitInitializer(Class cls, Class viewController, Method (*lookup)(Class, SEL)) {
    if (class_getSuperclass(cls) != viewController) return NULL;
    Class meta = object_getClass(cls), superMeta = object_getClass(viewController);
    SEL alloc = sel_registerName("alloc"), allocWithZone = sel_registerName("allocWithZone:");
    if (lookup(meta, alloc) != lookup(superMeta, alloc) ||
        lookup(meta, allocWithZone) != lookup(superMeta, allocWithZone)) return NULL;

    // The UIKit initializer prepares the superclass. The scanner root must
    // need no additional state beyond its initially empty object references.
    unsigned int count = 0;
    Ivar *ivars = class_copyIvarList(cls, &count);
    free(ivars);
    Ivar child = class_getInstanceVariable(cls, "_childViewController");
    Ivar delegate = class_getInstanceVariable(cls, "_delegate");
    if (count != 2 || !child || !delegate ||
        child == class_getInstanceVariable(viewController, "_childViewController") ||
        delegate == class_getInstanceVariable(viewController, "_delegate") ||
        strcmp(ivar_getTypeEncoding(child), "@\"UIViewController\"") ||
        strcmp(ivar_getTypeEncoding(delegate), "@\"<VNDocumentCameraViewControllerDelegate>\"")) return NULL;

    Method uiKit = lookup(viewController, sel_registerName("initWithNibName:bundle:"));
    Dl_info owner = {0};
    if (!uiKit || strcmp(method_getTypeEncoding(uiKit), "@32@0:8@16@24") ||
        !SGDocumentImplementationInfo(method_getImplementation(uiKit), &owner) || !owner.dli_fname ||
        strcmp(owner.dli_fname, SGDocumentUIKitCorePath)) return NULL;
    const char *lifecycle[] = {
        "loadView", "viewDidLoad", "viewWillAppear:", "viewDidAppear:",
        "viewWillDisappear:", "viewDidDisappear:", "dealloc",
    };
    for (NSUInteger i = 0; i < sizeof(lifecycle) / sizeof(*lifecycle); i++) {
        SEL selector = sel_registerName(lifecycle[i]);
        Method inherited = lookup(viewController, selector);
        if (!inherited || lookup(cls, selector) != inherited ||
            SGDocumentUIKitLifecycleImage(inherited, lookup, NULL) != owner.dli_fbase) return NULL;
    }
    return uiKit;
}

static BOOL SGDocumentUIKitConstruction(Class cls, Method init, Method uiKit,
    Method (*lookup)(Class, SEL), SGDocumentCameraCancellationMethods *matched) {
    Class meta = object_getClass(cls), superMeta = class_getSuperclass(meta);
    SEL factory = sel_registerName("newDefaultViewController");
    Method defaultFactory = lookup(meta, factory);
    if (!defaultFactory || defaultFactory == lookup(superMeta, factory) ||
        strcmp(method_getTypeEncoding(defaultFactory), "@16@0:8")) return NO;
    matched->uiKitInitializer = uiKit;
    // The empty controller never calls this factory. Its current IMP only
    // qualifies the path that keeps the system initializer in control.
    if (SGDocumentImplementationImage(method_getImplementation(defaultFactory)) != matched->image) return YES;
    const void *start = SGDocumentImplementationAddress(method_getImplementation(init));
    // The range identifies the factory's caller. The empty UIKit initializer
    // has its own layout and lifecycle checks above.
    if (SGResolveFunctionRanges(matched->image, &start, &matched->initializerRange, 1))
        matched->defaultFactory = defaultFactory;
    return YES;
}

SGCapability SGDocumentCameraCancellationCapability(Class cls, Class viewController,
    Method (*lookup)(Class, SEL), SGDocumentCameraCancellationMethods *methods) {
    if (!cls) return SGCapabilityAbsent;
    const char *path = class_getImageName(cls);
    if (!path || strcmp(path, SGDocumentCameraPath) || !viewController) return SGCapabilityUnconfirmed;
    Method init = lookup(cls, @selector(init));
    if (!init) return SGCapabilityIncompatible;
    Dl_info info = {0};
    if (!SGDocumentImplementationInfo(method_getImplementation(init), &info) ||
        !info.dli_fname || strcmp(info.dli_fname, path)) return SGCapabilityUnconfirmed;
    const struct mach_header_64 *image = info.dli_fbase;
    SEL appear = sel_registerName("viewDidAppear:");
    Method appearance = lookup(cls, appear);
    if (!appearance || appearance != lookup(viewController, appear) ||
        strcmp(method_getTypeEncoding(appearance), "v20@0:8B16")) return SGCapabilityIncompatible;

    SGDocumentCameraCancellationMethods matched = {.image = image};
    const struct {
        __unsafe_unretained Class cls;
        SEL selector;
        const char *encoding;
        Method *resolved;
    } requirements[] = {
        {cls, @selector(init), "@16@0:8", NULL},
        {object_getClass(cls), sel_registerName("isSupported"), "B16@0:8", NULL},
        {cls, sel_registerName("delegate"), "@16@0:8", &matched.delegate},
    };
    for (NSUInteger i = 0; i < sizeof(requirements) / sizeof(*requirements); i++) {
        SGCapability result = SGDocumentMethodCapability(requirements[i].cls, requirements[i].selector,
            requirements[i].encoding, image, lookup, requirements[i].resolved);
        if (result != SGCapabilityPresent) return result;
    }
    Method uiKit = SGDocumentUIKitInitializer(cls, viewController, lookup);
    if (!uiKit || !SGDocumentUIKitConstruction(cls, init, uiKit, lookup, &matched)) {
        SGCapability result = SGDocumentMethodCapability(cls, sel_registerName("initWithChildViewController:"),
            "@24@0:8@16", image, lookup, &matched.childInitializer);
        if (result != SGCapabilityPresent) return result;
        // The native child initializer preserves inherited lifecycle methods.
        Method parentInit = lookup(viewController, sel_registerName("initWithNibName:bundle:"));
        if (class_getSuperclass(cls) != viewController || !parentInit ||
            strcmp(method_getTypeEncoding(parentInit), "@32@0:8@16@24") ||
            !SGDocumentEmptyChildUsesUIKit(cls, image, matched.childInitializer)) return SGCapabilityUnconfirmed;
    }
    if (methods) *methods = matched;
    return SGCapabilityPresent;
}
