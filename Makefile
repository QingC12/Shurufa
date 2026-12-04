DEBUG = 0
FINALPACKAGE = 1

ARCHS = arm64e
TARGET = iphone:clang:16.5:17.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = QingcKbState QingcHostBar

# 键盘扩展进程：只读几何、写状态文件，不碰任何微信视图。
QingcKbState_FILES = Hooks/KbState.xm Sources/QingcShared.m
QingcKbState_CFLAGS = -fobjc-arc -I./Sources
QingcKbState_FRAMEWORKS = UIKit Foundation
QingcKbState_LIBRARIES = substrate

# 宿主 App 进程：读状态文件，定位并摆放第三方快捷栏窗口。
QingcHostBar_FILES = Hooks/HostBar.xm Sources/QingcShared.m
QingcHostBar_CFLAGS = -fobjc-arc -I./Sources
QingcHostBar_FRAMEWORKS = UIKit Foundation
QingcHostBar_LIBRARIES = substrate

include $(THEOS_MAKE_PATH)/tweak.mk
