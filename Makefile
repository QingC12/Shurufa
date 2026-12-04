DEBUG = 0
FINALPACKAGE = 1

ARCHS = arm64e
TARGET = iphone:clang:16.5:17.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = QingcBar

# 单 dylib：只有键盘扩展进程需要它。宿主侧注入那一路（QingcHostBar）已删除。
QingcBar_FILES = Hooks/QingcBar.xm
QingcBar_CFLAGS = -fobjc-arc -O2
QingcBar_FRAMEWORKS = UIKit Foundation
QingcBar_LIBRARIES = substrate

include $(THEOS_MAKE_PATH)/tweak.mk
