#!/bin/sh
set -eu

cd "$(dirname "$0")"
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

swift build
app=.build/tinyTouch-demo.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks"
bin="$(swift build --show-bin-path)"
cp "$bin/TinyTouchApp" "$app/Contents/MacOS/TinyTouchApp"
ditto "$bin/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
sed -e 's/__VERSION__/0.0.0/' -e 's/__BUILD__/1/' \
  -e 's/dev.tinytouch.settings/dev.tinytouch.settings.demo/' \
  Resources/Info.plist > "$app/Contents/Info.plist"

scene="${1:-main}"
if [ $# -gt 0 ]; then shift; fi
exec "$app/Contents/MacOS/TinyTouchApp" --demo "$scene" --settings "$@"
