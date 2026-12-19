#!/usr/bin/env bash
# Disposable GitHub-hosted macOS runner only. Never reset a user's audio service.
set -euo pipefail
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted && ${RUNNER_OS:-} == macOS ]]
pkg="$RUNNER_TEMP/BlackHole.pkg"
curl --fail --silent --show-error --location --proto '=https' \
  https://existential.audio/downloads/BlackHole2ch-0.7.1.pkg -o "$pkg"
echo "57b540f27a3e29c37e310e01bee0fdfab76733087e47f997ef9dccf851400dcf  $pkg" | shasum -a 256 -c -
pkgutil --check-signature "$pkg"
brew install switchaudio-osx
sudo installer -pkg "$pkg" -target /
sudo killall coreaudiod
for _ in {1..15}; do
  if SwitchAudioSource -a -t input | grep -qx 'BlackHole 2ch'; then break; fi
  sleep 1
done
SwitchAudioSource -s 'BlackHole 2ch' -t input
test "$(SwitchAudioSource -c -t input)" = 'BlackHole 2ch'
test "$(SwitchAudioSource -c -t output)" != 'BlackHole 2ch'
system_profiler SPAudioDataType
