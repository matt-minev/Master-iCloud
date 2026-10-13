# MasteriCloud - local replacement for iCloud (CloudKit / iCloud Drive / KVS) for sideloaded apps.
# Build:  make dylib        ->  ./MasteriCloud.dylib
#
# No Substrate: every hook is either a Logos "internal" generator hook (plain Objective-C runtime
# method replacement, no code patching) or a hand-rolled objc_* runtime call. C functions, if one
# is ever needed, must go through fishhook (never MSHookFunction / inline patching).

TARGET := iphone:clang:16.5:14.0
ARCHS := arm64
THEOS_PACKAGE_SCHEME := rootless
FINALPACKAGE := 1

include $(THEOS)/makefiles/common.mk

TWEAK_NAME := MasteriCloud

$(TWEAK_NAME)_FILES := Tweak.xm $(wildcard src/*/*.m) $(wildcard src/*/*.mm) $(wildcard src/*/*.xm)
$(TWEAK_NAME)_CFLAGS := -fobjc-arc -Os -I$(CURDIR)/src $(foreach d,$(wildcard src/*),-I$(CURDIR)/$(d))
$(TWEAK_NAME)_FRAMEWORKS := Foundation
# CloudKit is weak-linked so the dylib still loads in hosts that strip it.
$(TWEAK_NAME)_LDFLAGS := -weak_framework CloudKit
$(TWEAK_NAME)_LOGOS_DEFAULT_GENERATOR := internal

include $(THEOS_MAKE_PATH)/tweak.mk

.PHONY: dylib
dylib:
	$(MAKE)
	cp .theos/obj/*.dylib .
