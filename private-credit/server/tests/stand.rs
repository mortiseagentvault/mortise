//! The pool, its server and the played model providers, for a test in another language. It prints where they are, takes
//! a line of JSON for each thing to do, and ends with its input. With CREDIT_STAND_SINCE its chain begins that many
//! seconds ago.
//!
//! cargo test --release --test stand -- --ignored --nocapture

mod world;

use private_credit::http;
use serde_json::{Value, json};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, BufReader, stdin};
use world::{MODEL, World, serve};

const BREATH: Duration = Duration::from_millis(200);

#[tokio::test(flavor = "multi_thread")]
#[ignore = "waits for another program"]
async fn stand() {
    // Credit gets old only as the chain's time does, and the agent goes by the machine's.
    let world = World::since(std::env::var("CREDIT_STAND_SINCE").map_or(0, |seconds| seconds.parse().unwrap())).await;
    let server = serve(http::router(world.service.clone())).await;
    let service = world.service.clone();
    // What creditd does in loops of its own, only faster.
    let [chain, costs] = [world.service.clone(), world.service.clone()];
    tokio::spawn(async move {
        loop {
            if let Err(error) = chain.follow().await {
                eprintln!("reading the chain: {error:#}");
            }
            _ = chain.act().await;
            tokio::time::sleep(BREATH).await;
        }
    });
    tokio::spawn(async move {
        loop {
            _ = costs.ask().await;
            tokio::time::sleep(BREATH).await;
        }
    });
    tokio::spawn(async move {
        loop {
            _ = service.settle().await;
            tokio::time::sleep(BREATH).await;
        }
    });
    let place = json!({
        "server": server, "rpc": world.rpc, "pool": world.address, "adapter": world.adapter, "vault": world.account(0),
        "model": MODEL,
    });
    println!("\nSTAND {place}");
    let mut lines = BufReader::new(stdin()).lines();
    // A chain has blocks also when nobody sends anything, and the server does not go on without.
    let mut blocks = tokio::time::interval(Duration::from_secs(20));
    loop {
        let line = tokio::select! {
            _ = blocks.tick() => {
                world.pass(0);
                continue;
            }
            line = lines.next_line() => line.unwrap(),
        };
        let Some(line) = line else { break };
        let said: Value = serde_json::from_str(&line).unwrap();
        let number = |name: &str| said[name].as_u64();
        if let Some(amount) = number("fund") {
            world.fund(0, amount);
        }
        if let Some(seconds) = number("pass") {
            world.pass(seconds);
        }
        // A session's time runs out.
        if let Some(seconds) = number("age") {
            world.file().execute("UPDATE spends SET ends = ends - ?1", [seconds]).unwrap();
        }
        let mut provider = world.provider.lock().unwrap();
        if let Some(usd) = said["usd"].as_f64() {
            provider.usd = Some(usd);
        }
        if let Some(breaks) = said["breaks"].as_bool() {
            provider.breaks = breaks;
        }
        println!("\nDONE {}", json!({ "calls": provider.calls.len(), "last": provider.calls.last() }));
    }
}
