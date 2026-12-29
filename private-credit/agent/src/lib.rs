//! The agent that spends a vault's private credit: it holds the notes' secrets and states, makes the proofs, and checks
//! what the server signs.
//!
//! It reaches the world through a [`Host`] alone. The program `credit` is one, with files and sockets. On WebAssembly
//! the host is whoever loads the module, and it lends four things: posting to a URL, the time, randomness, and a place
//! for the state.

mod agent;
pub mod chain;
pub mod keys;
#[cfg(not(target_arch = "wasm32"))]
pub mod native;
pub mod terms;
#[cfg(target_arch = "wasm32")]
mod wasm;

pub use agent::{Agent, Settings, USAGE};

use anyhow::Result;
use std::{future::Future, time::Duration};

/// An answer's status and body.
pub type Answer = (u16, Vec<u8>);

pub trait Web {
    /// Posts a body of this content type. An error does not name the URL, which may hold a key.
    fn post(
        &self,
        url: &str,
        kind: &str,
        body: Vec<u8>,
        limit: Duration,
    ) -> impl Future<Output = Result<Answer>> + Send;
}

pub trait Host: Web + Clone {
    /// Milliseconds since 1970.
    fn now(&self) -> u64;

    /// Keeps the agent's state in place of the one before, whole or not at all, and past a crash.
    fn save(&self, state: &str) -> Result<()>;
}
