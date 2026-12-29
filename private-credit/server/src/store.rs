//! Everything the server must not forget, in one SQLite file. Each method is one transaction, on disk before it returns:
//! the server answers only with what a crash cannot take back.

use anyhow::{Result, ensure};
use credit_agent::keys::evidence;
use credit_host::{Hash, Public, REQUEST, bytes, hex, words};
use rusqlite::{Connection, OptionalExtension, Transaction, TransactionBehavior, params};
use std::{
    fs,
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::Path,
};

/// Why the server turns something away.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Declined {
    /// Not this pool's key, domain, cap or time, or a root it never had.
    Statement,
    /// The proof does not hold.
    Proof,
    /// The nullifier was seen before.
    Spent,
    /// Not the secret of a request it accepted.
    Secret,
    /// The note is not the pool's, or no longer, or is worth less there than the close says.
    Note,
    /// The server has not seen the chain's latest blocks, or its key has signed enough.
    Unavailable,
}

/// Where a spend stands. An owner is served from `Open` on, and the server can prove it from the same moment.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(i64)]
pub enum Stage {
    /// A request it accepted, whose secret it does not have.
    Accepted = 1,
    /// The secret is here, and the session runs or its last calls do.
    Open = 2,
    /// The session is over, and so are its calls.
    Ended = 3,
    /// The next state is signed.
    Settled = 4,
    /// The server agreed to close the note.
    Closed = 5,
    /// An escape opened this state, or named it as the next, before the server had its secret.
    Escaped = 6,
}

impl Stage {
    fn from(value: i64) -> Self {
        [Self::Accepted, Self::Open, Self::Ended, Self::Settled, Self::Closed, Self::Escaped][value as usize - 1]
    }
}

#[derive(Clone, Debug)]
pub struct Spend {
    pub nullifier: Hash,
    pub stage: Stage,
    pub next_state: Hash,
    /// The session's key, until it is over.
    pub key: Option<String>,
    /// When the request was accepted, then when the session ends, then when it did.
    pub ends: u64,
    /// An escape named this state, so the answer may have made its secret public.
    pub named: bool,
    /// What shows that the server has the state's secret.
    pub evidence: Option<[u8; 32]>,
    /// What the session's calls cost so far, in millionths of a dollar.
    pub usage: u64,
    /// What the session pays on top of its usage, in percent.
    pub fee: u64,
    /// What the session paid, once settled.
    pub cost: Option<u64>,
    /// The signatures of the next state, or of the closing in `pool_signature`.
    pub proof_signature: Option<Vec<u8>>,
    pub pool_signature: Option<Vec<u8>>,
    /// On a close, the note and what it pays.
    pub index: Option<u64>,
    pub payout: Option<u64>,
}

/// A deposit as the chain tells it.
#[derive(Clone, Copy, Debug)]
pub struct Deposit {
    pub index: u64,
    pub leaf: Hash,
    pub root: Hash,
    pub expiry: u64,
}

/// What can happen to a note after its deposit.
#[derive(Clone, Copy, Debug)]
pub enum Event {
    Escaped { index: u64, current: Hash, next: Hash, due: u64 },
    Cut { index: u64 },
    Cancelled { index: u64, most: u64 },
    Settled { index: u64 },
}

/// What a session's calls hold of it: those under way, and those whose cost was not told yet.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Held {
    pub calls: u64,
    pub most: u64,
}

/// A call that is over and whose cost was not told.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Untold {
    pub call: i64,
    /// Its name at the provider.
    pub name: String,
    pub over: u64,
    /// Its answer came to its end, so the provider is done with it too.
    pub whole: bool,
}

/// A transaction the server owes the chain.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Duty {
    /// Show an escape's secret before it is due.
    Answer { index: u64, secret: Hash },
    /// Finish an escape that is due.
    Finish { index: u64 },
    /// Take what an expired note leaves.
    Expire { index: u64 },
}

/// How long an accepted request waits for its secret, in seconds. Past it the owner proves again, against a time that
/// still leaves its note the window.
const ACCEPTED: u64 = 3600;

/// leanSPHINCS is specified for 2^24 signatures under one key. The pool is replaced well before.
const MOST_SIGNATURES: u64 = (1 << 24) - (1 << 20);

