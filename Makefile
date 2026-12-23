TARGET := iphone:clang:15.6:15.0
ARCHS := arm64
FINALPACKAGE := 1
VLCSYNC_VERSION := 1.2.0

include $(THEOS)/makefiles/common.mk

LIBRARY_NAME := VLCSync
VLCSync_FILES := VLCSync.m
VLCSync_CFLAGS := -fobjc-arc -Wall -Werror -DVLCSYNC_VERSION=\"$(VLCSYNC_VERSION)\"
VLCSync_FRAMEWORKS := UIKit
VLCSync_INSTALL_PATH := /usr/lib

include $(THEOS_MAKE_PATH)/library.mk

# Also produce a copy with the version number in its name.
after-all::
	@cp $(THEOS_OBJ_DIR)/VLCSync.dylib VLCSync-$(VLCSYNC_VERSION).dylib
