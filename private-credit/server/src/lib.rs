//! Private credit off chain: `creditd`, a pool's server, and `credit`, the agent that spends a vault's notes there.
//!
//! The server checks a proof that some note covers a session, gives the session a key, passes its calls on to the models,
//! each paid for before it is sent, and signs what is left of the note, never learning which note it was. On chain it
//! answers escapes, finishes them and takes expired notes. The agent holds the notes' secrets and states, and makes the
//! proofs.

pub mod agent;
pub mod chain;
pub mod config;
pub mod guard;
pub mod http;
pub mod keys;
pub mod provider;
pub mod relay;
pub mod service;
pub mod store;