/// `calls` are those to the models that are not paid for: `most` is what one may cost, `name` its name at the provider,
/// `over` when the server heard its last, if it did, and `whole` whether that was the answer's end. `fates` is what
/// became of notes on chain, kept apart from `notes` since it may be read before the deposit is final.
const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS meta (name TEXT PRIMARY KEY, value ANY NOT NULL) STRICT;
CREATE TABLE IF NOT EXISTS notes (
    idx INTEGER PRIMARY KEY, leaf BLOB NOT NULL UNIQUE, expiry INTEGER NOT NULL
) STRICT;
CREATE TABLE IF NOT EXISTS fates (
    idx INTEGER PRIMARY KEY, settled INTEGER NOT NULL DEFAULT 0, most INTEGER
) STRICT;
CREATE TABLE IF NOT EXISTS roots (root BLOB PRIMARY KEY) STRICT;
CREATE TABLE IF NOT EXISTS escapes (
    idx INTEGER PRIMARY KEY, current BLOB NOT NULL, next BLOB NOT NULL, due INTEGER NOT NULL,
    cut INTEGER NOT NULL DEFAULT 0
) STRICT;
CREATE TABLE IF NOT EXISTS spends (
    nullifier BLOB PRIMARY KEY, stage INTEGER NOT NULL, next_state BLOB NOT NULL, secret BLOB, key TEXT UNIQUE,
    ends INTEGER NOT NULL DEFAULT 0, named INTEGER NOT NULL DEFAULT 0, usage INTEGER NOT NULL DEFAULT 0,
    fee INTEGER NOT NULL DEFAULT 0, cost INTEGER, proof_signature BLOB, pool_signature BLOB, idx INTEGER, payout INTEGER
) STRICT;
CREATE TABLE IF NOT EXISTS calls (
    id INTEGER PRIMARY KEY AUTOINCREMENT, nullifier BLOB NOT NULL, most INTEGER NOT NULL, name TEXT, over INTEGER,
    whole INTEGER NOT NULL DEFAULT 0
) STRICT;
CREATE INDEX IF NOT EXISTS calls_nullifier ON calls (nullifier);
CREATE TABLE IF NOT EXISTS losses (at INTEGER NOT NULL, amount INTEGER NOT NULL) STRICT;
CREATE INDEX IF NOT EXISTS spends_stage ON spends (stage) WHERE stage IN (2, 3);
";

pub struct Store(Connection);

impl Store {
    /// Opens the store of one pool.
    pub fn open(path: &Path, domain: &Hash) -> Result<Self> {
        // SQLite gives its other files the mode of this one, which holds sessions' keys and states' secrets.
        fs::OpenOptions::new().append(true).create(true).mode(0o600).open(path)?;
        fs::set_permissions(path, fs::Permissions::from_mode(0o600))?;
        let db = Connection::open(path)?;
        db.pragma_update(None, "journal_mode", "WAL")?;
        db.pragma_update(None, "synchronous", "FULL")?;
        db.execute_batch(SCHEMA)?;
        db.execute("INSERT OR IGNORE INTO meta VALUES ('domain', ?1)", [bytes(*domain)])?;
        let kept: [u8; 32] = db.query_row("SELECT value FROM meta WHERE name = 'domain'", [], |row| row.get(0))?;
        ensure!(kept == bytes(*domain), "{} belongs to another pool", path.display());
        Ok(Self(db))
    }

    fn write<T>(&mut self, act: impl FnOnce(&Transaction) -> Result<T>) -> Result<T> {
        let tx = self.0.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let done = act(&tx)?;
        tx.commit()?;
        Ok(done)
    }

    pub fn spend(&self, nullifier: &Hash) -> Result<Option<Spend>> {
        spend(&self.0, nullifier)
    }

    /// Whether the pool's tree ever had this root.
    pub fn has_root(&self, root: &Hash) -> Result<bool> {
        Ok(self.0.prepare_cached("SELECT 1 FROM roots WHERE root = ?1")?.exists([bytes(*root)])?)
    }

    /// Takes a request whose statement and proof were checked. The same request again is taken again, for an owner that
    /// did not hear the first answer. None is taken while the server lost `most_lost` in a day.
    pub fn accept(&mut self, public: &Public, now: u64, most_lost: u64) -> Result<Result<(), Declined>> {
        assert_eq!(public.kind, REQUEST);
        self.write(|tx| {
            match spend(tx, &public.nullifier)? {
                Some(seen) if seen.stage == Stage::Accepted && seen.next_state == public.next_state => {}
                Some(_) => return Ok(Err(Declined::Spent)),
                None if meta(tx, "signatures")? >= MOST_SIGNATURES || lost(tx, now)? >= most_lost => {
                    return Ok(Err(Declined::Unavailable));
                }
                None => {}
            }
            tx.execute(
                "INSERT OR REPLACE INTO spends (nullifier, stage, next_state, ends) VALUES (?1, ?2, ?3, ?4)",
                params![bytes(public.nullifier), Stage::Accepted as i64, bytes(public.next_state), now],
            )?;
            Ok(Ok(()))
        })
    }

