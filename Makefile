THEOS ?= $(HOME)/theos
TARGET ?= iphone:clang:latest
ARCHS ?= arm64 arm64e
REVERIE_OBJ_VARIANT = $(if $(filter rootless,$(THEOS_PACKAGE_SCHEME)),rootless,$(if $(filter 1,$(REVERIE_LEGACY_ARM64E)),legacy,rootful))
REVERIE_CLIPBOARD_PRESENTER_DEVELOPMENT ?= 0
ifneq ($(REVERIE_CLIPBOARD_PRESENTER_DEVELOPMENT),0)
ifneq ($(REVERIE_CLIPBOARD_PRESENTER_DEVELOPMENT),1)
$(error REVERIE_CLIPBOARD_PRESENTER_DEVELOPMENT must be 0 or 1)
endif
endif
REVERIE_CLIPBOARD_BUILD_FLAG = -DSG_CLIPBOARD_PRESENTER=1
ifeq ($(REVERIE_CLIPBOARD_PRESENTER_DEVELOPMENT),1)
REVERIE_CLIPBOARD_BUILD_FLAG += -DSG_CLIPBOARD_VALIDATE_PROMPT=1
endif
REVERIE_BUILD_SUFFIX = -clipboard-prompt$(if $(filter 1,$(REVERIE_CLIPBOARD_PRESENTER_DEVELOPMENT)),-development)
export REVERIE_CLIPBOARD_BUILD_FLAG
ifeq ($(REVERIE_CLIPBOARD_PRESENTER_DEVELOPMENT),1)
THEOS_PACKAGE_DIR_NAME ?= packages/presenter
PACKAGE_VERSION ?= $(THEOS_PACKAGE_BASE_VERSION)~presenter2
endif
REVERIE_MIN_IOS = $(if $(filter rootless,$(THEOS_PACKAGE_SCHEME)),15.0,$(if $(filter 1,$(REVERIE_LEGACY_ARM64E)),12.0,14.0))
TARGET_OS_DEPLOYMENT_VERSION ?= $(REVERIE_MIN_IOS)
TARGET_OS_DEPLOYMENT_VERSION_arm64e ?= $(REVERIE_MIN_IOS)
# Retain Theos's target and schema suffixes in each package variant.
THEOS_OBJ_DIR_NAME ?= obj/$(REVERIE_OBJ_VARIANT)$(REVERIE_BUILD_SUFFIX)$(if $(filter-out $(_THEOS_PLATFORM_DEFAULT_TARGET),$(THEOS_TARGET_NAME)),/$(THEOS_TARGET_NAME))$(_THEOS_OBJ_DIR_EXTENSION)
THEOS_STAGING_DIR_NAME ?= stage/$(REVERIE_OBJ_VARIANT)$(REVERIE_BUILD_SUFFIX)
export TARGET ARCHS TARGET_OS_DEPLOYMENT_VERSION TARGET_OS_DEPLOYMENT_VERSION_arm64e THEOS_OBJ_DIR_NAME THEOS_STAGING_DIR_NAME
FINALPACKAGE = 1
# Use numeric root ownership even on a host without a working fakeroot.
DPKG_DEB ?= dpkg-deb
export DPKG_DEB
_THEOS_PLATFORM_DPKG_DEB = $(CURDIR)/Packaging/build-deb
THEOS_PLATFORM_DEB_COMPRESSION_TYPE ?= xz
include $(THEOS)/makefiles/common.mk

ifeq ($(REVERIE_LEGACY_ARM64E),1)
ifeq ($(THEOS_PACKAGE_SCHEME),rootless)
$(error REVERIE_LEGACY_ARM64E requires a rootful build)
endif
override THEOS_PACKAGE_NAME = dev.torrekie.reverie.legacy
# Use ordinary collection construction instead of private empty literal globals.
ADDITIONAL_OBJCFLAGS += -fobjc-runtime=ios-8.0
export ADDITIONAL_OBJCFLAGS
else
# iOS 14 and 15 libobjc reads class_ro as an unauthenticated pointer.
# This option leaves the authentication of isa and superclass unchanged.
REVERIE_OBJC_CLASS_METADATA_FLAGS = -fno-ptrauth-objc-class-ro
export REVERIE_OBJC_CLASS_METADATA_FLAGS
endif

