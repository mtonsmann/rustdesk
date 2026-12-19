#!/usr/bin/env bash
# Run from a prepared checkout on an Apple Silicon Mac with an iPad runtime.
set -euo pipefail
cd "$(dirname "$0")/../.."
: "${VCPKG_ROOT:?Set VCPKG_ROOT to the bootstrapped RustDesk vcpkg checkout}"

out="$PWD/build/ipad-audio"
deps="$out/sim-vcpkg"
target=aarch64-apple-ios-sim
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
export IPHONEOS_DEPLOYMENT_TARGET=15.0

# magnum-opus and scrap both look for installed/arm64-ios. Shadow that
# triplet only inside this build tree, keeping real-device libraries separate.
mkdir -p "$deps"/{ports,triplets}
cp -R res/vcpkg/{aom,libvpx,libyuv,opus} "$deps/ports/"
patch -d "$deps/ports/libvpx" -p0 < scripts/ipad-audio/simulator-libvpx.patch
cat "$VCPKG_ROOT/triplets/community/arm64-ios-simulator.cmake" > "$deps/triplets/arm64-ios.cmake"
cat >> "$deps/triplets/arm64-ios.cmake" <<'EOF'

set(VCPKG_OSX_DEPLOYMENT_TARGET "15.0")
set(VCPKG_BUILD_TYPE release)
# Match libsodium's Apple simulator build. Identical --host and --build
# make Autoconf try to execute an iOS binary on the macOS runner.
set(VCPKG_MAKE_BUILD_TRIPLET "--host=aarch64-apple-darwin23")
EOF
# No device-only FFmpeg/hwcodec in the simulator.
echo '{"dependencies":["aom","libvpx","libyuv","opus","libsodium"]}' > "$deps/vcpkg.json"
"$VCPKG_ROOT/vcpkg" install --triplet=arm64-ios --x-manifest-root="$deps" \
  --overlay-triplets="$deps/triplets" --overlay-ports="$deps/ports" \
  --x-install-root="$deps/installed" --clean-buildtrees-after-build

# libsodium-sys 0.2.7 cannot build for apple-ios-sim. Only override it for
# that target, since the Rust build scripts also link the native macOS copy.
cat > "$deps/sodium.toml" <<EOF
[target.aarch64-apple-ios-sim.sodium]
rustc-link-lib = ["static=sodium"]
rustc-link-search = ["native=$deps/installed/arm64-ios/lib"]
EOF
VCPKG_ROOT="$deps" VCPKG_INSTALLED_ROOT="$deps/installed" \
  BINDGEN_EXTRA_CLANG_ARGS_aarch64_apple_ios_sim="--target=arm64-apple-ios15.0-simulator -isysroot '$sdk'" \
  CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 \
  cargo rustc --config "$deps/sodium.toml" --locked --release --lib \
    --crate-type staticlib --features flutter --target "$target"

# Flutter's generic iOS Simulator destination can also request x86_64.
echo 'ARCHS[sdk=iphonesimulator*] = arm64' > "$deps/simulator.xcconfig"
(cd flutter && XCODE_XCCONFIG_FILE="$deps/simulator.xcconfig" \
  flutter build ios --debug --simulator --no-pub)
app="$PWD/flutter/build/ios/iphonesimulator/Runner.app"
bundle=$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")
plutil -extract NSMicrophoneUsageDescription raw "$app/Info.plist"
if [[ ${GITHUB_ACTIONS:-} == true ]]; then
  ditto -c -k --keepParent "$app" "$out/RustDesk-iPad-simulator.zip"
fi

# A dedicated simulator keeps test screenshots free of existing peers.
device=$(xcrun simctl create 'RustDesk audio test' 'iPad Pro (12.9-inch) (5th generation)')
trap 'xcrun simctl delete "$device"' EXIT
xcrun simctl bootstatus "$device" -b
xcrun simctl install "$device" "$app"
launch=$(xcrun simctl launch --stdout="$out/stdout.log" --stderr="$out/stderr.log" \
  "$device" "$bundle" -AppleLanguages '(en)' -AppleLocale en_US)
pid=${launch##*: }
[[ $pid =~ ^[0-9]+$ ]]
sleep 10
xcrun simctl io "$device" screenshot "$out/simulator.png"
kill -0 "$pid"
if grep -Eq 'Unhandled Exception|Failed to lookup symbol|\[ERROR:flutter/runtime/' "$out/stderr.log"; then
  echo 'Flutter failed during startup. See simulator stderr.' >&2
  exit 1
fi
echo 'iPad smoke test passed. Inspect build/ipad-audio/simulator.png for the connection screen.'
