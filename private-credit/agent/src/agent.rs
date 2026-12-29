//! The agent of a vault: it holds the secrets and states of the vault's notes, proves, and checks what the server signs.
//!
//! Its state is kept before each step that shows the server anything, so that a crash loses no money. It takes the
//! pool's terms and tree from the chain, never from the server, which could use them to mark it.

use crate::{
    Host,
    chain::{Chain, Deposited, closing, keccak, number, too_long},
    keys::{evidence, signs_close, signs_state},
    terms::{CENT, allowance, chargeable, price},
};
use anyhow::{Context, Result, bail, ensure};
use credit_host::{
    Hash, Note, Pool, Public, Signature, Tree, bytes, from_bytes, from_hex, hex, prove, seed, start, to_bytes, words,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::time::Duration;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Settings {
    pub server: String,
    pub pool: String,
    /// The vault, which owns the notes.
    pub vault: String,
    pub from_block: u64,
    /// The most blocks one eth_getLogs may span, if the RPC has a limit that it does not tell by refusing.
    pub log_blocks: Option<u64>,
    /// What the server says it takes on top of what a session spent, in percent. A charge past that is told.
    pub fee: u64,
}

/// Numbers whose deposit was never made leave gaps. One this long is the end.
const GAP: usize = 100;
/// How long the server may take to answer.
const ANSWER: Duration = Duration::from_secs(60);
/// How long the server or the chain is asked where a note stands, when the answer is not needed to go on.
const ASK: Duration = Duration::from_secs(10);
/// Blocks behind the latest at which the pool is asked for its count, so that every node of an RPC has the block.
const LAG: u64 = 20;
/// A range of blocks up to this long is not halved, if an RPC refuses to give its logs.
const LEAST: u64 = 500;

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
    /// The deposit was made, and is not final yet.
    #[serde(default)]
    waiting: bool,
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
            waiting: false,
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

pub struct Agent<H> {
    host: H,
    settings: Settings,
    chain: Chain<H>,
    pool: Pool,
    pool_key: [u8; 32],
    master: Hash,
    vault: Hash,
    state: State,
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
    let pool = [&keccak(function.as_bytes())[..4], arguments].concat();
    json!({ "adapter": hex(&adapter), "pool": hex(&pool) })
}

fn address(text: &str) -> Option<[u8; 20]> {
    from_hex(text)?.try_into().ok()
}

fn parse(state: Option<&str>) -> Result<State> {
    state.map_or(Ok(State::default()), |state| serde_json::from_str(state).context("the agent's state"))
}

/// What an agent is told to do, by [`Agent::act`].
pub const USAGE: &str = "deposit <amount> | session | end <note> <seen> | settle [note] | close <note> | \
                         escape <note> [insist] | notes | recover";

impl<H: Host> Agent<H> {
    /// An agent in the state it saved last, if any. `seed` is the seed of every note's secrets, in hexadecimal.
    pub async fn open(host: H, settings: Settings, rpc: String, seed: &str, state: Option<&str>) -> Result<Self> {
        let mut vault = [0; 32];
        vault[12..].copy_from_slice(&address(&settings.vault).context("vault is not an address")?);
        let chain = Chain::new(host.clone(), rpc, address(&settings.pool).context("pool is not an address")?);
        let master = from_hex(seed).and_then(|bytes| bytes.try_into().ok()).context("not a seed")?;
        let state = parse(state)?;
        let (pool, pool_key) = chain.pool().await?;
        chargeable(pool.cap, settings.fee)?;
        Ok(Self { host, settings, chain, pool, pool_key, master: words(master), vault: words(vault), state })
    }

    /// Does what the words say, as [`USAGE`] lists them. Amounts are in millionths of a dollar.
    pub async fn act(&mut self, words: &[&str]) -> Result<Value> {
        match words {
            ["deposit", amount] => self.deposit(amount.parse()?).await,
            ["session"] => self.session(self.host.now() / 1000).await,
            ["end", note, seen] => self.end(note.parse()?, seen.parse()?).await,
            ["settle"] => self.settle(None).await,
            ["settle", note] => self.settle(Some(note.parse()?)).await,
            ["close", note] => self.close(note.parse()?).await,
            ["escape", note] => self.escape(note.parse()?, false).await,
            ["escape", note, "insist"] => self.escape(note.parse()?, true).await,
            ["notes"] => self.look().await,
            ["recover"] => self.recover().await,
            _ => bail!("no such call: {}. There are: {USAGE}", words.join(" ")),
        }
    }

    fn save(&self) -> Result<()> {
        self.host.save(&serde_json::to_string(&self.state)?)
    }

    fn seed(&self, number: u64) -> Hash {
        seed(&self.master, &self.pool.domain, &self.vault, number)
    }

    fn start(&self, number: u64) -> Hash {
        start(&self.seed(number), &self.pool.domain)
    }

    /// Whether the pool has notes of this owner that the state does not: it was lost, or is an old copy.
    fn misses(&self) -> bool {
        let next = self.state.notes.len() as u64;
        let starts: Vec<_> = (next..next + GAP as u64).map(|number| self.start(number)).collect();
        let made = |deposit: &Deposited| deposit.owner == self.vault && starts.contains(&deposit.start);
        self.state.deposits.iter().any(made)
    }

    /// The notes, after a look at the chain. Those the state does not hold are found again.
    async fn look(&mut self) -> Result<Value> {
        self.sync().await?;
        if self.misses() { self.recover().await } else { Ok(self.notes()) }
    }

    /// The deposit of a new note, for the vault to make.
    pub async fn deposit(&mut self, amount: u64) -> Result<Value> {
        self.sync().await?;
        // One bought before would be taken for a new one.
        ensure!(!self.misses(), "the vault has notes this state lost: recover them first");
        let next = self.state.notes.len() as u64;
        let number_ = next;
        self.state.notes.push(Held::new(number_, amount));
        self.save()?;
        let start = bytes(self.start(number_));
        let call = call(Op::Deposit, "deposit(uint64,bytes32)", &[number(amount), start].concat());
        Ok(json!({ "note": number_, "amount": amount, "start": hex(&start), "call": call }))
    }

    /// Reads the pool's final deposits, and finds this owner's among them. The pool's own count says whether the RPC left
    /// one out. It is asked for near the latest block, whose state every RPC still has, so the deposits are read to there.
    pub async fn sync(&mut self) -> Result<()> {
        let (last, _) = self.chain.head("finalized").await?;
        let looked_for = self.state.notes.iter().any(|held| held.index.is_none());
        let mut new = vec![];
        if looked_for || self.from() <= last {
            new = self.read_on(last, looked_for).await?;
        }
        let mut notes = std::mem::take(&mut self.state.notes);
        for held in notes.iter_mut().filter(|held| held.index.is_none()) {
            self.adopt(held);
            held.waiting = held.index.is_none() && new.iter().any(|deposit| self.made(held.number, deposit));
        }
        self.state.notes = notes;
        self.save()
    }

    /// The first block that was not read yet.
    fn from(&self) -> u64 {
        self.state.block.map_or(self.settings.from_block, |block| block + 1)
    }

    /// Takes in the deposits up to the last final block, and gives those after it: up to the latest if `newest`.
    async fn read_on(&mut self, last: u64, newest: bool) -> Result<Vec<Deposited>> {
        let latest = self.chain.head("latest").await?.0;
        let tip = latest.saturating_sub(LAG).max(last);
        let mut new = vec![];
        // Unless this node is behind one that was asked before.
        if self.from() <= tip {
            let mut deposits = self.all_to(tip).await?;
            new = deposits.split_off(deposits.partition_point(|(block, _)| *block <= last));
            self.state.deposits.extend(deposits.into_iter().map(|(_, deposit)| deposit));
            self.state.block = self.state.block.max(Some(last));
        }
        let next = self.from().max(tip + 1);
        if newest && next <= latest {
            // Not every node may have these blocks yet, so nothing rests on them.
            new.extend(self.chain.deposits(next, latest).await.unwrap_or_default());
        }
        Ok(new.into_iter().map(|(_, deposit)| deposit).collect())
    }

    /// The deposits from the first block that was not read yet to `tip`, if with those before they are all there are.
    async fn all_to(&mut self, tip: u64) -> Result<Vec<(u64, Deposited)>> {
        let count = self.chain.count(tip).await?;
        loop {
            let deposits = self.deposits(self.from(), tip).await?;
            let known = self.state.deposits.len() as u64;
            let next = |(at, (_, deposit)): (usize, &(u64, Deposited))| deposit.index == known + at as u64;
            if known + deposits.len() as u64 == count && deposits.iter().enumerate().all(next) {
                return Ok(deposits);
            }
            ensure!(self.state.block.is_some(), "the RPC left out a deposit");
            // Or what it told before was wrong. The pool still has all of it, and says where the notes not used yet are.
            (self.state.deposits, self.state.block) = (vec![], None);
            let unused = |held: &&mut Held| held.spends == 0 && !matches!(held.step, Some(Step::Shown | Step::Again));
            self.state.notes.iter_mut().filter(unused).for_each(|held| held.index = None);
        }
    }

    /// The deposits in a range of blocks, in as few calls as the RPC allows.
    async fn deposits(&self, mut from: u64, last: u64) -> Result<Vec<(u64, Deposited)>> {
        let mut span = self.settings.log_blocks.unwrap_or(u64::MAX).max(1);
        let mut deposits: Vec<(u64, Deposited)> = vec![];
        while from <= last {
            let to = last.min(from.saturating_add(span - 1));
            match self.chain.deposits(from, to).await {
                Ok(more) => {
                    let blocks: Vec<_> = more.iter().map(|(block, _)| *block).collect();
                    let within = blocks.iter().all(|block| (from..=to).contains(block));
                    ensure!(within && blocks.is_sorted(), "the RPC told of blocks it was not asked for");
                    deposits.extend(more);
                    from = to + 1;
                }
                Err(error) if too_long(&error) && to - from >= LEAST => span = (to - from).div_ceil(2),
                Err(error) => return Err(error),
            }
        }
        Ok(deposits)
    }

    /// Gives a note its deposit, if the pool has it.
    fn adopt(&self, held: &mut Held) {
        if let Some(deposit) = self.state.deposits.iter().find(|deposit| self.made(held.number, deposit)) {
            (held.index, held.expiry) = (Some(deposit.index), deposit.expiry);
            (held.deposit, held.amount) = (deposit.amount, deposit.amount);
        }
    }

    /// Whether a deposit is this owner's note of that number.
    fn made(&self, number: u64, deposit: &Deposited) -> bool {
        deposit.owner == self.vault && deposit.start == self.start(number)
    }

    fn tree(&self) -> Tree {
        let mut tree = Tree::default();
        self.state.deposits.iter().for_each(|deposit| _ = tree.push(deposit.leaf(&self.pool.domain)));
        tree
    }

    fn held(&mut self, number: u64) -> Result<&mut Held> {
        usize::try_from(number)
            .ok()
            .and_then(|at| self.state.notes.get_mut(at))
            .with_context(|| format!("no note {number}"))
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

    async fn post(&self, path: &str, body: impl Into<Vec<u8>>, limit: Duration) -> Result<Value> {
        let url = format!("{}{path}", self.settings.server.trim_end_matches('/'));
        let (status, said) =
            self.host.post(&url, "application/json", body.into(), limit).await.context("the server")?;
        let said: Value = serde_json::from_slice(&said).with_context(|| format!("the server answered {status}"))?;
        let fine = (200..300).contains(&status);
        ensure!(fine, "the server declined: {}", said["error"].as_str().unwrap_or("no reason"));
        Ok(said)
    }

    async fn spend(&self, public: &Public, proof: Vec<u8>) -> Result<Value> {
        self.post("/v1/spend", [to_bytes(public), proof].concat(), ANSWER).await
    }

    /// Opens a session from a note that covers one, or goes on with one that was not opened to its end. The answer
    /// holds the session's key, and what was settled on the way: a session gone on with may be over, and its key never
    /// came.
    pub async fn session(&mut self, now: u64) -> Result<Value> {
        let (mut over, mut settled, mut stuck) = (vec![], vec![], None);
        loop {
            let (number, gone_on) = match self.pays(now, &over).await {
                Ok(pays) => pays,
                Err(error) => return Err(stuck.unwrap_or(error)),
            };
            let opened = self.open_session(number, now).await?;
            if opened["key"].is_string() {
                self.held(number)?.seen = None;
                self.save()?;
                let limit = allowance(self.pool.cap, self.settings.fee);
                let url = format!("{}/v1", self.settings.server);
                return Ok(json!({
                    "note": number, "url": url, "key": opened["key"], "ends": opened["ends"], "limit": limit,
                    "settled": settled,
                }));
            }
            // A server that takes a new request and gives no key gets no other secret.
            ensure!(gone_on, "note {number}'s session has no key: it is {}", opened["stage"]);
            match self.settle(Some(number)).await {
                Ok(steps) if steps[0]["stage"] == "settled" => settled.push(steps[0].clone()),
                Ok(_) => over.push(number),
                // Another note may still pay.
                Err(error) => {
                    over.push(number);
                    stuck.get_or_insert(error);
                }
            }
        }
    }

    /// The note the next session is paid from, and whether the server has its secret already. Not one in `over`.
    async fn pays(&mut self, now: u64, over: &[u64]) -> Result<(u64, bool)> {
        let until = self.pool.until(now);
        // Near its expiry a note is spent no more: it is closed, or escaped from, while there is time.
        let lives = |note: &&Held| note.expiry >= until && !note.leaving && !note.unsure;
        // One that ended is not gone on with, unless the server says it never began.
        let goes_on = |note: &&Held| note.step == Some(Step::Again) || note.step.is_some() && note.seen.is_none();
        let begun = |note: &&Held| lives(note) && goes_on(note) && !over.contains(&note.number);
        if let Some(note) = self.state.notes.iter().find(begun) {
            return Ok((note.number, note.step == Some(Step::Shown)));
        }
        self.sync().await?;
        let covers = |note: &&Held| {
            let left = note.amount - note.cost;
            lives(note) && note.index.is_some() && note.step.is_none() && left >= self.pool.cap
        };
        Ok((self.state.notes.iter().find(covers).context("no note covers a session")?.number, false))
    }

    /// Shows the server the note's secret, after its request if that is not accepted yet.
    async fn open_session(&mut self, number: u64, now: u64) -> Result<Value> {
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
        match self.post("/v1/session", secret.to_string(), ANSWER).await {
            Ok(opened) => Ok(opened),
            Err(error) => Err(self.behind(number, error).await),
        }
    }

    /// Where the server says a note's present state stands.
    async fn stage(&self, note: &Note, limit: Duration) -> Result<Value> {
        let nullifier = json!({ "nullifier": hex(&bytes(note.nullifier(note.spends))) });
        self.post("/v1/status", nullifier.to_string(), limit).await
    }

    /// Brings a note to where the server shows that it stands, through every state it signed, and tells what each cost.
    async fn catch_up(&self, held: &mut Held, settled: &mut Vec<Value>) -> Result<()> {
        let started = self.host.now();
        loop {
            let note = self.note(held)?;
            let left = ASK.saturating_sub(Duration::from_millis(self.host.now().saturating_sub(started)));
            ensure!(!left.is_zero(), "the server takes too long");
            let said = self.stage(&note, left).await?;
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
        self.catch_up(held, settled).await.is_ok()
    }

    /// After the server refused a call: asks where the note stands, so that the next call goes on from there. A state
    /// the server signed is left for `settle` to take, which tells what it cost. Nor is the state after it asked for,
    /// or the server would learn which sessions are one note's.
    async fn behind(&mut self, number: u64, error: anyhow::Error) -> anyhow::Error {
        match self.where_now(number).await {
            Ok(()) => error.context(format!("note {number}")),
            Err(error) => error,
        }
    }

    async fn where_now(&mut self, number: u64) -> Result<()> {
        let held = self.held(number)?.clone();
        let note = self.note(&held)?;
        let Ok(said) = self.stage(&note, ASK).await else { return Ok(()) };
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
        let ended = match self.post("/v1/session/end", secret.to_string(), ANSWER).await {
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
            let said = self.stage(&note, ANSWER).await?;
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
        let most = self.chain.most(note.index, ASK).await;
        let mut payout = note.left();
        if let Ok(most) = most {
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
        let now = self.host.now() / 1000;
        let notes = self.state.notes.iter().map(|note| {
            let (left, last) = (note.amount - note.cost, self.pool.last(note.expiry));
            let covers = note.index.is_some() && !note.leaving && !note.unsure && now <= last && left >= self.pool.cap;
            json!({
                "note": note.number, "index": note.index, "waiting": note.waiting, "expiry": note.expiry, "left": left,
                "sessions": note.spends, "step": note.step, "leaving": note.leaving, "unsure": note.unsure,
                "recovered": note.recovered, "lastSession": last, "covers": covers,
            })
        });
        json!({ "notes": notes.collect::<Vec<_>>(), "poolNotes": self.state.deposits.len() })
    }
}
