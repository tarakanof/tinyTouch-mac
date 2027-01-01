#!/bin/sh
set -eu

cd "$(dirname "$0")"
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

version="${APP_VERSION:-$(cat VERSION 2>/dev/null || echo 0.0.0)}"
# CFBundleShortVersionString allows only numbers and dots.
version="${version%%-*}"
build="${BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"

identity="${SIGN_IDENTITY:-$(security find-identity -p codesigning -v 2>/dev/null |
  awk -F'"' '/Developer ID Application|Apple Development/ {print $2; exit}')}"

cli="${TINYTOUCH_CLI_BUNDLE:-build/cli/bin/tinytouch}"
cache_key="$(git -C tinytouch rev-parse HEAD):$identity"
if [ -n "${TINYTOUCH_CLI_BUNDLE:-}" ]; then
  test -x "$cli/tinytouch" || { echo "Missing CLI in $cli" >&2; exit 1; }
elif [ ! -x "$cli/tinytouch" ] || [ "$(cat build/cli/revision 2>/dev/null || true)" != "$cache_key" ]; then
  if [ ! -f tinytouch/release/build-standalone-macos.sh ]; then
    echo "The tinytouch submodule is missing. Run: git submodule update --init" >&2
    exit 1
  fi
  TINYTOUCH_SIGNING_IDENTITY="$identity" \
    TINYTOUCH_BUILD_DIR="$PWD/build/cli" TINYTOUCH_VENV_DIR="$PWD/build/cli-venv" \
    TINYTOUCH_OUTPUT="$PWD/build/cli/tinytouch.tar.gz" \
    zsh tinytouch/release/build-standalone-macos.sh
  echo "$cache_key" > build/cli/revision
fi

swift build -c release
bin="$(swift build -c release --show-bin-path)"

app=dist/tinyTouch.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks"
cp "$bin/TinyTouchApp" "$app/Contents/MacOS/TinyTouchApp"
ditto "$bin/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
# Only sandboxed apps need Sparkle's XPC services.
rm -rf "$app/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices" \
  "$app/Contents/Frameworks/Sparkle.framework/XPCServices"
ditto "$cli" "$app/Contents/Resources/tinytouch"
xcrun actool Resources/AppIcon.icon --compile "$app/Contents/Resources" \
  --platform macosx --minimum-deployment-target 27.0 --app-icon AppIcon \
  --output-partial-info-plist "$(mktemp)" >/dev/null
sed -e "s/__VERSION__/$version/" -e "s/__BUILD__/$build/" Resources/Info.plist > "$app/Contents/Info.plist"

timestamp=--timestamp=none
if [ "${RELEASE:-0}" = 1 ]; then
  case "$identity" in
    "Developer ID Application:"*) ;;
    *) echo "A release needs a Developer ID Application identity, not '${identity:-ad-hoc}'." >&2; exit 1 ;;
  esac
  timestamp=--timestamp
  cli_dir="$app/Contents/Resources/tinytouch"
  find "$cli_dir/_internal" -type f \( -name '*.so' -o -name '*.dylib' \) -print0 |
    xargs -0 codesign --force --sign "$identity" --options runtime --timestamp
  # Must match the CLI's own signing script, or Keychain stops trusting the helper.
  team="$(codesign -d --verbose=2 "$cli_dir/tinytouch" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
  requirement="identifier \"com.tinytouch.cli\" and anchor apple generic and certificate leaf[subject.OU] = \"$team\""
  codesign --force --sign "$identity" --identifier com.tinytouch.cli --options runtime --timestamp \
    --requirements "=designated => $requirement" "$cli_dir/tinytouch"
  codesign --verify --strict -R "=$requirement" "$cli_dir/tinytouch"
fi
# Inside out: helpers before the framework.
sparkle="$app/Contents/Frameworks/Sparkle.framework"
codesign --force --sign "${identity:--}" --options runtime $timestamp "$sparkle/Versions/B/Autoupdate"
codesign --force --sign "${identity:--}" --options runtime $timestamp "$sparkle/Versions/B/Updater.app"
codesign --force --sign "${identity:--}" --options runtime $timestamp "$sparkle"
# No --deep: the CLI must keep its own signature and identifier.
codesign --force --sign "${identity:--}" --options runtime $timestamp "$app"
codesign --verify --strict "$app"
# Must match CLI.trusted in CLI.swift.
app_team="$(codesign -d --verbose=2 "$app" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
requirement="identifier \"com.tinytouch.cli\" and anchor apple generic and certificate leaf[subject.OU] = \"$app_team\""
if ! codesign --verify --strict -R "=$requirement" "$app/Contents/Resources/tinytouch/tinytouch"; then
  echo "The bundled CLI must be signed by the app's signing team ($app_team)." >&2
  exit 1
fi
echo "Signed with: ${identity:-ad-hoc}"

echo "Built $(pwd)/$app"
