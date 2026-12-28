# Original Makefile from YTLite
DEBUG = 0
FINALPACKAGE = 1
ARCHS = arm64
TARGET := iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = YouMod
$(TWEAK_NAME)_FRAMEWORKS = UIKit Foundation AVFoundation AVKit VideoToolbox AudioToolbox MediaPlayer LocalAuthentication PhotosUI UserNotifications
$(TWEAK_NAME)_CFLAGS = -fobjc-arc -Wno-unguarded-availability-new
$(TWEAK_NAME)_FILES = $(wildcard Files/*.x)

include $(THEOS_MAKE_PATH)/tweak.mk

after-stage::
	@tools/stage-ffmpeg.sh "$(THEOS_STAGING_DIR)"
	@tools/stage-vlckit.sh "$(THEOS_STAGING_DIR)"
