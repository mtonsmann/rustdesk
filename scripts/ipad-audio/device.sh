#!/usr/bin/env bash
# Prepare a device archive for local signing. Never send signing material to CI.
set -euo pipefail
cd "$(dirname "$0")/../.."
export IPHONEOS_DEPLOYMENT_TARGET=15.0
cargo rustc --locked --release --lib --crate-type staticlib \
  --features flutter,hwcodec --target aarch64-apple-ios
mkdir -p build/ipad-audio
(cd flutter && flutter build ipa --release --no-codesign --no-pub \
  --build-number="${IPAD_BUILD_NUMBER:-${GITHUB_RUN_NUMBER:-1}}")
archive=flutter/build/ios/archive/Runner.xcarchive
app="$archive/Products/Applications/Runner.app"
plutil -extract NSMicrophoneUsageDescription raw "$app/Info.plist"
test "$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")" = io.github.mtonsmann.rustdesk.audio
ditto -c -k --keepParent "$archive" build/ipad-audio/RustDesk-iPad-unsigned.zip
python3 scripts/ipad-audio/privacy/verify.py "$app"
