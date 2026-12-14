include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = ReveriePreferences
ReveriePreferences_FILES = SGPreferences.m SGReadingPresentation.m SGCapabilities.m SGLocationCapability.m SGCameraCapability.m SGMicrophoneCapability.m SGFitnessCapability.m SGNetworkCapability.m ../Shared/SGConfiguration.m
ReveriePreferences_FILES += ../Shared/SGClipboardCapability.m
ReveriePreferences_FILES += ../Shared/SGDirectPressureSupport.m ../Shared/SGDeviceReadingSupport.m ../Shared/SGSensorHistorySupport.m ../Shared/SGPhoneMotionSupport.m ../Shared/SGNetworkReadingImage.m
ReveriePreferences_FILES += ../Shared/SGArtwork.m ../Shared/Artwork/SGArtworkDrawing.c
ReveriePreferences_FILES += ../Shared/Artwork/SGModuleIcons.c ../Shared/Artwork/SGModuleDeviceGlyphs.c ../Shared/Artwork/SGModuleServiceGlyphs.c
ReveriePreferences_FILES += ../Shared/SGDreamSceneView.m ../Shared/Artwork/SGDreamScene.c ../Shared/Artwork/SGSceneWater.c ../Shared/Artwork/SGSceneAnimal.c ../Shared/Artwork/SGSceneLake.c
ReveriePreferences_FILES += ../Shared/Artwork/SGByteCurrent.c
ifeq ($(REVERIE_LEGACY_ARM64E),1)
# Clang 10 parses the SDK's fixed-underlying-type enums in Objective-C mode.
# Theos's .c rule does not inherit the legacy Objective-C runtime flag.
$(foreach source,$(filter ../Shared/Artwork/%.c,$(ReveriePreferences_FILES)),\
    $(eval $(source)_CFLAGS += -x objective-c $(filter -fobjc-runtime=%,$(ADDITIONAL_OBJCFLAGS))))
endif
ReveriePreferences_CFLAGS = -fobjc-arc $(REVERIE_CLIPBOARD_BUILD_FLAG) $(REVERIE_OBJC_CLASS_METADATA_FLAGS)
ReveriePreferences_FILES += ../Shared/SGSystemCameraPickerSupport.m ../Shared/SGDocumentCameraSupport.m ../Shared/SGCaptureGraphSupport.m ../Shared/SGFunctionRange.m ../Shared/SGMethodArguments.m
ReveriePreferences_FILES += ../Shared/SGARWorldTrackingSupport.m
ReveriePreferences_FILES += ../Shared/SGLocationSampleSupport.m
ReveriePreferences_FILES += ../Shared/SGAbsoluteAltitudeSupport.m
ReveriePreferences_FILES += ../Shared/SGAppListSupport.m
ReveriePreferences_FILES += ../Shared/SGScreenCaptureSupport.m
ReveriePreferences_FRAMEWORKS = Foundation UIKit CoreGraphics QuartzCore
ReveriePreferences_PRIVATE_FRAMEWORKS = Preferences
ReveriePreferences_EXTRA_FRAMEWORKS = Cephei
ReveriePreferences_INSTALL_PATH = /Library/PreferenceBundles
ReveriePreferences_LDFLAGS = -Wl,-install_name,$(THEOS_PACKAGE_INSTALL_PREFIX)$(ReveriePreferences_INSTALL_PATH)/ReveriePreferences.bundle/ReveriePreferences

REVERIE_ALT_LIST_DIRECTORY := $(strip $(REVERIE_ALT_LIST_PATH))
ifneq ($(REVERIE_ALT_LIST_DIRECTORY),)
ifeq ($(filter /%,$(REVERIE_ALT_LIST_DIRECTORY)),)
REVERIE_ALT_LIST_DIRECTORY := $(THEOS_PROJECT_DIR)/$(REVERIE_ALT_LIST_DIRECTORY)
endif
REVERIE_ALT_LIST_DIRECTORY := $(abspath $(REVERIE_ALT_LIST_DIRECTORY))
REVERIE_ALT_LIST_BINARY := $(REVERIE_ALT_LIST_DIRECTORY)/AltList.framework/AltList
REVERIE_ALT_LIST_LINK_INPUT := $(firstword $(wildcard $(REVERIE_ALT_LIST_BINARY).tbd $(REVERIE_ALT_LIST_BINARY)))
ifeq ($(REVERIE_ALT_LIST_LINK_INPUT),)
$(error REVERIE_ALT_LIST_PATH must point to a directory containing AltList.framework with AltList.tbd or AltList. Checked $(REVERIE_ALT_LIST_DIRECTORY))
endif
# Link the selected file directly so Theos cannot resolve a different AltList.
ReveriePreferences_OBJ_FILES += $(REVERIE_ALT_LIST_LINK_INPUT)
ReveriePreferences_CFLAGS += -F$(REVERIE_ALT_LIST_DIRECTORY)
else
ReveriePreferences_EXTRA_FRAMEWORKS += AltList
endif

include $(THEOS_MAKE_PATH)/bundle.mk
