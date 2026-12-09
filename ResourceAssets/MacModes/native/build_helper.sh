#!/bin/zsh
set -eu
HERE=${0:A:h}
mkdir -p "$HERE/build"
xcrun clang -arch arm64 -mmacosx-version-min=12.0 -dynamiclib -fobjc-arc -fexceptions -std=gnu11 \
  -O2 -Wall -Wextra -Werror -Wno-unused-function -Wno-deprecated-declarations \
  -fvisibility=hidden -framework Foundation -framework CoreFoundation \
  -Wl,-install_name,@executable_path/../Frameworks/SimsMacLocal.dylib \
  -Wl,-current_version,1.0,-compatibility_version,1.0 \
  -Wl,-exported_symbol,___cxa_guard_release \
  "$HERE/SimsMacLocal.m" -o "$HERE/build/SimsMacLocal.dylib"
/usr/bin/codesign --force --sign - --timestamp=none "$HERE/build/SimsMacLocal.dylib"
/usr/bin/codesign --verify --strict "$HERE/build/SimsMacLocal.dylib"
