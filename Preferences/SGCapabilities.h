#import "../Shared/SGCapability.h"
#import "../Shared/SGSensorHistorySupport.h"

typedef struct {
    SGCapability relativeAltitude;
    SGCapability pressure;
    SGCapability temperature;
    SGCapability absoluteAltitude;
} SGAltitudeCapabilities;

typedef struct {
    SGCapability coordinates;
    SGCapability altitude;
    SGCapability accuracy;
    SGCapability heading;
} SGLocationCapabilities;

typedef struct {
    SGCapability systemPicker;
    SGCapability documentScanner;
    BOOL documentScannerUsesDefaultFactory;
} SGCameraInterfaceCapabilities;

SGCapability SGResearchCapability(void);
NSDictionary<NSString *, NSNumber *> *SGReadDeviceCapabilities(void);
SGAltitudeCapabilities SGReadAltitudeCapabilities(void);
SGRecorderHistoryCapabilities SGReadRecorderHistoryCapabilities(void);
SGLocationCapabilities SGReadLocationCapabilities(void);
SGCapability SGReadMotionCapability(void);
SGCapability SGReadCameraCapability(void);
SGCapability SGReadCaptureGraphCapability(void);
SGCapability SGReadARWorldTrackingCapability(void);
SGCameraInterfaceCapabilities SGReadCameraInterfaceCapabilities(void);
SGCapability SGReadMicrophoneCapability(void);
SGCapability SGReadLimitedPhotosCapability(void);
SGCapability SGReadStoreRecommendationCapability(void);

typedef struct {
    SGCapability configuration;
    SGCapability output;
    SGCapability updates;
    BOOL activeFileOutputs;
} SGScreenCaptureMicrophoneCapabilities;

SGScreenCaptureMicrophoneCapabilities SGReadScreenCaptureMicrophoneCapabilities(void);
