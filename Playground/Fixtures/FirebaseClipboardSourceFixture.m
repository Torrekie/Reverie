// Source-attribution check using the SDK and this app's private named board.
// Build with SGFirebaseClipboardReader.m, ARC, UIKit, WebKit and the static
// Firebase 9.6.0 device frameworks Core, CoreInternal, DynamicLinks,
// GoogleUtilities and FBLPromises. Link with -ObjC, -lz and the toolchain's
// Swift compatibility-library search path, and use /usr/lib/swift as an rpath.
// Info.plist supplies ReverieFixtureMode = native, deny or explicit, and
// FirebaseDeepLinkAutomaticRetrievalEnabled = YES except in explicit mode.
// Set FirebaseDataCollectionDefaultEnabled and FIREBASE_ANALYTICS_COLLECTION_ENABLED
// to NO. A normal application-identifier is the fixture's only entitlement.
// The private tmp/receipt.plist records SDK reads and local request matches.
// For the product check, define REVERIE_FIREBASE_PRODUCT_FIXTURE=1 and omit
// SGFirebaseClipboardReader.m entirely. This variant uses the real general
// board and the installed tweak, without providing any attribution or answer.
// Consume tmp/action.plist's writeTestLink=YES command once; only an uninjected
// launch may then write the test link, local-only with a ten-minute expiration.
// Later launches leave the general board unchanged. Use this same binary for
// the native baseline and every protected round.
#ifndef REVERIE_FIREBASE_PRODUCT_FIXTURE
#define REVERIE_FIREBASE_PRODUCT_FIXTURE 0
#endif
#import <UIKit/UIKit.h>
#include <unistd.h>
#import <objc/runtime.h>
#import <FirebaseCore/FIRApp.h>
#import <FirebaseCore/FIROptions.h>
#if REVERIE_FIREBASE_PRODUCT_FIXTURE
#import <dlfcn.h>
#import <mach-o/dyld.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif
#else
#import "SGFirebaseClipboardReader.h"
#endif

@interface FIRDynamicLinks : NSObject
+ (instancetype)dynamicLinks;
- (void)checkForPendingDeepLink;
@end

static UIPasteboard *board;
static NSString * const sample = @"https://reveriefixture.page.link/example?_icp=1";
static NSString * const expectedLink = @"https://reveriefixture.page.link/example";
static NSString *mode;
static BOOL completed;
static NSUInteger reads, nativeReads, matchedText, requests, matchedLink;
static NSUInteger requestCompletions;
static NSString *(*originalString)(id, SEL);
static UILabel *status;

#if REVERIE_FIREBASE_PRODUCT_FIXTURE
static NSDictionary *productAtStart;
static NSString *preparationError, *stringIMPImage;
static NSString *productBoardName;
static _Thread_local BOOL productBodyReading;
static BOOL writeTestLinkRequested, actionConsumed, wroteTestLink, nativeStringObservable;
static NSInteger startingChangeCount;
static NSUInteger typeQueries, availableTypes, bodyCalls, bodyReturns, matchedBodies, emptyBodies;
static NSUInteger pasteActions, matchedPastes;
static NSMutableDictionary *productReceipt;
static UIButton *pasteButton;
static BOOL (*originalHasURLs)(id, SEL);
static NSString *(*originalBody)(id, SEL);

static void saveProductReceipt(void) {
    productReceipt[@"pasteActions"] = @(pasteActions);
    productReceipt[@"matchedPastes"] = @(matchedPastes);
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"receipt.plist"];
    [productReceipt writeToFile:path atomically:YES];
}

static NSDictionary *productState(void) {
    NSMutableDictionary *state = [@{@"reverieMapped": @NO, @"reverieSensorsMapped": @NO,
        @"statusAvailable": @NO} mutableCopy];
    NSString *loaderPath;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        NSString *path = [NSString stringWithUTF8String:_dyld_get_image_name(i)];
        if ([path.lastPathComponent isEqualToString:@"Reverie.dylib"]) {
            state[@"reverieMapped"] = @YES;
            loaderPath = path;
        } else if ([path.lastPathComponent isEqualToString:@"ReverieSensors.dylib"]) {
            state[@"reverieSensorsMapped"] = @YES;
        }
    }
    if (loaderPath) {
        void *image = dlopen(loaderPath.UTF8String, RTLD_LAZY | RTLD_NOLOAD | RTLD_FIRST);
        CFDictionaryRef (*copyStatus)(void) = image ? dlsym(image, "SGCopyStatus") : NULL;
        NSDictionary *snapshot = copyStatus ? CFBridgingRelease(copyStatus()) : nil;
        if (snapshot) {
            state[@"statusAvailable"] = @YES;
            state[@"configurationReceived"] = snapshot[@"configurationReceived"] ?: @NO;
            NSDictionary *modes = snapshot[@"effectiveModes"];
            NSString *policy = modes[@"clipboard"] ?: modes[@"clipboardAutomatic"];
            if (policy) state[@"clipboardPolicy"] = policy;
        }
        if (image) dlclose(image);
    }
    return state;
}

