#import "SGCapability.h"
#import "SGFunctionRange.h"
#import <objc/runtime.h>

typedef struct {
    SGFunctionRange setup;
    SGFunctionRange create;
    BOOL emptyChild;
} SGSystemCameraPickerConstruction;

extern const char SGPickerChildCompletionSignature[];
SGCapability SGSystemCameraPickerCancellationCapability(Class picker, Class navigation,
    Method (*lookup)(Class, SEL), BOOL *resultMatches, SGSystemCameraPickerConstruction *construction);
SGCapability SGSystemCameraPickerResultCapability(Class picker, Method (*lookup)(Class, SEL));