    /// Takes the secret of an accepted request, and opens its session: from here on the server can prove the state was
    /// spent. Returns the spend as it then is. The fee holds for the session whatever the server's is later.
    pub fn show(
        &mut self,
        domain: &Hash,
        secret: &Hash,
        now: u64,
        ends: u64,
        fee: u64,
    ) -> Result<Result<Spend, Declined>> {
        let nullifier = credit::nullifier(domain, secret);
        let mut key = [0; 32];
        getrandom::fill(&mut key).map_err(|error| anyhow::anyhow!("no randomness: {error}"))?;
        let key = format!("sk-mortise-{}", &hex(&key)[2..]);
        self.write(|tx| {
            tx.execute(
                "UPDATE spends SET stage = ?1, secret = ?2, key = ?3, ends = ?4, fee = ?5
                 WHERE nullifier = ?6 AND stage = ?7 AND ends >= ?8",
                params![
                    Stage::Open as i64,
                    bytes(*secret),
                    key,
                    ends,
                    fee,
                    bytes(nullifier),
                    Stage::Accepted as i64,
                    now.saturating_sub(ACCEPTED)
                ],
            )?;
            Ok(match spend(tx, &nullifier)? {
                Some(seen) if !matches!(seen.stage, Stage::Accepted | Stage::Closed | Stage::Escaped) => Ok(seen),
                _ => Err(Declined::Secret),
            })
        })
    }

    /// The session a key was given to, while it is open.
    pub fn session_of(&self, key: &str) -> Result<Option<Spend>> {
        let mut query = self.0.prepare_cached("SELECT * FROM spends WHERE key = ?1 AND stage = 2")?;
        Ok(query.query_row([key], row).optional()?)
    }

    /// What a session's calls hold of it.
    pub fn held(&self, nullifier: &Hash) -> Result<Held> {
        held(&self.0, nullifier)
    }

    /// Holds the most a call can cost, before it is sent, if with what the others cost or hold it stays within `room`.
    /// Returns the call's number here.
    pub fn hold(&mut self, nullifier: &Hash, most: u64, room: u64) -> Result<Option<i64>> {
        self.write(|tx| {
            let query = "SELECT usage FROM spends WHERE nullifier = ?1 AND stage = 2";
            let usage: u64 = tx.query_row(query, [bytes(*nullifier)], |row| row.get(0))?;
            let held = held(tx, nullifier)?.most;
            if (usage + held).saturating_add(most) > room {
                return Ok(None);
            }
            tx.execute("INSERT INTO calls (nullifier, most) VALUES (?1, ?2)", params![bytes(*nullifier), most])?;
            Ok(Some(tx.last_insert_rowid()))
        })
    }

    /// The provider gave a call this name.
    pub fn named(&mut self, call: i64, name: &str) -> Result<()> {
        self.write(|tx| {
            tx.execute("UPDATE calls SET name = ?1 WHERE id = ?2", params![name, call])?;
            Ok(())
        })
    }

    /// A call cost this much: its session pays that, and has back what the call held. Nothing if it was paid before.
    pub fn paid(&mut self, call: i64, cost: u64) -> Result<()> {
        self.write(|tx| {
            let query = "DELETE FROM calls WHERE id = ?1 RETURNING nullifier";
            let nullifier: Option<[u8; 32]> = tx.query_row(query, [call], |row| row.get(0)).optional()?;
            let Some(nullifier) = nullifier else { return Ok(()) };
            let update = "UPDATE spends SET usage = usage + ?1 WHERE nullifier = ?2 AND stage = 2";
            ensure!(tx.execute(update, params![cost, nullifier])? == 1, "a call paid by no open session");
            Ok(())
        })
    }

    /// The server heard the last of a call without being told its cost: of this one, or of all when it starts.
    pub fn untold(&mut self, call: Option<i64>, now: u64, whole: bool) -> Result<()> {
        self.write(|tx| {
            let update = "UPDATE calls SET over = ?1, whole = ?3 WHERE id = ifnull(?2, id) AND over IS NULL";
            tx.execute(update, params![now, call, whole])?;
            Ok(())
        })
    }

