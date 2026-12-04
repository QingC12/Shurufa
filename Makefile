DEBUG = 0
FINALPACKAGE = 1

ARCHS = arm64e

# Share the SDK and deployment targets with the PreferenceBundle.
include AxsWeTypeBareBuild.mk
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AxsWeTypeBare
AxsWeTypeBare_FILES = $(wildcard Hooks/*.xm Sources/*.m)
AxsWeTypeBare_CFLAGS = -fobjc-arc -I./Headers -I./Sources
AxsWeTypeBare_FRAMEWORKS = UIKit Foundation CoreFoundation
AxsWeTypeBare_LIBRARIES = substrate
# Linux CI has no Apple ld64. Ask clang for LLVM's Mach-O linker; it then
# supplies -platform_version from the target triple itself.
AxsWeTypeBare_LDFLAGS = -fuse-ld=lld

include $(THEOS_MAKE_PATH)/tweak.mk
