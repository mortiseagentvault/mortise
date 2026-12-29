//! An agent as a WebAssembly module. It opens in the state the host gives, does one thing, and is done.
//!
//! A text or a list of bytes crosses as its place and length. An answer is both in one number, the place in the high
//! half, and the reader frees it. The host's functions answer only once they are done, so a future never waits.

use crate::{Agent, Answer, Host, Settings, Web};
use anyhow::{Context as _, Result, bail};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    alloc::{Layout, alloc, dealloc},
    future::Future,
    pin::pin,
    task::{Context, Poll, Waker},
    time::Duration,
};

#[link(wasm_import_module = "host")]
unsafe extern "C" {
    /// The answer: its status in two bytes and then its body, or the status 0 and why there is none.
    fn post(url: *const u8, urls: usize, kind: *const u8, kinds: usize, body: *const u8, length: usize, ms: u32)
    -> u64;
    fn now() -> f64;
    /// Nothing, or why the state is not saved.
    fn save(state: *const u8, length: usize) -> u64;
    fn random(to: *mut u8, length: usize);
    /// Told where the module stopped, before it does.
    fn stopped(place: *const u8, length: usize);
}

#[derive(Clone, Copy)]
struct Lent;

impl Web for Lent {
    async fn post(&self, url: &str, kind: &str, body: Vec<u8>, limit: Duration) -> Result<Answer> {
        let ms = limit.as_millis() as u32;
        // SAFETY: the host reads what these name, and gives an answer it placed with `room`.
        let answer =
            unsafe { taken(post(url.as_ptr(), url.len(), kind.as_ptr(), kind.len(), body.as_ptr(), body.len(), ms)) };
        let (status, body) = answer.split_first_chunk().context("the host gave no answer")?;
        match u16::from_le_bytes(*status) {
            0 => bail!("{}", String::from_utf8_lossy(body)),
            status => Ok((status, body.to_vec())),
        }
    }
}

impl Host for Lent {
    fn now(&self) -> u64 {
        // SAFETY: takes nothing.
        unsafe { now() as u64 }
    }

    fn save(&self, state: &str) -> Result<()> {
        // SAFETY: as in `post`.
        let wrong = unsafe { taken(save(state.as_ptr(), state.len())) };
        if wrong.is_empty() { Ok(()) } else { bail!("the state is not saved: {}", String::from_utf8_lossy(&wrong)) }
    }
}

#[unsafe(no_mangle)]
unsafe extern "Rust" fn __getrandom_v03_custom(to: *mut u8, length: usize) -> Result<(), getrandom::Error> {
    // SAFETY: the host fills what the caller lends.
    unsafe { random(to, length) };
    Ok(())
}

/// Room for this many bytes, for the host to write.
#[unsafe(no_mangle)]
extern "C" fn room(length: usize) -> *mut u8 {
    match Layout::array::<u8>(length) {
        // SAFETY: not of size zero.
        Ok(layout) if length > 0 => unsafe { alloc(layout) },
        _ => std::ptr::null_mut(),
    }
}

/// # Safety
///
/// An answer's place and length, once.
#[unsafe(no_mangle)]
unsafe extern "C" fn free(at: *mut u8, length: usize) {
    if length > 0 {
        // SAFETY: made with this layout, by `room` or as a vector without spare room.
        unsafe { dealloc(at, Layout::array::<u8>(length).expect("a length that was made")) };
    }
}

/// The bytes the host placed with `room`.
///
/// # Safety
///
/// What the host gave, once.
unsafe fn taken(packed: u64) -> Vec<u8> {
    let (at, length) = ((packed >> 32) as usize as *mut u8, packed as u32 as usize);
    // SAFETY: made by `room` with this length.
    if length == 0 { vec![] } else { unsafe { Vec::from_raw_parts(at, length, length) } }
}

fn given(answer: Result<Value>) -> u64 {
    let answer = answer.map_or_else(|error| json!({ "error": format!("{error:#}") }), |done| json!({ "done": done }));
    let answer = answer.to_string().into_bytes().into_boxed_slice();
    let length = answer.len() as u64;
    (Box::into_raw(answer).cast::<u8>() as usize as u64) << 32 | length
}

fn finished<T>(future: impl Future<Output = T>) -> T {
    match pin!(future).poll(&mut Context::from_waker(Waker::noop())) {
        Poll::Ready(done) => done,
        Poll::Pending => unreachable!("the host's functions do not wait"),
    }
}

#[derive(Deserialize)]
struct Task {
    settings: Settings,
    rpc: String,
    seed: String,
    /// The state as it was saved last, if it was.
    state: Option<String>,
    /// What to do, as `Agent::act` takes it.
    words: Vec<String>,
}

/// Does a task, and answers `{"done": …}` or `{"error": …}`.
///
/// # Safety
///
/// What `room` gave, once.
#[unsafe(no_mangle)]
unsafe extern "C" fn run(at: usize, length: usize) -> u64 {
    std::panic::set_hook(Box::new(|panic| {
        let place = panic.location().map(ToString::to_string).unwrap_or_default();
        // SAFETY: the host reads it.
        unsafe { stopped(place.as_ptr(), place.len()) }
    }));
    // SAFETY: forwarded from the caller.
    let task = unsafe { taken((at as u64) << 32 | length as u64) };
    given((|| {
        let Task { settings, rpc, seed, state, words } = serde_json::from_slice(&task)?;
        let words: Vec<_> = words.iter().map(String::as_str).collect();
        finished(async { Agent::open(Lent, settings, rpc, &seed, state.as_deref()).await?.act(&words).await })
    })())
}
