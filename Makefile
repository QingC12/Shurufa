DEBUG = 0
FINALPACKAGE = 1

ARCHS = arm64e

# Share the SDK and deployment targets with the PreferenceBundle.
include QingcWeTypeBareBuild.mk
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = QingcWeTypeBare
QingcWeTypeBare_FILES = $(wildcard Hooks/*.xm Sources/*.m)
QingcWeTypeBare_CFLAGS = -fobjc-arc -I./Headers -I./Sources
QingcWeTypeBare_FRAMEWORKS = UIKit Foundation CoreFoundation
QingcWeTypeBare_LIBRARIES = substrate

include $(THEOS_MAKE_PATH)/tweak.mk
