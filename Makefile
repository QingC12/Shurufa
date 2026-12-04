export THEOS_MAKE_PATH ?= $(THEOS)/makefiles
include $(THEOS)/makefiles/common.mk

# 四份探针共用一份源码，靠 QC_VARIANT 区分标记文件名、偏好域键名与过滤器。
# A = Executables 形式 / B = Bundles 形式 / C = 两者都有（0.1.4 原形式）/ D = 注入引擎对照
TWEAK_NAME = QingcA QingcB QingcC QingcD

QingcA_FILES = Hooks/QingcProbe.xm
QingcA_CFLAGS = -fobjc-arc -Wno-error -DQC_VARIANT=1
QingcA_FRAMEWORKS = UIKit Foundation CoreGraphics

QingcB_FILES = Hooks/QingcProbe.xm
QingcB_CFLAGS = -fobjc-arc -Wno-error -DQC_VARIANT=2
QingcB_FRAMEWORKS = UIKit Foundation CoreGraphics

QingcC_FILES = Hooks/QingcProbe.xm
QingcC_CFLAGS = -fobjc-arc -Wno-error -DQC_VARIANT=3
QingcC_FRAMEWORKS = UIKit Foundation CoreGraphics

QingcD_FILES = Hooks/QingcProbe.xm
QingcD_CFLAGS = -fobjc-arc -Wno-error -DQC_VARIANT=4
QingcD_FRAMEWORKS = UIKit Foundation CoreGraphics

include $(THEOS_MAKE_PATH)/tweak.mk
