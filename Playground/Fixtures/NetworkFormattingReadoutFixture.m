#import <UIKit/UIKit.h>
#import <Network/Network.h>
#import <dlfcn.h>
#import <execinfo.h>
#import <mach-o/dyld.h>
#import <objc/runtime.h>
#include <stdarg.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static const char *ImageName(const char *path) {
    const char *slash = strrchr(path, '/');
    return slash ? slash + 1 : path;
}

@interface FormattingProbe : NSObject
@property(nonatomic) NSUInteger calls;
@property(nonatomic, copy) NSArray<NSString *> *frames;
@property(nonatomic, copy) NSString *text;
@end
@implementation FormattingProbe
- (NSString *)description {
    self.calls++;
    void *frames[16];
    int count = backtrace(frames, 16);
    NSMutableArray *images = [NSMutableArray arrayWithCapacity:count];
    for (int i = 0; i < count; i++) {
        void *address = frames[i];
#if __has_feature(ptrauth_calls)
        address = ptrauth_strip(address, ptrauth_key_return_address);
#endif
        Dl_info image = {0};
        [images addObject:dladdr(address, &image) && image.dli_fname ? @(ImageName(image.dli_fname)) : @"?"];
    }
    self.frames = images;
    return self.text ?: @"probe";
}
@end

static NSString *FormatWithLocale(NSLocale *locale, NSString *format, ...) NS_FORMAT_FUNCTION(2,3);
static NSString *FormatWithLocale(NSLocale *locale, NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *text = [[NSString alloc] initWithFormat:format locale:locale arguments:args];
    va_end(args);
    return text;
}

static NSDictionary *FormatReadings(NSString *text, NSString *prefix, FormattingProbe *probe) {
    return @{@"interfaceMarker": @([text containsString:@", interface: "] || [text containsString:@", fallback: "]),
             @"formatIntact": @([text hasPrefix:prefix] && [text hasSuffix:@"]|7|probe|tail"]),
             @"probeCalls": @(probe.calls), @"probeFrames": probe.frames ?: @[]};
}

static NSDictionary *ReadFormat(nw_path_t path, NSLocale *locale) {
    FormattingProbe *probe = [FormattingProbe new];
    NSString *text = FormatWithLocale(locale, @"head[%@]|%d|%@|tail", path, 7, probe);
    return FormatReadings(text, @"head[", probe);
}

typedef NSAttributedString *(*AttributedFormatter)(id __attribute__((ns_consumed)), SEL,
    NSAttributedString *, NSUInteger, id, va_list) __attribute__((ns_returns_retained));

static NSAttributedString *FormatAttributed(AttributedFormatter initializer, SEL selector,
    NSString *format, ...) NS_FORMAT_FUNCTION(3,4);
static NSAttributedString *FormatAttributed(AttributedFormatter initializer, SEL selector,
    NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSAttributedString *attributed = [[NSAttributedString alloc] initWithString:format];
    NSAttributedString *result = initializer([NSAttributedString alloc], selector, attributed, 0, nil, arguments);
    va_end(arguments);
    return result;
}

static NSDictionary *ReadAttributedFormat(nw_path_t path) {
    SEL selector = sel_registerName("_initWithFormat:options:locale:arguments:");
    Method method = class_getInstanceMethod(object_getClass([NSAttributedString alloc]), selector);
    if (!method || strcmp(method_getTypeEncoding(method), "@48@0:8@16Q24@32*40")) return @{@"available": @NO};
    AttributedFormatter initializer = (AttributedFormatter)method_getImplementation(method);
    const void *address = (const void *)initializer;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    if (!dladdr(address, &image) || !image.dli_fname ||
        strcmp(image.dli_fname, "/System/Library/Frameworks/Foundation.framework/Foundation")) return @{@"available": @NO};

    FormattingProbe *probe = [FormattingProbe new];
    NSAttributedString *result = FormatAttributed(initializer, selector, @"head[%@]|%d|%@|tail", path, 7, probe);
    NSMutableDictionary *readings = [FormatReadings(result.string, @"head[", probe) mutableCopy];
    readings[@"available"] = @YES;
    return readings;
}

static NSDictionary *ReadLocalizedString(nw_path_t path) {
    FormattingProbe *probe = [FormattingProbe new];
    NSString *text = [NSString localizedStringWithFormat:@"head[%@]|%d|%@|tail", path, 7, probe];
    return FormatReadings(text, @"head[", probe);
}

static NSDictionary *ReadImmutableAppend(nw_path_t path) {
    FormattingProbe *probe = [FormattingProbe new];
    NSString *text = [@"before/" stringByAppendingFormat:@"head[%@]|%d|%@|tail", path, 7, probe];
    return FormatReadings(text, @"before/head[", probe);
}

static NSDictionary *ReadMutableAppend(nw_path_t path) {
    FormattingProbe *probe = [FormattingProbe new];
    NSMutableString *text = [NSMutableString stringWithString:@"before/"];
    [text appendFormat:@"head[%@]|%d|%@|tail", path, 7, probe];
    return FormatReadings(text, @"before/head[", probe);
}

