//! An agent with files and sockets.

use crate::{Agent, Answer, Host, Settings, Web};
use anyhow::{Context, Result, ensure};
use credit_host::hex;
use serde::Deserialize;
use std::{
    fs,
    io::Write,
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Config {
    pub server: String,
    pub pool: String,
    pub vault: String,
    pub from_block: u64,
    pub log_blocks: Option<u64>,
    pub fee: u64,
    /// A file with the RPC's URL.
    pub rpc: PathBuf,
    /// A file with the seed of every note's secrets, in hexadecimal.
    pub seed: PathBuf,
    pub state: PathBuf,
}

#[derive(Clone)]
pub struct Http(reqwest::Client);

impl Http {
    pub fn new() -> Result<Self> {
        Ok(Self(reqwest::Client::builder().build()?))
    }
}

impl Web for Http {
    async fn post(&self, url: &str, kind: &str, body: Vec<u8>, limit: Duration) -> Result<Answer> {
        let answer = self.0.post(url).header("content-type", kind).body(body).timeout(limit).send().await;
        let answer = answer.map_err(reqwest::Error::without_url)?;
        let status = answer.status().as_u16();
        Ok((status, answer.bytes().await.map_err(reqwest::Error::without_url)?.into()))
    }
}

#[derive(Clone)]
pub struct Files {
    http: Http,
    state: PathBuf,
    /// Held as long as the agent, so no other works on the same notes.
    _lock: Arc<fs::File>,
}

impl Web for Files {
    async fn post(&self, url: &str, kind: &str, body: Vec<u8>, limit: Duration) -> Result<Answer> {
        let until = Instant::now() + limit;
        for pause in [1, 2, 4].map(Duration::from_secs) {
            let answer = self.http.post(url, kind, body.clone(), until - Instant::now()).await?;
            // Asked too often: it did not take the call, and may a little later.
            if answer.0 != 429 || Instant::now() + pause >= until {
                return Ok(answer);
            }
            tokio::time::sleep(pause).await;
        }
        self.http.post(url, kind, body, until - Instant::now()).await
    }
}

impl Host for Files {
    fn now(&self) -> u64 {
        SystemTime::now().duration_since(UNIX_EPOCH).expect("a time after 1970").as_millis() as u64
    }

    /// Writes the state beside the old one, then puts it in its place.
    fn save(&self, state: &str) -> Result<()> {
        let beside = self.state.with_extension("new");
        let mut file = fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&beside)?;
        file.write_all(state.as_bytes())?;
        file.sync_all()?;
        fs::rename(&beside, &self.state)?;
        // The rename itself must last too.
        let folder = self.state.parent().filter(|folder| !folder.as_os_str().is_empty());
        Ok(fs::File::open(folder.unwrap_or(Path::new(".")))?.sync_all()?)
    }
}

pub async fn open(config: Config) -> Result<Agent<Files>> {
    let lock = fs::File::create(config.state.with_extension("lock"))?;
    lock.try_lock().context("another agent works on these notes")?;
    let state = match fs::read_to_string(&config.state) {
        Ok(state) => Some(state),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
        Err(error) => return Err(error.into()),
    };
    let (rpc, seed) = (secret(&config.rpc)?, secret(&config.seed)?);
    let Config { server, pool, vault, from_block, log_blocks, fee, .. } = config;
    let settings = Settings { server, pool, vault, from_block, log_blocks, fee };
    let host = Files { http: Http::new()?, state: config.state, _lock: Arc::new(lock) };
    Agent::open(host, settings, rpc, &seed, state.as_deref()).await
}

/// Makes the seed of an owner's notes.
pub fn create_seed(path: &Path) -> Result<()> {
    let mut seed = [0; 32];
    getrandom::fill(&mut seed).map_err(|error| anyhow::anyhow!("no randomness: {error}"))?;
    let mut file = fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(path)?;
    writeln!(file, "{}", hex(&seed))?;
    Ok(file.sync_all()?)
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
