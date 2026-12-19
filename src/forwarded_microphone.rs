//! Negotiated iPad -> Mac microphone channel. Never send these packets as voice-call audio.
use base::message_proto::{forwarded_microphone::Union, ForwardedMicrophone, Message};
use std::net::{IpAddr, SocketAddr};

pub(crate) const CAPABILITY: &str = "forwarded_microphone";

#[cfg(all(test, target_os = "macos", feature = "flutter"))]
#[path = "../scripts/ipad-audio/test-peer/client.rs"]
mod peer_tests;

#[cfg(target_os = "macos")]
pub(crate) fn host_build() -> bool {
    cfg!(feature = "screencapturekit") && option_env!("RUSTDESK_AUDIO_EXCLUDES_SELF") == Some("1")
}

pub(crate) fn message(request_id: i64, body: Union) -> Message {
    let mut msg = Message::new();
    msg.set_forwarded_microphone(ForwardedMicrophone {
        request_id,
        union: Some(body),
        ..Default::default()
    });
    msg
}

fn tailnet_address(addr: IpAddr) -> bool {
    match addr {
        IpAddr::V4(ip) => u32::from(ip) >> 22 == 0x6440_0000 >> 22,
        IpAddr::V6(ip) => ip.segments()[..3] == [0xfd7a, 0x115c, 0xa1e0],
    }
}

// Direct IP connections skip RustDesk's secured transport. A 100.x address alone
// is also used by carriers. Require a tunnel and confirmation on the iPad.
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub(crate) fn transport_allowed(stream: &hbb_common::Stream, peer: &str) -> bool {
    if stream.is_secured() {
        return true;
    }
    let local = stream.local_addr().ip();
    let peer = peer
        .parse::<IpAddr>()
        .ok()
        .or_else(|| peer.parse::<SocketAddr>().ok().map(|a| a.ip()));
    let Some(peer) = peer else {
        return false;
    };
    let local = canonical(local);
    let peer = canonical(peer);
    if local.is_loopback() && peer.is_loopback() {
        return true;
    }
    tailnet_address(local) && tailnet_address(peer) && on_tunnel(local)
}

fn canonical(addr: IpAddr) -> IpAddr {
    match addr {
        IpAddr::V6(v6) => v6.to_ipv4_mapped().map_or(addr, IpAddr::V4),
        _ => addr,
    }
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
fn on_tunnel(local: IpAddr) -> bool {
    use hbb_common::libc;
    use std::{
        ffi::CStr,
        net::{Ipv4Addr, Ipv6Addr},
        ptr,
    };

    // SAFETY: getifaddrs owns the list and its sockaddr pointers until freeifaddrs.
    // Check the family before reading the corresponding payload.
    unsafe {
        let mut list = ptr::null_mut();
        if libc::getifaddrs(&mut list) != 0 {
            return false;
        }
        let mut current = list;
        let mut matched = false;
        while let Some(entry) = current.as_ref() {
            current = entry.ifa_next;
            if entry.ifa_addr.is_null()
                || entry.ifa_name.is_null()
                || !CStr::from_ptr(entry.ifa_name)
                    .to_bytes()
                    .starts_with(b"utun")
            {
                continue;
            }
            let addr = match (*entry.ifa_addr).sa_family as i32 {
                libc::AF_INET => {
                    let addr = &*entry.ifa_addr.cast::<libc::sockaddr_in>();
                    IpAddr::V4(Ipv4Addr::from(addr.sin_addr.s_addr.to_ne_bytes()))
                }
                libc::AF_INET6 => {
                    let addr = &*entry.ifa_addr.cast::<libc::sockaddr_in6>();
                    IpAddr::V6(Ipv6Addr::from(addr.sin6_addr.s6_addr))
                }
                _ => continue,
            };
            if addr == local {
                matched = true;
                break;
            }
        }
        libc::freeifaddrs(list);
        matched
    }
}

#[cfg(any(target_os = "ios", test))]
pub(crate) struct Encoder {
    inner: magnum_opus::Encoder,
    partial: Vec<f32>,
}

#[cfg(any(target_os = "ios", test))]
impl Encoder {
    pub(crate) fn new() -> hbb_common::ResultType<Self> {
        use magnum_opus::{Application::Voip, Channels::Mono, Encoder};
        Ok(Self {
            inner: Encoder::new(48_000, Mono, Voip)?,
            partial: Vec::with_capacity(960),
        })
    }

    pub(crate) fn encode(
        &mut self,
        id: i64,
        mut pcm: &[f32],
    ) -> hbb_common::ResultType<Vec<Message>> {
        let mut packets = Vec::with_capacity((pcm.len() + self.partial.len()) / 960);
        while !pcm.is_empty() {
            let count = (960 - self.partial.len()).min(pcm.len());
            self.partial.extend_from_slice(&pcm[..count]);
            pcm = &pcm[count..];
            if self.partial.len() == 960 {
                let encoded = self.inner.encode_vec_float(&self.partial, 1275)?;
                packets.push(message(id, Union::Opus(encoded.into())));
                self.partial.clear();
            }
        }
        Ok(packets)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use hbb_common::protobuf::Message as _;
    use magnum_opus::{Channels::Mono, Decoder};

    #[test]
    fn irregular_taps_reach_only_the_forwarded_microphone_in_order() {
        let samples: Vec<_> = (0..48_000)
            .map(|i| (std::f32::consts::TAU * i as f32 * 440. / 48_000.).sin() * 0.4)
            .collect();
        let mut encoder = Encoder::new().unwrap();
        let mut decoder = Decoder::new(48_000, Mono).unwrap();
        let mut received = Vec::new();
        for chunk in samples.chunks(4133) {
            for msg in encoder.encode(77, chunk).unwrap() {
                let wire = msg.write_to_bytes().unwrap();
                let msg = Message::parse_from_bytes(&wire).unwrap();
                let packet = msg.forwarded_microphone();
                assert_eq!(packet.request_id, 77);
                let mut pcm = [0.; 960];
                assert_eq!(
                    decoder
                        .decode_float(packet.opus(), &mut pcm, false)
                        .unwrap(),
                    960
                );
                received.extend(pcm);
            }
        }
        assert_eq!(received.len(), 48_000);
        let tone = |hz: f32| {
            let mut xy = (0., 0.);
            for (i, s) in received.iter().enumerate() {
                let phase = std::f32::consts::TAU * hz * i as f32 / 48_000.;
                xy.0 += s * phase.sin();
                xy.1 += s * phase.cos();
            }
            2. * f32::hypot(xy.0, xy.1) / received.len() as f32
        };
        assert!(tone(440.) > 0.15);
        assert!(tone(440.) > 10. * tone(880.));
    }

    #[test]
    fn direct_audio_requires_addresses_in_the_vpn_ranges() {
        for ip in [
            "100.64.0.1",
            "100.127.255.254",
            "::ffff:100.64.1.2",
            "fd7a:115c:a1e0::1",
        ] {
            assert!(tailnet_address(canonical(ip.parse().unwrap())));
        }
        for ip in [
            "100.63.255.255",
            "100.128.0.1",
            "192.168.0.1",
            "fd7a:115c:a1e1::1",
        ] {
            assert!(!tailnet_address(canonical(ip.parse().unwrap())));
        }
    }
}
