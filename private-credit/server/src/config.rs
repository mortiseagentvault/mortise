//! The server's settings: a JSON file that names the files of its secrets and holds none.

use crate::{
    chain::{Address, Sender},
    provider::Kind,
};
use anyhow::{Context, Result, ensure};
use credit_host::from_hex;
use serde::Deserialize;
use std::{fs, net::SocketAddr, os::unix::fs::PermissionsExt, path::Path, path::PathBuf};

/// A model provider.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Source {
    /// What it is called, which callers are never told.
    pub name: String,
    pub kind: Kind,
    /// The URL of its chat completions API, up to the version.
    pub url: String,
    /// A file with the server's own key there, which pays for every call.
    pub key: PathBuf,
    /// The models sessions may call, by the provider's names.
    pub models: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Guarded {
    pub models: Vec<String>,
    /// A file with the words it goes by.
    pub words: PathBuf,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Config {
    pub listen: SocketAddr,
    pub pool: String,
    /// The block the pool was deployed in.
    pub from_block: u64,
    /// The most blocks one eth_getLogs may span.
    #[serde(default = "log_blocks")]
    pub log_blocks: u64,
    /// How often the chain is looked at, in seconds.
    #[serde(default = "poll")]
    pub poll: u64,
    pub store: PathBuf,
    pub seed: PathBuf,
    /// A file with the RPC's URL.
    pub rpc: PathBuf,
    pub sender: Sender,
    pub providers: Vec<Source>,
    /// What keeps some calls from the models that would answer anything.
    pub guard: Option<Guarded>,
    /// How long a session lasts, in seconds.
    #[serde(default = "session")]
    pub session: u64,
    /// How long after its end the state after a session that cost nothing is signed, in seconds.
    #[serde(default = "idle")]
    pub idle: u64,
    /// What a session pays on top of what its calls cost, in percent. The agents' owners must be told.
    pub fee: u64,
    /// What the server may lose in a day to calls it could not charge, in millionths of a dollar, before it accepts no
    /// more requests.
    #[serde(default = "most_lost")]
    pub most_lost: u64,
}

fn log_blocks() -> u64 {
    10_000
}
fn poll() -> u64 {
    20
}
fn session() -> u64 {
    3600
}
fn idle() -> u64 {
    600
}
fn most_lost() -> u64 {
    20_000_000
}

impl Config {
    pub fn load(path: &Path) -> Result<Self> {
        let text = fs::read(path).with_context(|| path.display().to_string())?;
        let config: Self = serde_json::from_slice(&text).with_context(|| path.display().to_string())?;
        ensure!(config.providers.iter().any(|source| !source.models.is_empty()), "no models to call");
        ensure!((60..=86_400).contains(&config.session), "a session lasts a minute to a day");
        ensure!(config.log_blocks > 0, "logBlocks is 0");
        // No session is opened once the chain was not read for a minute.
        ensure!((1..=20).contains(&config.poll), "poll is 1 to 20 seconds");
        Ok(config)
    }

    pub fn pool(&self) -> Result<Address> {
        from_hex(&self.pool).and_then(|bytes| bytes.try_into().ok()).context("pool is not an address")
    }
}

/// Refuses a secret's file that others than its owner can read.
pub fn private(path: &Path) -> Result<()> {
    let mode = fs::metadata(path).with_context(|| path.display().to_string())?.permissions().mode();
    ensure!(mode & 0o077 == 0, "{} can be read by others than its owner", path.display());
    Ok(())
}

/// What a secret's file says: one word.
pub fn secret(path: &Path) -> Result<String> {
    private(path)?;
    let text = fs::read_to_string(path)?.trim().to_string();
    ensure!(!text.is_empty() && !text.contains(char::is_whitespace), "{} is not one word", path.display());
    Ok(text)
}
