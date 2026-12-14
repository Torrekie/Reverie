// Compare the actual Core Motion measurements with the product's readers.
// The guest starts no sensor and makes no changes to method dispatch.
#import <UIKit/UIKit.h>
#define REVERIE_SENSOR_MODULE 1
#import "../../../Tweak/SGMotion.m"

#define L(key) NSLocalizedString((key), nil)

static SGMode checkMode;
static NSDictionary *altimeterRule(NSString *module) {
    return @{@"pressure": @97.25, @"temperature": @18.5};
}
static SGMode modeForRule(NSDictionary *rule) { return checkMode; }

typedef NSMeasurement *(*MeasurementReader)(id, SEL);
static MeasurementReader pressure, temperature;
static id (*backingValue)(id, SEL, NSString *);
static BOOL recordMethod(Class cls, SEL selector, IMP replacement, IMP *previous) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NO;
    *previous = method_getImplementation(method);
    if (selector == sel_registerName("pressure")) pressure = (MeasurementReader)replacement;
    if (selector == sel_registerName("temperature")) temperature = (MeasurementReader)replacement;
    if (selector == @selector(valueForKey:)) backingValue = (void *)replacement;
    return YES;
}

SGHostInterface SGHost = {.rule = altimeterRule, .modeForRule = modeForRule, .instanceHook = recordMethod};

static NSString *unavailable(void) {
    Class cls = NSClassFromString(@"CMAmbientPressureData");
    if (!cls) return L(@"The system has no ambient pressure sample class.");
    NSMutableArray *details = [NSMutableArray arrayWithObjects:L(@"The measurement readers could not be verified."),
        @(class_getImageName(cls) ?: class_getName(cls)), NSStringFromClass(class_getSuperclass(cls)), nil];
    for (NSString *name in @[@"initWithPressure:andTimestamp:", @"ambientPressure", @"timestamp", @"copyWithZone:",
                             @"description", @"encodeWithCoder:", @"pressure", @"temperature"]) {
        Method method = class_getInstanceMethod(cls, NSSelectorFromString(name));
        if (!method) {
            [details addObject:[NSString stringWithFormat:@"%@  %@", name, L(@"Missing")]];
            continue;
        }
        objc_property_t property = class_getProperty(cls, name.UTF8String);
        [details addObject:[NSString stringWithFormat:@"%@  %s  %@%@", name, method_getTypeEncoding(method),
            SGMotionCoreMotionMethodImage(cls, method_getImplementation(method)) ? @"CoreMotion" : L(@"Unknown source"),
            property ? [NSString stringWithFormat:@"\n%s", property_getAttributes(property)] : @""]];
    }
    return [details componentsJoinedByString:@"\n\n"];
}

static BOOL matches(NSMeasurement *value, NSUnit *unit, double expected) {
    return [value isKindOfClass:NSMeasurement.class] && [value.unit isEqual:unit] && value.doubleValue == expected;
}

static BOOL pairMatches(NSMeasurement *air, NSMeasurement *heat) {
    if (checkMode == SGModeUnavailable) return !air && !heat;
    return matches(air, NSUnitPressure.kilopascals, checkMode == SGModeSpoof ? 97.25 : 101.5) &&
           matches(heat, NSUnitTemperature.celsius, checkMode == SGModeSpoof ? 18.5 : 22.25);
}

static NSString *readings(void) {
    SGDirectPressureSample resolved;
    if (!SGResolveDirectPressureSample(&resolved)) return unavailable();
    SGMotionPreparePressureSamples(resolved);
    if (!SGMotionPressureReadsReady || !pressure || !temperature) return unavailable();

    id sample = SGMotionCreatePressureSample(@{@"pressure": @101.5, @"temperature": @22.25}, 35);
    if (object_getClass(sample) != resolved.sampleClass) return L(@"Could not create the system sample.");
    SEL p = sel_registerName("pressure"), t = sel_registerName("temperature");
    MeasurementReader nativeP = (MeasurementReader)class_getMethodImplementation(resolved.sampleClass, p);
    MeasurementReader nativeT = (MeasurementReader)class_getMethodImplementation(resolved.sampleClass, t);
    NSUnitPressure *kPa = NSUnitPressure.kilopascals;
    NSUnitTemperature *celsius = NSUnitTemperature.celsius;
    if (!matches(nativeP(sample, p), kPa, 101.5) || !matches(nativeT(sample, t), celsius, 22.25))
        return [NSString stringWithFormat:@"%@\n\n%@\n%@", L(@"Unexpected native readings or units."),
                nativeP(sample, p), nativeT(sample, t)];

    SGMotionMarkPressureDelivery(sample);
    id copy = SGMotionPressureCopy(sample, @selector(copyWithZone:), NULL);
    if (object_getClass(copy) != resolved.sampleClass) return L(@"Could not copy the system sample.");

    BOOL keys = backingValue && [resolved.sampleClass accessInstanceVariablesDirectly] &&
        SGMotionPressureHasStorage(resolved.sampleClass, p, "_pressure") &&
        SGMotionPressureHasStorage(resolved.sampleClass, t, "_temperature");
    NSMutableArray *lines = [NSMutableArray arrayWithObjects:L(@"Known sample only. No sensor is running."),
        L(@"Native readings   101.5 kPa   22.25 °C"),
        copy == sample ? L(@"Copy returned the same object.") : L(@"Independent copy"), nil];
    const SGMode modes[] = {SGModeNative, SGModeSpoof, SGModeUnavailable, SGModeNative};
    NSArray *labels = @[L(@"Original"), L(@"Fixed"), L(@"Unavailable"), L(@"Restored")];
    for (NSUInteger i = 0; i < labels.count; i++) {
        checkMode = modes[i];
        BOOL ok = YES, storage = YES;
        for (id object in @[sample, copy]) {
            ok &= pairMatches(pressure(object, p), temperature(object, t));
            if (keys) storage &= pairMatches(backingValue(object, @selector(valueForKey:), @"_pressure"),
                                              backingValue(object, @selector(valueForKey:), @"_temperature"));
        }
        [lines addObject:[NSString stringWithFormat:@"%@   %@   KVC   %@\n%@   %@", labels[i], ok ? L(@"Match") : L(@"Mismatch"),
            keys ? (storage ? L(@"Match") : L(@"Mismatch")) : L(@"Not checked"),
            pressure(sample, p) ?: @"—", temperature(sample, t) ?: @"—"]];
        if (!ok) [lines addObject:[NSString stringWithFormat:@"%@   %@   %@", L(@"Copy"),
            pressure(copy, p) ?: @"—", temperature(copy, t) ?: @"—"]];
    }
    return [lines componentsJoinedByString:@"\n\n"];
}

@interface PressureApp : UIResponder <UIApplicationDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation PressureApp
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIViewController *page = [UIViewController new];
    page.title = L(@"Pressure and temperature");
    UITextView *text = [UITextView new];
    text.editable = NO;
    text.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    text.adjustsFontForContentSizeCategory = YES;
    text.textContainerInset = UIEdgeInsetsMake(20, 16, 20, 16);
    text.text = readings();
    page.view = text;
    self.window.rootViewController = [[UINavigationController alloc] initWithRootViewController:page];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(PressureApp.class)); }
}
