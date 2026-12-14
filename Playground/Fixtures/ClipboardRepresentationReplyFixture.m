// Temporary observer for an ordinary ReverieCheck app with Reverie injected.
// Build only this file as an ARC Foundation/UIKit dylib with the project's
// Substrate stub; do not link Shared implementations. Load it before the SDK
// check. It does not change PBServerConnection, make a read, answer a question
// or write a receipt.
// Dismissing the result hides the alert, but observation continues until exit.
#import <UIKit/UIKit.h>
#import "../../Shared/SGClipboardRepresentation.h"
#import <substrate.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#include <string.h>
#include <unistd.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static __typeof__(&SGRequestAutomaticClipboardRepresentation) SGReplyFixtureOriginal;
static void *SGReplyFixtureRequestAddress;
static NSObject *SGReplyFixtureLock;
static NSMutableArray<NSMutableDictionary *> *SGReplyFixtureReads;
static NSString *SGReplyFixtureFailure;
static BOOL SGReplyFixtureDismissed;
static UIAlertController *SGReplyFixtureAlert;

static BOOL SGReplyFixtureOwnedAddress(const void *address, const char *path) {
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info info = {0};
    return address && dladdr(address, &info) && info.dli_fname && !strcmp(info.dli_fname, path);
}

static NSString *SGReplyFixtureMessage(void) {
    NSMutableString *message = [NSMutableString string];
    @synchronized (SGReplyFixtureLock) {
        if (SGReplyFixtureFailure) return SGReplyFixtureFailure;
        BOOL received = NO;
        for (NSDictionary *read in SGReplyFixtureReads) {
            if ([read[@"replies"] unsignedIntegerValue]) received = YES;
            if (message.length) [message appendString:@"\n\n"];
            [message appendFormat:@"Request %@: load calls %@, reply calls %@\n%@",
                read[@"number"], read[@"loads"], read[@"replies"], read[@"lastReply"] ?: @"Waiting for the original reply"];
            [message appendFormat:@"\nrequestUptime %.6f", [read[@"requestUptime"] doubleValue]];
            if (read[@"firstReplyUptime"])
                [message appendFormat:@"\nfirstReplyUptime %.6f", [read[@"firstReplyUptime"] doubleValue]];
            if ([read[@"replies"] unsignedIntegerValue] > 1)
                [message appendFormat:@"\nlastReplyUptime %.6f", [read[@"lastReplyUptime"] doubleValue]];
        }
        if (!received) return nil;
    }
    [message appendString:@"\n\nCounts remain live while this alert is open. No data or file contents are inspected."];
    return message;
}

static void SGReplyFixtureShow(void) {
    @synchronized (SGReplyFixtureLock) {
        if (SGReplyFixtureDismissed) return;
    }
    NSString *message = SGReplyFixtureMessage();
    if (!message) return;
    if (SGReplyFixtureAlert) {
        SGReplyFixtureAlert.message = message;
        return;
    }
    UIApplication *application = UIApplication.sharedApplication;
    if (application.applicationState != UIApplicationStateActive) return;
    UIViewController *visible = application.keyWindow.rootViewController;
    if (!visible) return;
    while (visible.presentedViewController) visible = visible.presentedViewController;
    id<UIViewControllerTransitionCoordinator> transition = visible.transitionCoordinator;
    if (transition) {
        // The SDK action sheet may still be dismissing after its handler returns.
        BOOL scheduled = [transition animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
            dispatch_async(dispatch_get_main_queue(), ^{ SGReplyFixtureShow(); });
        }];
        if (scheduled) return;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Representation reply check"
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Close" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        @synchronized (SGReplyFixtureLock) { SGReplyFixtureDismissed = YES; }
        SGReplyFixtureAlert = nil;
    }]];
    SGReplyFixtureAlert = alert;
    [visible presentViewController:alert animated:YES completion:nil];
}

static void SGReplyFixtureRefresh(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ SGReplyFixtureShow(); });
}

static NSString *SGReplyFixtureFields(id data, id file, NSError *error) {
    NSMutableString *fields = [NSMutableString stringWithFormat:@"data %@, file %@\n",
        data ? @"non-nil" : @"nil", file ? @"non-nil" : @"nil"];
    if (!error) {
        [fields appendString:@"error nil"];
        return fields;
    }
    NSDictionary *info = error.userInfo;
    NSArray *keys = [[info allKeys] sortedArrayUsingSelector:@selector(compare:)];
    [fields appendFormat:@"domain %@\ncode %ld\nuserInfo keys %@\nNSUnderlyingError present %@",
        error.domain, (long)error.code, keys.count ? [keys componentsJoinedByString:@", "] : @"(none)",
        info[NSUnderlyingErrorKey] ? @"yes" : @"no"];
    id description = info[NSLocalizedDescriptionKey];
    // Only the compatibility errors' description is relevant here. Other native
    // failures can carry unrelated content in userInfo, so do not dump values.
    BOOL compatibilityError = [error.domain isEqualToString:@"PBErrorDomain"] &&
        (error.code == 13 || error.code == 14 || error.code == 20);
    if (!description) [fields appendString:@"\nNSLocalizedDescription absent"];
    else if (compatibilityError && [description isKindOfClass:NSString.class])
        [fields appendFormat:@"\nNSLocalizedDescription %@", description];
    else [fields appendFormat:@"\nNSLocalizedDescription value not displayed (%@)", NSStringFromClass([description class])];
    return fields;
}

