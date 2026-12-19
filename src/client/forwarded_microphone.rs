//! Explicit virtual input and callback readiness adapted from kdani1's rustdesk/rustdesk#16474.

use super::{
    audio_playback::{AudioPlaybackConfig, AudioPlaybackWriter},
    AudioBuffer,
};
use cpal::{
    platform::{CoreAudioDevice, CoreAudioHost},
    traits::{DeviceTrait, HostTrait, StreamTrait},
    BufferSize, SampleRate, StreamConfig,
};
use hbb_common::{
    anyhow::Context,
    bail, log,
    tokio::{self, sync::oneshot},
    ResultType,
};
use magnum_opus::{Channels::Mono, Decoder};
use std::{
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc::{self, RecvTimeoutError, TrySendError},
        Arc, Mutex,
    },
    time::{Duration, Instant},
};

const DEVICE: &str = "BlackHole 2ch";
const RATE: u32 = 48_000;
const FRAME: usize = 960;
const MAX_PACKET: usize = 1_275;
// AVAudioEngine may deliver multiple 20 ms frames in each tap.
const PACKET_CAPACITY: usize = 12;
// An ordered stream can release several taps together after a network stall.
// Extra space for decoded frames does not delay the first write.
const PCM_CAPACITY: usize = 20;
const ROUTE_CHECK: Duration = Duration::from_secs(1);

pub(crate) struct MicrophoneSink {
    packets: mpsc::SyncSender<Vec<u8>>,
    active: Arc<AtomicBool>,
}

impl MicrophoneSink {
    pub(crate) async fn open() -> Result<Self, String> {
        let (packets, receiver) = mpsc::sync_channel(PACKET_CAPACITY);
        let (ready, started) = oneshot::channel();
        let sink = Self {
            packets,
            active: Arc::new(AtomicBool::new(true)),
        };
        let active = sink.active.clone();
        // CPAL's CoreAudio stream must stay on its owner thread.
        std::thread::Builder::new()
            .name("forwarded-mic".into())
            .spawn(move || {
                let mut ready = Some(ready);
                let result = play(&active, receiver, &mut ready);
                active.store(false, Ordering::Release);
                if let Err(error) = result {
                    if let Some(tx) = ready {
                        if tx.send(Err(format!("{error:#}"))).is_err() {
                            log::trace!("Microphone request cancelled during startup");
                        }
                    } else {
                        log::trace!("Microphone output stopped: {error:#}");
                    }
                }
            })
            .map_err(|e| format!("Cannot start BlackHole worker: {e}"))?;
        tokio::time::timeout(Duration::from_secs(3), started)
            .await
            .map_err(|_| "BlackHole 2ch output did not start")?
            .map_err(|_| "BlackHole 2ch worker stopped")??;
        Ok(sink)
    }

    pub(crate) fn send(&self, opus: &[u8]) -> Result<(), String> {
        if opus.is_empty() || opus.len() > MAX_PACKET {
            return Err("Invalid microphone packet".into());
        }
        if !self.is_alive() {
            return Err("Check the BlackHole 2ch input on the Mac".into());
        }
        match self.packets.try_send(opus.to_vec()) {
            // Never stall the desktop connection on congested audio.
            Ok(()) => Ok(()),
            Err(TrySendError::Full(_)) => {
                log::trace!("Dropping microphone packet while BlackHole output is busy");
                Ok(())
            }
            Err(TrySendError::Disconnected(_)) => Err("BlackHole 2ch worker stopped".into()),
        }
    }

    pub(crate) fn is_alive(&self) -> bool {
        self.active.load(Ordering::Acquire)
    }
}

impl Drop for MicrophoneSink {
    fn drop(&mut self) {
        self.active.store(false, Ordering::Release);
    }
}

