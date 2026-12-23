export THEOS ?= $(HOME)/theos
export ARCHS = arm64 arm64e
export TARGET = iphone:clang:16.5:17.0
export FINALPACKAGE = 1
THEOS_PACKAGE_SCHEME = rootless
INSTALL_TARGET_PROCESSES = SpringBoard Preferences

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = StandByNow
StandByNow_FILES = Tweak.m
StandByNow_CFLAGS = -fobjc-arc
StandByNow_FRAMEWORKS = UIKit CoreMotion
StandByNow_LIBRARIES = substrate

SUBPROJECTS = StandByNowPrefs

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/aggregate.mk

# Files that are only readable by root won't load on the phone.
before-package::
	@chmod -R u=rwX,go=rX "$(THEOS_STAGING_DIR)"
