THEOS ?= $(HOME)/theos
TARGET ?= iphone:clang:latest
ARCHS ?= arm64
TARGET_OS_DEPLOYMENT_VERSION ?= 12.0
TARGET_OS_DEPLOYMENT_VERSION_arm64e ?= 14.0
PACKAGE_FORMAT ?= ipa
PACKAGE_VERSION ?= $(shell sed -n 's/^Version: //p' ../control)
REVERIE_BRANCH_VERSION ?= 1.45.0
REVERIE_BRANCH_VARIANT ?= standard
ifeq ($(REVERIE_BRANCH_VARIANT),noidfa)
_REVERIE_BRANCH_ASSET = Branch_noidfa.zip
_REVERIE_BRANCH_SUFFIX = -noidfa
else
_REVERIE_BRANCH_ASSET = Branch.zip
endif
_REVERIE_BRANCH_ZIP = $(CURDIR)/.theos/Branch-$(REVERIE_BRANCH_VERSION)$(_REVERIE_BRANCH_SUFFIX).zip
ifneq ($(filter package-with-branch,$(MAKECMDGOALS)),)
REVERIE_BRANCH_ARCHIVE ?= $(_REVERIE_BRANCH_ZIP)
endif
ifneq ($(strip $(REVERIE_BRANCH_ARCHIVE)),)
ifeq ($(filter 1.45.0/standard 1.45.0/noidfa 1.40.2/standard,$(REVERIE_BRANCH_VERSION)/$(REVERIE_BRANCH_VARIANT)),)
$(error Unsupported Branch SDK: $(REVERIE_BRANCH_VERSION) $(REVERIE_BRANCH_VARIANT))
endif
# Keep each SDK checker alongside the ordinary IPA even with a custom version.
override PACKAGE_VERSION := $(PACKAGE_VERSION)+branch$(REVERIE_BRANCH_VERSION)$(_REVERIE_BRANCH_SUFFIX)
endif
FINALPACKAGE = 1
include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = ReverieCheck
ReverieCheck_FILES = main.m SGCheckController.m SGDashboardController.m SGDashboardGraphic.m SGPrivacyCheckController.m SGClipboardCheckController.m SGProbe.m SGScreenCaptureCheck.m
ReverieCheck_FILES += ../Shared/SGClipboardCapability.m
ReverieCheck_FILES += ../Shared/SGClipboardMach.m ../Tweak/SGClipboardPromptClient.m
# The app checks runtime facts and the question connection; it does not contain the presenter.
../Shared/SGClipboardCapability.m_CFLAGS += -DSG_CLIPBOARD_PRESENTER=1
ReverieCheck_FILES += ../Shared/SGArtwork.m ../Shared/Artwork/SGArtworkDrawing.c
ReverieCheck_FILES += ../Shared/SGDreamSceneView.m ../Shared/Artwork/SGDreamScene.c ../Shared/Artwork/SGSceneWater.c ../Shared/Artwork/SGSceneAnimal.c ../Shared/Artwork/SGSceneLake.c
ReverieCheck_FILES += ../Shared/Artwork/SGByteCurrent.c
ifeq ($(REVERIE_LEGACY_ARM64E),1)
# Clang 10 parses the SDK's fixed-underlying-type enums in Objective-C mode.
$(foreach source,$(filter ../Shared/Artwork/%.c,$(ReverieCheck_FILES)),$(eval $(source)_CFLAGS += -x objective-c))
# The SDK's NSAssert uses a filename macro that Clang 10 lacks.
SGDashboardGraphic.m_CFLAGS += -D__FILE_NAME__=__FILE__
endif
ReverieCheck_FRAMEWORKS = UIKit Foundation CoreGraphics QuartzCore CoreMotion CoreLocation AVFoundation AudioToolbox CoreBluetooth SystemConfiguration Network GameController WebKit
ReverieCheck_WEAK_FRAMEWORKS = CoreNFC ARKit HomeKit HealthKit MapKit
ReverieCheck_CFLAGS = -fobjc-arc -Wno-unguarded-availability-new
ReverieCheck_CFLAGS += -I../Shared -I../Tweak \
    -DSGClipboardPromptConnection=SGCheckClipboardPromptConnection \
    -DSGAskClipboardPresenter=SGCheckAppAskClipboardPresenter \
    -DSGCheckClipboardPresenter=SGCheckAppCheckClipboardPresenter
ReverieCheck_RESOURCE_DIRS = Resources
_REVERIE_CHECK_BUNDLE_IDENTIFIER ?= dev.torrekie.reverie.check
_REVERIE_CHECK_RESOURCE_BUILD_DIR = $(THEOS_OBJ_DIR)/ios-$(_THEOS_TARGET_OS_DEPLOYMENT_VERSION)-$(_REVERIE_CHECK_BUNDLE_IDENTIFIER)
_REVERIE_CHECK_LAUNCH_BUILD_DIR = $(THEOS_OBJ_DIR)/ios-$(_THEOS_TARGET_OS_DEPLOYMENT_VERSION)
main.m_CFLAGS += -I"$(_THEOS_LOCAL_DATA_DIR)"
ReverieCheck_RESOURCE_FILES = $(_REVERIE_CHECK_RESOURCE_BUILD_DIR)/Info.plist $(_REVERIE_CHECK_LAUNCH_BUILD_DIR)/LaunchScreen.storyboardc
ReverieCheck_CODESIGN_FLAGS = -S$(_REVERIE_CHECK_RESOURCE_BUILD_DIR)/Check.entitlements -I$(_REVERIE_CHECK_BUNDLE_IDENTIFIER)
IBTOOL ?= xcrun --sdk iphoneos ibtool
IBTOOL_SDK ?= $(ISYSROOT)

