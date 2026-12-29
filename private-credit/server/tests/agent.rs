//! An agent against the server over HTTP, its calls sent to the pool as the vault sends them.

mod world;

use axum::{
    Json, Router,
    body::Bytes,
    extract::DefaultBodyLimit,
    http::{StatusCode, Uri},
};
use credit_agent::native::create_seed;
use credit_host::{Public, from_bytes, hex, to_bytes, words};
use private_credit::{
    http,
    keys::Keys,
    service::{Terms, now},
};
use serde_json::{Value, json};
use std::{
    fs,
    path::PathBuf,
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering::Relaxed},
    },
    time::Duration,
};
use world::{AMOUNT, CAP, TERM, TERMS, WINDOW, World, agent::Agent, serve};

struct Desk {
    world: World,
    server: String,
}

impl Desk {
    async fn new() -> Self {
        let world = World::new().await;
        let server = serve(http::router(world.service.clone())).await;
        let folder = world.folder.path();
        create_seed(&folder.join("agent.seed")).unwrap();
        create_seed(&folder.join("new.seed")).unwrap();
        fs::write(folder.join("rpc"), &world.rpc).unwrap();
        fs::set_permissions(folder.join("rpc"), std::os::unix::fs::PermissionsExt::from_mode(0o600)).unwrap();
        Self { world, server }
    }

    fn file(&self, name: &str) -> PathBuf {
        self.world.folder.path().join(name)
    }

    fn settings(&self, state: &str, server: &str) -> Value {
        json!({
            "server": server, "pool": self.world.address, "vault": self.world.account(0), "fromBlock": 0,
            "logBlocks": 9, "rpc": self.file("rpc"), "seed": self.file("agent.seed"), "state": self.file(state),
            "fee": 0,
        })
    }

    async fn agent_at(&self, state: &str, server: &str) -> anyhow::Result<Agent> {
        Agent::open(self.settings(state, server)).await
    }

    /// The agent's state as it is on disk.
    fn state(&self, name: &str) -> Value {
        serde_json::from_slice(&fs::read(self.file(name)).unwrap()).unwrap()
    }

    /// A server that passes calls on to the real one and changes the answers to one of them.
    async fn lying(&self, path: &'static str, change: impl Fn(&mut Value) + Clone + Send + Sync + 'static) -> String {
        let (real, client) = (self.server.clone(), reqwest::Client::new());
        let relay = move |uri: Uri, body: Bytes| async move {
            let call = client.post(format!("{real}{uri}")).header("content-type", "application/json").body(body);
            let answer = call.send().await.unwrap();
            let status = StatusCode::from_u16(answer.status().as_u16()).unwrap();
            let mut said: Value = answer.json().await.unwrap();
            if uri.path() == path {
                change(&mut said);
            }
            let status = if said.is_null() { StatusCode::BAD_GATEWAY } else { status };
            (status, Json(said))
        };
        serve(Router::new().fallback(relay).layer(DefaultBodyLimit::max(1 << 20))).await
    }

    /// The settings of an agent whose RPC passes calls on to the real one, and changes what comes back of some.
    async fn told(&self, change: impl Fn(&Value, &mut Value) -> u16 + Clone + Send + Sync + 'static) -> Value {
        let (real, client) = (self.world.rpc.clone(), reqwest::Client::new());
        let relay = move |Json(call): Json<Value>| async move {
            let mut said = client.post(real).json(&call).send().await.unwrap().json().await.unwrap();
            let status = change(&call, &mut said);
            (StatusCode::from_u16(status).unwrap(), Json(said))
        };
        fs::copy(self.file("rpc"), self.file("changed")).unwrap();
        fs::write(self.file("changed"), serve(Router::new().fallback(relay)).await).unwrap();
        let mut settings = self.settings("agent.json", &self.server);
        (settings["rpc"], settings["logBlocks"]) = (json!(self.file("changed")), Value::Null);
        settings
    }

    async fn agent(&self) -> Agent {
        self.agent_at("agent.json", &self.server).await.unwrap()
    }

    /// Buys a note through the call the agent makes.
    async fn buy(&self, agent: &mut Agent) {
        self.world.fund(0, AMOUNT);
        let deposit = agent.deposit(AMOUNT).await.unwrap();
        self.world.call(0, &deposit["call"]).unwrap();
        self.world.pass(0);
        self.world.service.follow().await.unwrap();
    }

