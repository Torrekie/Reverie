/*
 * Build two ordinary UIKit apps with different bundle identifiers, ARC,
 * Foundation and UIKit. Compile this file and Shared/SGBranchClipboardReader.m
 * from the project with -I Shared. For the fixture translation units only, use
 * -DSGBranchClipboardReader=SGFixtureBranchClipboardReader to keep the native
 * baseline's matcher separate from the product's Objective-C class. Define
 * PEER=0 in the reader and PEER=1 in the writer. Include Shared/SGClipboardRepresentation.m
 * and Shared/SGNetworkReadingImage.m. For readWithConsent also link
 * Shared/SGClipboardConsentSession.m. Omit that file in the reader used for
 * readWithLoader so the loaded product supplies its own session class.
 * Embed and sign the official 1.45.0 standard arm64 Branch.framework only
 * in the reader. Provide the same fresh random Salt and unique private
 * FixtureType strings in both Info.plists for each run.
 *
 * A cold launch consumes tmp/action.plist and writes tmp/receipt.plist in
 * that app's container. For the native baseline launch both without an action first. Require the
 * save and read observers to be ready, the reader SDK to be recognized
 * and Reverie absent. The write action replaces the general pasteboard
 * with a local-only item expiring in 150 seconds. Run it only with approval.
 *
 * First use mode=write in the reader. Require one save and one success.
 * Cold launch the reader with mode=read and expected set to that receipt's
 * writeProof. Repeat with mode=write in the writer and a cold reader.
 * Compare each readProof with its writeProof, and the two writes with one
 * another. Discard the temporary receipts after reporting counts and equality.
 *
 * For a scripted policy comparison, use writeForConsent and give its receipt
 * to readWithConsent as writerReceipt. Also supply expected and answer (allow,
 * deny or cancel). Both test apps can supply the successful marked save.
 * The optional peerWriter field is descriptive; omit it to leave the writer
 * unspecified while retaining proof of the test collection. directRead=YES
 * exercises an App getter outside the SDK. The scripted answer and the save
 * receipt limit this test; neither is a source of product authorization.
 * With a separately loaded product, readWithLoader takes the same inputs but
 * leaves getter observation, attribution and policy selection to the loader.
 * Its receipt omits the fixture getter count. For an install it records what
 * Branch receives at isBranchLink:, after the getter has returned. Only an
 * actual presentation supplies presentedPolicy (SGClipboardPolicy).
 */
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <CommonCrypto/CommonDigest.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <unistd.h>
#import "SGClipboardRepresentation.h"
#import "../../Tweak/SGRuntime.h"

