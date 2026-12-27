# 充电宠物 —— 越狱插件（SpringBoard 注入）
# 出包：GitHub Actions 编 无根 / 隐根 两种 deb

ARCHS = arm64 arm64e
TARGET = iphone:clang:16.0:15.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = ChargePet
ChargePet_FILES = Tweak.xm
ChargePet_FRAMEWORKS = UIKit Foundation CoreGraphics QuartzCore ImageIO
ChargePet_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-variable

BUNDLE_NAME = ChargePetPrefs
ChargePetPrefs_FILES = ChargePetPrefs/ChargePetPrefsController.m
ChargePetPrefs_INSTALL_PATH = /Library/PreferenceBundles
ChargePetPrefs_FRAMEWORKS = UIKit Foundation
ChargePetPrefs_CFLAGS = -IHeaders -fobjc-arc -Wno-deprecated-declarations -Wno-unused-variable
ChargePetPrefs_LDFLAGS = -undefined dynamic_lookup
ChargePetPrefs_RESOURCE_DIRS = ChargePetPrefs/Resources
ChargePetPrefs_CODESIGN_FLAGS = -Sentitlements/ChargePetPrefs.entitlements

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/bundle.mk
