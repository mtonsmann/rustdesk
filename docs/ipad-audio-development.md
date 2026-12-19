# Building and testing the iPad audio fork

[Setup and first call](ipad-audio.md) · [Apple workflow](../.github/workflows/ipad-audio.yml) · [Build scripts](../scripts/ipad-audio)

## Reproduce a build

Use a clean checkout of the fork's `ipad-audio` branch with submodules. The macOS and iOS jobs use different Flutter versions and generated bindings. Run each in a separate checkout.

```sh
git clone --branch ipad-audio --recurse-submodules https://github.com/mtonsmann/rustdesk.git
cd rustdesk
git push origin HEAD:refs/heads/ipad-audio-check/all
```

The last command requires write access to the fork. It starts a build for that temporary branch. Use `mac`, `ios`, `simulator`, `capture` or `widgets` in place of `all` to select a job. Remove your temporary branch after testing. GitHub also supports **Run workflow** when the workflow exists on the default branch.

The workflow calls the project's [standard bridge job](../.github/workflows/bridge.yml) for the matching generated sources. No changes to the generated bridge or `flutter_ffi.rs` are required. The [workflow](../.github/workflows/ipad-audio.yml) contains the complete dependency setup for an Apple Silicon macOS 26 runner, including pinned Rust, Flutter and vcpkg versions. For a local build, download that run's `bridge-artifact` for iOS or `bridge-artifact-flutter-3.44` for macOS into the checkout first. Apply the same platform patches as the workflow before resolving packages. Use the matching build script after dependency setup.

| Artifact | Contents and use |
| --- | --- |
| `rustdesk-mac` | `RustDesk-Mac.zip` contains a separate, locally ad hoc signed `RustDeskAudio.app` for Apple Silicon. No Apple Developer ID or notarization is included. |
| `rustdesk-ios` | `RustDesk-iPad-unsigned.zip` contains `Runner.xcarchive` for a physical device. Apple signing is still needed. |
| `rustdesk-simulator` | A debug app for an Apple Silicon iPad simulator and a launch screenshot. Simulator builds use software video decoding. The physical build keeps hardware video decoding. |

