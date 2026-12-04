export THEOS_MAKE_PATH ?= $(THEOS)/makefiles
include $(THEOS)/makefiles/common.mk

# 四份探针共用一份源码，靠 QC_VARIANT 区分标记文件名、横幅颜色、偏好域键名与过滤器。
#   A = Executables: SpringBoard        红条  → 验 SpringBoard 的可执行名匹配
#   B = Bundles: com.apple.springboard  橙条  → 验 SpringBoard 的 bundle 匹配
#   D = Bundles: com.apple.Preferences  绿条  → 注入引擎对照（设置 App）
#   E = Bundles: com.tencent.xin        蓝条  → 注入引擎对照（微信 App）
TWEAK_NAME = QingcA QingcB QingcD QingcE

QingcA_FILES = Hooks/QingcProbe.xm
QingcA_CFLAGS = -fobjc-arc -Wno-error -DQC_VARIANT=1
QingcA_FRAMEWORKS = UIKit Foundation CoreGraphics

QingcB_FILES = Hooks/QingcProbe.xm
QingcB_CFLAGS = -fobjc-arc -Wno-error -DQC_VARIANT=2
QingcB_FRAMEWORKS = UIKit Foundation CoreGraphics

QingcD_FILES = Hooks/QingcProbe.xm
QingcD_CFLAGS = -fobjc-arc -Wno-error -DQC_VARIANT=3
QingcD_FRAMEWORKS = UIKit Foundation CoreGraphics

QingcE_FILES = Hooks/QingcProbe.xm
QingcE_CFLAGS = -fobjc-arc -Wno-error -DQC_VARIANT=4
QingcE_FRAMEWORKS = UIKit Foundation CoreGraphics

include $(THEOS_MAKE_PATH)/tweak.mk
