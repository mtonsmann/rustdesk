# Use an iPad microphone on a remote Mac

This fork adds one optional audio channel to a RustDesk desktop session. You can speak into an iPad, see the Mac desktop and hear sound from Mac apps. The Mac receives your voice through a virtual input. Use it with Skydive, a recording app or another app that accepts a microphone.

Both ends need the fork for microphone sharing. Stock RustDesk still works for ordinary desktop sessions. There is no extra streaming service.

## Set up the Mac

1. Keep a working way back into the Mac. The fork's Apple Silicon build is **RustDeskAudio.app**, with its own app identity, settings and permissions. Leave the stock RustDesk app and service in place. Only use a build whose origin you trust. Open the fork in the signed-in user's session. Follow the Mac prompts to allow screen and system audio recording and Accessibility for the new app. Keep the original connection open if macOS asks you to quit and reopen the fork.
2. Install [BlackHole 2ch](https://github.com/ExistentialAudio/BlackHole) on this Mac. Use the signed 2-channel installer or `brew install --cask blackhole-2ch`. A driver installation can interrupt audio. Check the result with `system_profiler SPAudioDataType`. If the driver has appeared, a further restart is unnecessary for this test.
3. In **System Settings → Sound**, [select BlackHole 2ch for input](https://support.apple.com/guide/mac-help/change-the-sound-input-settings-mchlp2567/mac). Keep speakers or headphones as the Mac output. Check for 48,000 Hz on BlackHole in Audio MIDI Setup. Avoid a multi-output route that includes BlackHole.
4. In **RustDeskAudio → Settings → General → Audio Input Device**, keep **System Sound** selected and turn on **Allow remote microphone input**. The host must permit keyboard control and audio. End any RustDesk voice calls first.
5. Keep the fork running. Connect to the ID shown in **RustDeskAudio** using ordinary RustDesk authentication. A fresh install has its own settings. Test a new connection while your fallback connection is available.

**Anyone authorized to control this Mac with audio access can request the microphone while the Mac option is on.** Any Mac app listening to BlackHole can hear forwarded speech. Turn off the option when you no longer need it. The iPad never starts recording solely because a Mac sends a message.

## Connect and speak

1. Install the signed **RustDesk Audio** client on iPad. Use headphones for your first test. Leave the session's **Mute** setting off and disable iPad Silent Mode for playback outside microphone sharing.
2. Use an encrypted RustDesk connection. For direct IP over [Tailscale](https://tailscale.com/docs/concepts/tailscale-ip-addresses), make sure both devices are connected to the intended tailnet. If you already use direct access, enter the Mac's numeric Tailscale IP and configured port. Give the fork a distinct port if another RustDesk app listens on the standard port. Avoid exposing a direct listener to the internet.
3. Direct IP has no RustDesk transport encryption. Confirm the address and **Continue** only when the VPN is connected to the intended Mac. Both endpoints check for tunnel addresses. This check cannot identify the VPN provider or verify tailnet membership. Plain LAN, public IP and hostname-only direct connections cannot carry the microphone.
4. In the remote toolbar or **More**, choose **Share microphone with Mac**. Grant microphone access on iPad. Amber means the request is pending and can be cancelled. Red means audio has started leaving the iPad. The **Stop sharing mic** button stays visible when the toolbar hides.
5. On the Mac, watch the input meter under **System Settings → Sound → Input** as you speak. Play a short sound in another Mac app and listen on iPad. Only proceed when both directions work.
6. For [Skydive](https://help.openai.com/en/articles/20001745-using-skydive-on-mac-and-windows), use the ChatGPT desktop app on macOS 26 or later. Open **Skydive** from the sidebar. Follow its screen and control prompts. Allow **Skydive** under **Privacy & Security → Microphone** and unmute it. Say something harmless like “What app is open?” and watch for the response. Skydive can reply in text. The return channel plays sounds that the Mac actually produces.
7. Tap **Stop sharing mic** when finished. Mute or quit Skydive separately to end background listening. Closing its window can leave it running. The iPad also stops sharing on backgrounding, interruption, route loss or disconnect. Reconnecting requires a fresh tap.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| No mic action | Use both fork builds and a desktop session. Confirm that you connected to the new host and granted control and audio. |
| Host refuses the request | Check the opt-in, 48 kHz input, separate output, System Sound, and other sessions using voice or the virtual input. |
| Meter moves but Skydive hears nothing | Check the Skydive microphone permission and mute state. Reopen the app if it selected a previous input. |
| Echo or only your own voice returns | Keep the Mac's output on speakers or headphones and RustDeskAudio on System Sound. Disconnect other software monitoring BlackHole. |
| No return audio | Check Mac screen and system audio recording permission, iPad Silent Mode, volume, Bluetooth routing and the remote session's Mute setting. |
| iPad cannot reach the Mac | Confirm the iPad's own VPN connection. Check the target device and port. An encrypted RustDesk ID session can also use the normal relay. |

To roll back, stop sharing, turn off the Mac opt-in, quit the fork and restore the previous sound input. Keep the virtual driver if other apps use it. The driver's [uninstall instructions](https://github.com/ExistentialAudio/BlackHole#uninstallation-instructions) are separate.

See [builds, distribution and verification](ipad-audio-development.md) for the signing process and the limits of the tests.