    async fn session(&self, agent: &mut Agent, usd: f64) -> Value {
        let opened = agent.session(now()).await.unwrap();
        self.world.spend(opened["key"].as_str().unwrap(), usd).await;
        agent.end(opened["note"].as_u64().unwrap(), (usd * 1e6) as u64).await.unwrap();
        agent.settle(None).await.unwrap()
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_vaults_note_from_buying_to_closing() {
    let desk = Desk::new().await;
    // Another owner's note comes first.
    desk.world.deposit(1, 1).await;
    let mut agent = desk.agent().await;
    assert!(agent.session(now()).await.unwrap_err().to_string().contains("no note covers"));
    desk.buy(&mut agent).await;

    let opened = agent.session(now()).await.unwrap();
    // The answer was lost, and the agent with it: the next one goes on with the same session.
    drop(agent);
    let mut agent = desk.agent().await;
    assert_eq!(agent.session(now()).await.unwrap(), opened);
    assert_eq!(opened["url"], format!("{}/v1", desk.server));
    assert_eq!(agent.settle(None).await.unwrap()[0]["stage"], "open");
    assert_eq!(agent.end(0, 0).await.unwrap()["stage"], "settled");
    assert_eq!(agent.settle(None).await.unwrap()[0]["cost"], 0);

    let settled = desk.session(&mut agent, 0.734_2).await;
    let expected = json!([{
        "note": 0, "stage": "settled", "sessions": 2, "cost": 740_000, "left": AMOUNT - 740_000, "overcharged": false,
    }]);
    assert_eq!(settled, expected);
    assert_eq!(agent.settle(None).await.unwrap(), json!([]));

    let closed = agent.close(0).await.unwrap();
    assert_eq!(closed["payout"], AMOUNT - 740_000);
    desk.world.call(0, &closed["call"]).unwrap();
    assert_eq!(desk.world.balance(0), AMOUNT - 740_000);
    assert!(agent.session(now()).await.unwrap_err().to_string().contains("no note covers"));
}

/// A server that takes calls and never answers holds no one up for long.
#[tokio::test(flavor = "multi_thread")]
async fn a_vault_leaves_a_server_that_hangs() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    drop(agent);
    let silent = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut agent = desk.agent_at("agent.json", &format!("http://{}", silent.local_addr().unwrap())).await.unwrap();
    let escape = tokio::time::timeout(Duration::from_secs(15), agent.escape(0, false)).await.unwrap().unwrap();
    assert_eq!(escape["payout"], AMOUNT);
}

/// A closed note is found again as one, and not spent.
#[tokio::test(flavor = "multi_thread")]
async fn a_closed_note_is_found_again() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    fs::copy(desk.file("agent.json"), desk.file("old.json")).unwrap();
    let closed = agent.close(0).await.unwrap();
    desk.world.call(0, &closed["call"]).unwrap();
    let mut found = desk.agent_at("found.json", &desk.server).await.unwrap();
    assert_eq!(found.recover().await.unwrap()["notes"][0]["leaving"], true);
    let mut old = desk.agent_at("old.json", &desk.server).await.unwrap();
    assert!(old.session(now()).await.is_err());
    assert_eq!(old.notes()["notes"][0]["leaving"], true);
}

/// Without the server: from the deposit alone, and from a state it signed.
#[tokio::test(flavor = "multi_thread")]
async fn a_vault_leaves_without_the_server() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    desk.session(&mut agent, 0.5).await;
    desk.buy(&mut agent).await;
    drop(agent);
    let mut agent = desk.agent_at("agent.json", "http://127.0.0.1:1").await.unwrap();
    let mut left = 0;
    for note in 0..2 {
        let escape = agent.escape(note, false).await.unwrap();
        desk.world.call(0, &escape["call"]).unwrap();
        left += escape["payout"].as_u64().unwrap();
    }
    assert_eq!(left, 2 * AMOUNT - 500_000);
    desk.world.pass(WINDOW);
    desk.world.follow_and_act().await;
    assert_eq!(desk.world.balance(0), left);
}

/// The seed alone brings back every note, spent or not, and a session that was under way.
#[tokio::test(flavor = "multi_thread")]
async fn a_lost_state_is_found_again() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    // A deposit that was never made leaves a gap.
    agent.deposit(AMOUNT).await.unwrap();
    desk.buy(&mut agent).await;
    desk.session(&mut agent, 0.5).await;
    desk.session(&mut agent, 0.25).await;
    desk.buy(&mut agent).await;
    let opened = agent.session(now()).await.unwrap();
    let before = agent.notes();
    drop(agent);

    let mut agent = desk.agent_at("found.json", &desk.server).await.unwrap();
    let found = agent.recover().await.unwrap();
    for note in 1..3 {
        for (name, value) in before["notes"][note].as_object().unwrap() {
            assert!(name == "recovered" || found["notes"][note][name] == *value, "{name}");
        }
    }
    assert_eq!(found["notes"].as_array().unwrap().len(), 3);
    assert_eq!(agent.session(now()).await.unwrap(), opened);
    assert!(agent.recover().await.is_err(), "over a state");
}

#[tokio::test(flavor = "multi_thread")]
async fn one_agent_at_a_time() {
    let desk = Desk::new().await;
    let _agent = desk.agent().await;
    let second = desk.agent_at("agent.json", &desk.server).await.err().unwrap();
    assert!(second.to_string().contains("another "));
}

