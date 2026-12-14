#import "SGFrameworkHooks.h"
#import "SGRuntime.h"
#import <dlfcn.h>
#import <mach-o/loader.h>
#import <objc/runtime.h>
#include <stdatomic.h>
#include <string.h>

typedef struct {
    const char *path;
    const char *className;
    const char *alternateClassName;
    const char *module;
    void (*install)(void);
    void (*installClass)(Class);
} SGOptionalFramework;

static const SGOptionalFramework SGOptionalFrameworks[] = {
    {SGScreenCaptureImage, "SCStream", "SCStreamConfiguration", "microphoneScreenCaptureKit", SGInstallScreenCaptureKitHooks, SGInstallScreenCaptureKitClassHooks},
    {SGPhotosImage, "PHPhotoLibrary", NULL, "photos", SGInstallPhotosHooks, NULL},
    {SGVPNImage, "NEVPNConnection", NULL, "vpn", SGInstallVPNHooks, NULL},
};

static atomic_uint SGPendingFrameworks;
static dispatch_queue_t SGFrameworkInstallQueue;
static atomic_uint SGWaitingForFrameworkClasses;

static BOOL SGFrameworkOwnsClass(const char *path, const char *className) {
    Class cls = className ? objc_lookUpClass(className) : Nil;
    const char *owner = cls ? class_getImageName(cls) : NULL;
    return owner && !strcmp(owner, path);
}

static void SGFrameworkClassWillInitialize(void *context, Class cls) {
    const SGOptionalFramework *framework = context;
    unsigned mask = 1u << (2 * (framework - SGOptionalFrameworks));
    unsigned waiting = atomic_load_explicit(&SGWaitingForFrameworkClasses, memory_order_acquire);
    if (!(waiting & (mask | (mask << 1)))) return;
    const char *name = class_getName(cls);
    if (strcmp(name, framework->className)) {
        if (!framework->alternateClassName || strcmp(name, framework->alternateClassName)) return;
        mask <<= 1;
    }
    const char *image = class_getImageName(cls);
    if (!image || strcmp(image, framework->path)) return;
    if (!(atomic_fetch_and_explicit(&SGWaitingForFrameworkClasses, ~mask, memory_order_acq_rel) & mask)) return;
    if (framework->installClass) framework->installClass(cls);
    else framework->install();
}

static void *SGObjCRuntimeSymbol(const char *name) {
    void *symbol = dlsym(RTLD_DEFAULT, name);
    Dl_info image = {0};
    return symbol && dladdr(symbol, &image) && image.dli_fname &&
        !strcmp(image.dli_fname, "/usr/lib/libobjc.A.dylib") ? symbol : NULL;
}

SGClassInitializationObserver SGGetClassInitializationObserver(void) {
    return SGObjCRuntimeSymbol("_objc_addWillInitializeClassFunc");
}

SGImageLoadObserver SGGetImageLoadObserver(void) {
    return SGObjCRuntimeSymbol("objc_addLoadImageFunc");
}

static BOOL SGObserveFrameworkClassInitialization(const SGOptionalFramework *framework) {
    SGClassInitializationObserver observe = SGGetClassInitializationObserver();
    if (!observe) return NO;

    // These installers can use runtime metadata without messaging the initializing
    // class. Separate bits let both ScreenCaptureKit classes install concurrently.
    SGRegisterModule(@(framework->module), @"waitingForFramework", @[@"Waiting for the app to use the system framework"]);
    unsigned mask = 1u << (2 * (framework - SGOptionalFrameworks));
    if (framework->alternateClassName) mask |= mask << 1;
    atomic_fetch_or_explicit(&SGWaitingForFrameworkClasses, mask, memory_order_release);
    observe(SGFrameworkClassWillInitialize, (void *)framework);
    return YES;
}

const char *SGFrameworkInstallName(const struct mach_header *header) {
    if (header->magic != MH_MAGIC_64 || header->filetype != MH_DYLIB) return NULL;
    const uint8_t *cursor = (const uint8_t *)header + sizeof(struct mach_header_64);
    size_t remaining = header->sizeofcmds;
    for (uint32_t index = 0; index < header->ncmds && remaining >= sizeof(struct load_command); index++) {
        const struct load_command *command = (const struct load_command *)cursor;
        if (command->cmdsize < sizeof(*command) || command->cmdsize > remaining) break;
        if (command->cmd == LC_ID_DYLIB && command->cmdsize >= sizeof(struct dylib_command)) {
            uint32_t offset = ((const struct dylib_command *)command)->dylib.name.offset;
            if (offset >= sizeof(struct dylib_command) && offset < command->cmdsize &&
                memchr(cursor + offset, '\0', command->cmdsize - offset)) return (const char *)cursor + offset;
            break;
        }
        remaining -= command->cmdsize;
        cursor += command->cmdsize;
    }
    return NULL;
}

static void SGFrameworkMapped(const struct mach_header *header) {
    unsigned pending = atomic_load_explicit(&SGPendingFrameworks, memory_order_acquire);
    if (!pending) return;
    const char *name = SGFrameworkInstallName(header);
    if (!name) return;

    for (unsigned index = 0; index < sizeof(SGOptionalFrameworks) / sizeof(*SGOptionalFrameworks); index++) {
        const SGOptionalFramework *framework = &SGOptionalFrameworks[index];
        unsigned mask = 1u << index;
        if (!(pending & mask) || strcmp(name, framework->path)) continue;
        // libobjc calls this under its runtime lock. Check the actual mapped path
        // and install outside that lock; only subsequent App calls are covered.
        dispatch_async(SGFrameworkInstallQueue, ^{
            if (!(atomic_load_explicit(&SGPendingFrameworks, memory_order_relaxed) & mask)) return;
            Dl_info image = {0};
            if (!dladdr(header, &image) || image.dli_fbase != header ||
                !image.dli_fname || strcmp(image.dli_fname, framework->path)) return;
            atomic_fetch_and_explicit(&SGPendingFrameworks, ~mask, memory_order_relaxed);
            framework->install();
        });
        return;
    }
}

void SGInstallOptionalFrameworkHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void (*observe)(void (*)(const struct mach_header *)) = dlsym(RTLD_DEFAULT, "objc_addLoadImageFunc");
        unsigned pending = 0;
        for (unsigned index = 0; index < sizeof(SGOptionalFrameworks) / sizeof(*SGOptionalFrameworks); index++) {
            const SGOptionalFramework *framework = &SGOptionalFrameworks[index];
            if (SGFrameworkOwnsClass(framework->path, framework->className) ||
                SGFrameworkOwnsClass(framework->path, framework->alternateClassName) ||
                dlopen(framework->path, RTLD_LAZY | RTLD_LOCAL)) {
                framework->install();
                continue;
            }
            if (SGObserveFrameworkClassInitialization(framework)) continue;
            SGRegisterModule(@(framework->module), observe ? @"waitingForFramework" : @"unavailable", @[
                observe ? @"Waiting for the system framework to load" : @"Late framework loading is unavailable in this runtime"
            ]);
            if (observe) pending |= 1u << index;
        }
        if (!pending) return;

        SGFrameworkInstallQueue = dispatch_queue_create("dev.torrekie.reverie.framework-install", DISPATCH_QUEUE_SERIAL);
        atomic_store_explicit(&SGPendingFrameworks, pending, memory_order_release);
        // The observer replays images already mapped between the initial load attempts and registration.
        observe(SGFrameworkMapped);
    });
}
