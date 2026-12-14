#import <Foundation/Foundation.h>
#import <objc/runtime.h>

// Inspects method metadata and image identity without constructing location samples.
FOUNDATION_EXPORT BOOL SGLocationSampleImageMatches(const char *path);
FOUNDATION_EXPORT BOOL SGLocationUpdateFactoryMatches(Class location, Method (*lookup)(Class, SEL));
FOUNDATION_EXPORT Method SGLocationInspectVisitInitializer(Class visit, Method (*lookup)(Class, SEL), const void **image);
FOUNDATION_EXPORT Method SGLocationInspectFloorInitializer(Class floor, Method (*lookup)(Class, SEL));
