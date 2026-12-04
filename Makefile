export THEOS_MAKE_PATH ?= $(THEOS)/makefiles
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = QingcGlobal

QingcGlobal_FILES = Hooks/QingcGlobal.xm
QingcGlobal_CFLAGS = -fobjc-arc -Wno-error
QingcGlobal_FRAMEWORKS = UIKit Foundation CoreGraphics

include $(THEOS_MAKE_PATH)/tweak.mk