/// A server that lies: the agent keeps the state it can prove, and is told when it was charged too much.
#[tokio::test(flavor = "multi_thread")]
async fn a_server_that_lies() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    let opened = agent.session(now()).await.unwrap();
    desk.world.spend(opened["key"].as_str().unwrap(), 1.0).await;
    // The answers told half of what the server charges.
    agent.end(0, 500_000).await.unwrap();
    let held = agent.notes();
    drop(agent);

    // A cost that is no whole cent would mark the note, though the server's keys signed it.
    let next: [u8; 32] = desk.world.file().query_row("SELECT next_state FROM spends", [], |row| row.get(0)).unwrap();
    let signed = Keys::load(&desk.file("seed")).unwrap().state(&desk.world.pool.domain, &words(next), 990_001);
    let (proof, pool) = (hex(&to_bytes(&signed.proof)), hex(&signed.pool));
    let marked = move |said: &mut Value| {
        (said["cost"], said["proofSignature"], said["poolSignature"]) = (json!(990_001), json!(proof), json!(pool));
    };
    let mut agent = desk.agent_at("agent.json", &desk.lying("/v1/status", marked).await).await.unwrap();
    assert!(agent.settle(None).await.unwrap_err().to_string().contains("another state"));
    drop(agent);

    let lies: [fn(&mut Value); 5] = [
        |said| said["cost"] = json!(990_000),
        |said| said["cost"] = json!(CAP + 10_000),
        |said| said["poolSignature"] = said["proofSignature"].clone(),
        |said| said["proofSignature"] = said["poolSignature"].clone(),
        |said| said["poolSignature"] = json!(format!("0x00{}", &said["poolSignature"].as_str().unwrap()[4..])),
    ];
    for lie in lies {
        let mut agent = desk.agent_at("agent.json", &desk.lying("/v1/status", lie).await).await.unwrap();
        assert!(agent.settle(None).await.unwrap_err().to_string().contains("escape from it"));
        assert_eq!(agent.notes(), held);
    }
    let mut agent = desk.agent().await;
    let settled = agent.settle(None).await.unwrap();
    assert_eq!((&settled[0]["cost"], &settled[0]["overcharged"]), (&json!(1_000_000), &json!(true)));
}

/// A server that refuses every request, and signs a state for it at the cap all the same: no word of it is taken, since
/// it cannot show the secret of a session that never was.
#[tokio::test(flavor = "multi_thread")]
async fn a_server_that_charges_for_nothing() {
    let desk = Desk::new().await;
    let keys = Arc::new(Keys::load(&desk.file("seed")).unwrap());
    let (domain, calls) = (desk.world.pool.domain, Arc::new(Mutex::new(vec![])));
    for stage in ["settled", "open"] {
        let (keys, told, next) = (keys.clone(), calls.clone(), Arc::new(Mutex::new([0; 4])));
        let thief = move |uri: Uri, body: Bytes| async move {
            told.lock().unwrap().push(uri.path().to_string());
            if uri.path() != "/v1/status" {
                let public = body.get(..size_of::<Public>()).and_then(from_bytes::<Public>);
                *next.lock().unwrap() = public.map_or([0; 4], |public| public.next_state);
                return (StatusCode::SERVICE_UNAVAILABLE, Json(json!({ "error": "unavailable" })));
            }
            let signed = keys.state(&domain, &next.lock().unwrap(), CAP);
            let said = json!({
                "stage": stage, "evidence": hex(&[7; 32]), "cost": CAP, "proofSignature": hex(&to_bytes(&signed.proof)),
                "poolSignature": hex(&signed.pool),
            });
            (StatusCode::OK, Json(said))
        };
        let thief = serve(Router::new().fallback(thief).layer(DefaultBodyLimit::max(1 << 20))).await;
        let mut agent = desk.agent_at(&format!("{stage}.json"), &thief).await.unwrap();
        if stage == "settled" {
            desk.buy(&mut agent).await;
            fs::copy(desk.file("settled.json"), desk.file("bought.json")).unwrap();
        } else {
            assert_eq!(agent.recover().await.unwrap()["notes"][0]["left"], AMOUNT);
            assert_eq!(agent.notes()["notes"][0]["unsure"], true);
            agent = desk.agent_at("bought.json", &thief).await.unwrap();
        }
        for _ in 0..2 {
            assert!(format!("{:#}", agent.session(now()).await.unwrap_err()).contains("unavailable"));
        }
        assert_eq!(
            (&agent.notes()["notes"][0]["left"], &agent.notes()["notes"][0]["sessions"]),
            (&json!(AMOUNT), &json!(0))
        );
        let escape = agent.escape(0, false).await.unwrap();
        assert_eq!((&escape["payout"], &escape["unsettled"]), (&json!(AMOUNT), &json!(false)));
    }
    assert!(calls.lock().unwrap().iter().all(|path| path == "/v1/spend" || path == "/v1/status"), "a secret was given");
}

/// The server said it accepted the request, and the secret never left. What it signs after is not taken.
#[tokio::test(flavor = "multi_thread")]
async fn a_charge_without_the_secret() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    desk.session(&mut agent, 0.5).await;
    drop(agent);
    // As the server settled it, but for the evidence.
    let lying = desk.lying("/v1/status", |said| said["evidence"] = Value::Null).await;
    let mut state = desk.state("agent.json");
    let note = &mut state["notes"][0];
    (note["step"], note["spends"], note["amount"], note["cost"]) = (json!("shown"), json!(0), json!(AMOUNT), json!(0));
    (note["proofSignature"], note["poolSignature"]) = (Value::Null, Value::Null);
    fs::write(desk.file("cut.json"), state.to_string()).unwrap();
    let mut agent = desk.agent_at("cut.json", &lying).await.unwrap();
    assert!(agent.settle(None).await.unwrap_err().to_string().contains("cannot show"));
    assert_eq!(agent.notes()["notes"][0]["left"], AMOUNT);
}

