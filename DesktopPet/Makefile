# 桌面宠物 —— 越狱插件（SpringBoard 注入）
# 出包：GitHub Actions 编 无根 / 隐根 两种 deb

ARCHS = arm64 arm64e
TARGET = iphone:clang:16.0:15.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = DesktopPet
DesktopPet_FILES = Tweak.xm
DesktopPet_FRAMEWORKS = UIKit Foundation CoreGraphics QuartzCore ImageIO
DesktopPet_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-variable

BUNDLE_NAME = DesktopPetPrefs
DesktopPetPrefs_FILES = DesktopPetPrefs/DesktopPetPrefsController.m
DesktopPetPrefs_INSTALL_PATH = /Library/PreferenceBundles
DesktopPetPrefs_FRAMEWORKS = UIKit Foundation
DesktopPetPrefs_CFLAGS = -IHeaders -fobjc-arc -Wno-deprecated-declarations -Wno-unused-variable
DesktopPetPrefs_LDFLAGS = -undefined dynamic_lookup
DesktopPetPrefs_RESOURCE_DIRS = DesktopPetPrefs/Resources
DesktopPetPrefs_CODESIGN_FLAGS = -Sentitlements/DesktopPetPrefs.entitlements

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/bundle.mk
