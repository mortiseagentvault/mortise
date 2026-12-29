//! creditd keygen <seed file>    makes the server's keys and prints what the pool's constructor takes
//! creditd serve <config.json>   runs the server

use anyhow::{Context, Result, bail, ensure};
use credit_agent::{native::secret, terms::chargeable};
use credit_host::{hex, to_bytes};
use private_credit::{
    chain::Chain,
    config::Config,
    guard::Guard,
    http,
    keys::Keys,
    provider::{Provider, Providers},
    service::{Service, Terms},
    store::Store,
};
use std::{path::Path, sync::Arc, time::Duration};
use tokio::{
    net::TcpListener,
    signal::unix::{SignalKind, signal},
    task::JoinSet,
    time::{sleep, timeout},
};

/// The fewest escapes the sender's ether must answer when the server starts.
const FEW: u128 = 10;
/// How long calls under way hold up a stop. systemd waits for 90 seconds. What the others cost is asked for after.
const LAST: Duration = Duration::from_secs(75);

#[tokio::main]
async fn main() -> Result<()> {
    let arguments: Vec<_> = std::env::args().skip(1).collect();
    match arguments.iter().map(String::as_str).collect::<Vec<_>>()[..] {
        ["keygen", path] => {
            let keys = Keys::create(Path::new(path)).with_context(|| path.to_string())?;
            println!("SIGNING_KEY {}\nPROOF_KEY   {}", hex(&keys.pool_key()), hex(&to_bytes(&keys.proof_key)));
            Ok(())
        }
        ["serve", path] => serve(Config::load(Path::new(path))?).await,
        _ => bail!("creditd keygen <seed file> | creditd serve <config.json>"),
    }
}

async fn serve(config: Config) -> Result<()> {
    let keys = Keys::load(&config.seed)?;
    let chain = Chain::new(secret(&config.rpc)?, config.pool()?)?;
    let (pool, pool_key) = chain.pool().await?;
    ensure!(
        pool.server == keys.proof_key && pool_key[..] == keys.pool_key(),
        "the pool names other keys than the seed's"
    );
    chargeable(pool.cap, config.fee)?;
    let guard = config.guard.map(|guarded| Guard::load(guarded.models, &guarded.words)).transpose()?;
    let providers = config.providers.into_iter();
    let providers = providers.map(|one| Provider::new(one.kind, &one.name, &one.url, secret(&one.key)?, one.models));
    let provider = Providers::new(providers.collect::<Result<_>>()?, guard.unwrap_or_default())?;
    // Without a provider its models are not offered, and all else goes on.
    let read = timeout(Duration::from_secs(45), provider.read_prices()).await;
    let mut read = read.unwrap_or_else(|_| bail!("a provider is slow"));
    let sender = chain.sender(&config.sender).await?;
    let answers = chain.answers(&sender).await?;
    ensure!(answers >= FEW, "the sender {sender} has ether for {answers} answers to escapes, too few");
    // Before the store is touched: a second server on it would take the first one's calls to be over.
    let listener = TcpListener::bind(config.listen).await.with_context(|| config.listen.to_string())?;
    let store = Store::open(&config.store, &pool.domain)?;
    let Config { session, idle, fee, most_lost, from_block, log_blocks, .. } = config;
    let poll = Duration::from_secs(config.poll);
    let terms = Terms { session, idle, again: 60, fee, most_lost, from_block, log_blocks };
    let service = Arc::new(Service::new(pool, terms, keys, chain.clone(), config.sender, provider, store)?);
    service.follow().await.context("reading the chain")?;

    // Each has a loop of its own, so that a slow provider or transaction holds up nothing else.
    let mut loops = JoinSet::new();
    let (follow, act) = (service.clone(), service.clone());
    loops.spawn(async move {
        loop {
            let read = follow.follow().await;
            // No session opens on a chain read a minute ago, so another try comes sooner.
            let wait = if read.is_ok() { poll } else { poll.min(Duration::from_secs(5)) };
            told("reading the chain", read);
            sleep(wait).await;
        }
    });
    loops.spawn(async move {
        loop {
            told("the pool's duties", act.act().await);
            sleep(poll).await;
        }
    });
    // Before any session can end, since a cost is given up once it is an hour old.
    let asked = timeout(Duration::from_secs(60), service.ask()).await;
    told("asking what calls cost", asked.unwrap_or_else(|_| bail!("the provider is slow")));
    let settle = service.clone();
    loops.spawn(async move {
        loop {
            told("settling sessions", settle.settle().await);
            sleep(Duration::from_secs(10)).await;
        }
    });
    let (prices, ask) = (service.clone(), service.clone());
    loops.spawn(async move {
        loop {
            let wait = if read.is_ok() { 3600 } else { 60 };
            told("reading the models' prices", read);
            sleep(Duration::from_secs(wait)).await;
            read = prices.provider.read_prices().await;
        }
    });
    loops.spawn(async move {
        loop {
            sleep(Duration::from_secs(30)).await;
            told("asking what calls cost", ask.ask().await);
        }
    });
    let gas = sender.clone();
    loops.spawn(async move {
        loop {
            sleep(Duration::from_secs(3600)).await;
            match chain.answers(&gas).await {
                Ok(answers) if answers < 10 * FEW => eprintln!("{gas} has ether for {answers} answers only"),
                answers => told("reading the sender's ether", answers.map(|_| ())),
            }
        }
    });

    let (notes, lost) = (service.notes(), service.lost()?);
    eprintln!("pool {}, {notes} notes, sender {sender}, listening on {}", config.pool, config.listen);
    if lost > 0 {
        eprintln!("{lost} millionths of a dollar lost in a day, of {most_lost} before no request is accepted");
    }
    let mut stop = signal(SignalKind::terminate())?;
    tokio::select! {
        () = http::serve(listener, service.clone()) => Ok(()),
        _ = async { tokio::select! { _ = tokio::signal::ctrl_c() => {}, _ = stop.recv() => {} } } => {
            eprintln!("stopping, once the calls under way are over");
            _ = timeout(LAST, service.quiet()).await;
            Ok(())
        }
        // A server that no longer reads the chain must not serve: whoever runs it starts it again.
        stopped = loops.join_next() => bail!("a loop stopped: {stopped:?}"),
    }
}

fn told(what: &str, done: Result<()>) {
    if let Err(error) = done {
        eprintln!("{what}: {error:#}");
    }
}