    /// The calls whose cost the provider can be asked for.
    pub fn asked(&self) -> Result<Vec<Untold>> {
        let query = "SELECT id, name, over, whole FROM calls WHERE over IS NOT NULL AND name IS NOT NULL ORDER BY id";
        let mut query = self.0.prepare_cached(query)?;
        let untold = |row: &rusqlite::Row| {
            Ok(Untold { call: row.get(0)?, name: row.get(1)?, over: row.get(2)?, whole: row.get(3)? })
        };
        Ok(query.query_map([], untold)?.collect::<Result<_, _>>()?)
    }

    /// The session takes no more calls.
    pub fn over(&mut self, nullifier: &Hash, now: u64) -> Result<()> {
        self.write(|tx| {
            let update = "UPDATE spends SET ends = min(ends, ?1) WHERE nullifier = ?2 AND stage = 2";
            tx.execute(update, params![now, bytes(*nullifier)])?;
            Ok(())
        })
    }

    /// Ends a session whose time is up, and forgets its key, unless a call of it is under way or can still be told the
    /// cost of. That is given up `told` seconds after the call. Returns what the calls given up may have cost, which is
    /// the server's loss.
    pub fn ended(&mut self, nullifier: &Hash, now: u64, told: u64) -> Result<u64> {
        self.write(|tx| {
            let nullifier = bytes(*nullifier);
            let waits = "SELECT 1 FROM calls
                         WHERE nullifier = ?1 AND (over IS NULL OR (name IS NOT NULL AND over + ?2 > ?3))";
            if tx.prepare_cached(waits)?.exists(params![nullifier, told, now])? {
                return Ok(0);
            }
            let update = "UPDATE spends SET stage = 3, key = NULL, ends = ?1
                          WHERE nullifier = ?2 AND stage = 2 AND (ends <= ?1 OR named)";
            if tx.execute(update, params![now, nullifier])? == 0 {
                return Ok(0);
            }
            let query = "SELECT ifnull(sum(most), 0) FROM calls WHERE nullifier = ?1";
            let lost: u64 = tx.query_row(query, [nullifier], |row| row.get(0))?;
            tx.execute("DELETE FROM calls WHERE nullifier = ?1", [nullifier])?;
            lose(tx, lost, now)?;
            Ok(lost)
        })
    }

    /// The session's cost is final and the next state signed. What its calls cost past that is `lost`.
    pub fn settled(
        &mut self,
        nullifier: &Hash,
        cost: u64,
        lost: u64,
        now: u64,
        [proof, pool]: [&[u8]; 2],
    ) -> Result<()> {
        self.write(|tx| {
            let done = tx.execute(
                "UPDATE spends SET stage = ?1, cost = ?2, proof_signature = ?3, pool_signature = ?4
                 WHERE nullifier = ?5 AND stage = ?6",
                params![Stage::Settled as i64, cost, proof, pool, bytes(*nullifier), Stage::Ended as i64],
            )?;
            ensure!(done == 1, "a second cost for a session");
            let count = "INSERT OR REPLACE INTO meta VALUES ('signatures', ?1)";
            tx.execute(count, [meta(tx, "signatures")? + 1])?;
            lose(tx, lost, now)
        })
    }

    /// Sessions that run, or whose next state is not signed.
    pub fn sessions(&self) -> Result<Vec<Hash>> {
        let mut query = self.0.prepare_cached("SELECT nullifier FROM spends WHERE stage IN (2, 3)")?;
        Ok(query.query_map([], |row| Ok(words(row.get(0)?)))?.collect::<Result<_, _>>()?)
    }

