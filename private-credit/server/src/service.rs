//! What the server does for an owner, and what it does by itself.

use crate::{
    chain::{Chain, Sender, closing},
    keys::{Keys, Signed},
    provider::Providers,
    relay::{GIVEN_UP, PLACES},
    store::{Declined, Deposit, Duty, Spend, Stage, Store},
};
use anyhow::{Context, Result, ensure};
use credit_host::{CLOSE, Hash, Pool, Public, REQUEST, Tree, bytes, hex, proves, to_bytes};
use std::{
    collections::HashMap,
    sync::{Arc, Mutex, MutexGuard, atomic::AtomicU64, atomic::Ordering::Relaxed},
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio::{
    sync::Semaphore,
    task::{block_in_place, spawn_blocking},
};

/// Costs are whole cents, so a note's total does not tell which sessions it paid.
pub const CENT: u64 = 10_000;

/// What a session pays for what its calls cost: that and `fee` percent of it, in whole cents, rounded up.
pub fn price(usage: u64, fee: u64) -> u64 {
    usage.saturating_mul(100 + fee).div_ceil(100).div_ceil(CENT).saturating_mul(CENT)
}

/// The most a session's calls may cost for its price to stay within the cap.
pub fn allowance(cap: u64, fee: u64) -> u64 {
    cap * 100 / (100 + fee) / CENT * CENT
}

/// Whether sessions can be charged at a pool's cap and a fee. A cost is whole cents, so the cap must be too.
pub fn chargeable(cap: u64, fee: u64) -> Result<()> {
    ensure!(fee <= 100, "a fee of {fee} percent is more than what is spent");
    ensure!(cap.is_multiple_of(CENT) && allowance(cap, fee) > 0, "the pool's cap of {cap} is no whole number of cents");
    Ok(())
}
/// No secret is taken once the chain was last read this many seconds ago.
const STALE: u64 = 60;
/// Events are read again this many blocks back, in case the chain's last blocks changed.
const OVERLAP: u64 = 5_000;

/// Why a call failed: the owner's fault, or the server's.
#[derive(Debug)]
pub enum Failure {
    Declined(Declined),
    Internal(anyhow::Error),
}

impl From<Declined> for Failure {
    fn from(declined: Declined) -> Self {
        Self::Declined(declined)
    }
}

impl From<anyhow::Error> for Failure {
    fn from(error: anyhow::Error) -> Self {
        Self::Internal(error)
    }
}

pub struct Terms {
    /// How long a session lasts, in seconds.
    pub session: u64,
    /// How long after its end the state after a session that cost nothing is signed. Signatures would be had for nothing
    /// otherwise, as fast as the server makes them.
    pub idle: u64,
    /// How long a duty that failed waits before it is tried again.
    pub again: u64,
    /// What a session pays on top of what its calls cost, in percent: a provider may take a part of each payment to it.
    pub fee: u64,
    /// What the server loses in a day to calls it could not charge before it accepts no more requests.
    pub most_lost: u64,
    pub from_block: u64,
    pub log_blocks: u64,
}

pub struct Service {
    pub pool: Pool,
    pub terms: Terms,
    pub provider: Providers,
    keys: Keys,
    chain: Chain,
    sender: Sender,
    pub(crate) store: Mutex<Store>,
    /// The places for calls to the models, and how many of them each session has.
    pub(crate) places: Arc<Semaphore>,
    pub(crate) taken: Mutex<HashMap<Hash, usize>>,
    tree: Mutex<Tree>,
    /// One proof is checked per core.
    proofs: Arc<Semaphore>,
    /// One call is read per core.
    pub(crate) reading: Arc<Semaphore>,
    /// One session is finished at a time.
    finishing: tokio::sync::Mutex<()>,
    /// When the chain was last read.
    read: AtomicU64,
    /// When each duty that failed was last tried.
    failed: tokio::sync::Mutex<HashMap<String, u64>>,
}

pub fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).expect("a clock past 1970").as_secs()
}

pub(crate) fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().expect("no holder panicked")
}

impl Service {
    pub fn new(
        pool: Pool,
        terms: Terms,
        keys: Keys,
        chain: Chain,
        sender: Sender,
        provider: Providers,
        mut store: Store,
    ) -> Result<Self> {
        store.untold(None, now(), false)?;
        let mut tree = Tree::default();
        store.leaves()?.into_iter().for_each(|leaf| _ = tree.push(leaf));
        let cores = std::thread::available_parallelism()?.get();
        Ok(Self {
            pool,
            terms,
            provider,
            keys,
            chain,
            sender,
            store: Mutex::new(store),
            places: Arc::new(Semaphore::new(PLACES)),
            taken: Mutex::default(),
            tree: Mutex::new(tree),
            proofs: Arc::new(Semaphore::new(cores)),
            reading: Arc::new(Semaphore::new(cores)),
            finishing: tokio::sync::Mutex::default(),
            read: AtomicU64::new(0),
            failed: tokio::sync::Mutex::default(),
        })
    }

