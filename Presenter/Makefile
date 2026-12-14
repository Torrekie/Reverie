include $(THEOS)/makefiles/common.mk

TOOL_NAME = ReverieClipboardPresenter
ReverieClipboardPresenter_ARCHS = arm64
ReverieClipboardPresenter_FILES = main.m SGClipboardActivation.m ../Shared/SGClipboardQuestion.m ../Shared/SGConfiguration.m \
                                 ../Shared/SGClipboardPeerIdentity.m ../Shared/SGClipboardCapability.m ../Shared/SGClipboardMach.m
ReverieClipboardPresenter_FRAMEWORKS = Foundation CoreFoundation
REVERIE_CONFIGURATION_PATH_FLAGS ?= -DSG_CEPHEI_FRAMEWORK_PATH='"$(THEOS_PACKAGE_INSTALL_PREFIX)/Library/Frameworks/Cephei.framework/Cephei"'
ReverieClipboardPresenter_CFLAGS = -fobjc-arc -I../Shared $(REVERIE_CLIPBOARD_PATH_FLAGS) $(REVERIE_CLIPBOARD_BUILD_FLAG) $(REVERIE_CONFIGURATION_PATH_FLAGS)
ReverieClipboardPresenter_CODESIGN_FLAGS = -SEntitlements.plist -Idev.torrekie.reverie.clipboard-presenter
ReverieClipboardPresenter_INSTALL_PATH = /usr/libexec

include $(THEOS_MAKE_PATH)/tool.mk
