#!/bin/sh
# 构建入口。CI 里调 `sh build.sh roothide`。
set -e

SCHEME="${1:-roothide}"
export THEOS_PACKAGE_SCHEME="$SCHEME"
export THEOS_IGNORE_PARALLEL_BUILDING_NOTICE=yes
export FINALPACKAGE=1
export DEBUG=0

make clean >/dev/null 2>&1 || true
make package ARCHS=arm64e THEOS_PACKAGE_SCHEME="$SCHEME" FINALPACKAGE=1 DEBUG=0

echo "=== built packages ==="
ls -l ./packages/*.deb
