export THEOS_MAKE_PATH ?= $(THEOS)/makefiles
include $(THEOS)/makefiles/common.mk

# 阶段 0 已定案（0.1.7-47 真机）：filter 必须用 Bundles 写法，Executables 不生效。
# 因此从此以后只保留一份 dylib：QingcGlobal，filter = { Filter: { Bundles: [...] } }。
TWEAK_NAME = QingcGlobal

QingcGlobal_FILES = Hooks/QingcGlobal.xm
QingcGlobal_CFLAGS = -fobjc-arc -Wno-error
QingcGlobal_FRAMEWORKS = UIKit Foundation CoreGraphics

include $(THEOS_MAKE_PATH)/tweak.mk
