export THEOS ?= $(HOME)/theos
export ARCHS = arm64 arm64e
export TARGET = iphone:clang:16.5:17.0
export FINALPACKAGE = 1
THEOS_PACKAGE_SCHEME = rootless
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = StandByNow
StandByNow_FILES = Tweak.m
StandByNow_CFLAGS = -fobjc-arc
StandByNow_FRAMEWORKS = Foundation
StandByNow_LIBRARIES = substrate

include $(THEOS_MAKE_PATH)/tweak.mk

# Fix perms so SpringBoard can read the staged files.
before-package::
	@chmod -R u=rwX,go=rX "$(THEOS_STAGING_DIR)"