@protocol Collection <NSObject>
- (NSUUID *)UUID;
- (NSString *)name;
@end
@protocol BranchFixtureSDK
+ (id)sharedInstance;
- (void)setCheckOnInstall:(BOOL)enabled;
- (id)initWithCallback:(id)callback;
- (void)makeRequest:(id)transport key:(NSString *)key callback:(id)callback;
@end
static NSString *const marker = @"https://reverie-branch.invalid/local-test";
static NSString *fixtureType, *fixtureSalt, *generalName, *expected;
static NSString *writeProof, *readProof;
static NSMutableDictionary *receipt;
static BOOL writing, reading, verifyingConsent;
static NSInteger fixtureChangeCount;
static SGClipboardConsentAnswer fixtureAnswer;
static SGClipboardConsentSession *consent;
static BOOL wantsLoader;
static __typeof__(&SGPrepareClipboardURLReader) loaderPrepare;
static __typeof__(&SGCurrentClipboardURLReadOrigin) loaderOrigin;
static __typeof__(&SGRequestAutomaticClipboardURLWithPolicy) loaderRequest;
static SGClipboardRepresentationError nativeError;
static unsigned writes, writeOK, requests, replies, foreign, classified, getters;
static NSString *SGFixtureFile(NSString *n) {
    return [NSTemporaryDirectory() stringByAppendingPathComponent:n];
}
static NSString *SGFixtureCollectionProof(NSUUID *uuid) {
    if (![uuid isKindOfClass:NSUUID.class])
        return nil;
    unsigned char raw[16], digest[CC_SHA256_DIGEST_LENGTH];
    [uuid getUUIDBytes:raw];
    NSMutableData *d = [[fixtureSalt dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    [d appendBytes:raw length:sizeof(raw)];
    CC_SHA256(d.bytes, (CC_LONG)d.length, digest);
    return [[NSData dataWithBytes:digest length:sizeof(digest)] base64EncodedStringWithOptions:0];
}
static void SGSaveFixtureReceipt(void) {
    @synchronized(receipt) {
        receipt[@"writes"] = @(writes);
        receipt[@"accepted"] = @(writeOK);
        if (!wantsLoader) receipt[@"getter"] = @(getters);
        receipt[@"attributed"] = @(classified);
        receipt[@"requests"] = @(requests);
        receipt[@"replies"] = @(replies);
        receipt[@"unexpectedRepresentation"] = @(foreign);
        if (writeOK && writeProof)
            receipt[@"writeProof"] = writeProof;
        if (replies && readProof)
            receipt[@"readProof"] = readProof;
        [receipt writeToFile:SGFixtureFile(@"receipt.plist") atomically:YES];
    }
}
static NSString *SGWriteCollectionProof(id<Collection> c) {
    return [[c name] isEqual:generalName] ? SGFixtureCollectionProof([c UUID]) : nil;
}
static NSUInteger (*saveSync)(id, SEL, id, id, NSError *__autoreleasing *);
static void (*saveAsync)(id, SEL, id, id, void (^)(NSUInteger, NSError *));
static NSUInteger traceSave(id srv, SEL s, id c, id ep, NSError *__autoreleasing *err) {
    if (!writing)
        return saveSync(srv, s, c, ep, err);
    NSString *tag = SGWriteCollectionProof(c);
    NSError *e = nil;
    ++writes;
    NSUInteger state = saveSync(srv, s, c, ep, &e);
    if (err)
        *err = e;
    if (!e && tag) {
        ++writeOK;
        writeProof = tag;
    } else if (e)
        receipt[@"writeError"] = @(e.code);
    SGSaveFixtureReceipt();
    return state;
}
static void traceAsync(id srv, SEL s, id c, id ep, void (^reply)(NSUInteger, NSError *)) {
    if (!writing) {
        saveAsync(srv, s, c, ep, reply);
        return;
    }
    NSString *tag = SGWriteCollectionProof(c);
    ++writes;
    saveAsync(srv, s, c, ep, ^(NSUInteger state, NSError *e) {
        if (!e && tag) {
            ++writeOK;
            writeProof = tag;
        } else if (e)
            receipt[@"writeError"] = @(e.code);
        SGSaveFixtureReceipt();
        if (reply)
            reply(state, e);
    });
}
static SGBranchClipboardReader *matcher;
static NSURL *(*getURL)(id, SEL);
static void (*getItem)(id, SEL, id, NSUUID *, id, NSUInteger, NSString *, SGClipboardRepresentationReply);
static void (*getItemWithDataOwner)(id, SEL, id, NSUUID *, id, NSUInteger, NSString *, NSInteger,
                                    SGClipboardRepresentationReply);
static NSURL *traceURL(id obj, SEL s) {
    if (!reading)
        return getURL(obj, s);
    if (![[obj pasteboardTypes] containsObject:fixtureType]) {
        receipt[@"fixtureReplaced"] = @YES;
        return nil;
    }
    ++getters;
    BOOL install = [matcher isInstallReadFromURLCaller:__builtin_return_address(0)];
    NSURL *value = SGReadClipboardURLWithOrigin(obj, install, ^NSURL * {
        return getURL(obj, s);
    });
    receipt[@"returnedMarker"] = @([value.absoluteString isEqual:marker]);
    return value;
}
static void SGObserveFixtureLoad(id name, NSUUID *uuid, NSString *type, SGClipboardRepresentationLoad submit,
                                 SGClipboardRepresentationReply reply) {
    if (!reading) {
        submit(reply);
        return;
    }
    NSString *tag = SGFixtureCollectionProof(uuid);
    SGClipboardURLReadOrigin origin = wantsLoader ? loaderOrigin() : SGCurrentClipboardURLReadOrigin();
    // Keep this fixture confined to its own sample even if the board changed.
    if (![name isEqual:generalName] || ![type isEqual:@"public.url"] || ![tag isEqual:expected] ||
        (!wantsLoader && origin == SGClipboardOutsideURLGetter)) {
        ++foreign;
        if (reply)
            reply(nil, nil, [NSError errorWithDomain:@"ReverieFixture" code:1 userInfo:nil]);
        return;
    }
    ++requests;
    if (origin == SGClipboardBranchInstallURLGetter)
        ++classified;
    SGClipboardRepresentationReply observedReply = ^(id data, id f, NSError *e) {
        ++replies;
        if (!e)
            readProof = tag;
        else {
            receipt[@"readError"] = @(e.code);
            if (verifyingConsent) receipt[@"errorDomain"] = e.domain;
        }
        if (reply)
            reply(data, f, e);
    };
    if (!verifyingConsent) {
        submit(observedReply);
        return;
    }
    UIPasteboard *board = UIPasteboard.generalPasteboard;
    SGClipboardCollectionCheck current = ^BOOL(NSUUID *selected) {
        return [uuid isEqual:selected] && board.changeCount == fixtureChangeCount;
    };
    SGClipboardConsentPresenter present = ^dispatch_block_t(SGClipboardPolicy policy, SGClipboardConsentReply answer) {
        receipt[@"presentations"] = @([receipt[@"presentations"] unsignedIntegerValue] + 1);
        receipt[@"presentedPolicy"] = @(policy);
        answer(fixtureAnswer);
        return nil;
    };
    SGClipboardRepresentationLoad load = ^(SGClipboardRepresentationReply completion) {
        if (!current(uuid) || ![board.pasteboardTypes containsObject:fixtureType]) {
            receipt[@"fixtureReplaced"] = @YES;
            if (completion) completion(nil, nil, [NSError errorWithDomain:@"ReverieFixture" code:1 userInfo:nil]);
            return;
        }
        receipt[@"submissions"] = @([receipt[@"submissions"] unsignedIntegerValue] + 1);
        submit(completion);
    };
    if (wantsLoader) {
        loaderRequest(board, uuid, current, present, nativeError, load, observedReply);
    } else {
        SGRequestAutomaticClipboardURLRepresentation(origin, uuid, ^dispatch_block_t(SGClipboardConsentReply complete) {
            return [consent requestForCollection:uuid stillCurrent:current present:present completion:complete];
        }, nativeError, load, observedReply);
    }
}
static void traceLoad(id srv, SEL s, id name, NSUUID *uuid, id message, NSUInteger index, NSString *type,
                      SGClipboardRepresentationReply reply) {
    SGObserveFixtureLoad(name, uuid, type, ^(SGClipboardRepresentationReply completion) {
        getItem(srv, s, name, uuid, message, index, type, completion);
    }, reply);
}
static void traceLoadWithDataOwner(id srv, SEL s, id name, NSUUID *uuid, id message, NSUInteger index,
                                   NSString *type, NSInteger dataOwner, SGClipboardRepresentationReply reply) {
    SGObserveFixtureLoad(name, uuid, type, ^(SGClipboardRepresentationReply completion) {
        getItemWithDataOwner(srv, s, name, uuid, message, index, type, dataOwner, completion);
    }, reply);
}
@interface LocalTransport : NSObject
@end
@implementation LocalTransport
- (void)postRequest:(NSDictionary *)params url:(NSString *)url key:(NSString *)key callback:(id)callback {
    receipt[@"transportCalls"] = @1;
}
@end
static BOOL SGMethodMatches(Method m, const char *const enc[], unsigned n) {
    if (!m || method_getNumberOfArguments(m) != n)
        return NO;
    char *ret = method_copyReturnType(m);
    BOOL ok = strcmp(ret, enc[0]) == 0;
    free(ret);
    for (unsigned i = 2; i < n && ok; i++) {
        char *t = method_copyArgumentType(m, i);
        ok = strcmp(t, enc[i - 1]) == 0;
        free(t);
    }
    return ok;
}
static BOOL SGDetectsReverie(void) {
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *p = _dyld_get_image_name(i);
        if (!p)
            continue;
        NSString *n = [@(p) lastPathComponent];
        if ([n isEqual:@"Reverie.dylib"] || [n isEqual:@"ReverieSensors.dylib"])
            return YES;
    }
    return dlsym(RTLD_DEFAULT, "SGCopyStatus") != NULL;
}
#if !PEER
static void *SGLoaderSymbol(void *image, const char *path, const char *name) {
    void *entry = dlsym(image, name);
    Dl_info symbol = {0};
    return entry && dladdr(entry, &symbol) && !strcmp(symbol.dli_fname, path) ? entry : NULL;
}
static BOOL SGFindLoadedClipboardEntries(void) {
    Class session = objc_lookUpClass("SGClipboardConsentSession");
    const char *path = session ? class_getImageName(session) : NULL;
    if (!path || ![[@(path) lastPathComponent] isEqual:@"Reverie.dylib"]) return NO;
    Class reader = objc_lookUpClass("SGBranchClipboardReader");
    const char *readerPath = reader ? class_getImageName(reader) : NULL;
    if (!readerPath || strcmp(readerPath, path)) return NO;
    void *image = dlopen(path, RTLD_NOLOAD | RTLD_LAZY | RTLD_FIRST);
    if (!image) return NO;
    loaderPrepare = SGLoaderSymbol(image, path, "SGPrepareClipboardURLReader");
    loaderOrigin = SGLoaderSymbol(image, path, "SGCurrentClipboardURLReadOrigin");
    loaderRequest = SGLoaderSymbol(image, path, "SGRequestAutomaticClipboardURLWithPolicy");
    if (loaderPrepare && loaderOrigin && loaderRequest) return YES;
    dlclose(image);
    return NO;
}
static void SGObserveInstallResult(id<BranchFixtureSDK> installer) {
    SEL selector = NSSelectorFromString(@"isBranchLink:");
    Method method = class_getClassMethod(objc_lookUpClass("Branch"), selector);
    if (!SGMethodMatches(method, (const char *[]){"B", "@"}, 3)) {
        [installer makeRequest:[LocalTransport new] key:@"key_test_fixture" callback:nil];
        return;
    }
    BOOL (*original)(id, SEL, NSString *) = (void *)method_getImplementation(method);
    __block NSUInteger calls = 0;
    IMP observer = imp_implementationWithBlock(^BOOL(id receiver, NSString *value) {
        ++calls;
        receipt[@"sdkReceivedMarker"] = @([value isEqual:marker]);
        receipt[@"sdkReceivedNil"] = @(value == nil);
        return original(receiver, selector, value);
    });
    method_setImplementation(method, observer);
    @try {
        [installer makeRequest:[LocalTransport new] key:@"key_test_fixture" callback:nil];
    } @finally {
        method_setImplementation(method, (IMP)original);
        imp_removeBlock(observer);
        receipt[@"sdkPredicateCalls"] = @(calls);
    }
}
#endif
@interface App : UIResponder <UIApplicationDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation App
- (BOOL)application:(UIApplication *)a didFinishLaunchingWithOptions:(NSDictionary *)op {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIViewController *v = [UIViewController new];
    v.view.backgroundColor = UIColor.whiteColor;
    self.window.rootViewController = v;
    [self.window makeKeyAndVisible];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self performRound];
    });
    return YES;
}
- (void)performRound {
    NSDictionary *config = [NSDictionary dictionaryWithContentsOfFile:SGFixtureFile(@"action.plist")];
    [NSFileManager.defaultManager removeItemAtPath:SGFixtureFile(@"action.plist") error:nil];
    NSString *mode = config[@"mode"] ?: @"ready";
    wantsLoader = [mode isEqual:@"readWithLoader"];
    receipt = [@{@"mode" : mode, @"uid" : @(getuid())} mutableCopy];
    fixtureType = [NSBundle.mainBundle objectForInfoDictionaryKey:@"FixtureType"];
    fixtureSalt = [NSBundle.mainBundle objectForInfoDictionaryKey:@"Salt"];
    if (![fixtureType isKindOfClass:NSString.class] || !fixtureType.length ||
        ![fixtureSalt isKindOfClass:NSString.class] || !fixtureSalt.length) {
        receipt[@"configurationError"] = @"Supply FixtureType and Salt in the fixture Info.plist.";
        SGSaveFixtureReceipt();
        return;
    }
    dlopen("/System/Library/PrivateFrameworks/Pasteboard.framework/Pasteboard", RTLD_NOW | RTLD_LOCAL);
    Class c = objc_lookUpClass("PBServerConnection");
    SEL syncSaveSelector = NSSelectorFromString(@"savePasteboard:dataProviderEndpoint:error:");
    SEL asyncSaveSelector = NSSelectorFromString(@"savePasteboard:dataProviderEndpoint:completionBlock:");
    SEL readSelector = NSSelectorFromString(
        @"requestItemFromPasteboardWithName:UUID:authenticationMessage:itemIndex:typeIdentifier:completionBlock:");
    Method syncSaveMethod = class_getInstanceMethod(c, syncSaveSelector),
           asyncSaveMethod = class_getInstanceMethod(c, asyncSaveSelector),
           readMethod = class_getInstanceMethod(c, readSelector);
    BOOL supportsSyncSave = SGMethodMatches(syncSaveMethod, (const char *[]){"Q", "@", "@", "^@"}, 5);
    BOOL supportsAsyncSave = SGMethodMatches(asyncSaveMethod, (const char *[]){"v", "@", "@", "@?"}, 5);
    BOOL supportsRead = SGMethodMatches(readMethod, (const char *[]){"v", "@", "@", "@", "Q", "@", "@?"}, 8);
    BOOL readWithDataOwner = NO;
    if (!supportsRead) {
        SEL ownerSelector = NSSelectorFromString(
            @"requestItemFromPasteboardWithName:UUID:authenticationMessage:itemIndex:typeIdentifier:dataOwner:completionBlock:");
        readMethod = class_getInstanceMethod(c, ownerSelector);
        readWithDataOwner = SGMethodMatches(readMethod, (const char *[]){"v", "@", "@", "@", "Q", "@", "q", "@?"}, 9);
        supportsRead = readWithDataOwner;
    }
    receipt[@"writeSync"] = @(supportsSyncSave);
    receipt[@"writeAsync"] = @(supportsAsyncSave);
    receipt[@"canRead"] = @(supportsRead);
    if (syncSaveMethod)
        receipt[@"syncEncoding"] = @(method_getTypeEncoding(syncSaveMethod));
    if (asyncSaveMethod)
        receipt[@"asyncEncoding"] = @(method_getTypeEncoding(asyncSaveMethod));
#if !PEER
    void *h = dlopen([[NSBundle.mainBundle.privateFrameworksPath
                         stringByAppendingPathComponent:@"Branch.framework/Branch"] fileSystemRepresentation],
                     RTLD_NOW | RTLD_LOCAL);
    if (wantsLoader) {
        receipt[@"sdkLoaded"] = @(h != NULL);
    } else {
        matcher = h ? [SGBranchClipboardReader readerForLoadedSDK] : nil;
        receipt[@"sdk"] = @(matcher != nil);
    }
#endif
    receipt[@"reverie"] = @(SGDetectsReverie());
    BOOL ok = supportsSyncSave && supportsAsyncSave && supportsRead;
    if (wantsLoader) {
#if !PEER
        BOOL found = SGFindLoadedClipboardEntries();
        receipt[@"loaderEntryReady"] = @(found);
        ok = ok && h && found;
#else
        ok = NO;
#endif
    } else {
        ok = ok && ![receipt[@"reverie"] boolValue];
#if !PEER
        ok = ok && matcher != nil;
#endif
    }
    if (!ok || [mode isEqual:@"ready"]) {
        SGSaveFixtureReceipt();
        return;
    }
    verifyingConsent = wantsLoader || [mode isEqual:@"readWithConsent"];
    BOOL writeConsent = [mode isEqual:@"writeForConsent"];
    if (![mode isEqual:@"write"] && ![mode isEqual:@"read"] && !verifyingConsent && !writeConsent) {
        SGSaveFixtureReceipt();
        return;
    }
    UIPasteboard *b = UIPasteboard.generalPasteboard;
    generalName = b.name;
    if ([mode isEqual:@"write"] || writeConsent) {
        if (writeConsent) receipt[@"peerWriter"] = @(PEER != 0);
        saveSync = (void *)method_setImplementation(syncSaveMethod, (IMP)traceSave);
        saveAsync = (void *)method_setImplementation(asyncSaveMethod, (IMP)traceAsync);
        writing = YES;
        [b setItems:@[
            @{@"public.url" : [NSURL URLWithString:marker], fixtureType : [NSData dataWithBytes:"T" length:1]}
        ]
            options:@{
                UIPasteboardOptionLocalOnly : @YES,
                UIPasteboardOptionExpirationDate : [NSDate dateWithTimeIntervalSinceNow:150]
            }];
        writing = NO;
        SGSaveFixtureReceipt();
        return;
    }
#if !PEER
    expected = config[@"expected"];
    if (!expected.length || ![b.pasteboardTypes containsObject:fixtureType]) {
        receipt[@"fixtureReplaced"] = @YES;
        SGSaveFixtureReceipt();
        return;
    }
    if (verifyingConsent) {
        NSDictionary *writer = config[@"writerReceipt"];
        if (![writer[@"mode"] isEqual:@"writeForConsent"] || ![writer[@"accepted"] isEqual:@1] ||
            ![writer[@"writes"] isEqual:@1] || ![writer[@"writeProof"] isEqual:expected]) {
            receipt[@"configurationError"] = @"Supply the matching successful fixture save receipt.";
            SGSaveFixtureReceipt();
            return;
        }
        if (writer[@"peerWriter"]) receipt[@"matchesPeerFixture"] = writer[@"peerWriter"];
        NSString *answer = config[@"answer"];
        if ([answer isEqual:@"allow"]) fixtureAnswer = SGClipboardConsentAllowed;
        else if ([answer isEqual:@"deny"]) fixtureAnswer = SGClipboardConsentDenied;
        else if ([answer isEqual:@"cancel"]) fixtureAnswer = SGClipboardConsentCancelled;
        else {
            receipt[@"configurationError"] = @"Supply an explicit fixture answer.";
            SGSaveFixtureReceipt();
            return;
        }
        nativeError = SGClipboardErrorsForRepresentationMethod(readMethod);
        if (!wantsLoader) {
            Class session = objc_lookUpClass("SGClipboardConsentSession");
            if (!session) {
                receipt[@"configurationError"] = @"Link SGClipboardConsentSession.m for readWithConsent.";
                SGSaveFixtureReceipt();
                return;
            }
            consent = [[session alloc] initWithPolicy:SGClipboardPolicyAskEveryTime];
        }
        fixtureChangeCount = b.changeCount;
        receipt[@"nativeErrorReady"] = @(nativeError != nil);
        receipt[@"presentations"] = @0;
        receipt[@"submissions"] = @0;
    }
    if (wantsLoader) {
        BOOL prepared = loaderPrepare(b);
        receipt[@"loaderReaderPrepared"] = @(prepared);
        if (!prepared) { SGSaveFixtureReceipt(); return; }
    } else {
        Method m = class_getInstanceMethod(object_getClass(b), @selector(URL));
        getURL = (void *)method_setImplementation(m, (IMP)traceURL);
    }
    if (readWithDataOwner)
        getItemWithDataOwner = (void *)method_setImplementation(readMethod, (IMP)traceLoadWithDataOwner);
    else
        getItem = (void *)method_setImplementation(readMethod, (IMP)traceLoad);
    id<BranchFixtureSDK> branchBoard =
        [(Class<BranchFixtureSDK>)NSClassFromString(@"BNCPasteboard") sharedInstance];
    [branchBoard setCheckOnInstall:YES];
    id<BranchFixtureSDK> installer = [[(id)NSClassFromString(@"BranchInstallRequest") alloc] initWithCallback:nil];
    reading = YES;
    @try {
        if (verifyingConsent && [config[@"directRead"] isEqual:@YES]) {
            NSURL *value = b.URL;
            receipt[@"returnedMarker"] = @([value.absoluteString isEqual:marker]);
            receipt[@"returnedNil"] = @(value == nil);
        } else if (wantsLoader) {
            SGObserveInstallResult(installer);
        } else {
            [installer makeRequest:[LocalTransport new] key:@"key_test_fixture" callback:nil];
        }
    } @finally {
        reading = NO;
    }
#endif
    SGSaveFixtureReceipt();
}
@end
int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(App.class));
    }
}