TWEAK_NAME = Reverie
REVERIE_CLIPBOARD_PATH_FLAGS = -DSG_CLIPBOARD_RESOURCES_PATH='"$(THEOS_PACKAGE_INSTALL_PREFIX)/Library/PreferenceBundles/ReveriePreferences.bundle"'
export REVERIE_CLIPBOARD_PATH_FLAGS
REVERIE_CONFIGURATION_PATH_FLAGS = -DSG_CEPHEI_FRAMEWORK_PATH='"$(THEOS_PACKAGE_INSTALL_PREFIX)/Library/Frameworks/Cephei.framework/Cephei"'
export REVERIE_CONFIGURATION_PATH_FLAGS
Reverie_FILES = Tweak/SGRuntime.m Tweak/SGLegacyWebContent.m Tweak/SGWebMediaHost.m Shared/SGConfiguration.m Shared/SGProcessScope.c Shared/SGClipboardConsentSession.m \
                Shared/SGClipboardCapability.m Shared/SGBranchClipboardReader.m Shared/SGFunctionRange.m Shared/SGFirebaseClipboardReader.m Shared/SGClipboardRepresentation.m Shared/SGNetworkReadingImage.m \
                Shared/SGClipboardPeerIdentity.m Shared/SGClipboardMach.m Tweak/SGClipboardPromptClient.m
Reverie_FRAMEWORKS = Foundation CoreFoundation
Reverie_CFLAGS += -fobjc-arc -IShared -ITweak $(REVERIE_OBJC_CLASS_METADATA_FLAGS) $(REVERIE_CLIPBOARD_BUILD_FLAG) $(REVERIE_CLIPBOARD_PATH_FLAGS) $(REVERIE_CONFIGURATION_PATH_FLAGS) \
                  -DSG_CONFIGURATION_FILE_PATH='"$(THEOS_PACKAGE_INSTALL_PREFIX)/var/mobile/Library/Preferences/dev.torrekie.reverie.settings.plist"'
ifeq ($(REVERIE_LEGACY_ARM64E),1)
# The modern Darwin module includes C enum syntax unsupported by Clang 10.
Reverie_USE_MODULES = 0
endif
# This target uses direct Substrate calls from Objective-C. Avoid the implicit Logos framework link.
Reverie_LOGOS_DEFAULT_GENERATOR = internal
Reverie_OBJ_FILES = $(CURDIR)/Linker/Substrate-$(if $(filter rootless,$(THEOS_PACKAGE_SCHEME)),rootless,rootful).tbd
include $(THEOS_MAKE_PATH)/tweak.mk

REVERIE_PACKAGE_PROJECTS = Sensors Preferences Presenter
SUBPROJECTS = $(REVERIE_PACKAGE_PROJECTS)
include $(THEOS_MAKE_PATH)/aggregate.mk

OTOOL ?= otool
NM ?= nm
LDID ?= ldid
PYTHON3 ?= python3
DPKG ?= dpkg
REVERIE_PACKAGE_CHECK = $(PYTHON3) Packaging/check-package.py $(REVERIE_OBJ_VARIANT) --otool "$(OTOOL)" --nm "$(NM)" --ldid "$(LDID)" --dpkg-deb "$(DPKG_DEB)"
ifeq ($(REVERIE_CLIPBOARD_PRESENTER_DEVELOPMENT),1)
REVERIE_PACKAGE_CHECK += --presenter-development
endif
REVERIE_PRESENTER_PLIST = Library/Reverie/dev.torrekie.reverie.clipboard-presenter.plist

ifneq ($(sort $(SUBPROJECTS)),$(sort $(REVERIE_PACKAGE_PROJECTS)))
internal-package-check::
	@printf '%s\n' 'Reverie requires these subprojects: $(REVERIE_PACKAGE_PROJECTS). Build ReverieCheck separately in Playground.' >&2; exit 1