The host build uses [the CPAL revision pinned by RustDesk](https://github.com/rustdesk-org/cpal/blob/3361bd6aa877e110f6df6cd98dc7c7f6427cb79b/src/host/screencapturekit/mod.rs#L214). The build copies that revision into a private build directory and enables [excludesCurrentProcessAudio](https://developer.apple.com/documentation/screencapturekit/scstreamconfiguration/excludescurrentprocessaudio) to keep its own microphone output out of the return stream. It checks Cargo's selected source before enabling the capability. This follows the audio isolation finding in [Remote Display #37](https://github.com/p-aq/remotedisplay/pull/37). A generic upstream build lacks that protection, so it does not offer the host capability.

## Install on a remote iPad

The bundle identifier in this fork is `io.github.mtonsmann.rustdesk.audio`. Use a distinct identifier for another team. A VPN provides network connectivity. Apple requires a signed distribution route.

1. For [internal TestFlight](https://developer.apple.com/documentation/xcode/distributing-your-app-for-beta-testing-and-releases/), use a paid Apple Developer team with an app identifier, App Store Connect record and matching signing credentials. Keep certificates, profiles, account tokens and signed builds off public runners.
2. Validate the archive contents on the signing Mac with `python3 scripts/ipad-audio/privacy/verify.py Runner.xcarchive/Products/Applications/Runner.app`. Review the app's data practices and [export compliance](https://developer.apple.com/help/app-store-connect/manage-app-information/overview-of-export-compliance/) for that team before upload. The fork leaves Apple's encryption questionnaire for the distributing team to answer. Apple reviews the uploaded build separately.
3. Open the archive in Xcode Organizer and select the correct team. If Xcode requires a signed archive, build the device target in `flutter/ios/Runner.xcworkspace` with the same dependencies and the team's signing configuration, then **Product → Archive**. Select **Distribute App → TestFlight Internal Only**. For command-line export, add the team's `teamID` to a local copy of the [export options](../flutter/ios/exportOptions.plist) and use the copy with `xcodebuild -exportArchive`. The options export locally for internal testing. Keep the team-specific copy outside the checkout.
4. After processing, [add the build to an internal testing group](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers/). Install TestFlight on the iPad and accept the invitation with the corresponding Apple account. This route works without pairing the iPad with Xcode. Builds expire after 90 days.
5. [Ad hoc distribution](https://developer.apple.com/help/account/provisioning-profiles/create-an-ad-hoc-provisioning-profile/) is an alternative for a device whose UDID is registered and included in a distribution profile.

## How the feature works

The [open microphone PR #16474](https://github.com/rustdesk/rustdesk/pull/16474) suggested a separate channel and explicit virtual output. It lacks an iOS sender and its proposed field 34 is now occupied by `OSLogin`. [#17243](https://github.com/rustdesk/rustdesk/pull/17243), [#17210](https://github.com/rustdesk/rustdesk/pull/17210) and [#16965](https://github.com/rustdesk/rustdesk/pull/16965) target other platform combinations. The fork starts from [upstream e52d5a3c](https://github.com/rustdesk/rustdesk/commit/e52d5a3c74c51fd0bd2862835576f529fb366940) and keeps the existing [iOS playback](https://github.com/rustdesk/rustdesk/pull/10235) and [macOS system audio](https://github.com/rustdesk/rustdesk/pull/10025) paths.

- A capable Mac advertises `forwarded_microphone = 1` in desktop peer info. Older clients ignore this extra JSON key. Older hosts omit it, so newer iPads send no microphone messages.
- A local tap sends a fresh request ID in protocol field 41001. The Mac requires a normally authenticated remote desktop, control and audio permissions, host opt-in, an eligible transport, System Sound, no active voice call and an exclusive virtual output. The Mac acknowledges only after a Core Audio callback runs.
- Only the matching acknowledgement can start the iPad's microphone permission request and engine. The iPad selects the first microphone channel to exclude echo references, converts to 48 kHz mono and sends 20 ms Opus frames over the existing desktop stream. The Mac decodes them to both BlackHole channels. A bounded queue and 60 ms startup buffer absorb irregular tap delivery.
- Tapping Stop invalidates the capture request before the network queue drains. A write already in flight or samples already rendered can finish. New callbacks cannot restart the request. A missing signal, revoked permission or changed audio route ends sharing. Mac voice calls and virtual microphone sessions cannot use the same input at once.
- The iPad can still mute return sound independently. No new port, separate relay or public microphone endpoint is added. The forwarding code keeps audio in memory.

## Tests and limits

- `flutter test test/forwarded_microphone_test.dart` checks the mobile button, persistent stop control, host error and direct-IP consent across reconnects.
- `bash scripts/ipad-audio/test-capture/run.sh --converter-only` runs the Swift converter on generated audio without opening an input device. The simulator probe adds a 660 Hz input and separate 1,200 Hz playback, checks for leakage and verifies that playback continues after sharing stops.
- `scripts/ipad-audio/mac.sh test` runs Rust codec, protocol, routing and exclusivity tests. The explicit `loopback` target requires a dedicated BlackHole 2ch input at 48 kHz, a separate output and recording permission. It writes a synthetic tone only to that named device and checks for silence after stop.
- The disposable Mac job exercises ordinary password login on loopback with throwaway credentials, an official checksum-pinned 1.4.6 app, denial before opt-in and actual tone delivery after opt-in. `ci-audio.sh` and the peer runner are for disposable hosted machines only.
- Simulator output callbacks establish that rendering continues. A physical iPad, Bluetooth routes, WAN conditions, the Mac screen and system audio permissions, and final voice recognition in Skydive need a separate hands-on check. Follow the [first-call checklist](ipad-audio.md#connect-and-speak).

## Existing files and runtime behavior affected

| Existing file or group | Scope |
| --- | --- |
| `libs/base/protos/message.proto` and `libs/base/src/config/keys.rs` | Add one negotiated message and one default-off host preference. Existing tags and audio frames are unchanged. |
| `src/lib.rs`, `src/client.rs` and `src/client/io_loop.rs` | Expose the target-specific modules, dispatch iOS microphone events and close the request with its session. |
| `src/ui_session_interface.rs` and `src/flutter.rs` | Forward iOS start and stop through the existing binding, interrupt capture synchronously and report status to Flutter. |
| `src/server/connection.rs` | Advertise the capability to desktop peers, dispatch packets after login, check liveness, release the sink on disconnect and exclude voice calls during forwarding. |
| `src/common.rs` | Use separate app names before RustDesk loads settings or creates IPC sockets. Give fresh Mac profiles a random ID so the two apps on one Mac avoid registering the same hardware-derived ID. Match each platform's URL scheme and keep stock release checks out of the fork. |
| `flutter/lib/models/model.dart`, `flutter/lib/mobile/pages/remote_page.dart` | Handle live state, direct-IP confirmation, permission and connection changes, the mic action and the persistent stop control. |
| `flutter/lib/desktop/pages/desktop_setting_page.dart` and `src/lang/*.rs` | Add the Mac opt-in and localized keys. Existing translations are untouched. |
| `flutter/ios/Runner.xcodeproj/project.pbxproj`, `Runner/Runner-Bridging-Header.h`, `Runner/Info.plist`, `Runner/Runner.entitlements` and `flutter/ios/exportOptions.plist` | Link the capture and privacy resources, select the correct device or simulator library, isolate app identity, explain permissions and prepare internal distribution without upstream signing entitlements. |
| Build-time edits in clean CI checkouts | Apply the upstream Mac Flutter compatibility patches, use a separate app name and URL scheme, and select iOS plugins with their own [privacy manifests](https://developer.apple.com/support/third-party-SDK-requirements/). The iOS plugin patch leaves other platforms' locks intact. |
