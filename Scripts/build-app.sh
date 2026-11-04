#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

swift build -c release >&2

build_dir="$root/build"
app="$build_dir/Good Display.app"

rm -rf "$build_dir"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Helpers"
touch "$build_dir/.metadata_never_index"

cp ".build/release/GoodDisplay" "$app/Contents/MacOS/GoodDisplay"
cp ".build/release/GoodDisplayDDC" "$app/Contents/Helpers/GoodDisplayDDC"
cp "Resources/Info.plist" "$app/Contents/Info.plist"

swift Scripts/make-icon.swift "$build_dir/AppIcon.iconset" >/dev/null 2>&1
iconutil -c icns "$build_dir/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
rm -rf "$build_dir/AppIcon.iconset"

codesign --force --sign - --identifier com.ronell.gooddisplay.ddc "$app/Contents/Helpers/GoodDisplayDDC"
codesign --force --sign - --identifier com.ronell.gooddisplay "$app"

echo "$app"
