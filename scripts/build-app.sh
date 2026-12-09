#!/bin/zsh
set -euo pipefail
project_root="${0:A:h:h}"
cd "$project_root"
mkdir -p .build/module-cache .build/clang-cache
export CLANG_MODULE_CACHE_PATH="$project_root/.build/clang-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$project_root/.build/module-cache"
swift build -c release --disable-sandbox -Xswiftc -disable-sandbox \
    -Xswiftc -file-prefix-map -Xswiftc "$project_root=/src/sims" \
    -Xswiftc -debug-prefix-map -Xswiftc "$project_root=/src/sims" \
    -Xswiftc -file-compilation-dir -Xswiftc /src/sims
app="$project_root/dist/sims.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release/PortToIos "$app/Contents/MacOS/sims"
cp .build/release/SimsUpdateInstaller "$app/Contents/MacOS/SimsUpdateInstaller"
for asset in profile.json runtime.zip SimsPackManifest.json; do
    if [[ ! -f "$project_root/ProfileAssets/Sims4/$asset" ]]; then
        echo "Missing Sims profile: $asset"
        exit 1
    fi
done
/usr/bin/ditto --norsrc --noextattr "$project_root/ProfileAssets/Sims4" "$app/Contents/Resources/Sims4"
/usr/bin/ditto --norsrc --noextattr "$project_root/ResourceAssets/Brand" "$app/Contents/Resources/Brand"
/usr/bin/ditto --norsrc --noextattr "$project_root/ResourceAssets/MacModes" "$app/Contents/Resources/MacModes"
swift -module-cache-path "$project_root/.build/module-cache" scripts/make-icon.swift "$project_root/.build/AppIcon.iconset" "$project_root/ResourceAssets/Brand"
cp "$project_root/.build/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>sims.</string>
<key>CFBundleDisplayName</key><string>sims.</string>
<key>CFBundleIdentifier</key><string>dev.porttoios.mac</string>
<key>CFBundleExecutable</key><string>sims</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.4.2</string>
<key>CFBundleVersion</key><string>6</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSPrincipalClass</key><string>NSApplication</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleLocalizations</key><array><string>de</string><string>en</string></array>
</dict></plist>
PLIST
plutil -lint "$app/Contents/Info.plist"
/usr/bin/strip -S "$app/Contents/MacOS/sims" "$app/Contents/MacOS/SimsUpdateInstaller"
codesign --force --sign - "$app/Contents/MacOS/SimsUpdateInstaller"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
echo "$app"
