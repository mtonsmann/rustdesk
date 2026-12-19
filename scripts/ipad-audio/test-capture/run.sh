#!/usr/bin/env bash
# Pass --converter-only on a Mac, or a disposable iPad simulator UDID on an
# Apple Silicon runner with BlackHole 2ch already selected as the host input.
set -euo pipefail
cd "$(dirname "$0")"
device=${1:?Expected --converter-only or a disposable simulator UDID}
runner=../../../flutter/ios/Runner
tmp=$(mktemp -d)
trap 'if [[ -n "${tone:-}" ]]; then kill "$tone" 2>/dev/null || true; fi; rm -rf "$tmp"' EXIT

# Run the production tap on synthetic PCM without opening any input device.
cat Tone.swift > "$tmp/main.swift"
sed -n '/^private func microphoneTap/,$p' "$runner/ForwardedMicrophone.swift" >> "$tmp/main.swift"
xcrun --sdk macosx swiftc -O "$tmp/main.swift" -o "$tmp/tone"
"$tmp/tone"
if [[ "$device" == --converter-only ]]; then exit 0; fi

bundle=org.rustdesk.tests.capture
app="$tmp/Capture.app"
mkdir "$app"
python3 - "$app/Info.plist" "$bundle" <<'PY'
import plistlib, sys
with open(sys.argv[1], "wb") as output:
    plistlib.dump(dict(CFBundleIdentifier=sys.argv[2], CFBundleName="Capture",
        CFBundleExecutable="Capture", CFBundlePackageType="APPL", CFBundleVersion="1",
        MinimumOSVersion="15.0", UIDeviceFamily=[2], UILaunchScreen={},
        NSMicrophoneUsageDescription="Test microphone forwarding with a synthetic tone."), output)
PY
{
  echo '#include <stdint.h>'
  grep '^void rd_ipad_mic_' "$runner/Runner-Bridging-Header.h"
  echo 'int32_t start_playback(void); uint64_t playback_frames(void);'
  echo 'void mute_playback_tone(void);'
} > "$tmp/Callbacks.h"
xcrun --sdk iphonesimulator clang -target arm64-apple-ios15.0-simulator -O2 -c Playback.c -o "$tmp/Playback.o"
xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios15.0-simulator -parse-as-library \
  -import-objc-header "$tmp/Callbacks.h" "$runner/ForwardedMicrophone.swift" Capture.swift \
  "$tmp/Playback.o" -framework AudioToolbox -o "$app/Capture"

[[ $(SwitchAudioSource -c -t input) == 'BlackHole 2ch' ]] || {
  echo 'Select BlackHole 2ch as the test runner input before booting the simulator.' >&2
  exit 1
}
uid=$(SwitchAudioSource -c -t input -f json | python3 -c 'import json,sys; print(json.load(sys.stdin)["uid"])')
output=$(SwitchAudioSource -c -t output)
echo "Playing 1,200 Hz through $output while recording 660 Hz from BlackHole 2ch"
[[ "$output" != 'BlackHole 2ch' ]]
xcrun simctl bootstatus "$device" -b
xcrun simctl install "$device" "$app"
xcrun simctl privacy "$device" grant microphone "$bundle"
result="$(xcrun simctl get_app_container "$device" "$bundle" data)/tmp/capture.txt"
rm -f "$result"
"$tmp/tone" "$uid" &
tone=$!
xcrun simctl launch "$device" "$bundle"
echo "Host routes after launch: $(SwitchAudioSource -c -t input) → $(SwitchAudioSource -c -t output)"
for _ in {1..30}; do
  kill -0 "$tone" || { echo 'Host microphone source ended early' >&2; exit 1; }
  if [[ -s "$result" ]]; then
    cat "$result"
    [[ $(SwitchAudioSource -c -t input) == 'BlackHole 2ch' && $(SwitchAudioSource -c -t output) == "$output" ]]
    grep -q '^PASS' "$result"
    exit 0
  fi
  sleep 1
done
echo 'Timed out waiting for the iPad microphone test.' >&2
exit 1