static BOOL prepareProductBoard(void) {
    productAtStart = productState();
    board = UIPasteboard.generalPasteboard;
    productBoardName = board.name;
    NSString *actionPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"action.plist"];
    NSDictionary *action = [NSDictionary dictionaryWithContentsOfFile:actionPath];
    writeTestLinkRequested = [action[@"writeTestLink"] isEqual:@YES];
    if (writeTestLinkRequested) {
        actionConsumed = [NSFileManager.defaultManager removeItemAtPath:actionPath error:nil];
        if (!actionConsumed) {
            preparationError = @"write-command-not-consumed";
            return NO;
        }
        if ([productAtStart[@"reverieMapped"] boolValue] || [productAtStart[@"reverieSensorsMapped"] boolValue]) {
            preparationError = @"test-write-requires-uninjected-launch";
            return NO;
        }
        [board setItems:@[@{@"public.url": [NSURL URLWithString:sample], @"public.utf8-plain-text": sample}]
                 options:@{UIPasteboardOptionLocalOnly: @YES,
                           UIPasteboardOptionExpirationDate: [NSDate dateWithTimeIntervalSinceNow:600]}];
        wroteTestLink = YES;
    }
    startingChangeCount = board.changeCount;
    return YES;
}
#else
static BOOL helperReady;
static NSUInteger taggedReads;
#endif

static void finish(BOOL timedOut) {
    if (completed) return;
    completed = YES;
    NSMutableDictionary *receipt = [@{@"mode": mode, @"uid": @(getuid()), @"pid": @(getpid()),
        @"reads": @(reads), @"nativeReads": @(nativeReads), @"matchedText": @(matchedText),
        @"requests": @(requests), @"matchedLink": @(matchedLink),
        @"localRequestCompletions": @(requestCompletions), @"timedOut": @(timedOut)} mutableCopy];
#if REVERIE_FIREBASE_PRODUCT_FIXTURE
    [receipt addEntriesFromDictionary:@{@"productAtStart": productAtStart, @"productAtFinish": productState(),
        @"preparationError": preparationError ?: @"", @"writeTestLinkRequested": @(writeTestLinkRequested),
        @"actionConsumed": @(actionConsumed), @"wroteTestLink": @(wroteTestLink),
        @"startingChangeCount": @(startingChangeCount), @"endingChangeCount": @(board.changeCount),
        @"nativeStringObservable": @(nativeStringObservable), @"stringIMPImage": stringIMPImage ?: @"",
        @"typeQueries": @(typeQueries), @"availableTypes": @(availableTypes),
        @"bodyCalls": @(bodyCalls), @"bodyReturns": @(bodyReturns),
        @"matchedBodies": @(matchedBodies), @"emptyBodies": @(emptyBodies)}];
    productReceipt = receipt;
    saveProductReceipt();
    pasteButton.enabled = !timedOut && !preparationError && requestCompletions == 1;
#else
    receipt[@"helperReady"] = @(helperReady);
    receipt[@"taggedReads"] = @(taggedReads);
    [UIPasteboard removePasteboardWithName:board.name];
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"receipt.plist"];
    [receipt writeToFile:path atomically:YES];
#endif
    status.text = timedOut ? @"检查超时" : @"检查已结束";
}

