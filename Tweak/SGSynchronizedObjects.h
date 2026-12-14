#import <AVFoundation/AVCaptureDataOutputSynchronizer.h>

NS_ASSUME_NONNULL_BEGIN

// Native collection filtering reuses existing data objects and only needs the collection factory.
FOUNDATION_EXPORT BOOL SGPrepareSynchronizedCollection(NSString * _Nullable * _Nullable failure);
FOUNDATION_EXPORT BOOL SGPrepareSynchronizedObjects(NSString * _Nullable * _Nullable failure);

typedef NSArray * _Nonnull (*SGSynchronizerConnectionsGetter)(id _Nonnull, SEL _Nonnull);
// Provider methods access only associated state in the virtual subclass.
// Restoration also needs the session's own connection list, distinct from each output's list.
FOUNDATION_EXPORT BOOL SGPrepareInputlessSynchronizer(Class methodsProvider,
    SGSynchronizerConnectionsGetter _Nullable * _Nonnull sessionConnections, NSString * _Nullable * _Nullable failure);
FOUNDATION_EXPORT AVCaptureDataOutputSynchronizer * _Nullable SGCreateInputlessSynchronizer(AVCaptureDataOutputSynchronizer *receiver);

// Only pass a newly generated buffer: the inspected initializer removes three
// synchronization attachments. It keeps the buffer alive until the data dies.
FOUNDATION_EXPORT AVCaptureSynchronizedSampleBufferData * _Nullable SGCreateSynchronizedSample(CMSampleBufferRef sample);
FOUNDATION_EXPORT AVCaptureSynchronizedMetadataObjectData * _Nullable SGCreateSynchronizedMetadata(CMTime timestamp);
FOUNDATION_EXPORT BOOL SGPrepareDroppedCalibration(void);
FOUNDATION_EXPORT AVCaptureSynchronizedData * _Nullable SGCreateDroppedCalibration(CMTime timestamp);

// The paired arrays contain only data selected by the caller for delivery.
// Output identity is retained; missing outputs stay absent from the collection.
// The inspected backing supports at most four entries.
FOUNDATION_EXPORT AVCaptureSynchronizedDataCollection * _Nullable SGCreateSynchronizedCollection(
    NSArray<AVCaptureOutput *> *possibleOutputs, NSArray<AVCaptureOutput *> *outputs,
    NSArray<AVCaptureSynchronizedData *> *data);

NS_ASSUME_NONNULL_END
