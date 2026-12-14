#import "SGCapability.h"
#import <objc/runtime.h>

// The caller makes AVFoundation available before checking its method metadata.
FOUNDATION_EXPORT SGCapability SGCaptureGraphCapability(Method (*lookup)(Class, SEL), NSString **blockedEntry);