endif

internal-package-check::
	@$(DPKG) --compare-versions "$(_THEOS_INTERNAL_PACKAGE_VERSION)" gt 0.1.0~alpha3 || { echo 'The package version must be newer than 0.1.0~alpha3.' >&2; exit 1; }

after-stage::
	$(ECHO_NOTHING)mkdir -p "$(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences"$(ECHO_END)
	$(ECHO_NOTHING)cp Preferences/Reverie.plist "$(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/Reverie.plist"$(ECHO_END)
	$(ECHO_NOTHING)install -d -m 0755 "$(THEOS_STAGING_DIR)/Library/Reverie" "$(THEOS_STAGING_DIR)/Library/LaunchDaemons"$(ECHO_END)
	$(ECHO_NOTHING)sed 's|@PREFIX@|$(THEOS_PACKAGE_INSTALL_PREFIX)|g' Packaging/clipboard-presenter.plist.in > "$(THEOS_STAGING_DIR)/$(REVERIE_PRESENTER_PLIST)"$(ECHO_END)

before-package:: $(THEOS_STAGING_DIR)/DEBIAN/control
	$(ECHO_NOTHING)set -e; for script in postinst prerm; do \
		dest="$(THEOS_STAGING_DIR)/DEBIAN/$$script"; \
		printf '#!%s/bin/sh\nset -e\n' '$(THEOS_PACKAGE_INSTALL_PREFIX)' > "$$dest"; \
		if [ "$$script" = postinst ]; then \
			sed 's|@PREFIX@|$(THEOS_PACKAGE_INSTALL_PREFIX)|g' Packaging/settings-postinst.in >> "$$dest"; \
		fi; \
		sed -e 's|@PREFIX@|$(THEOS_PACKAGE_INSTALL_PREFIX)|g' -e "s|@SCRIPT@|$$script|g" Packaging/presenter-maintainer.in >> "$$dest"; \
		chmod 755 "$$dest"; \
	done$(ECHO_END)
ifeq ($(THEOS_PACKAGE_SCHEME),rootless)
	$(ECHO_NOTHING)sed -e 's/firmware (>= 14\.0)/firmware (>= 15.0)/' -e 's/ws\.hbang\.common (>= 1\.17\.1)/ws.hbang.common (>= 2.0)/' "$(THEOS_STAGING_DIR)/DEBIAN/control" > "$(THEOS_STAGING_DIR)/DEBIAN/control.reverie"$(ECHO_END)
	$(ECHO_NOTHING)mv "$(THEOS_STAGING_DIR)/DEBIAN/control.reverie" "$(THEOS_STAGING_DIR)/DEBIAN/control"$(ECHO_END)
else ifeq ($(REVERIE_LEGACY_ARM64E),1)
	$(ECHO_NOTHING)sed -e 's/^Package: .*/Package: $(THEOS_PACKAGE_NAME)/' -e 's/^Name: .*/Name: Reverie (iOS 12-13)/' -e 's/firmware (>= 14\.0)/firmware (>= 12.0), firmware (<< 14.0)/' "$(THEOS_STAGING_DIR)/DEBIAN/control" > "$(THEOS_STAGING_DIR)/DEBIAN/control.reverie"$(ECHO_END)
	$(ECHO_NOTHING)echo 'Conflicts: dev.torrekie.reverie' >> "$(THEOS_STAGING_DIR)/DEBIAN/control.reverie"$(ECHO_END)
	$(ECHO_NOTHING)mv "$(THEOS_STAGING_DIR)/DEBIAN/control.reverie" "$(THEOS_STAGING_DIR)/DEBIAN/control"$(ECHO_END)
endif
	@$(REVERIE_PACKAGE_CHECK) "$(THEOS_STAGING_DIR)" --before-archive

after-package::
	@package="$(__THEOS_LAST_PACKAGE_FILENAME)"; \
	if ! $(REVERIE_PACKAGE_CHECK) "$$package" --staged "$(THEOS_STAGING_DIR)"; then \
		$(RM) -- "$$package"; exit 1; \
	fi