    /// Takes a close whose statement and proof were checked. The state is spent by it, so no session comes after. An
    /// owner whose request was accepted and who never showed the secret was served nothing, and may still close. A note
    /// whose stale escapes were cancelled closes at no more than the pool would pay an escape.
    pub fn close(&mut self, public: &Public) -> Result<Result<Spend, Declined>> {
        self.write(|tx| {
            let query = "SELECT idx FROM notes LEFT JOIN fates USING (idx)
                         WHERE leaf = ?1 AND settled IS NOT 1 AND ifnull(most, ?2) >= ?2";
            let named = params![bytes(public.closing_leaf), public.closing_amount];
            let index: Option<u64> = tx.query_row(query, named, |row| row.get(0)).optional()?;
            let Some(index) = index else { return Ok(Err(Declined::Note)) };
            match spend(tx, &public.nullifier)? {
                Some(seen) if seen.stage == Stage::Closed => return Ok(Ok(seen)),
                Some(seen) if seen.stage != Stage::Accepted => return Ok(Err(Declined::Spent)),
                _ => {}
            }
            tx.execute(
                "INSERT OR REPLACE INTO spends (nullifier, stage, next_state, idx, payout) VALUES (?1, ?2, ?3, ?4, ?5)",
                params![bytes(public.nullifier), Stage::Closed as i64, bytes([0; 4]), index, public.closing_amount],
            )?;
            Ok(Ok(spend(tx, &public.nullifier)?.expect("just written")))
        })
    }

    /// What the server lost in the last day.
    pub fn lost(&self, now: u64) -> Result<u64> {
        lost(&self.0, now)
    }

    pub fn closed(&mut self, nullifier: &Hash, signature: &[u8]) -> Result<()> {
        self.write(|tx| {
            tx.execute(
                "UPDATE spends SET pool_signature = ?1 WHERE nullifier = ?2 AND stage = ?3",
                params![signature, bytes(*nullifier), Stage::Closed as i64],
            )?;
            Ok(())
        })
    }

    /// The block up to which `name`'s events were taken in.
    pub fn block(&self, name: &str) -> Result<Option<u64>> {
        let query = "SELECT value FROM meta WHERE name = ?1";
        Ok(self.0.query_row(query, [name], |row| row.get(0)).optional()?)
    }

    pub fn leaves(&self) -> Result<Vec<Hash>> {
        let mut query = self.0.prepare("SELECT leaf FROM notes ORDER BY idx")?;
        Ok(query.query_map([], |row| Ok(words(row.get(0)?)))?.collect::<Result<_, _>>()?)
    }

    /// Takes in final deposits, in order, up to a block.
    pub fn deposited(&mut self, deposits: &[Deposit], block: u64) -> Result<()> {
        self.write(|tx| {
            for deposit in deposits {
                let next: u64 = tx.query_row("SELECT count(*) FROM notes", [], |row| row.get(0))?;
                ensure!(deposit.index == next, "deposit {} came where {next} was next", deposit.index);
                tx.execute(
                    "INSERT INTO notes (idx, leaf, expiry) VALUES (?1, ?2, ?3)",
                    params![deposit.index, bytes(deposit.leaf), deposit.expiry],
                )?;
                tx.execute("INSERT INTO roots VALUES (?1)", [bytes(deposit.root)])?;
            }
            set_block(tx, "deposits", block)
        })
    }

    /// Takes in what happened to notes, in order, up to a block. The same events may come again.
    ///
    /// An escape ends every request the server accepted without its secret from the states it opens: it pays out what
    /// such a session would have cost. A session that runs from one of them is ended too, since the answer publishes
    /// its secret.
    pub fn happened(&mut self, events: &[Event], block: u64) -> Result<()> {
        self.write(|tx| {
            for event in events {
                match *event {
                    Event::Escaped { index, current, next, due } => {
                        tx.execute(
                            "INSERT OR REPLACE INTO escapes (idx, current, next, due) VALUES (?1, ?2, ?3, ?4)",
                            params![index, bytes(current), bytes(next), due],
                        )?;
                        for nullifier in [current, next] {
                            tx.execute(
                                "INSERT INTO spends (nullifier, stage, next_state, named) VALUES (?1, ?2, ?3, 1)
                                 ON CONFLICT DO UPDATE SET named = 1, stage = iif(stage = ?4, ?2, stage)",
                                params![bytes(nullifier), Stage::Escaped as i64, bytes([0; 4]), Stage::Accepted as i64],
                            )?;
                        }
                    }
                    Event::Cut { index } => {
                        tx.execute("UPDATE escapes SET cut = 1 WHERE idx = ?1", [index])?;
                    }
                    Event::Cancelled { index, most } => {
                        tx.execute("DELETE FROM escapes WHERE idx = ?1", [index])?;
                        // It only falls, in whatever order it is read again.
                        tx.execute(
                            "INSERT INTO fates (idx, most) VALUES (?1, ?2)
                             ON CONFLICT DO UPDATE SET most = min(ifnull(most, ?2), ?2)",
                            [index, most],
                        )?;
                    }
                    Event::Settled { index } => {
                        tx.execute("DELETE FROM escapes WHERE idx = ?1", [index])?;
                        tx.execute(
                            "INSERT INTO fates (idx, settled) VALUES (?1, 1) ON CONFLICT DO UPDATE SET settled = 1",
                            [index],
                        )?;
                    }
                }
            }
            set_block(tx, "events", block)
        })
    }

