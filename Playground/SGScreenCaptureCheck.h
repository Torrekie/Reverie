#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSUInteger, SGScreenCaptureCheckOutput) {
    SGScreenCaptureCheckSamples,
    SGScreenCaptureCheckRecording,
    SGScreenCaptureCheckClip,
};

@interface SGScreenCaptureCheck : NSObject
// Tests for the runtime API. The system picker decides whether capture is allowed.
+ (BOOL)isAvailable;
+ (BOOL)isAvailableForOutput:(SGScreenCaptureCheckOutput)output;
+ (void)discardInterruptedMovie;
@property (nonatomic) SGScreenCaptureCheckOutput output;
@property (nonatomic, readonly, getter=isPicking) BOOL picking;
@property (nonatomic, copy, nullable) void (^started)(BOOL microphoneSelected);
// The sample is borrowed for this callback only.
@property (nonatomic, copy, nullable) void (^sample)(CMSampleBufferRef sample, NSInteger type);
// Called off the main queue with a finalized, private movie. The check deletes it before reporting completion.
@property (nonatomic, copy, nullable) NSDictionary<NSString *, NSString *> *(^inspectMovie)(NSURL *movie);
@property (nonatomic, copy, readonly, nullable) NSDictionary<NSString *, NSString *> *movieReadings;
@property (nonatomic, copy, nullable) void (^finished)(NSError * _Nullable error, BOOL cancelled);
// Start, stop and all callbacks run on the main queue.
- (void)start;
- (void)stop;
@end

NS_ASSUME_NONNULL_END
