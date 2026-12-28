//! The server, from a deposit to a close, and against owners, a provider and a machine that fail it.

mod world;

use credit_host::{Note, Public, Tree, Witness, bytes, from_bytes, hex, prove, to_bytes};
use private_credit::{
    http,
    provider::{OpenRouter, Told},
    relay::{CALLS, PLACES},
    service::{CENT, Terms, allowance, chargeable, now, price},
    store::{Declined, Deposit, Duty, Event, Held, Stage, Store},
};
use serde_json::{Value, json};
use std::{os::unix::fs::PermissionsExt, sync::Arc, time::Duration};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use world::{AMOUNT, CAP, TERM, TERMS, WINDOW, World, declined, faulty, serve};

#[tokio::test(flavor = "multi_thread")]
async fn from_a_deposit_to_a_close() {
    let world = World::new().await;
    world.deposit(1, 1).await;
    let mut note = world.deposit(0, 2).await;
    assert_eq!((note.index, world.balance(0)), (1, 0));

    world.request(&note).await.unwrap();
    // An answer that was lost is given again.
    world.request(&note).await.unwrap();
    let open = world.service.session(note.secret(0)).unwrap();
    assert_eq!((open.stage, open.key.as_ref().unwrap().len()), (Stage::Open, "sk-mortise-".len() + 64));
    assert_eq!(world.service.session(note.secret(0)).unwrap().key, open.key);

    world.spent(&open, 0.123_401).await;
    world.spent(&open, 0.006_6).await;
    world.service.settle().await.unwrap();
    assert_eq!(world.stage(&note, Stage::Open).usage, 130_001);
    // Its calls are over, so the end has the signatures at once.
    let ended = world.service.end(note.secret(0)).await.unwrap();
    assert_eq!((ended.stage, ended.key, ended.pool_signature.is_some()), (Stage::Settled, None, true));
    let first = note.secret(0);
    assert_eq!(world.settle(&mut note).await.cost, Some(140_000), "whole cents, rounded up");
    assert_eq!(world.service.session(first).unwrap().key, None, "no second session");

    // What a call costs past the cap is the server's loss.
    assert_eq!(world.session(&mut note, 2.5).await.cost, Some(CAP));
    assert_eq!(world.session(&mut note, 0.0).await.cost, Some(0));

    let left = AMOUNT - 140_000 - CAP;
    let closed = world.close(&note).await.unwrap();
    assert_eq!((closed.index, closed.payout), (Some(note.index), Some(left)));
    assert_eq!(world.close(&note).await.unwrap().pool_signature, closed.pool_signature);
    assert_eq!(declined(world.request(&note).await), Declined::Spent);
    world.paid(0, &closed).unwrap();
    assert_eq!((world.balance(0), world.earned()), (left, AMOUNT - left));
    world.service.follow().await.unwrap();
    assert_eq!(declined(world.close(&note).await), Declined::Note);
}

