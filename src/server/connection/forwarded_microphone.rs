use super::Connection;
use crate::{
    client::forwarded_microphone::MicrophoneSink,
    forwarded_microphone::{message, transport_allowed},
};
use base::{
    config::keys::OPTION_ALLOW_FORWARDED_MICROPHONE,
    message_proto::{forwarded_microphone::Union, ForwardedMicrophone},
};
use hbb_common::{
    config::Config,
    tokio::sync::{Semaphore, SemaphorePermit},
};
use std::time::{Duration, Instant};

// BlackHole is the machine's default input. A concurrent voice call would
// redirect that same input into another session instead of system sound.
const ALL: u32 = u16::MAX as u32;
static ROUTE: Semaphore = Semaphore::const_new(ALL as usize);

pub(super) fn supported() -> bool {
    cfg!(feature = "screencapturekit") && option_env!("RUSTDESK_AUDIO_EXCLUDES_SELF") == Some("1")
}

#[derive(Default)]
pub(super) struct Host {
    session: Option<Session>,
    voice: Option<SemaphorePermit<'static>>,
}

struct Session {
    id: i64,
    sink: MicrophoneSink,
    _exclusive: SemaphorePermit<'static>,
    deadline: Instant,
}

impl Host {
    pub(super) fn voice_call(&mut self, accepted: bool) -> bool {
        if !supported() {
            return accepted;
        }
        if accepted {
            self.voice = ROUTE.try_acquire().ok();
            self.voice.is_some()
        } else {
            self.voice = None;
            false
        }
    }
}

impl Connection<'_> {
    fn microphone_permission(&self) -> Result<(), &'static str> {
        if !self.is_authed_remote_conn() || !self.peer_keyboard_enabled() || !self.audio {
            return Err("The Mac must allow remote control and audio.");
        }
        if Config::get_option(OPTION_ALLOW_FORWARDED_MICROPHONE) != "Y" {
            return Err("Allow microphone sharing in RustDesk Settings on the Mac.");
        }
        if !Config::get_option("audio-input").is_empty()
            || crate::audio_service::get_voice_call_input_device().is_some()
        {
            return Err("End voice calls and choose System Sound in RustDesk on the Mac.");
        }
        Ok(())
    }

    async fn open_microphone(&mut self, id: i64) -> Result<(), String> {
        self.microphone_permission()?;
        if !transport_allowed(self.stream, &self.ip) {
            return Err("Use an encrypted RustDesk session or the Mac’s Tailscale IP.".into());
        }
        #[cfg(feature = "screencapturekit")]
        if !crate::audio_service::is_screen_capture_kit_available() {
            return Err("System audio capture is unavailable on this Mac.".into());
        }
        let lease = ROUTE
            .try_acquire_many(ALL)
            .map_err(|_| "Another session is using the Mac microphone.")?;
        let sink = MicrophoneSink::open().await?;
        self.microphone_permission()?;
        self.microphone.session = Some(Session {
            id,
            sink,
            _exclusive: lease,
            deadline: Instant::now() + Duration::from_secs(65),
        });
        Ok(())
    }

    async fn end_microphone(&mut self, reason: String) {
        if let Some(session) = self.microphone.session.take() {
            let id = session.id;
            drop(session);
            self.send(message(id, Union::Stop(reason))).await;
        }
    }

    pub(super) async fn check_microphone(&mut self) {
        let Some(session) = self.microphone.session.as_ref() else {
            return;
        };
        let reason = if let Err(reason) = self.microphone_permission() {
            reason
        } else if !session.sink.is_alive() {
            "Check the BlackHole 2ch input on the Mac."
        } else if Instant::now() >= session.deadline {
            "The Mac stopped receiving microphone audio."
        } else {
            return;
        };
        self.end_microphone(reason.into()).await;
    }

    pub(super) async fn handle_microphone(&mut self, packet: ForwardedMicrophone) {
        let id = packet.request_id;
        if !supported() || id <= 0 {
            return;
        }
        match packet.union {
            Some(Union::Start(true)) => {
                let reply = match self.open_microphone(id).await {
                    Ok(()) => Union::Ready(true),
                    Err(reason) => Union::Stop(reason),
                };
                self.send(message(id, reply)).await;
            }
            Some(Union::Opus(data)) => {
                let permitted = self.audio && self.peer_keyboard_enabled();
                let Some(session) = self.microphone.session.as_mut().filter(|s| s.id == id) else {
                    return;
                };
                if !permitted {
                    self.end_microphone("The Mac revoked control or audio permission.".into())
                        .await;
                } else if let Err(error) = session.sink.send(&data) {
                    self.end_microphone(error).await;
                } else {
                    session.deadline = Instant::now() + Duration::from_secs(5);
                }
            }
            Some(Union::Stop(_))
                if self.microphone.session.as_ref().is_some_and(|s| s.id == id) =>
            {
                self.end_microphone(String::new()).await;
            }
            _ => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_virtual_microphone_cannot_overlap_a_call_or_another_sender() {
        let first = ROUTE.try_acquire_many(ALL).unwrap();
        assert!(ROUTE.try_acquire_many(ALL).is_err());
        assert!(ROUTE.try_acquire().is_err());
        drop(first);
        let voice = ROUTE.try_acquire().unwrap();
        assert!(ROUTE.try_acquire_many(ALL).is_err());
        drop(voice);
        assert!(ROUTE.try_acquire_many(ALL).is_ok());
    }
}