@interface LocalTransport : NSObject
@end
@implementation LocalTransport
- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    return [NSClassFromString(@"FIRDynamicLinkNetworking") instanceMethodSignatureForSelector:sel];
}
- (void)forwardInvocation:(NSInvocation *)invocation {
    NSArray *parts = [NSStringFromSelector(invocation.selector) componentsSeparatedByString:@":"];
    NSUInteger linkSlot = [parts indexOfObject:@"uniqueMatchLinkToCheck"];
    NSUInteger callbackSlot = [parts indexOfObject:@"handler"];
    if (linkSlot == NSNotFound || callbackSlot == NSNotFound) {
        [self doesNotRecognizeSelector:invocation.selector];
        return;
    }
    __unsafe_unretained NSURL *link;
    __unsafe_unretained void (^reply)(NSDictionary *, NSString *, NSError *);
    [invocation getArgument:&link atIndex:linkSlot+2];
    [invocation getArgument:&reply atIndex:callbackSlot+2];
    void (^completion)(NSDictionary *, NSString *, NSError *) = [reply copy];
    requests++;
    matchedLink += [link.absoluteString isEqualToString:expectedLink];
    dispatch_async(dispatch_get_main_queue(), ^{
        completion(nil, nil, [NSError errorWithDomain:@"reverie.local-fixture" code:1 userInfo:nil]);
        ++requestCompletions;
        finish(NO);
    });
}
@end
static id localTransport(id receiver, SEL selector) { return [LocalTransport new]; }
#if !REVERIE_FIREBASE_PRODUCT_FIXTURE
static id testBoard(id receiver, SEL selector) { return board; }
static BOOL install(Class cls, SEL selector, IMP replacement, IMP *original) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || *original) return NO;
    *original = method_setImplementation(method, replacement);
    return *original != NULL;
}
#endif
static NSString *readString(id receiver, SEL selector) {
#if REVERIE_FIREBASE_PRODUCT_FIXTURE
    if (!productBodyReading || ![((UIPasteboard *)receiver).name isEqualToString:productBoardName])
        return originalString(receiver, selector);
#else
    if (receiver != board) return originalString(receiver, selector);
#endif
    ++reads;
#if REVERIE_FIREBASE_PRODUCT_FIXTURE
    // If the saved IMP is already a product wrapper, this observer cannot count
    // native execution beneath it. Keep that distinction in the receipt.
    if (nativeStringObservable) ++nativeReads;
#else
    BOOL automatic = SGFirebaseClipboardReadIsAutomatic();
    taggedReads += automatic;
    if ([mode isEqual:@"deny"] && automatic) return nil;
    ++nativeReads;
#endif
    NSString *value = originalString(receiver, selector);
    matchedText += [value isEqualToString:sample];
    return value;
}
#if REVERIE_FIREBASE_PRODUCT_FIXTURE
static BOOL readHasURLs(id receiver, SEL selector) {
    BOOL result = originalHasURLs(receiver, selector);
    if (productBodyReading && [((UIPasteboard *)receiver).name isEqualToString:productBoardName]) {
        ++typeQueries;
        availableTypes += result;
    }
    return result;
}

static NSString *readBody(id receiver, SEL selector) {
    ++bodyCalls;
    BOOL previous = productBodyReading;
    productBodyReading = YES;
    NSString *value;
    @try {
        value = originalBody(receiver, selector);
    } @finally {
        productBodyReading = previous;
    }
    ++bodyReturns;
    matchedBodies += [value isEqualToString:sample];
    emptyBodies += value == nil;
    return value;
}

static BOOL installProductObservers(void) {
    Class concrete = object_getClass(board);
    Method getter = class_getInstanceMethod(concrete, @selector(string));
    Method types = class_getInstanceMethod(concrete, @selector(hasURLs));
    Method body = class_getInstanceMethod(NSClassFromString(@"FIRDLDefaultRetrievalProcessV2"),
                                         NSSelectorFromString(@"retrievePasteboardContents"));
    if (!getter || !types || !body) {
        preparationError = @"observation-method-unavailable";
        return NO;
    }
    originalString = (void *)method_setImplementation(getter, (IMP)readString);
    originalHasURLs = (void *)method_setImplementation(types, (IMP)readHasURLs);
    // This saved IMP includes an installed product wrapper. Never find or call
    // an unwrapped SDK implementation to obtain a different result.
    originalBody = (void *)method_setImplementation(body, (IMP)readBody);
    const void *implementation = (const void *)originalString;
#if __has_feature(ptrauth_calls)
    implementation = ptrauth_strip(implementation, ptrauth_key_function_pointer);
#endif
    Dl_info image;
    if (dladdr(implementation, &image) && image.dli_fname) {
        stringIMPImage = [NSString stringWithUTF8String:image.dli_fname].lastPathComponent;
        nativeStringObservable = [stringIMPImage isEqualToString:@"UIKit"] || [stringIMPImage isEqualToString:@"UIKitCore"];
    }
    return YES;
}

@interface ProductFixtureController : UIViewController
@end

@implementation ProductFixtureController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.whiteColor;
    status = [UILabel new];
    status.textColor = UIColor.blackColor;
    status.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    status.adjustsFontForContentSizeCategory = YES;
    status.numberOfLines = 0;
    status.textAlignment = NSTextAlignmentCenter;
    status.text = @"正在检查";
    pasteButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [pasteButton setTitle:@"系统粘贴" forState:UIControlStateNormal];
    pasteButton.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    pasteButton.titleLabel.adjustsFontForContentSizeCategory = YES;
    pasteButton.enabled = NO;
    [pasteButton addTarget:self action:@selector(showPasteMenu:) forControlEvents:UIControlEventTouchUpInside];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[status, pasteButton]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 24;
    [self.view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:self.view.layoutMarginsGuide.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:self.view.layoutMarginsGuide.trailingAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [pasteButton.heightAnchor constraintGreaterThanOrEqualToConstant:44]
    ]];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self becomeFirstResponder];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self resignFirstResponder];
}

