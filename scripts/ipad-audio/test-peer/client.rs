//! Only the authenticated session and the synthetic microphone are exercised here.
//! run.py starts either the unmodified older host or the fork, on loopback.
use super::{message, Encoder, CAPABILITY};
use crate::{
    client::{Client, Interface},
    flutter::FlutterHandler,
    trusted_devices,
    ui_session_interface::Session,
};
use base::message_proto::{
    forwarded_microphone::Union, login_response, message::Union as Packet, Message, TestDelay,
};
use cpal::{
    platform::CoreAudioHost,
    traits::{DeviceTrait, HostTrait, StreamTrait},
    BufferSize, SampleRate, StreamConfig,
};
use hbb_common::{
    config::{Config, PeerConfig},
    protobuf::Message as _,
    rendezvous_proto::ConnType,
    tokio::{self, time},
    Stream,
};
use std::{
    env,
    f32::consts::TAU,
    sync::{Arc, Mutex},
    time::Duration,
};

async fn next(peer: &mut Stream) -> Packet {
    loop {
        let bytes = peer.next().await.expect("peer disconnected").unwrap();
        let Some(packet) = Message::parse_from_bytes(&bytes).unwrap().union else {
            continue;
        };
        if let Packet::TestDelay(delay) = packet {
            if delay.from_client {
                return Packet::TestDelay(delay);
            }
            let mut reply = Message::new();
            reply.set_test_delay(delay);
            peer.send(&reply).await.unwrap();
        } else {
            return packet;
        }
    }
}

async fn microphone_reply(peer: &mut Stream, id: i64) -> Union {
    loop {
        if let Packet::ForwardedMicrophone(packet) = next(peer).await {
            assert_eq!(packet.request_id, id);
            return packet.union.expect("empty microphone reply");
        }
    }
}

async fn send_tone(peer: &mut Stream, id: i64) {
    eprintln!("PEER_TEST=ready");
    let device = CoreAudioHost::new()
        .unwrap()
        .devices()
        .unwrap()
        .find(|d| matches!(d.name().as_deref(), Ok("BlackHole 2ch")))
        .expect("missing BlackHole");
    let samples = Arc::new(Mutex::new(Vec::with_capacity(48_000 * 6)));
    let captured = samples.clone();
    let input = device
        .build_input_stream(
            &StreamConfig {
                channels: 2,
                sample_rate: SampleRate(48_000),
                buffer_size: BufferSize::Default,
            },
            move |data: &[f32], _| {
                let mut captured = captured.lock().unwrap();
                if captured.len() + data.len() <= captured.capacity() {
                    captured.extend_from_slice(data);
                }
            },
            |_| eprintln!("BlackHole input error"),
            None,
        )
        .unwrap();
    input.play().unwrap();
    let mut encoder = Encoder::new().unwrap();
    let pcm: [f32; 960] = std::array::from_fn(|i| (TAU * i as f32 / 48.).sin() * 0.15);
    for _ in 0..60 {
        for packet in encoder.encode(id, &pcm).unwrap() {
            peer.send(&packet).await.unwrap();
        }
        time::sleep(Duration::from_millis(20)).await;
    }
    peer.send(&message(id, Union::Stop(String::new())))
        .await
        .unwrap();
    assert!(matches!(microphone_reply(peer, id).await, Union::Stop(s) if s.is_empty()));
    eprintln!("PEER_TEST=stop");
    time::sleep(Duration::from_millis(250)).await;
    drop(input);
    let samples = samples.lock().unwrap();
    let heard = samples
        .chunks_exact(1920)
        .filter(|frame| {
            let (mut x, mut y) = (0., 0.);
            for (i, &v) in frame.iter().step_by(2).enumerate() {
                let phase = TAU * i as f32 / 48.;
                x += v * phase.cos();
                y += v * phase.sin();
            }
            f32::hypot(x, y) / 480. > 0.04
        })
        .count();
    assert!(heard >= 30, "too few 1 kHz frames in BlackHole");
    assert!(samples.iter().rev().take(3840).all(|v| v.abs() < 0.01));
}

