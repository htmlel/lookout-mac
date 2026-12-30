#!/bin/sh
# Builds build/Lookout.app and runs the self-test.
set -e
cd "$(dirname "$0")"
APP=build/Lookout.app ICNS=build/Lookout.icns
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -parse-as-library Sources/*.swift -o "$APP/Contents/MacOS/Lookout" & CODE=$!
# Icon: icon.swift draws the 1024px PNG, sips makes the sizes, iconutil packs them. Only when the drawing changed.
if [ ! -f "$ICNS" ] || [ icon.swift -nt "$ICNS" ]; then
  I=build/Lookout.iconset; rm -rf "$I"; mkdir -p "$I"
  swiftc icon.swift -o build/mkicon && build/mkicon "$I/icon_512x512@2x.png"
  for n in 16 32 128 256 512; do
    sips -z $n $n "$I/icon_512x512@2x.png" --out "$I/icon_${n}x${n}.png" >/dev/null
    [ $n = 512 ] || sips -z $((n*2)) $((n*2)) "$I/icon_512x512@2x.png" --out "$I/icon_${n}x${n}@2x.png" >/dev/null
  done
  iconutil -c icns "$I" -o "$ICNS"
fi
wait $CODE
cp Info.plist "$APP/Contents/"; cp "$ICNS" "$APP/Contents/Resources/"
# Signed with the Apple Development certificate when there is one, so permissions survive rebuilds
ID=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
codesign --force -s "${ID:--}" "$APP"
"$APP/Contents/MacOS/Lookout" --selftest

[ "$1" = --no-install ] && exit 0
# Install in Applications: copied next to it first and swapped in, so nothing catches a half-copied app
rm -rf /Applications/.Lookout.new && ditto "$APP" /Applications/.Lookout.new && rm -rf /Applications/Lookout.app && mv /Applications/.Lookout.new /Applications/Lookout.app
