#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
app="$("$root/Scripts/build-app.sh")"
dmg="$root/build/Good Display.dmg"
stage="$root/build/dmg"

rm -rf "$stage" "$dmg"
mkdir -p "$stage"
cp -R "$app" "$stage/"
ln -s /Applications "$stage/Applications"

hdiutil create -volname "Good Display" -srcfolder "$stage" -ov -format UDZO "$dmg" >/dev/null

rm -rf "$stage" "$app"
echo "$dmg"
