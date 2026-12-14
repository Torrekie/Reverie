#pragma once
#include <objc/objc.h>

#define SGScreenCaptureImage "/System/Library/Frameworks/ScreenCaptureKit.framework/ScreenCaptureKit"
#define SGScreenCaptureStartRequestName \
    "startCapture:withContentFilter:preservedFilter:transactionID:properties:extensionToken:completionHandler:"

typedef id (*SGScreenCaptureStreamConfigIMP)(id, SEL);

typedef struct {
    __unsafe_unretained Class configuration;
    __unsafe_unretained Class stream;
    __unsafe_unretained Class clip;
    __unsafe_unretained Class startProxy;
    IMP submitStart;
    BOOL configurationMicrophone;
    BOOL streamOutput;
    BOOL streamInit;
    BOOL streamUpdate;
    BOOL fileOutputs;
    BOOL updateOnlyCompletes;
    SGScreenCaptureStreamConfigIMP streamConfiguration;
} SGScreenCaptureSupport;

// Reads declared methods and their mapped image. Never sends messages to the framework classes.
__attribute__((visibility("hidden")))
void SGReadScreenCaptureSupport(SGScreenCaptureSupport *support);
