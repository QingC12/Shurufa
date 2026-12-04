DEBUG = 0
FINALPACKAGE = 1

ARCHS = arm64 arm64e

# Share the SDK and deployment targets with the PreferenceBundle.
include AxsWeTypeBareBuild.mk
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AxsWeTypeBare
AxsWeTypeBare_FILES = $(wildcard Hooks/*.xm Sources/*.m)
AxsWeTypeBare_CFLAGS = -fobjc-arc -I./Headers -I./Sources
AxsWeTypeBare_FRAMEWORKS = UIKit Foundation CoreFoundation
AxsWeTypeBare_LIBRARIES = substrate

include $(THEOS_MAKE_PATH)/tweak.mk