static dispatch_block_t SGReplyFixtureObserve(BOOL automatic, NSUUID *collection,
    SGClipboardRepresentationDecision decide, SGClipboardRepresentationError errorForAnswer,
    SGClipboardRepresentationLoad load, SGClipboardRepresentationReply reply) {
    NSTimeInterval requestUptime = NSProcessInfo.processInfo.systemUptime;
    // The existing Check reaches this dispatcher through SGHandleClipboardItem's
    // verified SDK path. The fixture never calls the dispatcher to create a read.
    if (!automatic || !collection || !reply)
        return SGReplyFixtureOriginal(automatic, collection, decide, errorForAnswer, load, reply);
    NSMutableDictionary *read = [@{@"loads": @0, @"replies": @0, @"requestUptime": @(requestUptime)} mutableCopy];
    @synchronized (SGReplyFixtureLock) {
        read[@"number"] = @(SGReplyFixtureReads.count + 1);
        [SGReplyFixtureReads addObject:read];
    }
    SGClipboardRepresentationLoad observedLoad = ^(SGClipboardRepresentationReply completion) {
        @synchronized (SGReplyFixtureLock) { read[@"loads"] = @([read[@"loads"] unsignedIntegerValue] + 1); }
        load(completion);
        SGReplyFixtureRefresh();
    };
    SGClipboardRepresentationReply observedReply = ^(id data, id file, NSError *error) {
        NSTimeInterval replyUptime = NSProcessInfo.processInfo.systemUptime;
        NSString *fields = SGReplyFixtureFields(data, file, error);
        @synchronized (SGReplyFixtureLock) {
            NSUInteger replies = [read[@"replies"] unsignedIntegerValue];
            if (!replies) SGReplyFixtureDismissed = NO;
            if (!replies || replyUptime < [read[@"firstReplyUptime"] doubleValue])
                read[@"firstReplyUptime"] = @(replyUptime);
            if (!replies || replyUptime >= [read[@"lastReplyUptime"] doubleValue]) {
                read[@"lastReplyUptime"] = @(replyUptime);
                read[@"lastReply"] = fields;
            }
            read[@"replies"] = @(replies + 1);
        }
        reply(data, file, error);
        SGReplyFixtureRefresh();
    };
    return SGReplyFixtureOriginal(automatic, collection, decide, errorForAnswer, observedLoad, observedReply);
}

static void SGReplyFixtureInstall(void) {
    Class controller = objc_lookUpClass("SGClipboardCheckController");
    const char *controllerImage = controller ? class_getImageName(controller) : NULL;
    if (getuid() != 501 || !controllerImage ||
        strcmp(controllerImage, NSBundle.mainBundle.executablePath.fileSystemRepresentation)) return;
    SGReplyFixtureLock = [NSObject new];
    SGReplyFixtureReads = [NSMutableArray array];
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) { SGReplyFixtureShow(); }];
    Class session = objc_lookUpClass("SGClipboardConsentSession");
    const char *path = session ? class_getImageName(session) : NULL;
    if (!path || ![[@(path) lastPathComponent] isEqualToString:@"Reverie.dylib"]) {
        SGReplyFixtureFailure = @"The injected Reverie image was not found. No observation was installed.";
        SGReplyFixtureRefresh();
        return;
    }
    void *image = dlopen(path, RTLD_NOLOAD | RTLD_LAZY | RTLD_FIRST);
    void *request = image ? dlsym(image, "SGRequestAutomaticClipboardRepresentation") : NULL;
    if (!SGReplyFixtureOwnedAddress(request, path)) {
        if (image) dlclose(image);
        SGReplyFixtureFailure = @"The Reverie export owner did not match. No observation was installed.";
        SGReplyFixtureRefresh();
        return;
    }
    SGReplyFixtureRequestAddress = request;
    MSHookFunction(SGReplyFixtureRequestAddress, (void *)SGReplyFixtureObserve, (void **)&SGReplyFixtureOriginal);
    if (!SGReplyFixtureOriginal) {
        SGReplyFixtureFailure = @"The function observer could not be installed. No SDK reply has been checked.";
        SGReplyFixtureRefresh();
    }
    // Keep the verified image loaded for the observer's original-function call.
}

__attribute__((constructor)) static void SGReplyFixtureInitialize(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ SGReplyFixtureInstall(); });
}
