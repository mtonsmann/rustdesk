use super::{Data, Interface, InvokeUiSession, Remote};
use crate::forwarded_microphone::{message, transport_allowed, Encoder};
use base::message_proto::{forwarded_microphone::Union, ForwardedMicrophone};
use hbb_common::{log, tokio::sync::mpsc::UnboundedSender, Stream};
use std::{
    ffi::{c_char, CStr},
    sync::{
        atomic::{AtomicI64, Ordering},
        Mutex,
    },
    time::{Duration, Instant},
};

extern "C" {
    fn rd_ipad_mic_start(id: i64);
    fn rd_ipad_mic_stop(id: i64);
}

static NEXT_ID: AtomicI64 = AtomicI64::new(1);
static INPUT: Mutex<Option<Input>> = Mutex::new(None);
const MAX_SAMPLES: usize = 24_000;

struct Input {
    id: i64,
    tx: UnboundedSender<Data>,
    samples: Vec<f32>,
}

pub(super) struct Request {
    id: i64,
    encoder: Option<Encoder>,
    active: bool,
    last_input: Instant,
}

fn stop_if(matches: impl FnOnce(&Input) -> bool) {
    let mut slot = INPUT.lock().unwrap();
    if let Some(input) = slot.as_ref().filter(|input| matches(input)) {
        // Swift tears down only this ID, on the main queue.
        unsafe { rd_ipad_mic_stop(input.id) };
        *slot = None;
    }
}

fn still_sharing(id: i64) -> bool {
    INPUT
        .lock()
        .unwrap()
        .as_ref()
        .is_some_and(|input| input.id == id)
}

// Stop capture directly from the UI even if the IO loop is stalled sending
// data. A closing session must never stop another session's microphone.
pub(crate) fn cancel_for(sender: &UnboundedSender<Data>) {
    stop_if(|input| input.tx.same_channel(sender));
}

impl Drop for Request {
    fn drop(&mut self) {
        stop_if(|input| input.id == self.id);
    }
}

// The AVAudioEngine callback cannot block behind a socket write. At most one
// wakeup is queued per batch, and stale callbacks cannot reach a new session.
#[no_mangle]
unsafe extern "C" fn rd_ipad_mic_pcm(id: i64, samples: *const f32, count: i32) {
    if samples.is_null() || count <= 0 || count as usize > MAX_SAMPLES {
        return;
    }
    let Ok(mut slot) = INPUT.try_lock() else {
        return;
    };
    let Some(input) = slot.as_mut().filter(|input| input.id == id) else {
        return;
    };
    let wake = input.samples.is_empty();
    if input.samples.len() + count as usize > MAX_SAMPLES {
        input.samples.clear();
    }
    // SAFETY: the tap owns count Float32 elements until this synchronous call returns.
    input
        .samples
        .extend_from_slice(unsafe { std::slice::from_raw_parts(samples, count as usize) });
    if wake && input.tx.send(Data::MicrophoneInput(id, None)).is_err() {
        log::trace!("Microphone session already closed");
    }
}

#[no_mangle]
unsafe extern "C" fn rd_ipad_mic_failure(id: i64, description: *const c_char) {
    let Ok(mut slot) = INPUT.lock() else { return };
    let Some(input) = slot.as_ref().filter(|input| input.id == id) else {
        return;
    };
    let error = if description.is_null() {
        "The microphone stopped.".to_owned()
    } else {
        // SAFETY: Swift supplies a NUL-terminated string valid through the call.
        unsafe { CStr::from_ptr(description) }
            .to_string_lossy()
            .into_owned()
    };
    if input
        .tx
        .send(Data::MicrophoneInput(id, Some(error)))
        .is_err()
    {
        log::trace!("Microphone session already closed");
    }
    *slot = None;
}

impl Request {
    fn reserve(tx: UnboundedSender<Data>) -> Option<Self> {
        let mut slot = INPUT.lock().unwrap();
        if slot.is_some() {
            return None;
        }
        let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
        *slot = Some(Input {
            id,
            tx,
            samples: Vec::with_capacity(MAX_SAMPLES),
        });
        Some(Self {
            id,
            encoder: None,
            active: false,
            last_input: Instant::now(),
        })
    }

