TARGET := iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME := roothide
ARCHS = arm64 arm64e
DEBUG = 0
FINALPACKAGE = 1

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = CarPlayLyrics
CarPlayLyrics_FILES = Tweak.xm
CarPlayLyrics_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-parameter
# v3.2.1 正式版：日志函数、调用点、诊断限流代码已全部物理剔除，零日志零 IO
ifeq ($(FINALPACKAGE),1)
CarPlayLyrics_CFLAGS += -DNP_RELEASE
endif
CarPlayLyrics_LDFLAGS = -Wl,-undefined,dynamic_lookup -lsubstrate

include $(THEOS_MAKE_PATH)/tweak.mk