    /// What the server owes the chain at this time, the most urgent first.
    pub fn duties(&self, now: u64) -> Result<Vec<Duty>> {
        let mut duties = vec![];
        let mut query = self.0.prepare_cached("SELECT idx, current, next, due, cut FROM escapes ORDER BY due")?;
        let mut rows = query.query([])?;
        while let Some(row) = rows.next()? {
            let index = row.get(0)?;
            if now >= row.get(3)? {
                duties.push(Duty::Finish { index });
                continue;
            }
            // The next state's secret proves the escape stale; its own, that one more session was served.
            let stale = self.secret(row.get(2)?)?;
            let spent = if row.get(4)? { None } else { self.secret(row.get(1)?)? };
            duties.extend(stale.or(spent).map(|secret| Duty::Answer { index, secret }));
        }
        let mut query = self.0.prepare_cached(
            "SELECT idx FROM notes LEFT JOIN fates USING (idx)
             WHERE settled IS NOT 1 AND expiry < ?1 AND idx NOT IN (SELECT idx FROM escapes)",
        )?;
        for index in query.query_map([now], |row| row.get(0))? {
            duties.push(Duty::Expire { index: index? });
        }
        Ok(duties)
    }

    fn secret(&self, nullifier: [u8; 32]) -> Result<Option<Hash>> {
        let query = "SELECT secret FROM spends WHERE nullifier = ?1";
        let secret: Option<Option<[u8; 32]>> = self.0.query_row(query, [nullifier], |row| row.get(0)).optional()?;
        Ok(secret.flatten().map(words))
    }
}

fn set_block(tx: &Transaction, name: &str, block: u64) -> Result<()> {
    tx.execute("INSERT OR REPLACE INTO meta VALUES (?1, ?2)", params![name, block])?;
    Ok(())
}

/// A count kept in `meta`: 0 before the first.
fn meta(tx: &Transaction, name: &str) -> Result<u64> {
    let query = "SELECT value FROM meta WHERE name = ?1";
    Ok(tx.query_row(query, [name], |row| row.get(0)).optional()?.unwrap_or(0))
}

fn held(db: &Connection, nullifier: &Hash) -> Result<Held> {
    let mut query = db.prepare_cached("SELECT count(*), ifnull(sum(most), 0) FROM calls WHERE nullifier = ?1")?;
    Ok(query.query_row([bytes(*nullifier)], |row| Ok(Held { calls: row.get(0)?, most: row.get(1)? }))?)
}

/// Counts a sum the server spent and could not charge.
fn lose(db: &Connection, amount: u64, now: u64) -> Result<()> {
    if amount > 0 {
        db.execute("INSERT INTO losses VALUES (?1, ?2)", [now, amount])?;
    }
    Ok(())
}

fn lost(db: &Connection, now: u64) -> Result<u64> {
    let query = "SELECT ifnull(sum(amount), 0) FROM losses WHERE at > ?1";
    Ok(db.query_row(query, [now.saturating_sub(86_400)], |row| row.get(0))?)
}

fn spend(db: &Connection, nullifier: &Hash) -> Result<Option<Spend>> {
    let mut query = db.prepare_cached("SELECT * FROM spends WHERE nullifier = ?1")?;
    Ok(query.query_row([bytes(*nullifier)], row).optional()?)
}

fn row(row: &rusqlite::Row) -> rusqlite::Result<Spend> {
    Ok(Spend {
        nullifier: words(row.get("nullifier")?),
        stage: Stage::from(row.get("stage")?),
        next_state: words(row.get("next_state")?),
        key: row.get("key")?,
        ends: row.get("ends")?,
        named: row.get("named")?,
        evidence: row.get::<_, Option<[u8; 32]>>("secret")?.map(|secret| evidence(&words(secret))),
        usage: row.get("usage")?,
        fee: row.get("fee")?,
        cost: row.get("cost")?,
        proof_signature: row.get("proof_signature")?,
        pool_signature: row.get("pool_signature")?,
        index: row.get("idx")?,
        payout: row.get("payout")?,
    })
}
