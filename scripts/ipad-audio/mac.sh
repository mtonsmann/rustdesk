#!/usr/bin/env bash
# Run in a clean Apple Silicon checkout prepared as in ipad-audio.yml.
set -euo pipefail
cd "$(dirname "$0")/../.."

# ScreenCaptureKit otherwise sends our BlackHole feeder back to the iPad.
# Patch a verified, isolated copy of the locked dependency. Do not mutate
# the user's Cargo cache. See also p-aq/remotedisplay#37.
revision=3361bd6aa877e110f6df6cd98dc7c7f6427cb79b
out="$PWD/build/ipad-audio"
mkdir -p "$out"
cpal="$out/cpal"
config="$out/mac-cargo.toml"
grep -Fq "rustdesk-org/cpal?branch=osx-screencapturekit#$revision" Cargo.lock
if [[ ! -d "$cpal/.git" ]]; then
  git init -q "$cpal"
fi
git -C "$cpal" fetch --quiet --depth=1 https://github.com/rustdesk-org/cpal "$revision"
git -C "$cpal" archive "$revision" | tar -xf - -C "$cpal"
python3 - "$cpal" "$config" <<'PY'
import json, pathlib, sys
root, config = map(pathlib.Path, sys.argv[1:])
def replace(path, old, new):
    text = path.read_text()
    if text.count(old) != 1:
        sys.exit(f"Unexpected pinned CPAL source in {path}")
    path.write_text(text.replace(old, new))
replace(root / 'src/host/screencapturekit/mod.rs',
        'cfg.set_excludes_current_process_audio(false);',
        'cfg.set_excludes_current_process_audio(true);')
# Preserve the original (unused, Windows-only) subcrate's Git identity.
replace(root / 'Cargo.toml', 'path = "asio-sys"',
        'git = "https://github.com/rustdesk-org/cpal", branch = "osx-screencapturekit"')
config.write_text('paths = ' + json.dumps([str(root)]) + '\n')
PY

export MACOSX_DEPLOYMENT_TARGET=12.3
features=$(./build.py --flutter --hwcodec --unix-file-copy-paste --screencapturekit --print-features)
cargo --config "$config" metadata --locked --format-version 1 --filter-platform aarch64-apple-darwin \
  --features "$features" | jq -e --arg file "$cpal/Cargo.toml" \
  'any(.packages[]; .name == "cpal" and .manifest_path == $file)'
export RUSTDESK_AUDIO_EXCLUDES_SELF=1
case "${1:-build}" in
  build)
    cargo --config "$config" build --locked --release --features "$features"
    cp target/release/liblibrustdesk.dylib target/release/librustdesk.dylib
    # The stock app is the fallback for a remote installation. Use its Flutter
    # build recipe with a separate executable, app ID and URL scheme.
    bundle=io.github.mtonsmann.audio.host
    project=flutter/macos/Runner.xcodeproj
    runner=flutter/macos/Runner
    sed -i.bak -e 's/RustDesk\.app/RustDeskAudio.app/g' -e "s/com\.carriez\.rustdesk/$bundle/g" \
      "$project/project.pbxproj" "$project/xcshareddata/xcschemes/Runner.xcscheme"
    sed -i.bak -e 's/^PRODUCT_NAME = RustDesk$/PRODUCT_NAME = RustDeskAudio/' \
      -e "s/^PRODUCT_BUNDLE_IDENTIFIER = .*/PRODUCT_BUNDLE_IDENTIFIER = $bundle/" \
      "$runner/Configs/AppInfo.xcconfig"
    sed -i.bak 's/customModule="RustDesk"/customModule="RustDeskAudio"/g' "$runner/Base.lproj/MainMenu.xib"
    plutil -replace CFBundleURLTypes.0.CFBundleURLName -string "$bundle" "$runner/Info.plist"
    # Replacing index 0 can insert the new scheme and leave rustdesk:// at
    # index 1. Only the installed fallback should claim the original scheme.
    plutil -replace CFBundleURLTypes.0.CFBundleURLSchemes -json '["rustdeskaudio"]' "$runner/Info.plist"
    (cd flutter && FLUTTER_XCODE_ARCHS=arm64 FLUTTER_XCODE_ONLY_ACTIVE_ARCH=YES \
      flutter build macos --release --no-pub)
    app=flutter/build/macos/Build/Products/Release/RustDeskAudio.app
    test "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = "$bundle"
    test "$(plutil -extract CFBundleURLTypes raw "$app/Contents/Info.plist")" = 1
    test "$(plutil -extract CFBundleURLTypes.0.CFBundleURLSchemes raw "$app/Contents/Info.plist")" = 1
    test "$(plutil -extract CFBundleURLTypes.0.CFBundleURLSchemes.0 raw "$app/Contents/Info.plist")" = rustdeskaudio
    test -x "$app/Contents/MacOS/RustDeskAudio"
    cp target/release/service "$app/Contents/MacOS/"
    codesign --force --sign - --timestamp=none "$app/Contents/MacOS/service"
    codesign --force --sign - --timestamp=none --entitlements "$runner/Release.entitlements" "$app"
    codesign --verify --deep --strict "$app"
    ditto -c -k --keepParent "$app" "$out/RustDesk-Mac.zip"
    ;;
  test)
    cargo --config "$config" test --locked --release --lib --features "$features" forwarded_microphone
    ;;
  loopback)
    cargo --config "$config" test --locked --release --lib --features "$features" \
      client::forwarded_microphone::tests::microphone_blackhole_opus_loopback -- --ignored --exact
    ;;
  *) exit 2 ;;
esac
