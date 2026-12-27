# 通知叼信 —— 越狱插件（SpringBoard 注入）
# 出包：GitHub Actions 编 无根 / 隐根 两种 deb

ARCHS = arm64 arm64e
TARGET = iphone:clang:16.0:15.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = NotifyPet
NotifyPet_FILES = Tweak.xm
NotifyPet_FRAMEWORKS = UIKit Foundation CoreGraphics QuartzCore ImageIO
NotifyPet_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-variable

BUNDLE_NAME = NotifyPetPrefs
NotifyPetPrefs_FILES = NotifyPetPrefs/NotifyPetPrefsController.m
NotifyPetPrefs_INSTALL_PATH = /Library/PreferenceBundles
NotifyPetPrefs_FRAMEWORKS = UIKit Foundation
NotifyPetPrefs_CFLAGS = -IHeaders -fobjc-arc -Wno-deprecated-declarations -Wno-unused-variable
NotifyPetPrefs_LDFLAGS = -undefined dynamic_lookup
NotifyPetPrefs_RESOURCE_DIRS = NotifyPetPrefs/Resources
NotifyPetPrefs_CODESIGN_FLAGS = -Sentitlements/NotifyPetPrefs.entitlements

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/bundle.mk
