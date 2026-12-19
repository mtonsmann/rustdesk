# Building and testing the iPad audio fork

[Setup and first call](ipad-audio.md) · [Apple workflow](../.github/workflows/ipad-audio.yml) · [Build scripts](../scripts/ipad-audio)

## Reproduce a build

Use a clean checkout of the fork's `ipad-audio` branch with submodules. The macOS and iOS jobs use different Flutter versions and generated bindings. Run each in a separate checkout.

```sh
git clone --branch ipad-audio --recurse-submodules https://github.com/mtonsmann/rustdesk.git
cd rustdesk
git push origin HEAD:refs/heads/ipad-audio-check/all
```

The last command requires write access to the fork and an enabled **iPad audio** workflow. It starts a build for that temporary branch. Use `mac`, `ios`, `simulator`, `capture` or `widgets` in place of `all` to select a job. Remove your temporary branch after testing. GitHub also supports **Run workflow** when the workflow exists on the default branch.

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

- A capable Mac advertises `forwarded_microphone = 1` in desktop peer info. The [1.2.3 client](https://github.com/rustdesk/rustdesk/blob/1.2.3/flutter/lib/models/model.dart#L593-L600) accepts additional JSON keys and [1.4.6](https://github.com/rustdesk/rustdesk/blob/1.4.6/src/client/io_loop.rs#L2034-L2052) reads only the properties it knows. Older hosts omit the capability, so newer iPads send no microphone messages.
- A local tap sends a fresh request ID in protocol field 41001. The Mac requires a normally authenticated remote desktop, control and audio permissions, host opt-in, an eligible transport, System Sound, no active voice call and an exclusive virtual output. The Mac acknowledges only after a Core Audio callback runs.
- Only the matching acknowledgement can start the iPad's microphone permission request and engine. The iPad selects the first microphone channel to exclude echo references, converts to 48 kHz mono and sends 20 ms Opus frames over the existing desktop stream. The Mac decodes them to both BlackHole channels. A bounded queue and 60 ms startup buffer absorb irregular tap delivery.
- Tapping Stop invalidates the capture request before the network queue drains. A write already in flight or samples already rendered can finish. New callbacks cannot restart the request. A missing signal, revoked permission or changed audio route ends sharing. Mac voice calls and virtual microphone sessions cannot use the same input at once.
- The iPad can still mute return sound independently. No new port, separate relay or public microphone endpoint is added. The forwarding code keeps audio in memory.

## Tests and limits

- `flutter test test/forwarded_microphone_test.dart` checks the mobile button, persistent stop control, host error and direct-IP consent across reconnects.
- `bash scripts/ipad-audio/test-capture/run.sh --converter-only` runs the Swift converter on generated audio without opening an input device. The simulator probe adds a 660 Hz input and separate 1,200 Hz playback, checks for leakage and verifies that playback continues after sharing stops. The hosted simulator uses BlackHole for input and Null Audio Device for output. The runner's output-only Apple device also routed Simulator audio to the virtual input in testing.
- `scripts/ipad-audio/mac.sh test` runs Rust codec, protocol, routing and exclusivity tests. The explicit `loopback` target requires a dedicated BlackHole 2ch input at 48 kHz, a separate output and recording permission. It writes a synthetic tone only to that named device and checks for silence after stop.
- The disposable Mac job exercises ordinary password login on loopback with throwaway credentials, an official checksum-pinned 1.4.6 app, denial before opt-in and actual tone delivery after opt-in. `ci-audio.sh` and the peer runner are for disposable hosted machines only.
- Simulator output callbacks establish that rendering continues. A physical iPad, Bluetooth routes, WAN conditions, the Mac screen and system audio permissions, and final voice recognition in Skydive need a separate hands-on check. Follow the [first-call checklist](ipad-audio.md#connect-and-speak).

## What the audio measurements show

These tests used synthetic speech and tones. No user recordings or real account sessions were required. The hosted Apple jobs used the `macos-26-arm64` image `20261215.0569.1` and Xcode 26.6. The [device archive](https://github.com/mtonsmann/rustdesk/actions/runs/50465569551/job/155716669885) from [ce131130](https://github.com/mtonsmann/rustdesk/commit/ce13113032c67caeb1d122abf7a733a50b596b2b) is version 1.5.5, build 16. The app and its 20 embedded frameworks target physical iOS and declare matching minimum versions. Flutter flagged the upstream transparent launch image as a placeholder. Apple signing, validation and distribution are separate steps.

| Check | Result | Limit |
| --- | --- | --- |
| [iPad simulator capture](https://github.com/mtonsmann/rustdesk/actions/runs/50465569551/job/155716669863) | iOS 26.5 on a simulated 12.9-inch iPad Pro captured 660 Hz. The simultaneous 1,200 Hz playback component measured below 0.0001. RemoteIO rendered 28,421 frames during capture and 50,712 after stop. | Separate virtual devices. The simulator does not model physical speaker feedback. |
| [Mobile controls](https://github.com/mtonsmann/rustdesk/actions/runs/50465569551/job/155716669883) | All four Flutter tests passed, including cancellation while pending, Stop with the toolbar hidden, host refusal and fresh confirmation on reconnect. | Widget tests use a test binding. |
| [Paired iPad and Mac](https://github.com/mtonsmann/rustdesk/actions/runs/50467877925/job/155722016176) | XCTest connected the [simulator app](https://github.com/mtonsmann/rustdesk/actions/runs/50460096954) to the [Mac app](https://github.com/mtonsmann/rustdesk/actions/runs/50462681527), received video, tapped Share, confirmed and tapped Stop. Only the left input channel had a 660 Hz source. The right channel went from silence to 0.04005 at 660 Hz and back to silence for 2.25 seconds while the source continued. | Both apps ran on one disposable Mac. The first returned tone demonstrates delivery. The shared device means later echoes cannot establish call quality. |
| [Final Mac build](https://github.com/mtonsmann/rustdesk/actions/runs/50467204882/job/155721735785) | [2baf3053](https://github.com/mtonsmann/rustdesk/commit/2baf305341f99aed86abae4b504f1f4dc2b9a310) passed five unit tests, a BlackHole loopback test and four authenticated peer cases. Official 1.4.6 worked as client and host. The fork rejected microphone requests by default, then delivered a 1 kHz tone after opt-in and went silent on Stop. | Disposable accounts on loopback. The [test runner](../scripts/ipad-audio/test-peer/run.py) pins the official disk image and uses a generated source. The Mac commit only narrowed visibility of its checkbox. |
| [Older Mac client](https://github.com/mtonsmann/rustdesk/actions/runs/50466327826/job/155717200619) | The unmodified Apple Silicon 1.2.3 client authenticated to the [fork host](https://github.com/mtonsmann/rustdesk/actions/runs/50462681527) and saved Mac peer information. The [official disk image](https://github.com/rustdesk/rustdesk/releases/download/1.2.3/rustdesk-1.2.3-aarch64.dmg) had SHA-256 `647bc014238086d7a73a3d8f1543a1a559b5240f1796e1311a2142be0b57152e`. | Login and capability compatibility on loopback. A stock client cannot forward its microphone. |
| Speech through the virtual device | The Swift tap converted 8.74 seconds of speech at 22.05 and 48 kHz. Each sample went through 438 Opus packets, RustDesk serialization and the Mac output worker. BlackHole readback had zero clipped samples, no silent intervals across 345 active 20 ms frames and silence in the last 100 ms after stop. | Local test with an in-memory transport. One frame of the 22.05 kHz sample missed the strict waveform match. All 345 matched at 48 kHz. |
| Speech recognition | Apple's local English recognizer recovered the same 23 words from the original and both decoded samples. | Tested decoded PCM before the virtual device. Skydive was not invoked. |
| Return audio isolation | In three trials, ScreenCaptureKit received tones from two test apps. Enabling self-exclusion dropped the host's 1,200 Hz signal from 0.025 to below 0.000001 while preserving the other app's 660 Hz signal at 0.025. | Controlled app filter on the Mac, independent of iPad playback. Physical speakers can still cause acoustic echo. |
| Network stalls | A 20-frame decoded buffer avoided overwrites across 2,880 modeled callback schedules with 100–180 ms stalls. The initial playback delay remains 60 ms. | The model starts after the bounded packet queue. Delayed or dropped packets can still introduce gaps. |
| Direct connection checks | The transport check recognized both live IPv4 and IPv6 tunnel addresses on a test Mac. It rejected sample LAN, public IP and hostname-only destinations for an unsecured stream. | Address checks only. This did not open a network connection or establish the iPad's route. |

## Existing files and runtime behavior affected

| Existing file or group | Scope |
| --- | --- |
| `README.md` | Point readers to this branch and distinguish the fork's builds from the upstream downloads. |
| `libs/base/protos/message.proto` and `libs/base/src/config/keys.rs` | Add one negotiated message and one default-off host preference. Existing tags and audio frames are unchanged. |
| `src/lib.rs`, `src/client.rs` and `src/client/io_loop.rs` | Expose the target-specific modules, dispatch iOS microphone events and close the request with its session. |
| `src/ui_session_interface.rs` and `src/flutter.rs` | Forward iOS start and stop through the existing binding, interrupt capture synchronously and report status to Flutter. |
| `src/server/connection.rs` | Advertise the capability to desktop peers, dispatch packets after login, check liveness, release the sink on disconnect and exclude voice calls during forwarding. |
| `src/common.rs` | Use separate app names before RustDesk loads settings or creates IPC sockets. Give fresh Mac profiles a random ID so the two apps on one Mac avoid registering the same hardware-derived ID. Match each platform's URL scheme and keep stock release checks out of the fork. |
| `flutter/lib/models/model.dart`, `flutter/lib/mobile/pages/remote_page.dart` | Handle live state, direct-IP confirmation, permission and connection changes, the mic action and the persistent stop control. |
| `flutter/lib/desktop/pages/desktop_setting_page.dart` and `src/lang/*.rs` | Show the Mac opt-in only in the audio host and add the labels and prompts. Existing translations are untouched. |
| `flutter/ios/Runner.xcodeproj/project.pbxproj`, `Runner/Runner-Bridging-Header.h`, `Runner/Info.plist`, `Runner/Runner.entitlements` and `flutter/ios/exportOptions.plist` | Link the capture and privacy resources, select the correct device or simulator library, isolate app identity, explain permissions and prepare internal distribution without upstream signing entitlements. |
| Build-time edits in clean CI checkouts | Apply the upstream Mac Flutter compatibility patches, use a separate app name and URL scheme, and select iOS plugins with their own [privacy manifests](https://developer.apple.com/support/third-party-SDK-requirements/). The iOS plugin patch leaves other platforms' locks intact. |