/// A server that has the secret and says it has not: the agent asks for its session again, and says on leaving that the
/// secret is out.
#[tokio::test(flavor = "multi_thread")]
async fn a_server_that_denies_a_secret() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    drop(agent);
    let refusing = desk.lying("/v1/session", |said| *said = Value::Null).await;
    let mut agent = desk.agent_at("agent.json", &refusing).await.unwrap();
    assert!(agent.session(now()).await.is_err());
    drop(agent);
    let denying = desk.lying("/v1/status", |said| *said = json!({ "stage": "accepted" })).await;
    let mut agent = desk.agent_at("agent.json", &denying).await.unwrap();
    desk.world.file().execute("UPDATE spends SET stage = 1, secret = NULL, ends = ends - 4201", []).unwrap();
    assert!(agent.session(now()).await.is_err());
    assert_eq!(agent.notes()["notes"][0]["step"], "again");
    drop(agent);
    // The state was lost with it, so whether the secret is out is not known.
    let mut agent = desk.agent_at("found.json", &denying).await.unwrap();
    assert_eq!(agent.recover().await.unwrap()["notes"][0]["step"], "again");
    let escape = agent.escape(0, false).await.unwrap();
    assert_eq!((&escape["payout"], &escape["unsettled"]), (&json!(AMOUNT), &json!(true)));
}

/// The agent asks after the state a call was about and no other, or the server would learn which sessions are one
/// note's. What a session cost is left for `settle` to tell.
#[tokio::test(flavor = "multi_thread")]
async fn an_end_that_got_no_answer() {
    let desk = Desk::new().await;
    let asked = Arc::new(AtomicUsize::new(0));
    let counted = asked.clone();
    let server = desk.lying("/v1/status", move |_| _ = counted.fetch_add(1, Relaxed)).await;
    let mut agent = desk.agent_at("agent.json", &server).await.unwrap();
    desk.buy(&mut agent).await;
    let opened = agent.session(now()).await.unwrap();
    desk.world.spend(opened["key"].as_str().unwrap(), 0.5).await;
    drop(agent);
    let relay = desk.lying("/v1/session/end", |said| *said = Value::Null).await;
    let mut agent = desk.agent_at("agent.json", &relay).await.unwrap();
    assert!(agent.end(0, 100_000).await.is_err());
    drop(agent);
    let mut agent = desk.agent_at("agent.json", &server).await.unwrap();
    assert!(agent.session(now()).await.unwrap_err().to_string().contains("no note covers"));
    assert_eq!((asked.load(Relaxed), &agent.notes()["notes"][0]["left"]), (0, &json!(AMOUNT)));
    let settled = agent.settle(None).await.unwrap();
    assert_eq!((&settled[0]["cost"], &settled[0]["overcharged"]), (&json!(500_000), &json!(true)));
    assert_eq!(asked.load(Relaxed), 1);
}

/// A session whose key never came, and that is over when the agent comes back, does not stand in the way of the next.
#[tokio::test(flavor = "multi_thread")]
async fn a_key_that_never_came() {
    let mut desk = Desk::new().await;
    desk.world.serve_on(&desk.world.rpc.clone(), Terms { idle: 600, ..TERMS }).await;
    desk.server = serve(http::router(desk.world.service.clone())).await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    desk.buy(&mut agent).await;
    drop(agent);
    let age = |seconds: u64| desk.world.file().execute("UPDATE spends SET ends = ends - ?1", [seconds]).unwrap();
    let silent = desk.lying("/v1/session", |said| *said = Value::Null).await;
    let mut agent = desk.agent_at("agent.json", &silent).await.unwrap();
    assert!(agent.session(now()).await.is_err());
    drop(agent);
    // Before the server signs what is left, another note pays, and when what it signs does not hold.
    age(700);
    desk.world.service.settle().await.unwrap();
    let forged = desk.lying("/v1/status", |said| *said = json!({ "stage": "settled", "cost": 0 })).await;
    let mut agent = desk.agent_at("agent.json", &forged).await.unwrap();
    assert_eq!(agent.session(now()).await.unwrap()["note"], 1);
    drop(agent);
    let mut agent = desk.agent().await;
    assert_eq!(agent.session(now()).await.unwrap()["note"], 1);
    age(700);
    desk.world.service.settle().await.unwrap();
    let settled = agent.settle(Some(0)).await.unwrap();
    assert_eq!((&settled[0]["cost"], &settled[0]["overcharged"]), (&json!(0), &Value::Null));
    drop(agent);
    // After it, the same note does.
    let mut agent = desk.agent_at("agent.json", &silent).await.unwrap();
    agent.end(1, 0).await.unwrap();
    assert!(agent.session(now()).await.is_err());
    drop(agent);
    for _ in [1, 2] {
        age(700);
        desk.world.service.settle().await.unwrap();
    }
    let opened = desk.agent().await.session(now()).await.unwrap();
    assert_eq!((&opened["note"], &opened["settled"][0]["stage"]), (&json!(0), &json!("settled")));
}

/// A server that takes requests and secrets, and gives no key for them, is shown one secret and not every note's.
#[tokio::test(flavor = "multi_thread")]
async fn a_server_that_gives_no_key() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    desk.buy(&mut agent).await;
    drop(agent);
    let asked = Arc::new(AtomicUsize::new(0));
    let counted = asked.clone();
    let mute = desk.lying("/v1/session", move |said| {
        counted.fetch_add(1, Relaxed);
        said["key"] = Value::Null;
    });
    let mut agent = desk.agent_at("agent.json", &mute.await).await.unwrap();
    assert!(agent.session(now()).await.unwrap_err().to_string().contains("no key"));
    assert_eq!((asked.load(Relaxed), &agent.notes()["notes"][1]["step"]), (1, &Value::Null));
}