#[tokio::test]
#[ignore = "Disposable GitHub-hosted macOS runner only. See scripts/ipad-audio/test-peer/run.py"]
async fn authenticated_peer() {
    assert_eq!(env::var("RUNNER_ENVIRONMENT").unwrap(), "github-hosted");
    assert_eq!(env::var("GITHUB_ACTIONS").unwrap(), "true");
    assert_eq!(env::var("RUNNER_OS").unwrap(), "macOS");
    assert!(crate::common::global_init());
    crate::common::load_custom_client();
    assert!(Config::file().starts_with(env::var("RUNNER_TEMP").unwrap()));
    // The test client starts with an empty profile. A hardware-derived ID is
    // at most 29 bits. Fresh audio hosts use RustDesk's independent ID range.
    let initial = Config::get_id();
    assert!((1_000_000_000..2_000_000_000).contains(&initial.parse::<u32>().unwrap()));
    crate::common::load_custom_client();
    assert!(Config::get_id() == initial);
    let mode = env::var("RUSTDESK_PEER_TEST").unwrap();
    let port: u16 = env::var("RUSTDESK_PEER_PORT").unwrap().parse().unwrap();
    let address = format!("127.0.0.1:{port}");
    assert!(crate::common::is_direct_ip_access(&address));
    let mut password = String::new();
    std::io::stdin().read_line(&mut password).unwrap();
    assert!(!password.trim().is_empty());
    // The CI host has no Screen Recording grant. Only exercise the upstream mic.
    let mut prefs = PeerConfig::default();
    prefs.disable_clipboard.v = true;
    prefs.disable_audio.v = true;
    prefs.store(&address);
    let session = Session::<FlutterHandler>::default();
    let kind = ConnType::DEFAULT_CONN;
    session.lc.write().unwrap().initialize(
        address.clone(),
        kind,
        None,
        false,
        None,
        None,
        None,
        "",
    );
    let ((mut peer, direct, key, _, _), _) = Client::start(&address, "", "", kind, session.clone())
        .await
        .unwrap();
    assert!(direct && peer.local_addr().ip().is_loopback());
    eprintln!("PEER_TEST=connected");
    let mut trust = trusted_devices::client::Session::new(
        &session.lc.read().unwrap(),
        peer.is_secured(),
        key.as_deref(),
    )
    .unwrap();
    let mut sent_login = false;
    let info = loop {
        match next(&mut peer).await {
            Packet::Hash(hash) => {
                assert!(!sent_login);
                assert!(
                    session
                        .handle_hash(password.trim(), hash, &mut trust, &mut peer)
                        .await
                );
                sent_login = true;
                eprintln!("PEER_TEST=login");
            }
            Packet::LoginResponse(response) => {
                assert!(sent_login);
                match trust.respond(response, &session).await.union {
                    Some(login_response::Union::PeerInfo(info)) => break info,
                    _ => panic!("the host did not accept the normal password login"),
                }
            }
            _ => {}
        }
    };
    eprintln!("PEER_TEST=accepted");
    let additions: serde_json::Value = serde_json::from_str(&info.platform_additions).unwrap();
    if mode == "legacy" {
        assert_eq!(info.version, "1.4.6");
        assert!(additions.get(CAPABILITY).is_none());
        // Confirm the old host still responds after login, without any new packets.
        let mut ping = Message::new();
        ping.set_test_delay(TestDelay {
            from_client: true,
            time: 42,
            ..Default::default()
        });
        peer.send(&ping).await.unwrap();
        loop {
            match next(&mut peer).await {
                Packet::TestDelay(t) if t.time == 42 => break,
                Packet::ForwardedMicrophone(_) => panic!("unexpected microphone packet"),
                _ => {}
            }
        }
    } else {
        assert_eq!(info.version, crate::VERSION);
        assert_eq!(additions.get(CAPABILITY).and_then(|v| v.as_u64()), Some(1));
        eprintln!("PEER_TEST=capable");
        let id = 17;
        peer.send(&message(id, Union::Start(true))).await.unwrap();
        match (mode.as_str(), microphone_reply(&mut peer, id).await) {
            ("deny", Union::Stop(reason)) if reason.contains("Allow microphone sharing") => {}
            ("allow", Union::Ready(true)) => send_tone(&mut peer, id).await,
            _ => panic!("incorrect host microphone permission response"),
        }
    }
}
