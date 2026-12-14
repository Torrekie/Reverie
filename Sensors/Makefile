include $(THEOS)/makefiles/common.mk
LIBRARY_NAME = ReverieSensors
ReverieSensors_FILES = ../Tweak/SGModules.m ../Tweak/SGDevice.m ../Tweak/SGMotion.m ../Tweak/SGPressureDelivery.m ../Tweak/SGMotionAccess.m ../Tweak/SGAxisSample.m ../Tweak/SGFusionAccess.m ../Tweak/SGFusionSample.m ../Tweak/SGLegacyAcceleration.m ../Tweak/SGDerivedMotion.m ../Tweak/SGSensorHistory.m ../Tweak/SGLocation.m ../Tweak/SGMapLocation.m ../Tweak/SGRegionStore.m ../Tweak/SGLocationAccess.m ../Tweak/SGHeadingSample.m ../Tweak/SGCapture.m ../Tweak/SGCaptureFigTerminal.m ../Tweak/SGMetadataConnection.m ../Tweak/SGDocumentCamera.m ../Tweak/SGSystemCameraPicker.m ../Tweak/SGSystemCameraPickerResults.m ../Tweak/SGMovieCapture.m ../Tweak/SGPreviewCapture.m ../Tweak/SGPhotoAccess.m ../Tweak/SGPhotoExportConsumer.m ../Tweak/SGPhotoMatteAccess.m ../Tweak/SGDepthAccess.m ../Tweak/SGDepthConsumer.m ../Tweak/SGAR.m ../Tweak/SGARObserverContract.m ../Tweak/SGPhotoObjects.m ../Tweak/SGSynchronizedObjects.m ../Tweak/SGAudio.m ../Tweak/SGAudioQueue.m ../Tweak/SGAudioQueueTap.m ../Tweak/SGSilentAudioQueue.m ../Tweak/SGSilentAudioQueueTap.m ../Tweak/SGRecorder.m ../Tweak/SGEngine.m ../Tweak/SGReplayKit.m ../Tweak/SGScreenCaptureKit.m ../Tweak/SGURL.m ../Tweak/SGWebAppLink.m ../Tweak/SGWiFi.m ../Tweak/SGCellular.m ../Tweak/SGNetworkPath.m ../Tweak/SGNetworkDescription.m ../Tweak/SGResearch.m ../Tweak/SGPhotos.m ../Tweak/SGIdentity.m ../Tweak/SGVPN.m
ReverieSensors_FILES += ../Tweak/SGSpeechActivity.m ../Shared/SGDirectPressureSupport.m ../Shared/SGDeviceReadingSupport.m ../Shared/SGSensorHistorySupport.m ../Shared/SGPhoneMotionSupport.m ../Shared/SGNetworkReadingImage.m
ReverieSensors_FRAMEWORKS = Foundation UIKit CoreFoundation CoreMotion CoreLocation AVFoundation AudioToolbox CoreMedia CoreVideo CoreGraphics QuartzCore ImageIO SystemConfiguration
ReverieSensors_FILES += ../Shared/SGSystemCameraPickerSupport.m ../Shared/SGDocumentCameraSupport.m ../Shared/SGCaptureGraphSupport.m
ReverieSensors_FILES += ../Shared/SGARWorldTrackingSupport.m
ReverieSensors_FILES += ../Tweak/SGARSpriteTexture.m ../Tweak/SGARSpriteDraw.m
ReverieSensors_FILES += ../Tweak/SGFrameworkHooks.m
ReverieSensors_FILES += ../Tweak/SGSafariURLIdentity.m ../Tweak/SGStandaloneSafariIdentity.m ../Tweak/SGStoreOverlayIdentity.m
ReverieSensors_FILES += ../Tweak/SGAudioSample.m
ReverieSensors_FILES += ../Shared/SGLocationSampleSupport.m
ReverieSensors_FILES += ../Shared/SGAbsoluteAltitudeSupport.m
ReverieSensors_FILES += ../Tweak/SGAppList.m ../Tweak/SGAppListCollector.m ../Tweak/SGAppCaller.m ../Shared/SGAppListSupport.m
ReverieSensors_FILES += ../Shared/SGScreenCaptureSupport.m ../Shared/SGFunctionRange.m ../Shared/SGMethodArguments.m
ReverieSensors_CFLAGS = -fobjc-arc -DREVERIE_SENSOR_MODULE=1 -I../Shared -I../Tweak $(REVERIE_OBJC_CLASS_METADATA_FLAGS)
ReverieSensors_OBJ_FILES = $(abspath ../Linker/Substrate-$(if $(filter rootless,$(THEOS_PACKAGE_SCHEME)),rootless,rootful).tbd)
ReverieSensors_INSTALL_PATH = /Library/MobileSubstrate/DynamicLibraries
include $(THEOS_MAKE_PATH)/library.mk