/// A recovery that is cut off leaves notes that are known to be unsure, and goes on from there.
#[tokio::test(flavor = "multi_thread")]
async fn a_recovery_that_is_cut_off() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    desk.session(&mut agent, 0.5).await;
    desk.session(&mut agent, 0.25).await;
    let before = agent.notes();
    drop(agent);

    let asked = Arc::new(AtomicUsize::new(0));
    let failing = desk.lying("/v1/status", move |said| {
        // The second question gets no answer.
        if asked.fetch_add(1, Relaxed) == 1 {
            *said = Value::Null;
        }
    });
    let mut agent = desk.agent_at("found.json", &failing.await).await.unwrap();
    let found = agent.recover().await.unwrap();
    assert_eq!((&found["notes"][0]["unsure"], &found["notes"][0]["sessions"]), (&json!(true), &json!(1)));
    assert_eq!(desk.state("found.json")["notes"][0]["unsure"], true);
    assert!(agent.session(now()).await.unwrap_err().to_string().contains("no note covers"));
    assert!(agent.close(0).await.unwrap_err().to_string().contains("not all recovered"));
    let mut found = agent.recover().await.unwrap();
    assert_eq!(found["notes"][0]["recovered"].take(), true);
    found["notes"][0]["recovered"] = json!(false);
    assert_eq!(found, before);
    assert!(agent.recover().await.is_err(), "over a state");
}

/// A caller that stops waiting for a recovery finds the notes unsure.
#[tokio::test(flavor = "multi_thread")]
async fn a_recovery_nobody_waits_for() {
    if Agent::elsewhere() {
        return;
    }
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    drop(agent);
    let silent = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let silent = format!("http://{}", silent.local_addr().unwrap());
    let mut agent = desk.agent_at("found.json", &silent).await.unwrap();
    // Nor is a note bought over the ones that were lost.
    assert!(agent.deposit(AMOUNT).await.unwrap_err().to_string().contains("recover them first"));
    assert!(tokio::time::timeout(Duration::from_secs(2), agent.recover()).await.is_err());
    assert_eq!(agent.notes()["notes"][0]["unsure"], true);
}

/// The state is lost and the server gone: a note that was never spent still pays all of it, from the seed alone.
#[tokio::test(flavor = "multi_thread")]
async fn a_lost_state_and_no_server() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    drop(agent);
    let mut agent = desk.agent_at("found.json", "http://127.0.0.1:1").await.unwrap();
    assert_eq!(agent.recover().await.unwrap()["notes"][0]["unsure"], true);
    let escape = agent.escape(0, false).await.unwrap();
    assert_eq!((&escape["payout"], &escape["unsure"]), (&json!(AMOUNT), &json!(true)));
    desk.world.call(0, &escape["call"]).unwrap();
    desk.world.follow_and_act().await;
    desk.world.pass(WINDOW);
    desk.world.follow_and_act().await;
    assert_eq!(desk.world.balance(0), AMOUNT);
}

/// The state is lost, and the server says it knows of no session. The chain shows the lie once it cancels an escape: the
/// call is not given again, but to an owner that insists.
#[tokio::test(flavor = "multi_thread")]
async fn a_server_that_denies_what_it_signed() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    desk.session(&mut agent, 0.5).await;
    desk.session(&mut agent, 0.5).await;
    drop(agent);
    let denying = desk.lying("/v1/status", |said| *said = json!({ "stage": "unknown" })).await;
    let mut agent = desk.agent_at("found.json", &denying).await.unwrap();
    let found = agent.recover().await.unwrap();
    assert_eq!((&found["notes"][0]["unsure"], &found["notes"][0]["recovered"]), (&json!(false), &json!(true)));
    let escape = agent.escape(0, false).await.unwrap();
    assert_eq!((&escape["payout"], &escape["recovered"]), (&json!(AMOUNT), &json!(true)));
    // Asked for again before it was sent, it is given again.
    assert_eq!(agent.escape(0, false).await.unwrap()["call"], escape["call"]);
    desk.world.call(0, &escape["call"]).unwrap();
    desk.world.follow_and_act().await;
    assert!(agent.escape(0, false).await.unwrap_err().to_string().contains("was cancelled"));
    assert_eq!(agent.escape(0, true).await.unwrap()["payout"], AMOUNT - CAP);
    drop(agent);
    // An honest answer gives the later state, and the call from it.
    let mut agent = desk.agent_at("found.json", &desk.server).await.unwrap();
    let escape = agent.escape(0, false).await.unwrap();
    assert_eq!(escape["settled"].as_array().unwrap().len(), 2);
}

/// An escape from an old state is under way when the server comes back with the latest one. That the old one is cancelled
/// says nothing against the latest.
#[tokio::test(flavor = "multi_thread")]
async fn an_old_escape_that_is_cancelled() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    fs::copy(desk.file("agent.json"), desk.file("old.json")).unwrap();
    desk.session(&mut agent, 0.5).await;
    desk.session(&mut agent, 0.5).await;
    drop(agent);
    let mut agent = desk.agent_at("old.json", "http://127.0.0.1:1").await.unwrap();
    let escape = agent.escape(0, false).await.unwrap();
    desk.world.call(0, &escape["call"]).unwrap();
    drop(agent);
    let mut agent = desk.agent_at("old.json", &desk.server).await.unwrap();
    let latest = agent.escape(0, false).await.unwrap();
    assert_eq!(latest["payout"], AMOUNT - 1_000_000);
    desk.world.follow_and_act().await;
    let again = agent.escape(0, false).await.unwrap();
    assert_eq!((&again["call"], &again["payout"]), (&latest["call"], &json!(AMOUNT - CAP)));
    desk.world.call(0, &again["call"]).unwrap();
    desk.world.pass(WINDOW);
    desk.world.follow_and_act().await;
    assert_eq!(desk.world.balance(0), AMOUNT - CAP);
}

