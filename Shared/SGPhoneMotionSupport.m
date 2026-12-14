#import "SGPhoneMotionSupport.h"
#import <objc/runtime.h>

BOOL SGPhoneMotionLifecycleMatches(Class manager, SGPhoneMotionKind kind, SGPhoneMotionMethodMatches matches) {
    static const char *const start[] = {SG_PHONE_MOTION_START_NAMES};
    static const char *const handler[] = {SG_PHONE_MOTION_HANDLER_NAMES};
    static const char *const stop[] = {SG_PHONE_MOTION_STOP_NAMES};
    static const char *const data[] = {SG_PHONE_MOTION_DATA_NAMES};
    static const char *const available[] = {SG_PHONE_MOTION_AVAILABLE_NAMES};
    static const char *const active[] = {SG_PHONE_MOTION_ACTIVE_NAMES};
    static const char *const interval[] = {SG_PHONE_MOTION_SET_INTERVAL_NAMES};
    const char *handlerArguments[] = {@encode(id), "@?"};
    const char *intervalArguments[] = {@encode(NSTimeInterval)};
    return matches(manager, sel_registerName(start[kind]), @encode(void), 0, NULL) &&
        matches(manager, sel_registerName(handler[kind]), @encode(void), 2, handlerArguments) &&
        matches(manager, sel_registerName(stop[kind]), @encode(void), 0, NULL) &&
        matches(manager, sel_registerName(data[kind]), @encode(id), 0, NULL) &&
        matches(manager, sel_registerName(available[kind]), @encode(BOOL), 0, NULL) &&
        matches(manager, sel_registerName(active[kind]), @encode(BOOL), 0, NULL) &&
        matches(manager, sel_registerName(interval[kind]), @encode(void), 1, intervalArguments);
}
