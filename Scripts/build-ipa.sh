#!/usr/bin/env bash
# Builds an UNSIGNED FlashDown.ipa (FlareStore or any sideloader signs it when you install).
set -uo pipefail
cd "$(dirname "$0")/.."

SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"
LOG=build-ipa.log

echo "::group::XcodeGen"
rm -rf build FlashDown.xcodeproj
xcodegen generate --spec project.yml || exit 1
echo "::endgroup::"

echo "::group::xcodebuild"
xcodebuild \
  -project FlashDown.xcodeproj \
  -scheme FlashDown \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  build 2>&1 | tee "$LOG"
STATUS=${PIPESTATUS[0]}
echo "::endgroup::"

if [ "$STATUS" -ne 0 ]; then
  {
    echo "## Build failed"
    echo ""
    echo "Copy the lines below and paste them to Claude. They are the first errors:"
    echo ""
    echo '```'
    grep -E "error:|fatal error|Resolve Package|could not resolve" "$LOG" | sort -u | head -40
    echo '```'
  } >> "$SUMMARY"
  exit 1
fi

APP="$(find build/Build/Products/Release-iphoneos -maxdepth 1 -name '*.app' | head -1)"
if [ -z "$APP" ]; then
  echo "Could not find the built .app" >&2
  exit 1
fi

# iPhone Duo (iOS 27) lays out apps linked against an older SDK with a blank strip on the right.
# Stamping the binary as linked against SDK 27.1 turns on the native full-screen layout (same trick as PanelSnap).
BIN="$APP/FlashDown"
MINOS=$(xcrun vtool -show-build "$BIN" 2>/dev/null | awk '/minos/{print $2; exit}')
if xcrun vtool -set-build-version ios "${MINOS:-17.0}" 27.1 -replace -output "$BIN.new" "$BIN"; then
  mv "$BIN.new" "$BIN" && chmod +x "$BIN"
  echo "Stamped SDK 27.1:"; xcrun vtool -show-build "$BIN" | grep -E "platform|minos|sdk" || true
else
  echo "::warning::Could not stamp the SDK version (layout may show a strip on iPhone Duo)"
fi

PL="$APP/Info.plist"
for kv in "DTPlatformVersion:27.1" "DTSDKName:iphoneos27.1"; do
  k="${kv%%:*}"; v="${kv#*:}"
  /usr/libexec/PlistBuddy -c "Set :$k $v" "$PL" 2>/dev/null || /usr/libexec/PlistBuddy -c "Add :$k string $v" "$PL" || true
done
/usr/libexec/PlistBuddy -c "Print :UIFileSharingEnabled" "$PL" || true

rm -rf Payload FlashDown.ipa
mkdir Payload
cp -R "$APP" Payload/
zip -qry FlashDown.ipa Payload
ls -lh FlashDown.ipa
