#import <Foundation/Foundation.h>

// Preference order for features with several independent reading paths.
typedef NS_ENUM(NSUInteger, SGCapability) {
    SGCapabilityAbsent,
    SGCapabilityIncompatible,
    SGCapabilityUnconfirmed,
    SGCapabilityPresent,
};