static NSDictionary *ReadArrayDescription(nw_path_t path) {
    FormattingProbe *first = [FormattingProbe new], *last = [FormattingProbe new];
    first.text = @"probe-first";
    last.text = @"probe-last";
    NSString *text = [@[first, path, last] descriptionWithLocale:nil indent:0];
    NSRange start = [text rangeOfString:first.text], end = [text rangeOfString:last.text];
    return @{@"interfaceMarker": @([text containsString:@", interface: "] || [text containsString:@", fallback: "]),
             @"formatIntact": @(start.location != NSNotFound && end.location != NSNotFound && NSMaxRange(start) <= end.location),
             @"firstProbeCalls": @(first.calls), @"lastProbeCalls": @(last.calls),
             @"firstProbeFrames": first.frames ?: @[], @"lastProbeFrames": last.frames ?: @[]};
}

static NSDictionary *ProductStatus(void) {
    NSMutableArray *loaded = [NSMutableArray array];
    NSDictionary *status = nil;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *path = _dyld_get_image_name(i);
        if (!path) continue;
        const char *name = ImageName(path);
        BOOL core = !strcmp(name, "Reverie.dylib");
        if (!core && strcmp(name, "ReverieSensors.dylib")) continue;
        [loaded addObject:@(name)];
        if (!core) continue;
        void *handle = dlopen(path, RTLD_LAZY | RTLD_NOLOAD | RTLD_LOCAL | RTLD_FIRST);
        if (!handle) continue;
        void *symbol = dlsym(handle, "SGCopyStatus");
        const void *address = symbol;
#if __has_feature(ptrauth_calls)
        address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
        Dl_info owner = {0};
        if (address && dladdr(address, &owner) && owner.dli_fname && !strcmp(owner.dli_fname, path))
            status = CFBridgingRelease(((CFDictionaryRef (*)(void))symbol)());
        dlclose(handle);
    }
    NSString *entry = @"_CFStringCreateWithFormatAndArgumentsAux2";
    BOOL auxiliary = NO, appendAuxiliary = NO;
    for (NSDictionary *hook in status[@"hooks"]) {
        if (![hook[@"library"][@"image"] isEqual:@"CoreFoundation"]) continue;
        if ([hook[@"entry"] isEqual:entry]) auxiliary = YES;
        if ([hook[@"entry"] isEqual:@"_CFStringAppendFormatAndArgumentsAux2"]) appendAuxiliary = YES;
    }
    return @{@"productImages": loaded, @"statusAvailable": @(status != nil), @"auxiliaryHook": @(auxiliary),
             @"appendAuxiliaryHook": @(appendAuxiliary),
             @"networkPathMode": status[@"effectiveModes"][@"networkPath"] ?: (loaded.count ? @"unknown" : @"uninjected")};
}

@interface NetworkFormattingApp : UIResponder <UIApplicationDelegate>
@property(nonatomic, strong) UIWindow *window;
@property(nonatomic, strong) nw_path_monitor_t monitor;
@property(nonatomic, strong) nw_path_t savedPath;
@property(nonatomic, strong) NSDate *savedAt;
@property(nonatomic, strong) UIButton *button;
@property(nonatomic, strong) UILabel *label;
@property(nonatomic) NSUInteger sequence;
@end
@implementation NetworkFormattingApp
- (void)readSaved {
    nw_path_t path = self.savedPath;
    if (!path) return;
    NSDictionary *result = @{@"sequence": @(++_sequence), @"pid": @(NSProcessInfo.processInfo.processIdentifier),
        @"savedAt": self.savedAt, @"status": @(nw_path_get_status(path)), @"product": ProductStatus(),
        @"defaultFormat": ReadFormat(path, nil), @"localizedFormat": ReadFormat(path, [NSLocale localeWithLocaleIdentifier:@"en_US"]),
        @"localizedString": ReadLocalizedString(path), @"immutableAppend": ReadImmutableAppend(path),
        @"mutableAppend": ReadMutableAppend(path), @"arrayDescription": ReadArrayDescription(path),
        @"attributedFormat": ReadAttributedFormat(path)};
    NSURL *documents = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    BOOL saved = [result writeToURL:[documents URLByAppendingPathComponent:@"network-format.plist"] atomically:YES];
    self.label.text = saved ? [NSString stringWithFormat:@"已读取保存的路径（%lu）", (unsigned long)_sequence] : @"结果写入失败";
}
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIViewController *controller = [UIViewController new];
    controller.view.backgroundColor = UIColor.whiteColor;
    self.label = [UILabel new];
    self.label.text = @"等待首条已连接路径";
    self.label.textAlignment = NSTextAlignmentCenter;
    self.label.textColor = UIColor.blackColor;
    self.button = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.button setTitle:@"Read saved" forState:UIControlStateNormal];
    self.button.enabled = NO;
    [self.button addTarget:self action:@selector(readSaved) forControlEvents:UIControlEventTouchUpInside];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[self.label, self.button]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 16;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [controller.view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[[stack.centerXAnchor constraintEqualToAnchor:controller.view.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:controller.view.centerYAnchor]]];
    self.window.rootViewController = controller;
    [self.window makeKeyAndVisible];
    self.monitor = nw_path_monitor_create();
    nw_path_monitor_set_queue(self.monitor, dispatch_get_main_queue());
    __weak NetworkFormattingApp *weakSelf = self;
    nw_path_monitor_set_update_handler(self.monitor, ^(nw_path_t path) {
        NetworkFormattingApp *app = weakSelf;
        if (!app || app.savedPath || nw_path_get_status(path) != nw_path_status_satisfied) return;
        app.savedPath = path;
        app.savedAt = [NSDate date];
        nw_path_monitor_cancel(app.monitor);
        app.label.text = @"已保存首条已连接路径";
        app.button.enabled = YES;
    });
    nw_path_monitor_start(self.monitor);
    return YES;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(NetworkFormattingApp.class)); }
}