/// A note bought after a copy of the state was made is not bought again over it.
#[tokio::test(flavor = "multi_thread")]
async fn a_note_an_old_copy_does_not_know() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    fs::copy(desk.file("agent.json"), desk.file("old.json")).unwrap();
    desk.buy(&mut agent).await;
    let mut old = desk.agent_at("old.json", &desk.server).await.unwrap();
    assert!(old.deposit(AMOUNT).await.unwrap_err().to_string().contains("recover them first"));
    assert_eq!(old.recover().await.unwrap()["notes"][1]["recovered"], true);
    assert_eq!(old.deposit(AMOUNT).await.unwrap()["note"], 2);
}

/// A note whose deposit was not final when the state was found again is found by the next call.
#[tokio::test(flavor = "multi_thread")]
async fn a_note_too_new_to_be_found() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    desk.world.fund(0, AMOUNT);
    let deposit = agent.deposit(AMOUNT).await.unwrap();
    desk.world.call(0, &deposit["call"]).unwrap();
    drop(agent);
    let mut agent = desk.agent_at("found.json", &desk.server).await.unwrap();
    assert_eq!(agent.recover().await.unwrap()["notes"].as_array().unwrap().len(), 1);
    assert!(agent.recover().await.is_err());
    desk.world.pass(0);
    let found = agent.recover().await.unwrap();
    assert_eq!((&found["notes"][1]["index"], &found["notes"][1]["unsure"]), (&json!(1), &json!(false)));
}

/// An agent reads the pool's deposits through an RPC that takes short ranges only, and not too many calls.
#[tokio::test(flavor = "multi_thread")]
async fn an_rpc_with_limits() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    drop(agent);
    desk.world.mine(5000);
    let calls = Arc::new(AtomicUsize::new(0));
    let counted = calls.clone();
    let limits = move |call: &Value, said: &mut Value| {
        let block = |name: &str| u64::from_str_radix(&call["params"][0][name].as_str().unwrap()[2..], 16).unwrap();
        if call["method"] == "eth_getLogs" && counted.fetch_add(1, Relaxed) == 1 {
            *said = json!({ "error": { "code": 429, "message": "slow down" } });
            return 429;
        }
        if call["method"] == "eth_getLogs" && block("toBlock") - block("fromBlock") > 2000 {
            *said = json!({ "error": { "code": -32000, "message": "too many blocks" } });
        }
        200
    };
    let mut settings = desk.told(limits).await;
    settings["state"] = json!(desk.file("new.json"));
    let found = Agent::open(settings).await.unwrap().recover().await.unwrap();
    assert_eq!(found["notes"][0]["index"], 0);
    // 5000 blocks, 2500 twice since the RPC was busy, and four of at most 1250.
    assert!(calls.load(Relaxed) <= 8);
}

/// What an RPC once told wrong does not stay.
#[tokio::test(flavor = "multi_thread")]
async fn an_rpc_that_lied_once() {
    let desk = Desk::new().await;
    // The last final block, and the one the deposit is said to be in, if not what they are.
    let lies = Arc::new(Mutex::new((Some("0x5"), None)));
    let told = lies.clone();
    let lying = move |call: &Value, said: &mut Value| {
        let (last, block) = *told.lock().unwrap();
        if let (Some(last), true) = (last, call["params"][0] == "finalized") {
            said["result"]["number"] = json!(last);
        }
        if let (Some(block), true) = (block, call["method"] == "eth_getLogs" && !said["result"][0].is_null()) {
            said["result"][0]["blockNumber"] = json!(block);
        }
        200
    };
    let mut agent = Agent::open(desk.told(lying).await).await.unwrap();
    desk.world.mine(30);
    desk.world.fund(0, AMOUNT);
    let deposit = agent.deposit(AMOUNT).await.unwrap();
    desk.world.call(0, &deposit["call"]).unwrap();
    // It is known of at once, and not good for anything before it is final.
    let notes = agent.look().await.unwrap();
    assert_eq!((&notes["notes"][0]["index"], &notes["notes"][0]["waiting"]), (&Value::Null, &json!(true)));
    desk.world.mine(30);
    *lies.lock().unwrap() = (Some("0x8"), Some("0x99999"));
    assert!(agent.look().await.unwrap_err().to_string().contains("not asked for"));
    *lies.lock().unwrap() = (Some("0x8"), Some("0x7"));
    assert_eq!(agent.look().await.unwrap()["poolNotes"], 1);
    *lies.lock().unwrap() = (Some("0x9"), None);
    let notes = agent.look().await.unwrap();
    assert_eq!((&notes["poolNotes"], &notes["notes"][0]["index"]), (&json!(0), &Value::Null));
    // A node behind the one asked before says nothing new.
    *lies.lock().unwrap() = (None, None);
    assert_eq!(agent.look().await.unwrap()["poolNotes"], 1);
    *lies.lock().unwrap() = (Some("0x5"), None);
    assert_eq!(agent.look().await.unwrap()["poolNotes"], 1);
    desk.world.service.follow().await.unwrap();
    desk.session(&mut agent, 0.1).await;
}