fn route(host: &CoreAudioHost) -> ResultType<(CoreAudioDevice, CoreAudioDevice)> {
    // Even a default *input* opens DefaultOutput in CPAL. Only an enumerated device
    // opens a pinned HAL output that cannot follow the default back to speakers.
    let mut matches = host
        .devices()?
        .filter(|d| matches!(d.name().as_deref(), Ok(DEVICE)));
    let device = matches.next().context("Install BlackHole 2ch on the Mac")?;
    if matches.next().is_some() {
        bail!("More than one audio device is named BlackHole 2ch");
    }
    let input = host.default_input_device().context("No Mac audio input")?;
    if input.name()? != DEVICE {
        bail!("Select BlackHole 2ch as the Mac sound input");
    }
    if !host.default_output_device().is_some_and(|d| d != input) {
        bail!("Select speakers or headphones as the Mac sound output");
    }
    Ok((device, input))
}

fn decode(decoder: &mut Decoder, packet: &[u8]) -> ResultType<[f32; FRAME * 2]> {
    let mut mono = [0.0; FRAME];
    if decoder.decode_float(packet, &mut mono, false)? != FRAME {
        bail!("Expected a 20 ms microphone frame");
    }
    Ok(std::array::from_fn(|i| mono[i / 2]))
}

fn playback() -> ResultType<(AudioBuffer, AudioPlaybackWriter)> {
    let pcm = AudioBuffer(
        Arc::new(Mutex::new(ringbuf::HeapRb::new(FRAME * 2 * PCM_CAPACITY))),
        RATE as usize * 2,
        [0; 30],
        Default::default(),
    );
    let writer = AudioPlaybackWriter::new(
        AudioPlaybackConfig {
            sample_rate: RATE,
            channels: 2,
        },
        pcm.0.clone(),
        pcm.3.clone(),
    )?;
    Ok((pcm, writer))
}

