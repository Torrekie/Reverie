#import "SGClipboardQuestion.h"
#import "SGClipboardProbe.h"
#import <CoreFoundation/CFUserNotification.h>
#import <dlfcn.h>

static CFStringRef SGNotificationKey(const char *symbol) {
    const CFStringRef *key = dlsym(RTLD_DEFAULT, symbol);
    return key ? *key : NULL;
}

typedef struct {
    CFUserNotificationRef (*create)(CFAllocatorRef, CFTimeInterval, CFOptionFlags, SInt32 *, CFDictionaryRef);
    SInt32 (*receive)(CFUserNotificationRef, CFTimeInterval, CFOptionFlags *);
    SInt32 (*cancel)(CFUserNotificationRef);
    SInt32 (*update)(CFUserNotificationRef, CFTimeInterval, CFOptionFlags, CFDictionaryRef);
    CFStringRef header, message, defaultButton, alternateButton;
} SGClipboardQuestionAPI;

static const SGClipboardQuestionAPI *SGClipboardQuestionRuntime(void) {
    // CoreFoundation is already linked into the independent presenter.
    static SGClipboardQuestionAPI api;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        api = (SGClipboardQuestionAPI){
            .create = dlsym(RTLD_DEFAULT, "CFUserNotificationCreate"),
            .receive = dlsym(RTLD_DEFAULT, "CFUserNotificationReceiveResponse"),
            .cancel = dlsym(RTLD_DEFAULT, "CFUserNotificationCancel"),
            .update = dlsym(RTLD_DEFAULT, "CFUserNotificationUpdate"),
            .header = SGNotificationKey("kCFUserNotificationAlertHeaderKey"),
            .message = SGNotificationKey("kCFUserNotificationAlertMessageKey"),
            .defaultButton = SGNotificationKey("kCFUserNotificationDefaultButtonTitleKey"),
            .alternateButton = SGNotificationKey("kCFUserNotificationAlternateButtonTitleKey"),
        };
    });
    return api.create && api.receive && api.cancel && api.update &&
        api.header && api.message && api.defaultButton && api.alternateButton ? &api : NULL;
}

BOOL SGClipboardQuestionPresentationAvailable(void) {
    return SGClipboardQuestionRuntime() != NULL;
}

static NSBundle *SGClipboardStringsBundle(NSBundle *resources, NSArray<NSString *> *languages) {
    // A standalone presenter has no app localization to guide a secondary bundle.
    NSString *language = [NSBundle preferredLocalizationsFromArray:resources.localizations
                                                    forPreferences:languages].firstObject;
    NSURL *directory = language ? [resources URLForResource:language withExtension:@"lproj"] : nil;
    if (!directory) return resources;
    return [NSBundle bundleWithURL:directory] ?: resources;
}

dispatch_block_t SGPresentClipboardQuestion(NSBundle *reader, SGClipboardPolicy policy,
                                            NSBundle *resources, SGClipboardConsentReply reply) {
    id name = [reader objectForInfoDictionaryKey:@"CFBundleDisplayName"];
    if (![name isKindOfClass:NSString.class] || ![name length])
        name = [reader objectForInfoDictionaryKey:@"CFBundleName"];
    if (!SGIsApplicationBundle(reader) || !reader.bundleIdentifier.length ||
        ![name isKindOfClass:NSString.class] || ![name length] ||
        (policy != SGClipboardPolicyAskOnFirstUse && policy != SGClipboardPolicyAskEveryTime)) {
        reply(SGClipboardConsentCancelled);
        return nil;
    }

    const SGClipboardQuestionAPI *api = SGClipboardQuestionRuntime();
    if (!api) {
        reply(SGClipboardConsentCancelled);
        return nil;
    }
    NSBundle *strings = SGClipboardStringsBundle(resources, NSLocale.preferredLanguages);
    NSString *(^localized)(NSString *) = ^NSString *(NSString *key) {
        return [strings localizedStringForKey:key value:key table:@"ClipboardQuestion"];
    };
    NSString *scope = policy == SGClipboardPolicyAskOnFirstUse
        ? @"Tap a button to remember your choice for automatic reads until the app quits. Switching apps keeps your choice."
        : @"Your choice applies to this read. Reverie will ask again the next time it detects an automatic read by this app.";
    NSDictionary *options = @{
        (__bridge NSString *)api->header: localized(@"Reverie Clipboard Protection"),
        (__bridge NSString *)api->message: [NSString stringWithFormat:@"%@\n\n%@",
                  [NSString localizedStringWithFormat:localized(@"Allow “%@” to read the clipboard automatically?"), name],
                  localized(scope)],
        (__bridge NSString *)api->defaultButton: localized(@"Don’t Allow"),
        (__bridge NSString *)api->alternateButton: localized(@"Allow")
    };
    SInt32 error = 0;
    // Renew the system deadline while waiting. If the presenter dies, its alert must not outlive it indefinitely.
    // kCFUserNotificationNoteAlertLevel is 1; expiry is a cancellation, not a remembered answer.
    const CFTimeInterval lifetime = 15;
    id notification = CFBridgingRelease(api->create(NULL, lifetime, 1, &error, (__bridge CFDictionaryRef)options));
    if (error || !notification) {
        if (notification) api->cancel((__bridge CFUserNotificationRef)notification);
        reply(SGClipboardConsentCancelled);
        return nil;
    }

    SGClipboardProbe(reader.bundleIdentifier, "ui-created");
    __block SGClipboardConsentReply pending = [reply copy];
    __block dispatch_source_t renewal = nil;
    void (^finish)(SGClipboardConsentAnswer, BOOL) = ^(SGClipboardConsentAnswer answer, BOOL withdraw) {
        SGClipboardConsentReply completion;
        dispatch_source_t timer;
        @synchronized (notification) {
            if (!pending) return;
            completion = pending;
            pending = nil;
            timer = renewal;
            renewal = nil;
        }
        if (timer) dispatch_source_cancel(timer);
        if (answer != SGClipboardConsentCancelled) SGClipboardProbe(reader.bundleIdentifier, "ui-answered");
        if (withdraw) api->cancel((__bridge CFUserNotificationRef)notification);
        completion(answer);
    };
    renewal = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                     dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    dispatch_source_set_timer(renewal, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC),
                              5 * NSEC_PER_SEC, 100 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(renewal, ^{
        SInt32 status;
        @synchronized (notification) {
            if (!pending) return;
            status = api->update((__bridge CFUserNotificationRef)notification, lifetime, 1, (__bridge CFDictionaryRef)options);
        }
        if (status) finish(SGClipboardConsentCancelled, YES);
    });
    dispatch_resume(renewal);
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        CFOptionFlags button = 3;
        SInt32 status = api->receive((__bridge CFUserNotificationRef)notification, 0, &button);
        SGClipboardConsentAnswer answer = SGClipboardConsentCancelled;
        if (status == 0 && button == 0) answer = SGClipboardConsentDenied;
        if (status == 0 && button == 1) answer = SGClipboardConsentAllowed;
        finish(answer, status != 0);
    });
    return ^{ finish(SGClipboardConsentCancelled, YES); };
}