/// The fee is part of the price, and more than it is an overcharge.
#[tokio::test(flavor = "multi_thread")]
async fn a_fee_is_part_of_the_price() {
    let mut desk = Desk::new().await;
    desk.world.serve_on(&desk.world.rpc.clone(), Terms { fee: 6, ..TERMS }).await;
    desk.server = serve(http::router(desk.world.service.clone())).await;
    desk.world.fund(0, AMOUNT);
    for (at, fee, overcharged) in [(0, 6, false), (1, 5, true)] {
        let mut settings = desk.settings("agent.json", &desk.server);
        settings["fee"] = json!(fee);
        let mut agent = Agent::open(settings).await.unwrap();
        if at == 0 {
            desk.buy(&mut agent).await;
        }
        let opened = agent.session(now()).await.unwrap();
        assert_eq!(opened["limit"], if fee == 6 { 1_880_000 } else { 1_900_000 });
        desk.world.spend(opened["key"].as_str().unwrap(), 1.0).await;
        agent.end(0, 1_000_000).await.unwrap();
        let settled = agent.settle(None).await.unwrap();
        assert_eq!((&settled[0]["cost"], &settled[0]["overcharged"]), (&json!(1_060_000), &json!(overcharged)));
    }
}

/// The secret came late, after the server said it had none: the close is refused, and the session settled.
#[tokio::test(flavor = "multi_thread")]
async fn a_close_after_a_late_secret() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    agent.session(now()).await.unwrap();
    let mut state = desk.state("agent.json");
    drop(agent);
    state["notes"][0]["step"] = json!("again");
    fs::write(desk.file("agent.json"), state.to_string()).unwrap();
    let mut agent = desk.agent().await;
    assert!(format!("{:#}", agent.close(0).await.unwrap_err()).contains("spent"));
    agent.end(0, 0).await.unwrap();
    assert_eq!(agent.settle(None).await.unwrap()[0]["cost"], 0);
    assert_eq!(agent.close(0).await.unwrap()["payout"], AMOUNT);
}

/// A vault that changes its agent's seed buys again. The old notes are not the new seed's.
#[tokio::test(flavor = "multi_thread")]
async fn a_new_seed() {
    let desk = Desk::new().await;
    let mut old = desk.agent().await;
    desk.buy(&mut old).await;
    let mut settings = desk.settings("new.json", &desk.server);
    settings["seed"] = json!(desk.file("new.seed"));
    let mut new = Agent::open(settings).await.unwrap();
    assert_eq!(new.recover().await.unwrap()["notes"], json!([]));
    desk.buy(&mut new).await;
    assert_eq!(new.session(now()).await.unwrap()["note"], 0);
    assert_eq!(new.notes()["notes"][0]["index"], 1);
}

/// From an old copy of the state: the agent asks what the server signed since, before it spends or leaves.
#[tokio::test(flavor = "multi_thread")]
async fn an_old_copy_of_the_state() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    desk.session(&mut agent, 0.5).await;
    for copy in ["one.json", "two.json"] {
        fs::copy(desk.file("agent.json"), desk.file(copy)).unwrap();
    }
    desk.session(&mut agent, 0.25).await;
    desk.session(&mut agent, 0.25).await;
    let latest = agent.notes();
    drop(agent);

    // Each session since is taken as one of its own, and its cost told.
    let mut one = desk.agent_at("one.json", &desk.server).await.unwrap();
    for left in [750_000, 1_000_000].map(|spent| AMOUNT - spent) {
        assert!(one.session(now()).await.unwrap_err().to_string().contains("note 0"));
        let settled = one.settle(None).await.unwrap();
        assert_eq!((&settled[0]["cost"], &settled[0]["left"]), (&json!(250_000), &json!(left)));
    }
    assert_eq!(one.notes(), latest);
    assert_eq!(one.session(now()).await.unwrap()["note"], 0);

    let mut two = desk.agent_at("two.json", &desk.server).await.unwrap();
    let escape = two.escape(0, false).await.unwrap();
    assert_eq!((&escape["payout"], &escape["unsettled"]), (&json!(AMOUNT - 1_000_000), &json!(true)));
    assert_eq!((&escape["settled"][0]["cost"], &escape["settled"][1]["cost"]), (&json!(250_000), &json!(250_000)));
    desk.world.call(0, &escape["call"]).unwrap();
    desk.world.follow_and_act().await;
    desk.world.pass(WINDOW);
    desk.world.follow_and_act().await;
    assert_eq!(desk.world.balance(0), AMOUNT - 1_000_000 - CAP, "one session was open");
}

/// Two vaults on one seed share no secret.
#[tokio::test(flavor = "multi_thread")]
async fn one_seed_for_two_vaults() {
    let desk = Desk::new().await;
    let mut one = desk.agent().await;
    let mut settings = desk.settings("other.json", &desk.server);
    settings["vault"] = json!(desk.world.account(1));
    let mut other = Agent::open(settings).await.unwrap();
    let (one, other) = (one.deposit(AMOUNT).await.unwrap(), other.deposit(AMOUNT).await.unwrap());
    assert_eq!(one["note"], other["note"]);
    assert_ne!(one["start"], other["start"]);
}