include $(THEOS_MAKE_PATH)/application.mk

# For offline builds REVERIE_BRANCH_ARCHIVE can name the selected official zip.
.PHONY: package-with-branch
package-with-branch: package
ifneq ($(strip $(REVERIE_BRANCH_ARCHIVE)),)
after-stage:: $(REVERIE_BRANCH_ARCHIVE)
endif

$(_REVERIE_BRANCH_ZIP):
	@mkdir -p "$(@D)"
	@curl -fLsS --retry 2 'https://github.com/BranchMetrics/ios-branch-deep-linking-attribution/releases/download/$(REVERIE_BRANCH_VERSION)/$(_REVERIE_BRANCH_ASSET)' -o "$@.tmp" && mv "$@.tmp" "$@"

after-stage::
	@REVERIE_BRANCH_ARCHIVE="$(REVERIE_BRANCH_ARCHIVE)" REVERIE_BRANCH_VERSION="$(REVERIE_BRANCH_VERSION)" REVERIE_BRANCH_VARIANT="$(REVERIE_BRANCH_VARIANT)" sh Packaging/embed-branch.sh "$(THEOS_STAGING_DIR)/Applications/ReverieCheck.app" iphoneos
ifneq ($(strip $(REVERIE_BRANCH_ARCHIVE)),)
	@# The final IPA phase converts these resources unless they are already binary.
	@"$(THEOS_BIN_PATH)/convert_xml_plist.sh" -D "$(THEOS_STAGING_DIR)/Applications/ReverieCheck.app"
	@codesign --force --sign - --timestamp=none --generate-entitlement-der --entitlements "$(_REVERIE_CHECK_RESOURCE_BUILD_DIR)/Check.entitlements" "$(THEOS_STAGING_DIR)/Applications/ReverieCheck.app"
endif

ifeq ($(_THEOS_PACKAGE_FORMAT),ipa)
# Theos updates the destination ZIP in place. Start each archive in the freshly
# cleaned staging directory so a removed resource cannot survive a rebuild.
internal-package:: _THEOS_IPA_PACKAGE_FILENAME = $(abspath $(THEOS_STAGING_DIR))/ReverieCheck.ipa
after-package::
	@unzip -tqq "$(THEOS_STAGING_DIR)/ReverieCheck.ipa"
	@mv -f "$(THEOS_STAGING_DIR)/ReverieCheck.ipa" "$(__THEOS_LAST_PACKAGE_FILENAME)"
else
internal-package-check::
	@echo 'Reverie Check is distributed as an IPA. Use make package in Playground.' >&2; exit 1
endif

before-all:: $(_REVERIE_CHECK_RESOURCE_BUILD_DIR)/Info.plist $(_REVERIE_CHECK_LAUNCH_BUILD_DIR)/LaunchScreen.storyboardc $(_REVERIE_CHECK_RESOURCE_BUILD_DIR)/Check.entitlements $(_THEOS_LOCAL_DATA_DIR)/SGCheckIdentity.h

# Make does not invalidate existing objects when a command-line variable changes.
# Record the bundle identifier in the executable as well as its resources.
.PHONY: reverie-check-identity
$(_THEOS_LOCAL_DATA_DIR)/SGCheckIdentity.h: reverie-check-identity
	@mkdir -p "$(@D)"
	@printf '#define SG_CHECK_BUNDLE_IDENTIFIER "%s"\n' '$(_REVERIE_CHECK_BUNDLE_IDENTIFIER)' > "$@.tmp"
	@if cmp -s "$@.tmp" "$@"; then rm "$@.tmp"; else mv -f "$@.tmp" "$@"; fi

$(_REVERIE_CHECK_RESOURCE_BUILD_DIR)/Check.entitlements: Check.entitlements Makefile
	@mkdir -p "$(@D)"
	@sed 's#[$$](PRODUCT_BUNDLE_IDENTIFIER)#$(_REVERIE_CHECK_BUNDLE_IDENTIFIER)#' "$<" > "$@"

$(_REVERIE_CHECK_RESOURCE_BUILD_DIR)/Info.plist: Info.plist Makefile
	@mkdir -p "$(@D)"
	@sed -e 's#[$$](PRODUCT_BUNDLE_IDENTIFIER)#$(_REVERIE_CHECK_BUNDLE_IDENTIFIER)#' \
	     -e 's#<key>MinimumOSVersion</key><string>[^<]*</string>#<key>MinimumOSVersion</key><string>$(_THEOS_TARGET_OS_DEPLOYMENT_VERSION)</string>#' "$<" > "$@"

$(_REVERIE_CHECK_LAUNCH_BUILD_DIR)/LaunchScreen.storyboardc: LaunchScreen.storyboard
	@mkdir -p "$(@D)"
	@$(IBTOOL) --sdk "$(IBTOOL_SDK)" --compile "$@" "$<" --minimum-deployment-target "$(_THEOS_TARGET_OS_DEPLOYMENT_VERSION)" --target-device iphone --target-device ipad