    pub fn notes(&self) -> u64 {
        lock(&self.tree).len()
    }

    /// Whether the statement is on this pool's terms. Everyone names the same ones, so they mark no one.
    fn ours(&self, public: &Public) -> Result<(), Failure> {
        let terms = match public.kind {
            REQUEST => public.bound == self.pool.cap && self.pool.takes(public.until, now()),
            CLOSE => public.bound == 0 && public.until == 0,
            _ => false,
        };
        let named = public.server == self.pool.server && public.domain == self.pool.domain && public.request == [0; 4];
        if terms && named && lock(&self.store).has_root(&public.root)? {
            return Ok(());
        }
        Err(Declined::Statement.into())
    }

    async fn proven(&self, public: Public, proof: Vec<u8>) -> Result<(), Failure> {
        let turn = tokio::time::timeout(Duration::from_secs(5), self.proofs.clone().acquire_owned())
            .await
            .map_err(|_| Declined::Unavailable)?
            .expect("never closed");
        // The turn goes with the check, which runs to its end even if the caller hangs up. A proof is a stranger's
        // bytes: one that makes the verifier panic is refused too.
        let checked = spawn_blocking(move || {
            let _turn = turn;
            proves(&public, &proof)
        });
        match checked.await {
            Ok(true) => Ok(()),
            _ => Err(Declined::Proof.into()),
        }
    }

    /// Accepts a request. The owner sends its secret only after this.
    pub async fn request(&self, public: Public, proof: Vec<u8>) -> Result<(), Failure> {
        self.ours(&public)?;
        let seen = lock(&self.store).spend(&public.nullifier)?;
        if seen.is_some_and(|spend| spend.stage != Stage::Accepted) {
            return Err(Declined::Spent.into());
        }
        self.proven(public, proof).await?;
        Ok(lock(&self.store).accept(&public, now(), self.terms.most_lost)??)
    }

    /// Takes the secret of an accepted request and opens its session. The same secret again gives the same key, until an
    /// escape names the state: the answer publishes the secret, and a stranger could ask with it.
    pub fn session(&self, secret: Hash) -> Result<Spend, Failure> {
        if now() > self.read.load(Relaxed) + STALE {
            return Err(Declined::Unavailable.into());
        }
        let (ends, fee) = (now() + self.terms.session, self.terms.fee);
        let spend = lock(&self.store).show(&self.pool.domain, &secret, now(), ends, fee)??;
        if spend.named { Err(Declined::Secret.into()) } else { Ok(spend) }
    }

    /// Ends a session before its time. One whose secret never came ends at no cost, now that it did. Without calls under
    /// way the answer has the next state's signatures.
    pub async fn end(&self, secret: Hash) -> Result<Spend, Failure> {
        let spend = lock(&self.store).show(&self.pool.domain, &secret, now(), now(), self.terms.fee)??;
        lock(&self.store).over(&spend.nullifier, now())?;
        self.finish(&spend.nullifier).await?;
        Ok(self.status(&spend.nullifier)?.context("a spend that was there")?)
    }

    pub fn status(&self, nullifier: &Hash) -> Result<Option<Spend>> {
        lock(&self.store).spend(nullifier)
    }

    /// Agrees to close a note at what its proof says is left.
    pub async fn close(&self, public: Public, proof: Vec<u8>) -> Result<Spend, Failure> {
        self.ours(&public)?;
        self.proven(public, proof).await?;
        let mut spend = lock(&self.store).close(&public)??;
        if spend.pool_signature.is_none() {
            let (index, payout) = (spend.index.context("a close's note")?, spend.payout.context("a close's payout")?);
            let signature = block_in_place(|| self.keys.close(&closing(&self.pool.domain, index, payout)));
            lock(&self.store).closed(&public.nullifier, &signature)?;
            spend.pool_signature = Some(signature);
        }
        Ok(spend)
    }

    /// Finishes the sessions whose time is up.
    pub async fn settle(&self) -> Result<()> {
        let sessions = lock(&self.store).sessions()?;
        for nullifier in sessions {
            if let Err(error) = self.finish(&nullifier).await {
                eprintln!("finishing a session: {error:#}");
            }
        }
        Ok(())
    }