fn play(
    active: &Arc<AtomicBool>,
    packets: mpsc::Receiver<Vec<u8>>,
    ready: &mut Option<oneshot::Sender<Result<(), String>>>,
) -> ResultType<()> {
    let host = CoreAudioHost::new()?;
    let (device, input) = route(&host)?;
    // Querying CPAL's default output configuration opens an input AudioUnit.
    // Use BlackHole's stock format without opening a Mac microphone.
    let config = StreamConfig {
        channels: 2,
        sample_rate: SampleRate(RATE),
        buffer_size: BufferSize::Default,
    };
    let mut decoder = Decoder::new(RATE, Mono)?;
    let (pcm, mut writer) = playback()?;
    let status = writer.status.clone();
    let running = active.clone();
    let on_failure = active.clone();
    let stream = device
        .build_output_stream(
            &config,
            move |output: &mut [f32], _| {
                if running.load(Ordering::Acquire) {
                    writer.write_output(output);
                } else {
                    output.fill(0.0);
                }
            },
            move |_| on_failure.store(false, Ordering::Release),
            None,
        )
        .context("Cannot open BlackHole 2ch. Check that Audio MIDI Setup uses 48 kHz")?;
    stream.play()?;
    let mut priming = true;
    let mut checked = Instant::now();
    while active.load(Ordering::Acquire) {
        if status.ready.load(Ordering::Acquire) {
            if let Some(tx) = ready.take() {
                if tx.send(Ok(())).is_err() {
                    return Ok(());
                }
            }
        }
        if checked.elapsed() >= ROUTE_CHECK {
            if !status.ready.swap(false, Ordering::AcqRel)
                || host.default_input_device().as_ref() != Some(&input)
                || !host.default_output_device().is_some_and(|d| d != input)
            {
                bail!("BlackHole 2ch stopped or the Mac audio route changed");
            }
            checked = Instant::now();
        }
        let packet = match packets.recv_timeout(Duration::from_millis(20)) {
            Ok(packet) => packet,
            Err(RecvTimeoutError::Timeout) => continue,
            Err(RecvTimeoutError::Disconnected) => break,
        };
        if priming {
            // Allow 60 ms for uneven AVAudioEngine tap intervals before the first word.
            pcm.append_pcm2(&[0.0; FRAME * 2 * 3]);
            priming = false;
        }
        pcm.append_pcm2(&decode(&mut decoder, &packet)?);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use base::message_proto::Message;
    use hbb_common::protobuf::Message as _;
    use magnum_opus::{Application::Voip, Encoder};
    use std::f32::consts::TAU;

    fn tone() -> [f32; FRAME] {
        std::array::from_fn(|i| (TAU * 1_000.0 * i as f32 / RATE as f32).sin() * 0.15)
    }

    #[test]
    fn microphone_keeps_speech_in_order_after_a_stalled_burst() {
        let (pcm, mut writer) = playback().unwrap();
        // Three 120 ms taps arrive together. Sample beyond each de-click ramp.
        for i in 1..=18 {
            pcm.append_pcm2(&[i as f32 / 32.; FRAME * 2]);
        }
        for i in 1..=18 {
            let mut out = [0.; FRAME * 2];
            writer.write_output(&mut out);
            assert_eq!(out[FRAME], i as f32 / 32.);
        }
    }

    #[test]
    fn microphone_decodes_one_voice_packet_on_both_channels() {
        let mut encoder = Encoder::new(RATE, Mono, Voip).unwrap();
        let mut decoder = Decoder::new(RATE, Mono).unwrap();
        let pcm = tone();
        let packet = encoder.encode_vec_float(&pcm, MAX_PACKET).unwrap();
        let stereo = decode(&mut decoder, &packet).unwrap();
        assert!(stereo.iter().any(|s| s.abs() > 0.05));
        assert!(stereo.chunks_exact(2).all(|pair| pair[0] == pair[1]));
        let short = encoder
            .encode_vec_float(&pcm[..FRAME / 2], MAX_PACKET)
            .unwrap();
        assert!(decode(&mut decoder, &short).is_err());
    }

    #[tokio::test]
    #[ignore = "Requires BlackHole 2ch at 48 kHz as Mac input, a separate output and microphone permission"]
    async fn microphone_blackhole_opus_loopback() {
        let sink = MicrophoneSink::open().await.unwrap();
        let (device, _) = route(&CoreAudioHost::new().unwrap()).unwrap();
        let config = device.default_input_config().unwrap().config();
        assert_eq!((config.sample_rate.0, config.channels), (RATE, 2));
        let captured = Arc::new(Mutex::new(Vec::with_capacity(RATE as usize * 4)));
        let samples = captured.clone();
        let stream = device
            .build_input_stream(
                &config,
                move |data: &[f32], _| {
                    let mut samples = samples.lock().unwrap();
                    if samples.len() + data.len() <= samples.capacity() {
                        samples.extend_from_slice(data);
                    }
                },
                |error| eprintln!("BlackHole input error: {error}"),
                None,
            )
            .unwrap();
        stream.play().unwrap();
        let mut encoder = crate::forwarded_microphone::Encoder::new().unwrap();
        let pcm = tone().repeat(5);
        for _ in 0..12 {
            for message in encoder.encode(77, &pcm).unwrap() {
                let wire = message.write_to_bytes().unwrap();
                let parsed = Message::parse_from_bytes(&wire).unwrap();
                let packet = parsed.forwarded_microphone();
                assert_eq!(packet.request_id, 77);
                sink.send(packet.opus()).unwrap();
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        drop(sink);
        tokio::time::sleep(Duration::from_millis(200)).await;
        drop(stream);
        let samples = captured.lock().unwrap();
        // Verify the encoded frequency, not merely nonzero input.
        let tones = samples
            .chunks_exact(FRAME * 2)
            .filter(|block| {
                let mut sin = 0.0;
                let mut cos = 0.0;
                for (i, &value) in block.iter().step_by(2).enumerate() {
                    let phase = TAU * 1_000.0 * i as f32 / RATE as f32;
                    sin += value * phase.sin();
                    cos += value * phase.cos();
                }
                sin.hypot(cos) * 2.0 / FRAME as f32 > 0.04
            })
            .count();
        assert!(
            tones >= 30,
            "Captured only {tones} frames of the 1 kHz tone"
        );
        assert!(samples.iter().rev().take(FRAME * 4).all(|s| s.abs() < 0.01));
    }
}