/// The chain's final blocks are from before the pool.
#[tokio::test(flavor = "multi_thread")]
async fn a_pool_just_deployed() {
    let world = World::new().await;
    world.service.follow().await.unwrap();
    assert_eq!(world.service.notes(), 0);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_session_ends_at_its_time() {
    let world = World::new().await;
    let mut note = world.deposit(0, 1).await;
    world.request(&note).await.unwrap();
    let open = world.service.session(note.secret(0)).unwrap();
    assert!(open.ends > now() + 500 && open.ends <= now() + 600);
    world.age(&note, 601);
    assert_eq!(world.say(open.key.as_ref().unwrap(), json!({})).await.unwrap_err().status, 401);
    assert_eq!(world.settle(&mut note).await.cost, Some(0));
}

/// A session that cost nothing is signed later: signatures would be had for nothing otherwise.
#[tokio::test(flavor = "multi_thread")]
async fn a_session_that_cost_nothing_waits() {
    let mut world = World::new().await;
    world.serve_on(&world.rpc.clone(), Terms { idle: 100, ..TERMS }).await;
    let (mut idle, mut note) = (world.deposit(0, 1).await, world.deposit(1, 2).await);
    world.request(&idle).await.unwrap();
    assert_eq!(world.service.end(idle.secret(0)).await.unwrap().stage, Stage::Ended);
    world.age(&idle, 99);
    world.service.settle().await.unwrap();
    world.stage(&idle, Stage::Ended);
    world.age(&idle, 1);
    assert_eq!(world.settle(&mut idle).await.cost, Some(0));
    assert_eq!(world.session(&mut note, 0.000_001).await.cost, Some(10_000));
}

/// A session pays the fee on top, and its calls leave room for it.
#[tokio::test(flavor = "multi_thread")]
async fn a_fee_on_top() {
    let mut world = World::new().await;
    world.serve_on(&world.rpc.clone(), Terms { fee: 6, ..TERMS }).await;
    let mut note = world.deposit(0, 1).await;
    for (usd, cost) in [(1.0, 1_060_000), (1.88, CAP), (0.0, 0), (0.000_001, 10_000)] {
        world.request(&note).await.unwrap();
        let open = world.service.session(note.secret(note.spends)).unwrap();
        assert_eq!(world.service.left(open.key.as_ref().unwrap()).unwrap().1, 1_880_000);
        world.spent(&open, usd).await;
        world.service.end(note.secret(note.spends)).await.unwrap();
        assert_eq!(world.settle(&mut note).await.cost, Some(cost));
    }
    assert_eq!(world.service.lost().unwrap(), 0);
    // A session keeps the fee it began with.
    world.request(&note).await.unwrap();
    let open = world.service.session(note.secret(note.spends)).unwrap();
    world.spent(&open, 1.0).await;
    world.serve_on(&world.rpc.clone(), Terms { fee: 10, ..TERMS }).await;
    world.service.end(note.secret(note.spends)).await.unwrap();
    assert_eq!(world.settle(&mut note).await.cost, Some(1_060_000));

    assert!(chargeable(CAP, 6).is_ok() && chargeable(CENT, 0).is_ok());
    for (cap, fee) in [(CAP, 101), (CAP + 5_000, 6), (CENT, 6), (0, 0)] {
        assert!(chargeable(cap, fee).is_err());
    }
    for (fee, cap) in (0..=100).flat_map(|fee| [CENT, CAP, 7 * CENT].map(|cap| (fee, cap))) {
        assert!(price(allowance(cap, fee), fee) <= cap && price(allowance(cap, fee) + 2 * CENT, fee) > cap);
    }
}

/// What calls cost past a session's cap is counted, and past some of it in a day the server takes no more requests.
#[tokio::test(flavor = "multi_thread")]
async fn a_server_that_loses_too_much() {
    let world = World::new().await;
    let (mut note, other) = (world.deposit(0, 1).await, world.deposit(1, 2).await);
    world.session(&mut note, 2.6).await;
    assert_eq!(world.service.lost().unwrap(), 600_000);
    world.request(&other).await.unwrap();
    world.session(&mut note, 2.4).await;
    assert_eq!(world.service.lost().unwrap(), 1_000_000);
    assert_eq!(declined(world.request(&note).await), Declined::Unavailable);
    // What was accepted before is served, a note is closed all the same, and a day later all is as before.
    world.service.session(other.secret(0)).unwrap();
    world.close(&note).await.unwrap();
    world.file().execute("UPDATE losses SET at = at - 86400", []).unwrap();
    world.request(&world.deposit(2, 3).await).await.unwrap();
}

/// Many calls at once, each at the most it can cost: together they cost no more than the session has.
#[tokio::test(flavor = "multi_thread")]
async fn calls_that_come_together() {
    let world = World::new().await;
    let mut note = world.deposit(0, 1).await;
    world.request(&note).await.unwrap();
    let open = world.service.session(note.secret(0)).unwrap();
    world.provider.lock().unwrap().slow = 300;
    let world = Arc::new(world);
    // At a third of a dollar each, five fit.
    let calls: Vec<_> = (0..100)
        .map(|at| {
            let (world, key) = (world.clone(), open.key.clone().unwrap());
            let call = json!({ "max_tokens": 35_000, "stream": at % 2 == 0 });
            tokio::spawn(async move { world.say(&key, call).await.map_err(|refused| refused.status.as_u16()) })
        })
        .collect();
    let mut answers = vec![];
    for call in calls {
        answers.push(call.await.unwrap());
    }
    let taken = answers.iter().filter(|answer| answer.is_ok()).count();
    assert!(taken == 5 && answers.iter().all(|answer| matches!(answer, Ok(_) | Err(402 | 429))), "{taken}");
    let charged: f64 = world.provider.lock().unwrap().costs.values().sum();
    assert!(charged > 1.7 && charged <= 2.0, "{charged}");
    // What they did not cost has come back, and buys what it is enough for.
    let (spend, left, held) = world.service.left(open.key.as_ref().unwrap()).unwrap();
    assert_eq!((left, held), (CAP - spend.usage, Held::default()));
    let key = open.key.as_ref().unwrap();
    assert_eq!(world.say(key, json!({ "max_tokens": 35_000 })).await.unwrap_err().status, 402);
    world.say(key, json!({ "max_tokens": 20_000 })).await.unwrap();
    world.service.end(note.secret(0)).await.unwrap();
    assert!(world.settle(&mut note).await.cost.unwrap() <= CAP);
    assert_eq!(world.service.lost().unwrap(), 0);
}

/// A session has so many calls under way and no more, however little they cost.
#[tokio::test(flavor = "multi_thread")]
async fn a_session_with_many_calls() {
    let world = Arc::new(World::new().await);
    let note = world.deposit(0, 1).await;
    world.request(&note).await.unwrap();
    let key = world.service.session(note.secret(0)).unwrap().key.unwrap();
    world.provider.lock().unwrap().slow = 500;
    let calls: Vec<_> = (0..40)
        .map(|_| {
            let (world, key) = (world.clone(), key.clone());
            tokio::spawn(async move { world.say(&key, json!({})).await.map_err(|refused| refused.status.as_u16()) })
        })
        .collect();
    let mut refused = 0;
    for call in calls {
        refused += usize::from(call.await.unwrap() == Err(429));
    }
    assert_eq!(refused, 40 - CALLS);
}

/// A call that is under way when its session ends is paid by it, and the state is signed after.
#[tokio::test(flavor = "multi_thread")]
async fn a_call_that_outlasts_its_session() {
    let world = Arc::new(World::new().await);
    let mut note = world.deposit(0, 1).await;
    world.request(&note).await.unwrap();
    let key = world.service.session(note.secret(0)).unwrap().key.unwrap();
    (world.provider.lock().unwrap().slow, world.provider.lock().unwrap().usd) = (600, Some(0.3));
    let call = {
        let (world, key) = (world.clone(), key.clone());
        tokio::spawn(async move { world.say(&key, json!({})).await.unwrap() })
    };
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(world.service.end(note.secret(0)).await.unwrap().stage, Stage::Open);
    assert_eq!(world.say(&key, json!({})).await.unwrap_err().status, 401, "a call after the end");
    world.service.settle().await.unwrap();
    world.stage(&note, Stage::Open);
    assert!(call.await.unwrap().contains("hello"));
    world.stage(&note, Stage::Settled);
    assert_eq!(world.settle(&mut note).await.cost, Some(300_000));
}

/// A caller that hangs up pays for its call all the same.
#[tokio::test(flavor = "multi_thread")]
async fn a_caller_that_hangs_up() {
    let world = World::new().await;
    let mut note = world.deposit(0, 1).await;
    world.request(&note).await.unwrap();
    let key = world.service.session(note.secret(0)).unwrap().key.unwrap();
    (world.provider.lock().unwrap().slow, world.provider.lock().unwrap().usd) = (400, Some(0.3));
    for stream in [false, true] {
        let call = world.say(&key, json!({ "stream": stream }));
        assert!(tokio::time::timeout(Duration::from_millis(100), call).await.is_err());
    }
    tokio::time::sleep(Duration::from_millis(700)).await;
    world.service.end(note.secret(0)).await.unwrap();
    assert_eq!(world.settle(&mut note).await.cost, Some(600_000));
}

/// A caller that does not read its answer is cut off, and told so. Its call runs to the end and is paid for.
#[tokio::test(flavor = "multi_thread")]
async fn a_caller_that_does_not_read() {
    let world = World::new().await;
    let mut note = world.deposit(0, 1).await;
    world.request(&note).await.unwrap();
    let key = world.service.session(note.secret(0)).unwrap().key.unwrap();
    (world.provider.lock().unwrap().long, world.provider.lock().unwrap().usd) = (100_000_000, Some(0.3));
    let call = json!({ "model": world::MODEL, "messages": [], "stream": true }).to_string();
    let mut answer = world.service.call(&world.service.enter(&key).unwrap(), call.as_bytes()).await.unwrap();
    while world.service.left(&key).unwrap().2.calls > 0 {
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    let mut read = 0;
    let end = loop {
        match answer.body.recv().await {
            Some(Ok(part)) => read += part.len(),
            end => break end,
        }
    };
    assert!(end.is_some_and(|end| end.is_err()), "it looked whole");
    assert!(read < 50_000_000, "{read} bytes were kept");
    world.service.end(note.secret(0)).await.unwrap();
    assert_eq!(world.settle(&mut note).await.cost, Some(300_000));
}

/// An answer in parts that end anywhere tells the same.
#[test]
fn an_answer_in_parts() {
    let answer =
        b": wait\n\ndata: {\"id\":\"gen-1\"}\n\ndata: {\"id\":\"x\",\"usage\":{\"cost\":0.25}}\n\ndata: {\"id\":\"x\"}\n\ndata: [DONE]";
    for size in 1..=answer.len() {
        let mut told = Told::new(true);
        let mut said: Vec<u8> = answer.chunks(size).flat_map(|part| told.take(part)).collect();
        said.extend(told.end());
        assert_eq!(said, answer, "{size}");
        assert_eq!((told.id.as_deref(), told.cost), (Some("gen-1"), Some(250_000)), "{size}");
    }
}

/// The cost of an answer that broke off is asked for until it is told. The session holds it meanwhile, and is not signed.
#[tokio::test(flavor = "multi_thread")]
async fn an_answer_that_breaks_off() {
    let world = World::new().await;
    let mut note = world.deposit(0, 1).await;
    world.request(&note).await.unwrap();
    let key = world.service.session(note.secret(0)).unwrap().key.unwrap();
    (world.provider.lock().unwrap().breaks, world.provider.lock().unwrap().asked) = (true, 2);
    for stream in [true, false] {
        world.provider.lock().unwrap().usd = Some(0.000_2);
        assert!(world.say(&key, json!({ "stream": stream })).await.unwrap().contains("hello"));
    }
    let (spend, left, held) = world.service.left(&key).unwrap();
    assert_eq!((spend.usage, held.calls, left), (0, 2, CAP - held.most));
    // Neither is known yet.
    world.service.ask().await.unwrap();
    assert_eq!(world.service.left(&key).unwrap().2.calls, 2);
    world.service.end(note.secret(0)).await.unwrap();
    world.stage(&note, Stage::Open);
    world.service.ask().await.unwrap();
    assert_eq!(world.settle(&mut note).await.cost, Some(10_000));
    assert_eq!(world.service.lost().unwrap(), 0);
}

/// A call the provider knows nothing of cost nothing. One that was cut off, which may still run there, or that it cannot
/// be asked about, is the server's loss in the end.
#[tokio::test(flavor = "multi_thread")]
async fn an_answer_never_told() {
    let mut world = World::new().await;
    let mut lost = 0;
    let failed = Some((502, true));
    for (at, reached, cut, fails) in [
        (1, true, false, None),
        (2, false, false, None),
        (3, true, true, None),
        (4, true, true, failed),
        (5, true, false, failed),
    ] {
        let mut note = world.deposit(0, at).await;
        world.request(&note).await.unwrap();
        let key = world.service.session(note.secret(0)).unwrap().key.unwrap();
        (world.provider.lock().unwrap().breaks, world.provider.lock().unwrap().asked) = (true, 99);
        (world.provider.lock().unwrap().cut, world.provider.lock().unwrap().fails) = (cut, fails);
        let said = world.say(&key, json!({ "stream": true })).await;
        assert_eq!(said.is_err(), cut || fails.is_some());
        world.booked().await;
        let free = reached && !cut;
        lost += if free { 0 } else { world.service.left(&key).unwrap().2.most };
        world.service.end(note.secret(0)).await.unwrap();
        let later = async |seconds: u64, world: &mut World| {
            world.file().execute("UPDATE calls SET over = over - ?1", [seconds]).unwrap();
            // The time goes on though the server is started again.
            world.restart().await;
            if reached {
                world.service.ask().await.unwrap();
            }
            world.service.settle().await.unwrap();
        };
        later(540, &mut world).await;
        world.stage(&note, Stage::Open);
        later(if free { 60 } else { 2960 }, &mut world).await;
        world.stage(&note, if free { Stage::Settled } else { Stage::Open });
        later(100, &mut world).await;
        assert_eq!((world.settle(&mut note).await.cost, world.service.lost().unwrap()), (Some(0), lost));
    }
}

/// Errors that come without a cost or a name cost nothing. What they say of the server's account is not passed on.
#[tokio::test(flavor = "multi_thread")]
async fn errors_without_a_name() {
    let world = World::new().await;
    let mut note = world.deposit(0, 1).await;
    world.request(&note).await.unwrap();
    let key = world.service.session(note.secret(0)).unwrap().key.unwrap();
    world.provider.lock().unwrap().nameless = true;
    for at in 0..20 {
        let answer = world.say(&key, json!({ "max_tokens": 35_000, "stream": at % 2 == 0 })).await.unwrap();
        assert_eq!(answer, r#"{"error":{"code":502,"message":"see for why"}}"#);
    }
    assert_eq!(world.service.left(&key).unwrap().2, Held::default());
    world.service.end(note.secret(0)).await.unwrap();
    assert_eq!((world.settle(&mut note).await.cost, world.service.lost().unwrap()), (Some(0), 0));
}

/// A call the provider failed on may have cost something: one with a name is asked for, one that a gateway gave up on is
/// lost, and any other cost nothing. Nor did one the provider refused.
#[tokio::test(flavor = "multi_thread")]
async fn calls_that_failed() {
    let world = World::new().await;
    let mut lost = 0;
    let mut note = world.deposit(0, 1).await;
    for (status, named, paid, unknown) in [
        (502, false, 0, false),
        (400, true, 0, false),
        (502, true, 120_000, false),
        (504, true, 120_000, false),
        (504, false, 0, true),
        (524, false, 0, true),
    ] {
        world.request(&note).await.unwrap();
        let key = world.service.session(note.secret(note.spends)).unwrap().key.unwrap();
        (world.provider.lock().unwrap().fails, world.provider.lock().unwrap().usd) =
            (Some((status, named)), Some(0.12));
        assert!(!world.say(&key, json!({})).await.unwrap_err().why.contains("luck"));
        world.booked().await;
        let held = world.service.left(&key).unwrap().2;
        assert_eq!(held.calls, u64::from(paid > 0 || unknown), "{status} {named}");
        lost += if unknown { held.most } else { 0 };
        world.service.ask().await.unwrap();
        world.service.end(note.secret(note.spends)).await.unwrap();
        assert_eq!((world.settle(&mut note).await.cost, world.service.lost().unwrap()), (Some(paid), lost));
    }
    assert!(lost > 0);
}

/// Calls whose cost is not known yet: a session has so many and no more.
#[tokio::test(flavor = "multi_thread")]
async fn many_calls_without_a_cost() {
    let world = World::new().await;
    let mut note = world.deposit(0, 1).await;
    world.request(&note).await.unwrap();
    let key = world.service.session(note.secret(0)).unwrap().key.unwrap();
    (world.provider.lock().unwrap().breaks, world.provider.lock().unwrap().usd) = (true, Some(0.000_01));
    for _ in 0..64 {
        world.say(&key, json!({})).await.unwrap();
    }
    assert_eq!(world.say(&key, json!({})).await.unwrap_err().status, 429);
    world.service.ask().await.unwrap();
    assert_eq!(world.service.left(&key).unwrap().2, Held::default());
    world.service.end(note.secret(0)).await.unwrap();
    assert_eq!(world.settle(&mut note).await.cost, Some(10_000));
}

/// The server stops while calls are under way. The one the provider had named is asked for and paid.
#[tokio::test(flavor = "multi_thread")]
async fn a_crash_with_calls_under_way() {
    let mut world = World::new().await;
    let mut note = world.deposit(0, 1).await;
    world.request(&note).await.unwrap();
    let key = world.service.session(note.secret(0)).unwrap().key.unwrap();
    let store = &mut Store::open(&world.folder.path().join("credit.db"), &world.pool.domain).unwrap();
    let named = store.hold(&note.nullifier(0), 500_000, CAP).unwrap().unwrap();
    store.named(named, "gen-lost").unwrap();
    store.hold(&note.nullifier(0), 300_000, CAP).unwrap().unwrap();
    assert_eq!(store.hold(&note.nullifier(0), CAP - 799_999, CAP).unwrap(), None);
    assert_eq!(store.hold(&note.nullifier(0), u64::MAX, CAP).unwrap(), None);
    assert_eq!(store.asked().unwrap(), []);
    world.provider.lock().unwrap().costs.insert("gen-lost".into(), 0.25);
    world.restart().await;
    assert_eq!(world.service.left(&key).unwrap().2, Held { calls: 2, most: 800_000 });
    world.service.ask().await.unwrap();
    // Paid once, however often it is told.
    store.paid(named, 250_000).unwrap();
    let (spend, _, held) = world.service.left(&key).unwrap();
    assert_eq!((spend.usage, held), (250_000, Held { calls: 1, most: 300_000 }));
    world.service.end(note.secret(0)).await.unwrap();
    assert_eq!((world.settle(&mut note).await.cost, world.service.lost().unwrap()), (Some(250_000), 300_000));
}

/// A model that costs more than was worked out is offered no more.
#[tokio::test(flavor = "multi_thread")]
async fn a_model_that_costs_more() {
    let world = World::new().await;
    let note = world.deposit(0, 1).await;
    world.request(&note).await.unwrap();
    let key = world.service.session(note.secret(0)).unwrap().key.unwrap();
    world.say(&key, json!({})).await.unwrap();
    assert_eq!(world.service.provider.prices().len(), 1, "a call at its most is none");
    world.provider.lock().unwrap().usd = Some(0.3);
    world.say(&key, json!({})).await.unwrap();
    world.service.provider.read_prices().await.unwrap();
    assert_eq!(world.service.provider.prices(), []);
    assert_eq!(world.say(&key, json!({})).await.unwrap_err().status, 400);
    // A day later it is back.
    world.service.provider.withdrawn.lock().unwrap().values_mut().for_each(|at| *at -= 86_400);
    assert_eq!(world.service.provider.prices().len(), 1);
}

/// Calls that say nothing take up their session's places. However many sessions make them, all else goes on.
#[tokio::test(flavor = "multi_thread")]
async fn calls_that_never_come() {
    let world = World::new().await;
    let mut keys = vec![];
    for at in 0..=PLACES / CALLS {
        let note = world.deposit(at % 8, at as u64 + 1).await;
        world.request(&note).await.unwrap();
        keys.push(world.service.session(note.secret(0)).unwrap().key.unwrap());
    }
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    tokio::spawn(http::serve(listener, world.service.clone()));
    let silent = async |key: &str, calls: usize| {
        let head = "POST /v1/chat/completions HTTP/1.1\r\nhost: x\r\ncontent-length: 9\r\nauthorization: Bearer";
        let mut silent = vec![];
        for _ in 0..calls {
            let mut stream = tokio::net::TcpStream::connect(address).await.unwrap();
            stream.write_all(format!("{head} {key}\r\n\r\n").as_bytes()).await.unwrap();
            silent.push(stream);
        }
        silent
    };
    let pool = async || {
        let pool = reqwest::get(format!("http://{address}/v1/pool"));
        tokio::time::timeout(Duration::from_secs(5), pool).await.unwrap().unwrap().status().is_success()
    };
    let mut one = silent(&keys[0], 300).await;
    let mut answer = [0; 12];
    tokio::time::timeout(Duration::from_secs(5), one[299].read_exact(&mut answer)).await.unwrap().unwrap();
    assert_eq!(&answer, b"HTTP/1.1 429");
    assert!(pool().await);
    assert_eq!(world.say(&keys[0], json!({})).await.unwrap_err().status, 429);
    world.say(&keys[1], json!({})).await.unwrap();

    let mut all = vec![];
    for key in &keys[1..PLACES / CALLS] {
        all.extend(silent(key, CALLS).await);
    }
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(pool().await);
    assert_eq!(world.say(keys.last().unwrap(), json!({})).await.unwrap_err().status, 503);
    // Their places come back when they leave.
    drop((one, all));
    tokio::time::sleep(Duration::from_millis(500)).await;
    world.say(&keys[0], json!({})).await.unwrap();
}

/// A server that stops waits for the calls under way and takes no more.
#[tokio::test(flavor = "multi_thread")]
async fn a_server_that_stops() {
    let world = Arc::new(World::new().await);
    let note = world.deposit(0, 1).await;
    world.request(&note).await.unwrap();
    let key = world.service.session(note.secret(0)).unwrap().key.unwrap();
    world.provider.lock().unwrap().slow = 700;
    let call = {
        let (world, key) = (world.clone(), key.clone());
        tokio::spawn(async move { world.say(&key, json!({})).await })
    };
    tokio::time::sleep(Duration::from_millis(200)).await;
    let quiet = {
        let world = world.clone();
        tokio::spawn(async move { world.service.quiet().await })
    };
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(world.say(&key, json!({})).await.unwrap_err().status, 503);
    assert!(!quiet.is_finished());
    call.await.unwrap().unwrap();
    quiet.await.unwrap();
}

/// The most a call can cost counts all it says at the dearest price, and what is paid for each call.
#[tokio::test(flavor = "multi_thread")]
async fn a_long_prompt() {
    let world = World::new().await;
    let most_of = |word: &str, words: usize, tokens: u64| {
        let messages = json!([{ "role": "user", "content": word.repeat(words) }]);
        let call = json!({ "model": world::MODEL, "messages": messages, "max_tokens": tokens }).to_string();
        (world.service.provider.take(call.as_bytes()).ok().unwrap().most, call.len() as u64)
    };
    let most = |words, tokens| most_of("a", words, tokens);
    let (short, bytes) = most(1, 1);
    // 2 millionths a byte, 10 a token, 100 a call, and a thousandth for rounding.
    assert!(short > ((bytes + 1_000) * 2 + 10 + 100) * 1001 / 1000);
    assert!(short < ((bytes + 1_100) * 2 + 10 + 100) * 1001 / 1000);
    assert_eq!(most(100_001, 1).0 - short, 200_200);
    assert_eq!(most(1, 2_000).0 - most(1, 1_000).0, 10_010);
    assert_eq!(most(1, 100_000).0, most(1, 100_001).0, "no more than the model can answer");
    // One letter that stands for 18, which are 33 bytes.
    assert!(most_of("\u{fdfa}", 1_000, 1).0 > 33 * 1_000 * 2);
    // A tool nested deep is long once it is written out.
    let deep = |levels: usize| {
        let list = "[".repeat(levels) + &"]".repeat(levels);
        let tool = format!(r#"{{"type":"function","function":{{"name":"a","parameters":{{"enum":{list}}}}}}}"#);
        format!(r#"{{"model":"{}","messages":[],"max_tokens":1,"tools":[{tool}]}}"#, world::MODEL)
    };
    let take = |call: String| world.service.provider.take(call.as_bytes()).map(|call| call.most);
    assert!(take(deep(100)).unwrap() > 2 * 100 * 100 * 4);
    let mut many: Value = serde_json::from_str(&deep(100)).unwrap();
    many["tools"] = json!(vec![many["tools"][0].clone(); 1_000]);
    assert_eq!(take(many.to_string()).unwrap_err(), "the call is nested too deep");
}

/// A model is reckoned at the most it charges in any way it says. One that can think is reckoned to think as much as it
/// answers, or as much as some always do. One that may
/// charge in a way that is not known here is not offered.
#[tokio::test(flavor = "multi_thread")]
async fn what_models_charge() {
    let models = json!({ "data": [
        { "id": "kept", "pricing": { "prompt": "0.000001", "completion": "0.000001", "input_cache_write": "0.000004" } },
        { "id": "thinks", "pricing": { "prompt": "0", "completion": "0.001" }, "supported_parameters": ["reasoning"] },
        { "id": "odd", "pricing": { "prompt": "0", "completion": "1", "overrides": [{ "min_seconds": 5, "second": "1" }] } },
    ] });
    let url = serve(axum::Router::new().route("/models", axum::routing::get(async || axum::Json(models)))).await;
    let provider = OpenRouter::new(&url, "key".into(), ["kept", "thinks", "odd"].map(String::from).to_vec()).unwrap();
    provider.read_prices().await.unwrap();
    let prices = provider.prices();
    assert_eq!(prices.iter().map(|(name, _)| name.as_str()).collect::<Vec<_>>(), ["kept", "thinks"]);
    assert_eq!(prices[0].1.prompt, 0.000_004);
    let most = |reasoning: Value| {
        let call = json!({ "model": "thinks", "messages": [], "max_tokens": 2_000, "reasoning": reasoning });
        provider.take(call.to_string().as_bytes()).ok().unwrap().most
    };
    assert_eq!((most(json!(null)), most(json!({ "max_tokens": 5 }))), (4_004_000, 4_004_000));
    assert_eq!(most(json!({ "max_tokens": 3_000 })), 5_005_000);
    let little = json!({ "model": "thinks", "messages": [], "max_tokens": 1 }).to_string();
    assert_eq!(provider.take(little.as_bytes()).ok().unwrap().most, 1_026_025);
}

/// Ending a session that is long over does not make it seem to have ended now.
#[tokio::test(flavor = "multi_thread")]
async fn a_late_end() {
    let mut world = World::new().await;
    world.serve_on(&world.rpc.clone(), Terms { idle: 100, ..TERMS }).await;
    let note = world.deposit(0, 1).await;
    world.request(&note).await.unwrap();
    world.service.session(note.secret(0)).unwrap();
    let store = &mut Store::open(&world.folder.path().join("credit.db"), &world.pool.domain).unwrap();
    store.over(&note.nullifier(0), 500).unwrap();
    store.over(&note.nullifier(0), now()).unwrap();
    assert_eq!(world.stage(&note, Stage::Open).ends, 500);
}

/// A caller without a session is refused before it has sent its body.
#[tokio::test(flavor = "multi_thread")]
async fn a_strangers_body() {
    let world = World::new().await;
    let url = serve(http::router(world.service.clone())).await;
    let mut stream = tokio::net::TcpStream::connect(url.strip_prefix("http://").unwrap()).await.unwrap();
    let head =
        "POST /v1/chat/completions HTTP/1.1\r\nhost: x\r\nauthorization: Bearer x\r\ncontent-length: 900000\r\n\r\n";
    stream.write_all(head.as_bytes()).await.unwrap();
    let mut answer = [0; 12];
    tokio::time::timeout(Duration::from_secs(5), stream.read_exact(&mut answer)).await.unwrap().unwrap();
    assert_eq!(&answer, b"HTTP/1.1 401");
}

/// What a call may say, and what it is sent with.
#[tokio::test(flavor = "multi_thread")]
async fn calls_that_are_turned_away() {
    let mut world = World::new().await;
    let note = world.deposit(0, 1).await;
    world.request(&note).await.unwrap();
    let key = world.service.session(note.secret(0)).unwrap().key.unwrap();
    let text = |part: Value| json!([{ "role": "user", "content": [part] }]);
    let wrong = [
        json!({ "model": "test/other" }),
        json!({ "model": format!("{}:online", world::MODEL) }),
        json!({ "models": [world::MODEL] }),
        json!({ "plugins": [{ "id": "web" }] }),
        json!({ "web_search_options": {} }),
        json!({ "provider": { "order": ["dear"] } }),
        json!({ "service_tier": "priority" }),
        json!({ "n": 2 }),
        json!({ "messages": "hi" }),
        json!({ "messages": text(json!({ "type": "image_url", "image_url": { "url": "https://x" } })) }),
        json!({ "messages": text(json!({ "type": "text", "text": "hi", "cache_control": { "type": "ephemeral" } })) }),
        json!({ "messages": [{ "role": "assistant", "content": "hi", "audio": { "id": "x" } }] }),
        json!({ "tools": [{ "type": "openrouter:web_search" }] }),
        json!({ "tools": "web" }),
        json!({ "max_tokens": 0 }),
        json!({ "max_tokens": -5 }),
        json!({ "max_tokens": "many" }),
        json!({ "max_completion_tokens": 10 }),
        json!({ "stream": "yes" }),
        json!({ "reasoning": { "max_tokens": "many" } }),
    ];
    for changes in wrong {
        let refused = world.say(&key, changes.clone()).await.unwrap_err();
        assert_eq!(refused.status, 400, "{changes}: {}", refused.why);
    }
    // One whose thinking no session could pay.
    let thinks = json!({ "reasoning": { "max_tokens": 1_000_000 } });
    assert_eq!(world.say(&key, thinks).await.unwrap_err().status, 402);
    let thinks = json!({ "reasoning": { "max_tokens": u64::MAX } });
    assert_eq!(world.say(&key, thinks).await.unwrap_err().status, 402);
    assert_eq!(world.say("sk-mortise-", json!({})).await.unwrap_err().status, 401);
    assert!(world.provider.lock().unwrap().calls.is_empty());

    let tool = json!({ "type": "function", "function": { "name": "f", "parameters": {} } });
    let good = json!({
        "messages": [{ "role": "assistant", "content": null, "audio": null, "tool_calls": [] }], "tools": [tool],
        "temperature": 0.5, "stream": true, "max_tokens": null, "max_completion_tokens": 7,
    });
    world.say(&key, good).await.unwrap();
    world.say(&key, json!({ "max_tokens": null })).await.unwrap();
    let calls = world.provider.lock().unwrap().calls.clone();
    assert_eq!((&calls[0]["max_tokens"], &calls[1]["max_tokens"]), (&json!(7), &json!(4096)));
    assert_eq!((&calls[0]["max_completion_tokens"], &calls[0]["temperature"]), (&Value::Null, &json!(0.5)));
    let bounds = &calls[0]["provider"];
    assert_eq!((&bounds["require_parameters"], &bounds["data_collection"]), (&json!(true), &json!("deny")));
    assert_eq!(bounds["zdr"], true);
    let most = |name: &str| bounds["max_price"][name].as_f64().unwrap();
    // The dearest of its prices, a little more for rounding.
    assert!((most("prompt") - 2.002).abs() < 1e-9 && (most("completion") - 10.01).abs() < 1e-9);
    assert!((most("request") - 0.000_100_1).abs() < 1e-12);

    // Models without a price to go by are not offered at all.
    for model in ["test/auto", "test/free", "test/other"] {
        let provider = OpenRouter::new(&world.provider_url, "key".into(), vec![model.into()]).unwrap();
        provider.read_prices().await.unwrap();
        assert_eq!(provider.prices(), []);
    }
    // A server that lost its prices takes no call.
    world.service = world.restarted();
    world.service.follow().await.unwrap();
    assert_eq!(world.say(&key, json!({})).await.unwrap_err().status, 400);
}

/// An accepted request waits an hour for its secret. After that the owner proves again.
#[tokio::test(flavor = "multi_thread")]
async fn a_secret_that_comes_late() {
    let world = World::new().await;
    let note = world.deposit(0, 1).await;
    world.request(&note).await.unwrap();
    world.age(&note, 3601);
    assert_eq!(declined(world.service.session(note.secret(0))), Declined::Secret);
    world.request(&note).await.unwrap();
    assert_eq!(world.service.session(note.secret(0)).unwrap().stage, Stage::Open);
}

/// The server's key signs so often and no more.
#[tokio::test(flavor = "multi_thread")]
async fn a_key_that_signed_enough() {
    let world = World::new().await;
    let mut note = world.deposit(0, 1).await;
    world.session(&mut note, 0.0).await;
    let count = "UPDATE meta SET value = ?1 WHERE name = 'signatures'";
    assert_eq!(world.file().execute(count, [(1 << 24) - (1 << 20)]).unwrap(), 1);
    assert_eq!(declined(world.request(&note).await), Declined::Unavailable);
}

/// The store holds keys and secrets, and only its owner reads it.
#[tokio::test(flavor = "multi_thread")]
async fn the_stores_files() {
    let world = World::new().await;
    world.deposit(0, 1).await;
    for name in ["credit.db", "credit.db-wal", "credit.db-shm"] {
        let mode = std::fs::metadata(world.folder.path().join(name)).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600, "{name}");
    }
}

/// An RPC that leaves a deposit out, then an escape: neither is lost.
#[tokio::test(flavor = "multi_thread")]
async fn an_rpc_that_leaves_logs_out() {
    let mut world = World::new().await;
    let mut note = world.deposit(0, 1).await;
    let (url, faults) = faulty(&world.rpc).await;
    world.serve_on(&url, TERMS).await;
    let first = note.clone();
    world.session(&mut note, 0.0).await;
    world.session(&mut note, 0.0).await;

    faults.lock().unwrap().omit = 1;
    world.fund(1, AMOUNT);
    world.send(1, "deposit(uint64,bytes32)", &[&AMOUNT.to_string(), &hex(&[7; 32])]).unwrap();
    world.pass(0);
    assert!(world.service.follow().await.unwrap_err().to_string().contains("left out a deposit"));
    world.service.follow().await.unwrap();
    assert_eq!(world.service.notes(), 2);

    world.escape(0, &first, None).unwrap();
    // Some blocks back by the time the logs are read again.
    world.pass(0);
    faults.lock().unwrap().omit = 1;
    world.follow_and_act().await;
    assert!(world.escaped(&note).0 > 0, "it was not seen");
    world.follow_and_act().await;
    assert_eq!(world.escaped(&note).0, 0);
}

/// An RPC that keeps no old state cannot be checked for deposits it leaves out. Escapes are answered all the same.
#[tokio::test(flavor = "multi_thread")]
async fn an_rpc_that_forgets() {
    let mut world = World::new().await;
    let mut note = world.deposit(0, 1).await;
    let (url, faults) = faulty(&world.rpc).await;
    world.serve_on(&url, TERMS).await;
    let first = note.clone();
    world.session(&mut note, 0.0).await;
    world.session(&mut note, 0.0).await;
    faults.lock().unwrap().forgets = true;
    world.escape(0, &first, None).unwrap();
    world.pass(0);
    assert!(world.service.follow().await.unwrap_err().to_string().contains("missing trie node"));
    world.service.act().await.unwrap();
    assert_eq!(world.escaped(&note).0, 0);
}

/// What became of a note counts whenever its deposit is read, and what a stale escape cost is not given back when the
/// same events are read again.
#[tokio::test(flavor = "multi_thread")]
async fn events_before_their_deposit() {
    let folder = tempfile::tempdir().unwrap();
    let mut store = Store::open(&folder.path().join("db"), &[1; 4]).unwrap();
    let (cancelled, again) = (Event::Cancelled { index: 0, most: 10 }, Event::Cancelled { index: 0, most: 20 });
    store.happened(&[cancelled, Event::Settled { index: 1 }], 5).unwrap();
    let deposit = |index: u64| Deposit { index, leaf: [index; 4], root: [index; 4], expiry: 100 };
    store.deposited(&[deposit(0), deposit(1)], 5).unwrap();
    store.happened(&[again], 5).unwrap();
    assert_eq!(store.duties(101).unwrap(), [Duty::Expire { index: 0 }]);
    let mut close = |leaf: u64, amount: u64| {
        let mut public: Public = from_bytes(&vec![0; size_of::<Public>()]).unwrap();
        (public.closing_leaf, public.closing_amount, public.nullifier) = ([leaf; 4], amount, [leaf, amount, 0, 0]);
        store.close(&public).unwrap().map(|spend| spend.index)
    };
    assert_eq!((close(0, 11), close(0, 10), close(1, 1)), (Err(Declined::Note), Ok(Some(0)), Err(Declined::Note)));
}

/// An RPC that hangs at a block shows no escape since: no session on what it says.
#[tokio::test(flavor = "multi_thread")]
async fn an_rpc_that_hangs() {
    let mut world = World::new().await;
    let note = world.deposit(0, 1).await;
    let (url, faults) = faulty(&world.rpc).await;
    world.serve_on(&url, TERMS).await;
    world.request(&note).await.unwrap();
    faults.lock().unwrap().old = 1000;
    let hung = world.behind(&url, TERMS);
    assert!(hung.follow().await.unwrap_err().to_string().contains("s old"));
    assert_eq!(declined(hung.session(note.secret(0))), Declined::Unavailable);
    faults.lock().unwrap().old = 0;
    hung.follow().await.unwrap();
    assert_eq!(hung.session(note.secret(0)).unwrap().stage, Stage::Open);
}

/// A duty that failed is tried again, but not at once.
#[tokio::test(flavor = "multi_thread")]
async fn a_duty_that_failed() {
    let mut world = World::new().await;
    let note = world.deposit(0, 1).await;
    world.service = world.behind(&world.rpc, Terms { again: 4, ..TERMS });
    world.pass(TERM + 1);
    let gas = world.ether("0x0");
    world.follow_and_act().await;
    assert_eq!(world.held(&note), AMOUNT);
    world.ether(&gas);
    world.follow_and_act().await;
    assert_eq!(world.held(&note), AMOUNT, "at once");
    tokio::time::sleep(Duration::from_secs(5)).await;
    world.follow_and_act().await;
    assert_eq!(world.held(&note), 0);
}

/// Silent callers fill their places and no more, and not for long.
#[tokio::test(flavor = "multi_thread")]
async fn silent_callers() {
    let world = World::new().await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    tokio::spawn(http::serve(listener, Arc::clone(&world.service)));
    let ask = |seconds: u64| {
        let client = reqwest::Client::builder().timeout(Duration::from_secs(seconds)).build().unwrap();
        async move { client.get(format!("http://{address}/v1/pool")).send().await }
    };
    for _ in 0..2 {
        assert_eq!(ask(5).await.unwrap().status(), 200);
    }
    let mut silent = vec![];
    for at in 0..512 {
        let mut stream = tokio::net::TcpStream::connect(address).await.unwrap();
        // Half of them start to say something.
        if at % 2 == 0 {
            stream.write_all(b"GET /v1/pool HTTP/1.1\r\nhost: x\r\n").await.unwrap();
        }
        silent.push(stream);
    }
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert!(ask(2).await.is_err());
    // They stay connected, and lose their places.
    assert_eq!(ask(15).await.unwrap().status(), 200);
}

#[tokio::test(flavor = "multi_thread")]
async fn escapes_are_answered() {
    let world = World::new().await;
    let mut note = world.deposit(0, 1).await;
    let first = note.clone();
    let signed = world.session(&mut note, 1.0).await.pool_signature;
    let second = note.clone();
    world.session(&mut note, 0.5).await;

    // The first state, whose next was spent: the escape is cancelled.
    world.escape(0, &first, None).unwrap();
    world.follow_and_act().await;
    assert_eq!(world.escaped(&note), (0, 0));
    // The one after, from which the last session was served: cut, and by nothing more when all is read again.
    world.escape(0, &second, signed.as_ref()).unwrap();
    for _ in 0..2 {
        world.follow_and_act().await;
        assert_eq!(world.escaped(&note).1, AMOUNT - CAP - CAP, "the most after one cancelled, and a cap");
    }

    world.pass(WINDOW);
    world.follow_and_act().await;
    assert_eq!((world.held(&note), world.balance(0)), (0, AMOUNT - 2 * CAP), "the server finished it");
    assert!(world.earned() >= 1_500_000, "less than it served");
}

/// The last state, honestly escaped from: nothing the server knows speaks against it, before a crash or after.
#[tokio::test(flavor = "multi_thread")]
async fn an_honest_escape_is_left_alone() {
    let mut world = World::new().await;
    let mut note = world.deposit(0, 1).await;
    let signed = world.session(&mut note, 0.25).await.pool_signature;
    world.escape(0, &note, signed.as_ref()).unwrap();
    world.restart().await;
    world.follow_and_act().await;
    assert_eq!(world.escaped(&note).1, AMOUNT - 250_000);
    assert_eq!(declined(world.request(&note).await), Declined::Spent, "a state the escape opened");
    world.pass(WINDOW);
    world.follow_and_act().await;
    assert_eq!((world.balance(0), world.earned()), (AMOUNT - 250_000, 250_000));
}

/// A request accepted before an escape, whose secret comes after it: no session.
#[tokio::test(flavor = "multi_thread")]
async fn an_escape_ends_an_accepted_request() {
    let world = World::new().await;
    let note = world.deposit(0, 1).await;
    world.request(&note).await.unwrap();
    world.escape(0, &note, None).unwrap();
    world.follow_and_act().await;
    assert_eq!(declined(world.service.session(note.secret(0))), Declined::Secret);
    assert_eq!(declined(world.service.end(note.secret(0)).await), Declined::Secret);
    world.pass(WINDOW);
    world.follow_and_act().await;
    assert_eq!(world.balance(0), AMOUNT);
}

/// The other order: the escape is cut for the session, which ends, since the answer makes its secret public.
#[tokio::test(flavor = "multi_thread")]
async fn an_escape_during_a_session_is_cut() {
    let world = World::new().await;
    let mut note = world.deposit(0, 1).await;
    world.request(&note).await.unwrap();
    let open = world.service.session(note.secret(0)).unwrap();
    world.spent(&open, 1.5).await;
    world.escape(0, &note, None).unwrap();
    world.follow_and_act().await;
    assert_eq!(world.escaped(&note).1, AMOUNT - CAP);
    assert_eq!(declined(world.service.session(note.secret(0))), Declined::Secret, "a stranger's call");
    assert_eq!(world.say(open.key.as_ref().unwrap(), json!({})).await.unwrap_err().status, 401);
    assert_eq!(world.settle(&mut note).await.cost, Some(1_500_000));
    assert_eq!(declined(world.request(&note).await), Declined::Spent, "the escape named this state");
    // Read again, the cut escape is owed no second answer.
    world.service.follow().await.unwrap();
    let store = Store::open(&world.folder.path().join("credit.db"), &world.pool.domain).unwrap();
    assert_eq!(store.duties(now()).unwrap(), []);
}

/// What stale escapes cost is not given back by a close.
#[tokio::test(flavor = "multi_thread")]
async fn a_close_after_a_cancelled_escape() {
    let world = World::new().await;
    let mut note = world.deposit(0, 1).await;
    let first = note.clone();
    world.session(&mut note, 0.1).await;
    world.session(&mut note, 0.1).await;
    world.escape(0, &first, None).unwrap();
    world.follow_and_act().await;
    world.service.follow().await.unwrap();
    assert_eq!(declined(world.close(&note).await), Declined::Note);
    world.session(&mut note, 1.8).await;
    assert_eq!(world.close(&note).await.unwrap().payout, Some(AMOUNT - CAP));
}

/// Nor by one the server signed before them.
#[tokio::test(flavor = "multi_thread")]
async fn a_close_before_a_cancelled_escape() {
    let world = World::new().await;
    let mut note = world.deposit(0, 1).await;
    let first = note.clone();
    world.session(&mut note, 0.1).await;
    let signed = world.session(&mut note, 0.1).await.pool_signature;
    let closed = world.close(&note).await.unwrap();
    world.escape(0, &first, None).unwrap();
    world.follow_and_act().await;
    let refused = world.paid(0, &closed).unwrap_err();
    // Its name, or its selector where cast does not know that.
    assert!(refused.contains("BadAmount") || refused.contains("0x749b5939"), "{refused}");
    world.escape(0, &note, signed.as_ref()).unwrap();
    world.pass(WINDOW);
    world.follow_and_act().await;
    assert_eq!(world.balance(0), AMOUNT - CAP);
}

/// An owner that was accepted and showed no secret may close instead, and has no session after.
#[tokio::test(flavor = "multi_thread")]
async fn an_accepted_request_can_be_closed_instead() {
    let world = World::new().await;
    let note = world.deposit(0, 1).await;
    world.request(&note).await.unwrap();
    assert_eq!(world.close(&note).await.unwrap().payout, Some(AMOUNT));
    assert_eq!(declined(world.service.session(note.secret(0))), Declined::Secret);
    assert_eq!(declined(world.request(&note).await), Declined::Spent);
}

#[tokio::test(flavor = "multi_thread")]
async fn what_the_server_turns_away() {
    let world = World::new().await;
    let note = world.deposit(0, 1).await;
    let tree = world.tree().await;
    let (public, witness) = note.request(&tree, &world.pool, now());
    let proof = prove(&public, &witness).unwrap();
    type Change<'a> = &'a dyn Fn(&mut Public);
    let changes: [(&str, Declined, Change); 10] = [
        ("root", Declined::Statement, &|p| p.root[0] ^= 1),
        ("domain", Declined::Statement, &|p| p.domain[0] ^= 1),
        ("key", Declined::Statement, &|p| p.server.root[0] ^= 1),
        ("bound", Declined::Statement, &|p| p.bound -= 1),
        ("a time of one's own", Declined::Statement, &|p| p.until += 1),
        ("too short a time", Declined::Statement, &|p| p.until -= 2 * 3600),
        ("a mark", Declined::Statement, &|p| p.request[0] = 1),
        ("kind", Declined::Statement, &|p| p.kind = 3),
        ("another nullifier", Declined::Proof, &|p| p.nullifier[0] ^= 1),
        ("another next state", Declined::Proof, &|p| p.next_state[0] ^= 1),
    ];
    for (what, why, change) in changes {
        let mut changed = public;
        change(&mut changed);
        assert_eq!(declined(world.service.request(changed, proof.clone()).await), why, "{what}");
    }
    let (close, _) = note.close(&tree, &world.pool);
    let marks: [Change; 3] = [&|p| p.bound = 1, &|p| p.until = 1, &|p| p.request[0] = 1];
    for mark in marks {
        let mut marked = close;
        mark(&mut marked);
        assert_eq!(declined(world.service.close(marked, vec![]).await), Declined::Statement);
    }
    let mut wrong = vec![vec![], vec![0; 100], vec![0xff; 300_000], proof[..proof.len() / 2].to_vec()];
    wrong.extend((0..proof.len()).step_by(proof.len() / 40).map(|at| {
        let mut flipped = proof.clone();
        flipped[at] ^= 1;
        flipped
    }));
    for proof in wrong {
        assert_eq!(declined(world.service.request(public, proof).await), Declined::Proof);
    }
    assert_eq!(declined(world.service.session(note.secret(0))), Declined::Secret, "nothing was accepted");
    assert!(world.service.status(&note.nullifier(0)).unwrap().is_none());

    // A note the pool never took, proven against a tree of its owner's own.
    let false_note = Note::new([9; 4], world.pool.domain, [1; 4], AMOUNT, u64::MAX, 0);
    let mut own = Tree::default();
    own.push(false_note.leaf());
    let (false_public, false_witness) = false_note.request(&own, &world.pool, now());
    let false_proof = prove(&false_public, &false_witness).unwrap();
    assert_eq!(declined(world.service.request(false_public, false_proof).await), Declined::Statement);

    // The honest one still goes through, and then no other request from its state.
    world.service.request(public, proof).await.unwrap();
    let (mut other, mut witness) = note.request(&tree, &world.pool, now());
    witness.after_next[0] ^= 1;
    let Witness { next_blind, next_nullifier, after_next, .. } = &witness;
    other.next_state = credit::state(&note.leaf(), note.left(), next_blind, next_nullifier, after_next);
    let proof = prove(&other, &witness).unwrap();
    assert_eq!(declined(world.service.request(other, proof).await), Declined::Spent);
}

/// A call the provider refuses costs nothing, and the caller is not told what concerns the server's account. A server
/// that was stopped goes on with its sessions.
#[tokio::test(flavor = "multi_thread")]
async fn a_provider_that_fails() {
    let mut world = World::new().await;
    let mut note = world.deposit(0, 1).await;
    world.request(&note).await.unwrap();
    let open = world.service.session(note.secret(0)).unwrap();
    world.spent(&open, 0.4).await;
    world.provider.lock().unwrap().down = true;
    let refused = world.say(open.key.as_ref().unwrap(), json!({})).await.unwrap_err();
    assert_eq!((refused.status.as_u16(), refused.why.contains("openrouter.ai")), (502, false));
    world.provider.lock().unwrap().down = false;
    world.restart().await;
    assert_eq!(world.service.session(note.secret(0)).unwrap().key, open.key);
    world.spent(&open, 0.1).await;
    let gone = OpenRouter::new("http://127.0.0.1:1", "key".into(), vec![]).unwrap();
    assert!(gone.read_prices().await.is_err());
    world.service.end(note.secret(0)).await.unwrap();
    assert_eq!(world.settle(&mut note).await.cost, Some(500_000));
    assert_eq!(world.service.lost().unwrap(), 0);
}

/// The same secret from many calls at once gives one key.
#[tokio::test(flavor = "multi_thread")]
async fn one_key_a_session() {
    let world = World::new().await;
    let note = world.deposit(0, 1).await;
    world.request(&note).await.unwrap();
    let calls: Vec<_> = (0..16)
        .map(|_| {
            let (service, secret) = (world.service.clone(), note.secret(0));
            tokio::spawn(async move { service.session(secret).unwrap().key.unwrap() })
        })
        .collect();
    let mut keys = std::collections::HashSet::new();
    for call in calls {
        keys.insert(call.await.unwrap());
    }
    assert_eq!(keys.len(), 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_server_that_cannot_see_the_chain_serves_no_one() {
    let mut world = World::new().await;
    let note = world.deposit(0, 1).await;
    world.request(&note).await.unwrap();
    assert_eq!(declined(world.restarted().session(note.secret(0))), Declined::Unavailable);
    world.restart().await;
    world.service.session(note.secret(0)).unwrap();
}

#[tokio::test(flavor = "multi_thread")]
async fn an_expired_note_is_taken() {
    let world = World::new().await;
    let note = world.deposit(0, 1).await;
    world.pass(TERM + 1);
    world.follow_and_act().await;
    assert_eq!((world.held(&note), world.earned()), (0, AMOUNT));
    world.service.follow().await.unwrap();
    assert_eq!(declined(world.close(&note).await), Declined::Note);
}

/// The calls as an agent makes them.
#[tokio::test(flavor = "multi_thread")]
async fn over_http() {
    let world = World::new().await;
    let mut note = world.deposit(0, 1).await;
    let url = serve(http::router(world.service.clone())).await;
    let client = reqwest::Client::new();
    let post = async |path: &str, body: Value| {
        let answer = client.post(format!("{url}{path}")).json(&body).send().await.unwrap();
        (answer.status().as_u16(), answer.json::<Value>().await.unwrap())
    };
    let spend = async |(public, witness): (Public, Witness)| {
        let body = [to_bytes(&public), prove(&public, &witness).unwrap()].concat();
        let answer = client.post(format!("{url}/v1/spend")).body(body).send().await.unwrap();
        (answer.status().as_u16(), answer.json::<Value>().await.unwrap())
    };
    let pool: Value = client.get(format!("{url}/v1/pool")).send().await.unwrap().json().await.unwrap();
    assert_eq!((&pool["cap"], &pool["domain"]), (&json!(CAP), &json!(hex(&bytes(world.pool.domain)))));

    let tree = world.tree().await;
    let (secret, nullifier) =
        (json!({ "secret": hex(&bytes(note.secret(0))) }), json!({ "nullifier": hex(&bytes(note.nullifier(0))) }));
    assert_eq!(post("/v1/status", nullifier.clone()).await.1["stage"], "unknown");
    assert_eq!(post("/v1/session", secret.clone()).await, (400, json!({ "error": "secret" })));
    assert_eq!(spend(note.request(&tree, &world.pool, now())).await, (200, json!({ "stage": "accepted" })));
    let (status, open) = post("/v1/session", secret.clone()).await;
    let key = open["key"].as_str().unwrap();
    assert!(status == 200 && key.starts_with("sk-mortise-"));
    assert!(open["ends"].as_u64().unwrap() > now());
    let told = post("/v1/status", nullifier.clone()).await.1;
    assert_eq!((&told["stage"], &told["key"]), (&json!("open"), &Value::Null), "a key to whoever has the nullifier");
    assert_eq!(told["ends"], Value::Null, "an escape makes the nullifier public, and the hour is no one's business");

    // The models are called as their own clients call them.
    world.provider.lock().unwrap().usd = Some(0.25);
    let models: Value = client.get(format!("{url}/v1/models")).send().await.unwrap().json().await.unwrap();
    assert_eq!((&models["data"][0]["id"], models["data"].as_array().unwrap().len()), (&json!(world::MODEL), 1));
    let chat = async |key: &str, stream: bool, words: usize| {
        let messages = json!([{ "role": "user", "content": "a".repeat(words) }]);
        let call = json!({ "model": world::MODEL, "messages": messages, "stream": stream, "max_tokens": 30_000 });
        client.post(format!("{url}/v1/chat/completions")).bearer_auth(key).json(&call).send().await.unwrap()
    };
    let whole = chat(key, false, 2).await;
    assert_eq!(whole.json::<Value>().await.unwrap()["usage"]["cost"], 0.25);
    let stream = chat(key, true, 2).await;
    assert_eq!(stream.headers()["content-type"], "text/event-stream");
    let stream = stream.text().await.unwrap();
    assert!(stream.starts_with(": OPENROUTER") && stream.ends_with("data: [DONE]\n\n"));
    let stands = async |key: &str| client.get(format!("{url}/v1/key")).bearer_auth(key).send().await.unwrap();
    let stands_now: Value = stands(key).await.json().await.unwrap();
    assert_eq!(
        (&stands_now["spent"], &stands_now["left"], &stands_now["calls"]),
        (&json!(500_000), &json!(1_500_000), &json!(0))
    );
    assert_eq!(
        (stands("sk-mortise-1").await.status(), chat("sk-mortise-1", false, 2).await.status()),
        (401.try_into().unwrap(), 401.try_into().unwrap())
    );
    assert_eq!(chat(key, false, 1 << 20).await.status(), 413);
    let refused: Value = client
        .post(format!("{url}/v1/chat/completions"))
        .bearer_auth(key)
        .body("{")
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(refused["error"]["code"], 400);

    assert_eq!(post("/v1/session/end", secret).await.1["stage"], "settled");
    world.settle(&mut note).await;
    let told = post("/v1/status", nullifier).await.1;
    assert_eq!((&told["stage"], &told["cost"]), (&json!("settled"), &json!(500_000)));
    assert_eq!(told["poolSignature"].as_str().unwrap().len(), 2 + 2 * 7856);
    let (status, closed) = spend(note.close(&tree, &world.pool)).await;
    assert_eq!((status, &closed["payout"], &closed["index"]), (200, &json!(AMOUNT - 500_000), &json!(note.index)));

    for (body, status) in [(vec![1; 40], 400), (vec![1; 600_000], 413)] {
        let answer = client.post(format!("{url}/v1/spend")).body(body).send().await.unwrap();
        assert_eq!(answer.status().as_u16(), status);
    }
}

/// Of an error in an answer the caller learns its code and what it says, and nothing of the server's account.
#[test]
fn an_error_in_an_answer() {
    let error = json!({ "code": 429, "message": "at https://openrouter.ai/x wait", "metadata": { "a": 1 } });
    let error = json!({ "id": "gen-1", "error": error, "user_id": "u" });
    let plain = json!({ "id": "gen-1", "error": { "code": 429, "message": "at wait" } });
    let (mut stream, mut whole) = (Told::new(true), Told::new(false));
    let said = stream.take(format!("data: {{\"id\":\"gen-1\"}}\n\ndata: {error}\n\n").as_bytes());
    assert_eq!(String::from_utf8(said).unwrap(), format!("data: {{\"id\":\"gen-1\"}}\n\ndata: {plain}\n\n"));
    let within = json!({ "choices": [{ "error": { "code": 1, "message": "a://b c", "metadata": 1 }, "index": 0 }] });
    let said = stream.take(format!("event: x\r\ndata: {within}\n").as_bytes());
    let cleaned = json!({ "choices": [{ "error": { "code": 1, "message": "c" }, "index": 0 }] });
    assert_eq!(String::from_utf8(said).unwrap(), format!("event: x\r\ndata: {cleaned}\n"));
    assert!(stream.failed && !whole.failed);
    // Blanks that keep a connection open are passed on at once.
    assert_eq!((whole.take(b" \n"), whole.take(error.to_string().as_bytes())), (b" \n".to_vec(), vec![]));
    assert_eq!(String::from_utf8(whole.end()).unwrap(), plain.to_string());
}