/// The secret goes to a server that said it accepted the request, and to no other.
#[tokio::test(flavor = "multi_thread")]
async fn a_request_that_was_not_accepted() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    drop(agent);
    let vague = desk.lying("/v1/spend", |said| *said = json!({ "stage": "unknown" })).await;
    let mut agent = desk.agent_at("agent.json", &vague).await.unwrap();
    assert!(agent.session(now()).await.unwrap_err().to_string().contains("did not say it accepted"));
    // The server did accept it, and saw no secret. The state on disk says as much.
    assert_eq!(desk.state("agent.json")["notes"][0]["step"], "requested");
    assert_eq!(desk.world.file().query_row("SELECT stage FROM spends", [], |row| row.get(0)), Ok(1));
    drop(agent);
    assert!(desk.agent().await.session(now()).await.unwrap()["key"].is_string());
}

/// The agent writes down that a note is leaving before it asks, and takes no closing but the one it can prove.
#[tokio::test(flavor = "multi_thread")]
async fn a_close_that_goes_wrong() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    let state = desk.session(&mut agent, 0.5).await;
    assert_eq!(state[0]["stage"], "settled");
    drop(agent);
    let mut agent = desk.agent_at("agent.json", "http://127.0.0.1:1").await.unwrap();
    assert!(agent.close(0).await.is_err());
    assert_eq!(desk.state("agent.json")["notes"][0]["leaving"], true);
    drop(agent);
    let other = desk.state("agent.json")["notes"][0]["poolSignature"].clone();
    let lying = desk.lying("/v1/spend", move |said| said["poolSignature"] = other.clone()).await;
    let mut agent = desk.agent_at("agent.json", &lying).await.unwrap();
    assert!(agent.close(0).await.unwrap_err().to_string().contains("another closing"));
    drop(agent);
    assert_eq!(desk.agent().await.close(0).await.unwrap()["payout"], AMOUNT - 500_000);
}

/// A request that waited too long is made again, and none is made from a note about to expire.
#[tokio::test(flavor = "multi_thread")]
async fn a_request_that_waited() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    drop(agent);
    // Accepted, and as if the secret had not come.
    let cut = desk.lying("/v1/session", |said| *said = Value::Null).await;
    let mut agent = desk.agent_at("agent.json", &cut).await.unwrap();
    assert!(agent.session(now()).await.is_err());
    drop(agent);
    let mut agent = desk.agent().await;
    let update = "UPDATE spends SET stage = 1, secret = NULL, key = NULL, ends = ends - 4201";
    assert_eq!(desk.world.file().execute(update, []).unwrap(), 1);
    assert!(agent.session(now() + TERM).await.unwrap_err().to_string().contains("no note covers"));
    assert!(agent.session(now()).await.is_err(), "too old");
    assert!(agent.session(now()).await.unwrap()["key"].is_string());
}

/// Accepted too long ago, and its note about to expire: the agent ends it, and closes the note.
#[tokio::test(flavor = "multi_thread")]
async fn a_request_that_waited_too_long_to_be_made_again() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    agent.session(now()).await.unwrap();
    let update = "UPDATE spends SET stage = 1, secret = NULL, key = NULL, ends = ends - 4201";
    assert_eq!(desk.world.file().execute(update, []).unwrap(), 1);
    assert!(agent.close(0).await.unwrap_err().to_string().contains("not settled"));
    assert!(agent.end(0, 0).await.is_err());
    assert_eq!(agent.close(0).await.unwrap()["payout"], AMOUNT);
}

/// An end the server refused since the session never began: the note is still good for one.
#[tokio::test(flavor = "multi_thread")]
async fn a_session_after_an_end_that_was_refused() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    agent.session(now()).await.unwrap();
    let update = "UPDATE spends SET stage = 1, secret = NULL, key = NULL, ends = ends - 4201";
    assert_eq!(desk.world.file().execute(update, []).unwrap(), 1);
    assert!(agent.end(0, 0).await.is_err());
    assert!(agent.session(now()).await.unwrap()["key"].is_string());
}

/// An agent that ends a session the server never opened loses nothing.
#[tokio::test(flavor = "multi_thread")]
async fn an_end_before_the_secret_came() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    agent.session(now()).await.unwrap();
    // As if the secret had been lost on its way.
    let update = "UPDATE spends SET stage = 1, secret = NULL, key = NULL";
    assert_eq!(desk.world.file().execute(update, []).unwrap(), 1);
    assert_eq!(agent.end(0, 0).await.unwrap()["stage"], "settled");
    assert_eq!(agent.settle(None).await.unwrap()[0]["cost"], 0);
}

/// A session that ran out by itself is not said to have been charged right.
#[tokio::test(flavor = "multi_thread")]
async fn a_charge_nobody_checked() {
    let desk = Desk::new().await;
    let mut agent = desk.agent().await;
    desk.buy(&mut agent).await;
    let opened = agent.session(now()).await.unwrap();
    desk.world.spend(opened["key"].as_str().unwrap(), 2.0).await;
    desk.world.file().execute("UPDATE spends SET ends = ends - 601", []).unwrap();
    desk.world.service.settle().await.unwrap();
    let settled = agent.settle(Some(0)).await.unwrap();
    assert_eq!((&settled[0]["cost"], &settled[0]["overcharged"]), (&json!(CAP), &Value::Null));
}
