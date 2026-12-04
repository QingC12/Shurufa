DEBUG = 0
FINALPACKAGE = 1

ARCHS = arm64e

# Share the SDK and deployment targets with the PreferenceBundle.
include AxsWeTypeBareBuild.mk
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AxsWeTypeBare
AxsWeTypeBare_FILES = $(wildcard Hooks/*.xm Sources/*.m)
AxsWeTypeBare_CFLAGS = -fobjc-arc -I./Headers -I./Sources \
    -fno-ptrauth-calls -fno-ptrauth-returns -fno-ptrauth-intrinsics \
    -fno-ptrauth-indirect-gotos -fno-ptrauth-auth-traps
AxsWeTypeBare_FRAMEWORKS = UIKit Foundation CoreFoundation
AxsWeTypeBare_LIBRARIES = substrate
# Linux CI: Ubuntu's ld64.lld predates arm64e authenticated-pointer support, so
# the objects are built without ptrauth relocations and linked via LLVM lld.
AxsWeTypeBare_LDFLAGS = -fuse-ld=lld

include $(THEOS_MAKE_PATH)/tweak.mk
