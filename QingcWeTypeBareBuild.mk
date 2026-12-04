DEBUG ?= 0
FINALPACKAGE ?= 1

# arm64e only: this package targets roothide jailbreaks on arm64e devices.
ARCHS = arm64e

# Minimum iOS 17.0; SDK 16.5 is the pinned toolchain SDK.
TARGET = iphone:clang:16.5:17.0
