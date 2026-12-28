//! The agent of a vault: it holds the secrets and states of the vault's notes, proves, and checks what the server signs.
//!
//! Its state is one file, written before each step that shows the server anything, so that a crash loses no money. It
//! takes the pool's terms and tree from the chain, never from the server, which could use them to mark it.

use crate::{
    chain::{Chain, Deposited, closing, number},
    config::secret,
    keys::{evidence, signs_close, signs_state},
    service::{CENT, allowance, chargeable, price},
};
use anyhow::{Context, Result, bail, ensure};
use credit_host::{
    Hash, Note, Pool, Public, Signature, Tree, bytes, from_bytes, from_hex, hex, prove, seed, start, to_bytes, words,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha3::{Digest, Keccak256};
use std::{
    fs,
    io::Write,
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    time::Duration,
};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Settings {
    pub server: String,
    pub pool: String,
    /// The vault, which owns the notes.
    pub vault: String,
    pub from_block: u64,
    #[serde(default = "log_blocks")]
    pub log_blocks: u64,
    /// A file with the RPC's URL.
    pub rpc: PathBuf,
    /// A file with the seed of every note's secrets, in hexadecimal.
    pub seed: PathBuf,
    pub state: PathBuf,
    /// What the server says it takes on top of what a session spent, in percent. A charge past that is told.
    pub fee: u64,
}

fn log_blocks() -> u64 {
    10_000
}

/// Numbers whose deposit was never made leave gaps. One this long is the end.
const GAP: usize = 100;
/// How long the server is asked where a note stands, when the answer is not needed to go on.
const ASK: Duration = Duration::from_secs(10);

/// How far the state's one session has come.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
enum Step {
    /// The request may have reached the server. Its secret has not.
    Requested,
    /// The secret may have.
    Shown,
    /// The secret may have, and the server says it has not: the request is made again.
    Again,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Held {
    /// The note's place among this owner's, from which its secrets come.
    number: u64,
    /// Its place in the pool, once the deposit is final.
    index: Option<u64>,
    deposit: u64,
    expiry: u64,
    spends: u64,
    amount: u64,
    cost: u64,
    /// The server's signatures of the state, but before any session.
    proof_signature: Option<String>,
    pool_signature: Option<String>,
    step: Option<Step>,
    /// What the agent saw its session spend, in millionths of a dollar.
    seen: Option<u64>,
    /// The note was closed, or is being escaped from: it is spent no more.
    leaving: bool,
    /// Found again, and the server has not said yet whether it signed a later state.
    unsure: bool,
    /// Found again, so its state is the latest only as far as the server said.
    recovered: bool,
    /// The first state escaped from while the note could pay this much at most.
    left_from: Option<(u64, u64)>,
}

impl Held {
    /// Moves the session on, or back to its request. That its secret may be out is not forgotten.
    fn stand(&mut self, step: Step) {
        let out = self.unsure || matches!(self.step, Some(Step::Shown | Step::Again));
        self.step = Some(if out && step == Step::Requested { Step::Again } else { step });
    }

    fn new(number: u64, deposit: u64) -> Self {
        Self {
            number,
            index: None,
            deposit,
            expiry: 0,
            spends: 0,
            amount: deposit,
            cost: 0,
            proof_signature: None,
            pool_signature: None,
            step: None,
            seen: None,
            leaving: false,
            unsure: false,
            recovered: false,
            left_from: None,
        }
    }
}

#[derive(Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct State {
    notes: Vec<Held>,
    /// The pool's deposits so far, and the block they were read to.
    deposits: Vec<Deposited>,
    block: Option<u64>,
}

pub struct Agent {
    settings: Settings,
    http: reqwest::Client,
    chain: Chain,
    pool: Pool,
    pool_key: [u8; 32],
    master: Hash,
    vault: Hash,
    state: State,
    /// Held as long as the agent, so no other works on the same notes.
    _lock: fs::File,
}

/// Where a note's present state stands with the server.
enum Place {
    Step(Step),
    Settled,
    /// The note is closed, or was escaped from.
    Left,
}

/// Reads the server's answer. That a state had a session counts only with the evidence that the server has its secret.
/// Then it can take a cap off an escape from that state already, so taking the state it signed after costs no more.
/// Without, a server could charge a note for sessions it refused.
fn where_it_stands(note: &Note, said: &Value) -> Option<Place> {
    let shown = said["evidence"] == hex(&evidence(&note.secret(note.spends)));
    match said["stage"].as_str()? {
        "accepted" => Some(Place::Step(Step::Requested)),
        "open" | "ended" if shown => Some(Place::Step(Step::Shown)),
        "settled" if shown => Some(Place::Settled),
        "closed" | "escaped" => Some(Place::Left),
        _ => None,
    }
}

/// The adapter's operations, in its order.
enum Op {
    Deposit = 0,
    Close = 1,
    Escape = 2,
}

/// Bytes as the ABI's last argument: their length, then themselves, padded.
fn tail(data: &[u8]) -> Vec<u8> {
    let mut out = [&number(data.len() as u64), data].concat();
    out.resize(out.len().next_multiple_of(32), 0);
    out
}

/// A call as the vault's Gate takes it for the adapter, and as the pool takes it from the vault itself.
fn call(op: Op, function: &str, arguments: &[u8]) -> Value {
    let adapter = [&number(op as u64)[..], &number(64), &tail(arguments)].concat();
    let pool = [&Keccak256::digest(function.as_bytes())[..4], arguments].concat();
    json!({ "adapter": hex(&adapter), "pool": hex(&pool) })
}

/// Makes the seed of an owner's notes.
pub fn create_seed(path: &Path) -> Result<()> {
    let mut seed = [0; 32];
    getrandom::fill(&mut seed).map_err(|error| anyhow::anyhow!("no randomness: {error}"))?;
    let mut file = fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(path)?;
    writeln!(file, "{}", hex(&seed))?;
    Ok(file.sync_all()?)
}

impl Agent {
    pub async fn open(settings: Settings) -> Result<Self> {
        let lock = fs::File::create(settings.state.with_extension("lock"))?;
        lock.try_lock().context("another agent works on these notes")?;
        let state = match fs::read(&settings.state) {
            Ok(state) => serde_json::from_slice(&state).context("the agent's state")?,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => State::default(),
            Err(error) => return Err(error.into()),
        };
        let address = |text: &str| from_hex(text).and_then(|bytes| <[u8; 20]>::try_from(bytes).ok());
        let mut vault = [0; 32];
        vault[12..].copy_from_slice(&address(&settings.vault).context("vault is not an address")?);
        let chain = Chain::new(secret(&settings.rpc)?, address(&settings.pool).context("pool is not an address")?)?;
        let (pool, pool_key) = chain.pool().await?;
        chargeable(pool.cap, settings.fee)?;
        let master =
            from_hex(&secret(&settings.seed)?).and_then(|bytes| bytes.try_into().ok()).context("not a seed")?;
        let http = reqwest::Client::builder().timeout(Duration::from_secs(60)).build()?;
        Ok(Self {
            settings,
            http,
            chain,
            pool,
            pool_key,
            master: words(master),
            vault: words(vault),
            state,
            _lock: lock,
        })
    }

    /// Writes the state beside the old one, then puts it in its place.
    fn save(&self) -> Result<()> {
        let beside = self.settings.state.with_extension("new");
        let mut file = fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&beside)?;
        serde_json::to_writer(&mut file, &self.state)?;
        file.sync_all()?;
        fs::rename(&beside, &self.settings.state)?;
        // The rename itself must last too.
        let folder = self.settings.state.parent().filter(|folder| !folder.as_os_str().is_empty());
        Ok(fs::File::open(folder.unwrap_or(Path::new(".")))?.sync_all()?)
    }

    fn seed(&self, number: u64) -> Hash {
        seed(&self.master, &self.pool.domain, &self.vault, number)
    }

    fn start(&self, number: u64) -> Hash {
        start(&self.seed(number), &self.pool.domain)
    }

    /// The deposit of a new note, for the vault to make.
    pub async fn deposit(&mut self, amount: u64) -> Result<Value> {
        // Under a state that was lost, or an old copy of it, a note bought before would be taken for a new one.
        self.sync().await?;
        let next = self.state.notes.len() as u64;
        let starts: Vec<_> = (next..next + GAP as u64).map(|number| self.start(number)).collect();
        let made = |deposit: &Deposited| deposit.owner == self.vault && starts.contains(&deposit.start);
        ensure!(!self.state.deposits.iter().any(made), "the vault has notes this state lost: recover them first");
        let number_ = next;
        self.state.notes.push(Held::new(number_, amount));
        self.save()?;
        let start = bytes(self.start(number_));
        let call = call(Op::Deposit, "deposit(uint64,bytes32)", &[number(amount), start].concat());
        Ok(json!({ "note": number_, "amount": amount, "start": hex(&start), "call": call }))
    }

    /// Reads the pool's final deposits, and finds this owner's among them.
    pub async fn sync(&mut self) -> Result<()> {
        let (last, _) = self.chain.head("finalized").await?;
        let mut from = self.state.block.map_or(self.settings.from_block, |block| block + 1);
        while from <= last {
            let to = last.min(from + self.settings.log_blocks - 1);
            let known = self.state.deposits.len() as u64;
            self.state.deposits.extend(self.chain.deposits(known, from, to).await?);
            self.state.block = Some(to);
            from = to + 1;
        }
        let mut notes = std::mem::take(&mut self.state.notes);
        notes.iter_mut().filter(|held| held.index.is_none()).for_each(|held| self.adopt(held));
        self.state.notes = notes;
        self.save()
    }

    /// Gives a note its deposit, if the pool has it.
    fn adopt(&self, held: &mut Held) {
        let start = self.start(held.number);
        let made = |deposit: &&Deposited| deposit.start == start && deposit.owner == self.vault;
        if let Some(deposit) = self.state.deposits.iter().find(made) {
            (held.index, held.expiry) = (Some(deposit.index), deposit.expiry);
            (held.deposit, held.amount) = (deposit.amount, deposit.amount);
        }
    }

    fn tree(&self) -> Tree {
        let mut tree = Tree::default();
        self.state.deposits.iter().for_each(|deposit| _ = tree.push(deposit.leaf(&self.pool.domain)));
        tree
    }

    fn held(&mut self, number: u64) -> Result<&mut Held> {
        self.state.notes.get_mut(number as usize).with_context(|| format!("no note {number}"))
    }

    /// The note as the proofs and the pool see it.
    fn note(&self, held: &Held) -> Result<Note> {
        let index = held.index.with_context(|| format!("note {} has no final deposit", held.number))?;
        let seed = self.seed(held.number);
        let mut note = Note::new(seed, self.pool.domain, self.vault, held.deposit, held.expiry, index);
        (note.spends, note.amount, note.cost) = (held.spends, held.amount, held.cost);
        if let Some(signature) = &held.proof_signature {
            note.signature = Some(from_hex(signature).and_then(|bytes| from_bytes(&bytes)).context("a signature")?);
        }
        Ok(note)
    }

    async fn post(&self, path: &str, body: impl Into<reqwest::Body>) -> Result<Value> {
        let url = format!("{}{path}", self.settings.server.trim_end_matches('/'));
        let answer = self.http.post(url).header("content-type", "application/json").body(body).send().await?;
        let status = answer.status();
        let said: Value = answer.json().await.with_context(|| format!("the server answered {status}"))?;
        ensure!(status.is_success(), "the server declined: {}", said["error"].as_str().unwrap_or("no reason"));
        Ok(said)
    }

    async fn spend(&self, public: &Public, proof: Vec<u8>) -> Result<Value> {
        self.post("/v1/spend", [to_bytes(public), proof].concat()).await
    }

    /// Opens a session from a note that covers one, or goes on with one that was not opened to its end. The answer
    /// holds the session's key.
    pub async fn session(&mut self, now: u64) -> Result<Value> {
        let until = self.pool.until(now);
        // Near its expiry a note is spent no more: it is closed, or escaped from, while there is time.
        let lives = |note: &&Held| note.expiry >= until && !note.leaving && !note.unsure;
        // One that ended is not gone on with, unless the server says it never began.
        let goes_on = |note: &&Held| note.step == Some(Step::Again) || note.step.is_some() && note.seen.is_none();
        let begun = |note: &&Held| lives(note) && goes_on(note);
        let number = match self.state.notes.iter().find(begun) {
            Some(note) => note.number,
            None => {
                self.sync().await?;
                let covers = |note: &&Held| {
                    let left = note.amount - note.cost;
                    lives(note) && note.index.is_some() && note.step.is_none() && left >= self.pool.cap
                };
                self.state.notes.iter().find(covers).context("no note covers a session")?.number
            }
        };
        let held = self.held(number)?.clone();
        let note = self.note(&held)?;
        if held.step != Some(Step::Shown) {
            let (public, witness) = note.request(&self.tree(), &self.pool, now);
            let proof = prove(&public, &witness).map_err(|rule| anyhow::anyhow!("the note breaks a rule: {rule:?}"))?;
            self.held(number)?.stand(Step::Requested);
            self.save()?;
            let said = match self.spend(&public, proof).await {
                Ok(said) => said,
                Err(error) => return Err(self.behind(number, error).await),
            };
            // Only now is the secret evidence of a session the server owes.
            ensure!(said["stage"] == "accepted", "the server did not say it accepted note {number}'s request");
            self.held(number)?.stand(Step::Shown);
            self.save()?;
        }
        let secret = json!({ "secret": hex(&bytes(note.secret(note.spends))) });
        let opened = match self.post("/v1/session", secret.to_string()).await {
            Ok(opened) => opened,
            Err(error) => return Err(self.behind(number, error).await),
        };
        ensure!(opened["key"].is_string(), "note {number}'s session has no key: it is {}", opened["stage"]);
        self.held(number)?.seen = None;
        self.save()?;
        let limit = allowance(self.pool.cap, self.settings.fee);
        let url = format!("{}/v1", self.settings.server);
        Ok(json!({ "note": number, "url": url, "key": opened["key"], "ends": opened["ends"], "limit": limit }))
    }

    /// Where the server says a note's present state stands.
    async fn stage(&self, note: &Note) -> Result<Value> {
        self.post("/v1/status", json!({ "nullifier": hex(&bytes(note.nullifier(note.spends))) }).to_string()).await
    }

    /// Brings a note to where the server shows that it stands, through every state it signed, and tells what each cost.
    async fn catch_up(&self, held: &mut Held, settled: &mut Vec<Value>) -> Result<()> {
        loop {
            let note = self.note(held)?;
            let said = self.stage(&note).await?;
            match where_it_stands(&note, &said) {
                Some(Place::Settled) => {
                    held.stand(Step::Shown);
                    settled.push(self.take(held, &said)?);
                    continue;
                }
                Some(Place::Step(step)) => held.stand(step),
                Some(Place::Left) => held.leaving = true,
                None => {
                    ensure!(said["stage"] == "unknown", "the server does not show where note {} stands", held.number);
                }
            }
            return Ok(());
        }
    }

    /// Whether the server showed in time where the note stands. What it signed before it failed is taken all the same.
    async fn caught_up(&self, held: &mut Held, settled: &mut Vec<Value>) -> bool {
        matches!(tokio::time::timeout(ASK, self.catch_up(held, settled)).await, Ok(Ok(())))
    }

    /// After the server refused a call: asks where the note stands, so that the next call goes on from there. A state
    /// the server signed is left for `settle` to take, which tells what it cost. Nor is the state after it asked for,
    /// or the server would learn which sessions are one note's.
    async fn behind(&mut self, number: u64, error: anyhow::Error) -> anyhow::Error {
        match self.look(number).await {
            Ok(()) => error.context(format!("note {number}")),
            Err(error) => error,
        }
    }

    async fn look(&mut self, number: u64) -> Result<()> {
        let held = self.held(number)?.clone();
        let note = self.note(&held)?;
        let Ok(Ok(said)) = tokio::time::timeout(ASK, self.stage(&note)).await else { return Ok(()) };
        let held = self.held(number)?;
        match where_it_stands(&note, &said) {
            Some(Place::Settled) => held.stand(Step::Shown),
            Some(Place::Step(step)) => held.stand(step),
            Some(Place::Left) => held.leaving = true,
            None => return Ok(()),
        }
        self.save()
    }

    /// Ends a session. `seen` is what its calls' answers said they cost, in millionths of a dollar.
    pub async fn end(&mut self, number: u64, seen: u64) -> Result<Value> {
        let held = self.held(number)?;
        ensure!(held.step == Some(Step::Shown), "note {number} has no session");
        // Kept whatever the server answers, to hold what it charges against.
        held.seen = Some(seen);
        let held = held.clone();
        self.save()?;
        let note = self.note(&held)?;
        let secret = json!({ "secret": hex(&bytes(note.secret(note.spends))) });
        let ended = match self.post("/v1/session/end", secret.to_string()).await {
            Ok(ended) => ended,
            Err(error) => return Err(self.behind(number, error).await),
        };
        Ok(json!({ "note": number, "stage": ended["stage"] }))
    }

    /// Takes the server's signature of one note's session, or of every one that has it. Asked for together, the server
    /// can tell they have one owner.
    pub async fn settle(&mut self, only: Option<u64>) -> Result<Value> {
        let mut settled = vec![];
        let waits = |note: &&Held| note.step == Some(Step::Shown) && only.is_none_or(|only| only == note.number);
        let waiting: Vec<_> = self.state.notes.iter().filter(waits).map(|note| note.number).collect();
        for number in waiting {
            let mut held = self.held(number)?.clone();
            let note = self.note(&held)?;
            let said = self.stage(&note).await?;
            if said["stage"] != "settled" {
                settled.push(json!({ "note": number, "stage": said["stage"] }));
                continue;
            }
            let shown = matches!(where_it_stands(&note, &said), Some(Place::Settled));
            ensure!(shown, "the server charges note {number} for a session it cannot show: escape from it");
            settled.push(self.take(&mut held, &said)?);
            *self.held(number)? = held;
            self.save()?;
        }
        Ok(json!(settled))
    }

    /// Moves a note to the state the server signed after its session, if both signatures hold.
    fn take(&self, held: &mut Held, said: &Value) -> Result<Value> {
        let (number, mut note) = (held.number, self.note(held)?);
        let bytes = |name: &str| said[name].as_str().and_then(from_hex);
        let cost = said["cost"].as_u64().context("a settled session without a cost")?;
        let signed = credit::signed(&self.pool.domain, &note.next_state(), cost);
        let proof: Option<Signature> = bytes("proofSignature").and_then(|bytes| from_bytes(&bytes));
        let pool = bytes("poolSignature").filter(|signature| signs_state(&self.pool_key, &signed, signature));
        // Both signatures or none: the note is spent on with one and escaped from with the other.
        let (Some(proof), Some(pool)) = (proof, pool) else {
            bail!("the server's signature of note {number} does not hold: escape from it");
        };
        ensure!(
            cost.is_multiple_of(CENT) && note.settle(&self.pool, cost, proof),
            "the server signed another state of note {number}: escape from it"
        );
        // A charge past what was spent costs less than the cap an escape from the state before would lose, so the state
        // is held all the same, and the agent told. Unknown when the agent did not end the session itself.
        let more = held.seen.map(|seen| cost > price(seen, self.settings.fee));
        (held.spends, held.amount, held.cost) = (note.spends, note.amount, note.cost);
        held.proof_signature = note.signature.as_ref().map(|signature| hex(&to_bytes(signature)));
        held.pool_signature = Some(hex(&pool));
        (held.step, held.seen) = (None, None);
        Ok(json!({
            "note": number, "stage": "settled", "sessions": note.spends, "cost": cost, "left": note.left(),
            "overcharged": more,
        }))
    }

    /// The server's consent to close a note at what is left, as the vault sends it to the pool.
    pub async fn close(&mut self, number_: u64) -> Result<Value> {
        self.sync().await?;
        let held = self.held(number_)?.clone();
        ensure!(held.step != Some(Step::Shown), "note {number_} has a session that is not settled");
        ensure!(!held.unsure, "note {number_} is not all recovered");
        let note = self.note(&held)?;
        let (public, witness) = note.close(&self.tree(), &self.pool);
        let proof = prove(&public, &witness).map_err(|rule| anyhow::anyhow!("the note breaks a rule: {rule:?}"))?;
        self.held(number_)?.leaving = true;
        self.save()?;
        let closed = match self.spend(&public, proof).await {
            Ok(closed) => closed,
            Err(error) => return Err(self.behind(number_, error).await),
        };
        let signature = closed["poolSignature"].as_str().and_then(from_hex).context("a close without a signature")?;
        let agreed = closing(&self.pool.domain, note.index, note.left());
        ensure!(signs_close(&self.pool_key, &agreed, &signature), "the server signed another closing: escape");
        let arguments = [&number(note.index)[..], &number(note.left()), &number(96), &tail(&signature)].concat();
        let call = call(Op::Close, "close(uint256,uint64,bytes)", &arguments);
        Ok(json!({ "note": number_, "index": note.index, "payout": note.left(), "call": call }))
    }

    /// The opening of a note's latest state, to leave without the server. From a state that is not the latest an escape
    /// costs a cap, so a server that still answers is asked for one it signed since: `settled` tells what each cost.
    /// `unsettled` says that a session from this state is not, for which the server may take a cap off the payout, and
    /// `unsure` that this state may not be the latest. Once an escape from it was cancelled it is not, whatever the
    /// server says, and each further try costs a cap: the call is given again only to an owner that insists.
    pub async fn escape(&mut self, number_: u64, insist: bool) -> Result<Value> {
        // The chain is read only for a note not seen there yet: leaving must not wait for an RPC.
        if self.held(number_)?.index.is_none() {
            self.sync().await?;
        }
        let (mut held, mut settled) = (self.held(number_)?.clone(), vec![]);
        if self.caught_up(&mut held, &mut settled).await {
            held.unsure = false;
        }
        held.leaving = true;
        *self.held(number_)? = held.clone();
        self.save()?;
        let note = self.note(&held)?;
        // Without an answer from the chain the owner still gets its call.
        let most = tokio::time::timeout(ASK, self.chain.most(note.index)).await;
        let mut payout = note.left();
        if let Ok(Ok(most)) = most {
            let cancelled = held.left_from.is_some_and(|(spends, before)| spends == note.spends && most < before);
            ensure!(
                insist || !cancelled,
                "an escape from this state of note {number_} was cancelled, so there may be a later one, and another \
                 escape may cost a cap: insist to have the call"
            );
            // A later state asked for before the chain cancelled the first is not the one that was cancelled.
            if held.left_from.is_none_or(|(_, before)| before != most) {
                held.left_from = Some((note.spends, most));
                *self.held(number_)? = held.clone();
                self.save()?;
            }
            payout = payout.min(most);
        }
        let unsettled = matches!(held.step, Some(Step::Shown | Step::Again));
        let signature = held.pool_signature.as_deref().map_or(Some(vec![]), from_hex).context("a signature")?;
        let state = note.opening();
        let arguments = [
            &number(note.index)[..],
            &number(state.amount),
            &number(state.cost),
            &bytes(state.blind),
            &bytes(state.current),
            &bytes(state.next),
            &number(7 * 32),
            &tail(&signature),
        ]
        .concat();
        let call = call(Op::Escape, "escape(uint256,(uint64,uint64,bytes32,bytes32,bytes32),bytes)", &arguments);
        Ok(json!({
            "note": number_, "index": note.index, "payout": payout, "settled": settled, "unsettled": unsettled,
            "unsure": held.unsure, "recovered": held.recovered, "call": call,
        }))
    }

    /// Finds every note again from the seed, the chain and the server, for an owner that lost its state. The server
    /// sees the notes' sessions asked for together, so what it learns of them is the price of this. A note it does not
    /// answer for is held as unsure: it can be escaped from, and asked for again by the same call. So can a note whose
    /// deposit was not final the last time.
    pub async fn recover(&mut self) -> Result<Value> {
        self.sync().await?;
        let held = self.state.notes.len();
        let found = self.find(held as u64);
        self.state.notes.extend(found);
        self.save()?;
        let unsure = |note: &Held| note.unsure && note.index.is_some();
        ensure!(held == 0 || self.state.notes.iter().any(unsure), "there is no note this state does not hold");
        for number in 0..self.state.notes.len() as u64 {
            let mut held = self.held(number)?.clone();
            if held.unsure && held.index.is_some() {
                held.unsure = !self.caught_up(&mut held, &mut vec![]).await;
                *self.held(number)? = held;
                self.save()?;
            }
        }
        Ok(self.notes())
    }

    /// This seed's notes from a number on, as they were deposited. One without a deposit may still have it to come.
    fn find(&self, from: u64) -> Vec<Held> {
        let (mut notes, mut last) = (vec![], 0);
        while notes.len() < last + GAP {
            let mut held = Held::new(from + notes.len() as u64, 0);
            (held.unsure, held.recovered) = (true, true);
            self.adopt(&mut held);
            let made = held.index.is_some();
            notes.push(held);
            if made {
                last = notes.len();
            }
        }
        notes.truncate(last);
        notes
    }

    pub fn notes(&self) -> Value {
        let notes = self.state.notes.iter().map(|note| {
            json!({
                "note": note.number, "index": note.index, "expiry": note.expiry, "left": note.amount - note.cost,
                "sessions": note.spends, "step": note.step, "leaving": note.leaving, "unsure": note.unsure,
                "recovered": note.recovered,
            })
        });
        json!({ "notes": notes.collect::<Vec<_>>(), "poolNotes": self.state.deposits.len() })
    }
}