    fn capture(&mut self) -> Result<(), &'static str> {
        if self.encoder.is_some() {
            return Ok(());
        }
        let encoder = Encoder::new().map_err(|_| "Could not create the microphone encoder.")?;
        let slot = INPUT.lock().unwrap();
        if !slot.as_ref().is_some_and(|input| input.id == self.id) {
            return Err(""); // Already cancelled while waiting for the Mac.
        }
        self.encoder = Some(encoder);
        self.last_input = Instant::now();
        // Only run after a matching host acknowledgement of a local, explicit start.
        unsafe { rd_ipad_mic_start(self.id) };
        Ok(())
    }

    fn expired(&self) -> bool {
        let timeout = match (self.encoder.is_some(), self.active) {
            (false, _) => 10,
            (true, false) => 60, // The user may still be reading the system permission prompt.
            (true, true) => 5,
        };
        self.last_input.elapsed() > Duration::from_secs(timeout)
    }
}

impl<T: InvokeUiSession> Remote<T> {
    pub(super) fn clear_microphone(&mut self, reason: &str) -> Option<i64> {
        let id = self.microphone.take()?.id;
        self.handler
            .on_forwarded_microphone(if reason.is_empty() { "off" } else { "error" }, reason);
        Some(id)
    }

    pub(super) async fn stop_microphone(&mut self, peer: &mut Stream, reason: &str) {
        if let Some(id) = self.clear_microphone(reason) {
            if let Err(error) = peer.send(&message(id, Union::Stop(String::new()))).await {
                log::trace!("Could not send microphone stop: {error}");
            }
        }
    }

    pub(super) async fn check_microphone(&mut self, peer: &mut Stream) {
        if self.microphone.as_ref().is_some_and(Request::expired) {
            self.stop_microphone(peer, "Microphone timed out. Check access and try again.")
                .await;
        }
    }

    pub(super) async fn request_microphone(&mut self, peer: &mut Stream, enabled: bool) {
        if !enabled {
            self.stop_microphone(peer, "").await;
            return;
        }
        if self.microphone.is_some() {
            return;
        }
        if !self.is_connected || !self.handler.is_default() || !self.peer_info.forwarded_microphone
        {
            self.handler.on_forwarded_microphone(
                "error",
                "Connect to a Mac with microphone forwarding support.",
            );
            return;
        }
        if !transport_allowed(peer, &self.handler.get_id()) {
            self.handler.on_forwarded_microphone(
                "error",
                "Use an encrypted RustDesk session or the Mac’s Tailscale IP.",
            );
            return;
        }
        let Some(request) = Request::reserve(self.sender.clone()) else {
            self.handler
                .on_forwarded_microphone("error", "Another session is using this microphone.");
            return;
        };
        let id = request.id;
        self.microphone = Some(request);
        self.handler.on_forwarded_microphone("pending", "");
        if peer.send(&message(id, Union::Start(true))).await.is_err() {
            self.clear_microphone("Could not reach the Mac.");
        }
    }

    pub(super) async fn microphone_reply(
        &mut self,
        peer: &mut Stream,
        packet: ForwardedMicrophone,
    ) {
        let Some(request) = self
            .microphone
            .as_mut()
            .filter(|r| r.id == packet.request_id)
        else {
            return;
        };
        match packet.union {
            Some(Union::Ready(true)) => {
                if let Err(reason) = request.capture() {
                    self.stop_microphone(peer, reason).await;
                }
            }
            Some(Union::Stop(reason)) => {
                self.clear_microphone(&reason.chars().take(200).collect::<String>());
            }
            _ => {}
        }
    }

    pub(super) async fn microphone_input(
        &mut self,
        peer: &mut Stream,
        id: i64,
        failure: Option<String>,
    ) -> bool {
        let Some(request) = self.microphone.as_mut().filter(|r| r.id == id) else {
            return true;
        };
        if let Some(reason) = failure {
            self.stop_microphone(peer, &reason).await;
            return true;
        }
        let Some(encoder) = request.encoder.as_mut() else {
            return true;
        };
        let samples = {
            let mut slot = INPUT.lock().unwrap();
            let Some(input) = slot.as_mut().filter(|input| input.id == id) else {
                return true;
            };
            std::mem::replace(&mut input.samples, Vec::with_capacity(MAX_SAMPLES))
        };
        let Ok(packets) = encoder.encode(id, &samples) else {
            self.stop_microphone(peer, "Could not encode microphone audio.")
                .await;
            return true;
        };
        request.last_input = Instant::now();
        for packet in packets {
            if !still_sharing(id) {
                return true;
            }
            let result =
                hbb_common::tokio::time::timeout(Duration::from_secs(5), peer.send(&packet)).await;
            if !matches!(result, Ok(Ok(()))) {
                self.clear_microphone("The microphone connection was lost.");
                return false;
            }
            if !request.active && still_sharing(id) {
                request.active = true;
                self.handler.on_forwarded_microphone("active", "");
            }
        }
        true
    }
}