    /// Ends a session that is over, once its calls are, and signs its next state at what they cost.
    pub(crate) async fn finish(&self, nullifier: &Hash) -> Result<()> {
        let _turn = self.finishing.lock().await;
        let untold = lock(&self.store).ended(nullifier, now(), GIVEN_UP)?;
        self.tell_lost(untold, "calls whose cost was never told")?;
        let spend = self.status(nullifier)?.context("a session to finish")?;
        if spend.stage != Stage::Ended || (spend.usage == 0 && now() < spend.ends + self.terms.idle) {
            return Ok(());
        }
        let price = price(spend.usage, spend.fee);
        let cost = price.min(self.pool.cap);
        let Signed { proof, pool } = block_in_place(|| self.keys.state(&self.pool.domain, &spend.next_state, cost));
        lock(&self.store).settled(nullifier, cost, price - cost, now(), [&to_bytes(&proof), &pool])?;
        self.tell_lost(price - cost, "a session's calls cost more than its cap")
    }

    /// Says what the server spent and could not charge. Past some of it a day it takes no more requests, so that whoever
    /// finds a way to spend unseen does not find all of the server's money.
    fn tell_lost(&self, amount: u64, why: &str) -> Result<()> {
        if amount > 0 {
            let lost = self.lost()?;
            let full = if lost >= self.terms.most_lost { ": no more requests until a day passes" } else { "" };
            eprintln!("{why}: {amount} millionths of a dollar, {lost} in a day{full}");
        }
        Ok(())
    }

    pub fn lost(&self) -> Result<u64> {
        lock(&self.store).lost(now())
    }

    /// Takes in the chain: what happens to notes at once, then deposits, once their blocks are final.
    pub async fn follow(&self) -> Result<()> {
        let first = self.terms.from_block;
        let (last, time) = self.chain.head("latest").await?;
        let block = lock(&self.store).block("events")?;
        let mut from = block.map_or(first, |block| first.max(block.saturating_sub(OVERLAP)));
        while from <= last {
            let to = last.min(from + self.terms.log_blocks - 1);
            let events = self.chain.events(from, to).await?;
            lock(&self.store).happened(&events, to)?;
            from = to + 1;
        }
        // An RPC that hangs at an old block shows no escape since, so it does not count as the chain read now.
        ensure!(time + STALE >= now(), "the RPC's latest block is {} s old", now() - time);
        self.read.store(now(), Relaxed);

        let (last, _) = self.chain.head("finalized").await?;
        let block = lock(&self.store).block("deposits")?;
        let mut from = block.map_or(first, |block| block + 1);
        while from <= last {
            let to = last.min(from + self.terms.log_blocks - 1);
            let deposits = self.chain.deposits(self.notes(), from, to).await?;
            if deposits.is_empty() {
                lock(&self.store).deposited(&[], to)?;
            } else {
                // The store takes them before the tree does, so a failure leaves both as they were.
                let mut tree = lock(&self.tree).clone();
                let deposits: Vec<_> = deposits
                    .iter()
                    .map(|deposit| {
                        let (index, expiry, leaf) = (deposit.index, deposit.expiry, deposit.leaf(&self.pool.domain));
                        Deposit { index, leaf, root: tree.push(leaf), expiry }
                    })
                    .collect();
                lock(&self.store).deposited(&deposits, to)?;
                *lock(&self.tree) = tree;
            }
            from = to + 1;
        }
        Ok(())
    }

    /// Sends what the server owes the chain. One that fails is tried again later, while it is still owed.
    pub async fn act(&self) -> Result<()> {
        let (_, time) = self.chain.head("latest").await?;
        let duties = lock(&self.store).duties(time)?;
        let mut failed = self.failed.lock().await;
        failed.retain(|_, at| now() < *at + self.terms.again);
        for duty in duties {
            let name = match duty {
                Duty::Answer { index, secret } => format!("answer {index} {}", hex(&bytes(secret)[..4])),
                Duty::Finish { index } => format!("finish {index}"),
                Duty::Expire { index } => format!("expire {index}"),
            };
            if failed.contains_key(&name) {
                continue;
            }
            match self.chain.send(&self.sender, &duty).await {
                Ok(()) => eprintln!("{name}: done"),
                Err(error) => {
                    eprintln!("{name}: {error:#}");
                    failed.insert(name, now());
                }
            }
        }
        Ok(())
    }
}
