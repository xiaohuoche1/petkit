# 灵动岛律动 —— 越狱插件（SpringBoard 注入）
# 出包：GitHub Actions 编 无根 / 隐根 两种 deb

ARCHS = arm64 arm64e
TARGET = iphone:clang:16.0:15.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = IslandGlow
IslandGlow_FILES = Tweak.xm
IslandGlow_FRAMEWORKS = UIKit Foundation CoreGraphics QuartzCore AVFoundation
IslandGlow_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-variable

BUNDLE_NAME = IslandGlowPrefs
IslandGlowPrefs_FILES = IslandGlowPrefs/IslandGlowPrefsController.m
IslandGlowPrefs_INSTALL_PATH = /Library/PreferenceBundles
IslandGlowPrefs_FRAMEWORKS = UIKit Foundation
IslandGlowPrefs_CFLAGS = -IHeaders -fobjc-arc -Wno-deprecated-declarations -Wno-unused-variable
IslandGlowPrefs_LDFLAGS = -undefined dynamic_lookup
IslandGlowPrefs_RESOURCE_DIRS = IslandGlowPrefs/Resources
IslandGlowPrefs_CODESIGN_FLAGS = -Sentitlements/IslandGlowPrefs.entitlements

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/bundle.mk
