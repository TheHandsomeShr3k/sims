#!/bin/bash
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
build="$(mktemp -d "${TMPDIR:-/tmp}/sims-ui-tests.XXXXXX")"
trap 'rm -rf "$build"' EXIT
xcrun swiftc -swift-version 6 -parse-as-library -disable-sandbox -module-cache-path "$build/module-cache" \
  -emit-library -emit-module -module-name PortCore "$repo"/Sources/PortCore/*.swift \
  -o "$build/libPortCore.dylib"
xcrun swiftc -swift-version 6 -parse-as-library -disable-sandbox -module-cache-path "$build/module-cache" \
  -I "$build" -L "$build" -lPortCore -Xlinker -rpath -Xlinker "$build" \
  "$repo/Sources/PortToIos/ControllerResultPolicy.swift" \
  "$repo/Sources/PortToIos/InstallationProfiles.swift" \
  "$repo/Sources/PortToIos/LanguageSettings.swift" \
  "$repo/Sources/PortToIos/MacModesControllerClient.swift" \
  "$repo/Sources/PortToIos/MacModesModel.swift" \
  "$repo/Tests/MacModesUI/main.swift" \
  -o "$build/mac-modes-ui-tests"
"$build/mac-modes-ui-tests" -PortToIos.interfaceLanguage en
"$build/mac-modes-ui-tests" -PortToIos.interfaceLanguage de