- (BOOL)canBecomeFirstResponder { return YES; }

- (BOOL)canPerformAction:(SEL)action withSender:(id)sender {
    if (action == @selector(paste:)) return pasteButton.enabled;
    return [super canPerformAction:action withSender:sender];
}

- (void)showPasteMenu:(UIButton *)sender {
    if (!pasteButton.enabled) return;
    if (!self.isFirstResponder && ![self becomeFirstResponder]) {
        status.text = @"无法打开系统粘贴菜单";
        return;
    }
    status.text = @"请在系统菜单中选择「粘贴」。";
    UIMenuController *menu = UIMenuController.sharedMenuController;
    [menu setTargetRect:sender.bounds inView:sender];
    [menu setMenuVisible:YES animated:YES];
}

- (void)paste:(id)sender {
    if (!pasteButton.enabled) return;
    ++pasteActions;
    BOOL matched = [UIPasteboard.generalPasteboard.string isEqualToString:sample];
    matchedPastes += matched;
    saveProductReceipt();
    status.text = matched ? @"已粘贴测试链接" : @"粘贴结果与测试链接不符";
}
@end
#endif
@interface FixtureDelegate : UIResponder <UIApplicationDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation FixtureDelegate {
    BOOL _started;
}
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)options {
#if REVERIE_FIREBASE_PRODUCT_FIXTURE
    mode = @"product";
#else
    mode = [NSBundle.mainBundle objectForInfoDictionaryKey:@"ReverieFixtureMode"];
    if (![@[@"native", @"deny", @"explicit"] containsObject:mode]) return NO;
#endif
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
#if REVERIE_FIREBASE_PRODUCT_FIXTURE
    UIViewController *controller = [ProductFixtureController new];
#else
    UIViewController *controller = [UIViewController new];
    status = [[UILabel alloc] initWithFrame:controller.view.bounds];
    status.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    status.textAlignment = NSTextAlignmentCenter;
    status.text = @"正在检查";
    [controller.view addSubview:status];
#endif
    self.window.rootViewController = controller;
    [self.window makeKeyAndVisible];
    return YES;
}
- (void)applicationDidBecomeActive:(UIApplication *)app {
    if (_started) return;
    _started = YES;
#if REVERIE_FIREBASE_PRODUCT_FIXTURE
    if (!prepareProductBoard() || !installProductObservers()) {
        finish(NO);
        return;
    }
#else
    board = [UIPasteboard pasteboardWithUniqueName];
    [board setItems:@[@{@"public.url":[NSURL URLWithString:sample], @"public.utf8-plain-text":sample}]
             options:@{UIPasteboardOptionLocalOnly:@YES,
                       UIPasteboardOptionExpirationDate:[NSDate dateWithTimeIntervalSinceNow:90]}];
    helperReady = ![mode isEqual:@"native"] &&
        [SGFirebaseClipboardReader installWithInstanceHook:install];
    Method general = class_getClassMethod(UIPasteboard.class, @selector(generalPasteboard));
    method_setImplementation(general, (IMP)testBoard);
    Method getter = class_getInstanceMethod(object_getClass(board), @selector(string));
    originalString = (void *)method_setImplementation(getter, (IMP)readString);
#endif
    Method network = class_getInstanceMethod(FIRDynamicLinks.class, NSSelectorFromString(@"dynamicLinkNetworking"));
    method_setImplementation(network, (IMP)localTransport);
    // The local error still completes SDK retrieval and sets openURL. Reset
    // both install guards so a later cold launch actually reads again.
    [NSUserDefaults.standardUserDefaults removeObjectForKey:@"com.google.appinvite.readDeeplinkAfterInstall"];
    [NSUserDefaults.standardUserDefaults removeObjectForKey:@"com.google.appinvite.openURL"];
    FIROptions *options = [[FIROptions alloc] initWithGoogleAppID:@"1:123:ios:0123456789abcdef" GCMSenderID:@"123"];
    options.APIKey = @"offline-fixture";
    [FIRApp configureWithOptions:options];
#if !REVERIE_FIREBASE_PRODUCT_FIXTURE
    if ([mode isEqual:@"explicit"]) [[FIRDynamicLinks dynamicLinks] checkForPendingDeepLink];
#endif
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 12 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ finish(YES); });
}
@end
int main(int argc, char *argv[]) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(FixtureDelegate.class)); }
}
