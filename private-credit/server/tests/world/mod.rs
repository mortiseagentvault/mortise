//! A pool on a local chain that runs the code USDG and the SLH-DSA verifier have on Robinhood Chain, its server, and
//! owners with real proofs. Only the model providers are played, by the calls the server makes to them.
//!
//! Needs anvil and cast, and the pool built: `forge build` at the repository's root.
#![allow(dead_code)]

pub mod agent;

use axum::{
    Json, Router,
    body::Body,
    extract::{Path, State},
    http::{HeaderMap, StatusCode, Uri},
    response::{IntoResponse, Response},
    routing::{get, post},
};
use credit_host::{Hash, Note, Pool, Tree, bytes, from_bytes, from_hex, hex, prove, seed, start, to_bytes, words};
use private_credit::{
    chain::{Chain, Sender},
    guard::{Guard, Words},
    keys::Keys,
    provider::{self, Kind, Providers},
    relay::Refused,
    service::{Failure, Service, Terms, now},
    store::{Declined, Spend, Stage, Store},
};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    os::unix::fs::PermissionsExt,
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::{Arc, Mutex},
    time::Duration,
};

const USDG: &str = "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168";
const USDG_CODE: &str = "0x68184c449e1a8f34fa18d289737129fd27b66f8f";
const VERIFIER: &str = "0x69f2f5a002ACF42e49c2e3A785576ba1c4A6A4b3";
/// Where a proxy after ERC-1967 keeps its implementation.
const IMPLEMENTATION: &str = "0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc";
/// Nothing waits, but for what a test makes wait.
pub const TERMS: Terms =
    Terms { session: 600, idle: 0, again: 0, fee: 0, most_lost: 1_000_000, from_block: 0, log_blocks: 7 };
pub const AMOUNT: u64 = 25_000_000;
pub const CAP: u64 = 2_000_000;
pub const WINDOW: u64 = 7 * 86_400;
pub const TERM: u64 = 30 * 86_400;
pub const PROVIDER_KEY: &str = "provider-key";
pub const OTHER_KEY: &str = "other-key";
pub const MODEL: &str = "test/model";
/// Two of the other provider's, the second of them guarded.
pub const OPEN: &str = "open/model";
pub const GUARDED: &str = "open/uncensored";
const NOTE: &str = "noteOf(uint256)((address,uint48,uint64,uint64,bytes32))";
const ESCAPE: &str = "escapeOf(uint256)((uint48,uint64,bytes32,bytes32))";

fn run(program: &str, arguments: &[&str]) -> Result<String, String> {
    let done = Command::new(program).args(arguments).output().unwrap_or_else(|error| panic!("{program}: {error}"));
    let text = |bytes: Vec<u8>| String::from_utf8(bytes).unwrap().trim().to_string();
    if done.status.success() { Ok(text(done.stdout)) } else { Err(text(done.stderr)) }
}

/// The number a field of cast's output starts with.
fn number(field: &str) -> u64 {
    field.trim_start_matches('(').split(' ').next().unwrap().trim_end_matches(')').parse().unwrap()
}

/// The model provider as it is played: what it is asked, and how it answers.
#[derive(Default)]
pub struct Provider {
    /// The calls to models it took.
    pub calls: Vec<Value>,
    /// What a call costs, in dollars. As much as one can if not said.
    pub usd: Option<f64>,
    /// What every call cost, by its name.
    pub costs: HashMap<String, f64>,
    pub down: bool,
    /// How long an answer takes, in milliseconds.
    pub slow: u64,
    /// It answers with an error and names no call.
    pub nameless: bool,
    /// Such an answer says it cost nothing.
    pub free: bool,
    /// It fails with this status, and names the call or not.
    pub fails: Option<(u16, bool)>,
    /// The answer's connection breaks before its end.
    pub cut: bool,
    /// How many bytes a model says besides.
    pub long: usize,
    /// The answer breaks off before it tells its cost, and it is known only when asked for this often.
    pub breaks: bool,
    pub asked: u32,
}

type Played = Arc<Mutex<Provider>>;

/// A model whose price rises with the prompt, and one without a price to go by.
async fn models() -> Json<Value> {
    let price = json!({
        "prompt": "0.000001", "completion": "0.00001", "request": "0.0001", "web_search": "0.01",
        "input_cache_write": "0.00000125", "overrides": [{ "min_prompt_tokens": 200_000, "prompt": "0.000002" }],
    });
    let top = json!({ "max_completion_tokens": 100_000 });
    Json(json!({ "data": [
        { "id": MODEL, "pricing": price, "top_provider": top },
        { "id": "test/auto", "pricing": { "prompt": "-1", "completion": "-1" }, "top_provider": top },
        { "id": "test/free", "pricing": { "prompt": "0", "completion": "0" }, "top_provider": top },
    ] }))
}

/// A body whose connection breaks before its end.
fn cut() -> Body {
    let first = futures_util::stream::once(async { Ok("data: {}\n\n") });
    let end = futures_util::stream::once(async {
        tokio::time::sleep(Duration::from_millis(100)).await;
        Err(std::io::Error::other("cut"))
    });
    Body::from_stream(futures_util::StreamExt::chain(first, end))
}

async fn chat(State(played): State<Played>, headers: HeaderMap, Json(call): Json<Value>) -> Response {
    let slow = played.lock().unwrap().slow;
    tokio::time::sleep(Duration::from_millis(slow)).await;
    let mut provider = played.lock().unwrap();
    if headers["authorization"] != format!("Bearer {PROVIDER_KEY}").as_str() || provider.down {
        let error = json!({ "error": { "code": 403, "message": "manage it at https://provider.example/secret" } });
        return (StatusCode::FORBIDDEN, Json(error)).into_response();
    }
    let asked = call["messages"].to_string().len() as f64 * 0.000002;
    let most = asked + call["max_tokens"].as_f64().unwrap() * 0.00001 + 0.0001;
    let (id, usd) = (format!("gen-{}", provider.calls.len() + 1), provider.usd.unwrap_or(most));
    provider.costs.insert(id.clone(), usd);
    if provider.nameless {
        provider.calls.push(call);
        let error = json!({ "code": 502, "message": "see https://provider.example/settings for why" });
        return Json(json!({ "error": error, "user_id": "user_1" })).into_response();
    }
    let stream = call["stream"] == true;
    provider.calls.push(call);
    if let Some((status, named)) = provider.fails {
        let body = if provider.cut { cut() } else { Body::from("no such luck") };
        let mut failed = (StatusCode::from_u16(status).unwrap(), body).into_response();
        if named {
            failed.headers_mut().insert("x-generation-id", id.parse().unwrap());
        }
        return failed;
    }
    let (said, usage) =
        (json!({ "id": id, "choices": [{ "message": { "content": "hello" } }] }), json!({ "cost": usd }));
    let long = format!("data: {}\n\n", json!({ "id": id, "choices": [] })).repeat(provider.long / 50);
    if stream {
        let end = json!({ "id": id, "choices": [], "usage": usage });
        let end = if provider.breaks { String::new() } else { format!("data: {end}\n\ndata: [DONE]\n\n") };
        if provider.cut {
            return ([("content-type", "text/event-stream"), ("x-generation-id", &id)], cut()).into_response();
        }
        let body = format!(": PROVIDER AT WORK\n\ndata: {said}\n\n{long}{end}");
        return ([("content-type", "text/event-stream"), ("x-generation-id", &id)], Body::from(body)).into_response();
    }
    let mut said = said;
    if !provider.breaks {
        said["usage"] = usage;
    }
    ([("x-generation-id", id)], Json(said)).into_response()
}

async fn generation(State(played): State<Played>, uri: Uri) -> Response {
    let slow = played.lock().unwrap().slow;
    tokio::time::sleep(Duration::from_millis(slow)).await;
    let mut provider = played.lock().unwrap();
    if provider.asked > 0 {
        provider.asked -= 1;
        return StatusCode::NOT_FOUND.into_response();
    }
    Json(json!({ "data": { "total_cost": provider.costs[uri.query().unwrap().trim_start_matches("id=")] } }))
        .into_response()
}

/// The other provider's list, with prices and routes as one tells them.
async fn open_models(uri: Uri) -> Json<Value> {
    assert_eq!(uri.query(), Some("detailed=true"));
    let price = json!({
        "prompt": 1, "completion": 5, "cacheReadInputPer1kTokens": 1e-5, "currency": "USD", "unit": "per_million_tokens",
    });
    let model = |name: &str, category: &str| {
        json!({
            "id": name, "pricing": price, "category": category, "max_output_tokens": 100_000,
            "capabilities": { "reasoning": false, "tool_calling": true },
        })
    };
    let mut long = model("open/long", "Open");
    long["pricing"]["highContextThresholdTokens"] = json!(272_000);
    Json(json!({ "data": [
        model(OPEN, "Open"), model(GUARDED, "Uncensored"), model("open/unguarded", "Uncensored"),
        model("open/kept", "Open"), model("open/broken", "Open"), model("open/untold", "Open"), long,
    ] }))
}

async fn routes(Path(model): Path<String>) -> Result<Json<Value>, StatusCode> {
    if model == "open/broken" {
        return Err(StatusCode::INTERNAL_SERVER_ERROR);
    }
    let route = |kept: &str, input: f64, output: f64| {
        json!({
            "provider": "one", "available": true, "privacy": { "classification": kept },
            "pricing": { "inputPer1kTokens": input, "outputPer1kTokens": output, "cacheReadInputPer1kTokens": 1e-6 },
        })
    };
    let kept = if model == "open/kept" { "retained" } else { "zdr" };
    let untold = json!({ "privacy": { "classification": "zdr" }, "pricing": { "inputPer1kTokens": 0.001 } });
    if model == "open/untold" {
        return Ok(Json(json!({ "providers": [route(kept, 0.001, 0.005), untold] })));
    }
    let down = json!({ "provider": "down", "available": false, "privacy": { "classification": "zdr" } });
    let mut silent = down.clone();
    silent["pricing"] = json!({ "inputPer1kTokens": 0.001, "outputPer1kTokens": null });
    let routes = [route(kept, 0.001, 0.005), route(kept, 0.002, 0.01), route("retained", 1.0, 1.0), down, silent];
    Ok(Json(json!({ "providers": routes })))
}

/// A call as the other provider answers it: it adds fields of its own, and names the call in a header alone.
async fn open_chat(State(played): State<Played>, headers: HeaderMap, Json(call): Json<Value>) -> Response {
    let mut provider = played.lock().unwrap();
    assert_eq!(headers["authorization"], format!("Bearer {OTHER_KEY}").as_str());
    let (id, usd) = (format!("req_{}", provider.calls.len() + 1), provider.usd.unwrap());
    provider.costs.insert(id.clone(), usd);
    let stream = call["stream"] == true;
    provider.calls.push(call);
    if let Some((status, _)) = provider.fails {
        return (StatusCode::from_u16(status).unwrap(), [("x-request-id", id)], "no such luck").into_response();
    }
    if provider.nameless {
        let mut error = json!({ "error": { "message": "out of luck", "code": "failed" } });
        if provider.free {
            error["usage"] = json!({ "cost": 0 });
        }
        return ([("x-request-id", id)], Json(error)).into_response();
    }
    if provider.down {
        let why = "Call model-hub.example, or ModelHub's https://model-hub.example/help for a route";
        let error = json!({ "error": { "message": why, "code": "no_route" } });
        return (StatusCode::BAD_REQUEST, [("x-request-id", id)], Json(error)).into_response();
    }
    let mut end = json!({
        "id": "chatcmpl-1", "choices": [{ "message": { "content": "hello" } }],
        "provider": "Model Hub", "system_fingerprint": "modelhub-1", "x_modelhub_pricing": { "cost": usd },
        "usage": { "cost": usd, "currency": "USD", "x_modelhub": 1, "prompt_tokens": 3 },
    });
    if provider.breaks {
        end["usage"] = Value::Null;
    }
    if !stream {
        return ([("x-request-id", id)], Json(end)).into_response();
    }
    let head = [("content-type", "text/event-stream"), ("x-request-id", &id)];
    if provider.cut {
        return (head, cut()).into_response();
    }
    (head, format!("data: {{\"id\":\"chatcmpl-1\",\"choices\":[]}}\n\ndata: {end}\n\ndata: [DONE]\n\n")).into_response()
}

async fn requests(State(played): State<Played>, Path(id): Path<String>) -> Response {
    let mut provider = played.lock().unwrap();
    if provider.asked > 0 {
        provider.asked -= 1;
        return StatusCode::NOT_FOUND.into_response();
    }
    Json(json!({ "cost": provider.costs[&id].to_string(), "currency": "USD" })).into_response()
}

/// Serves a router on a port of its own.
pub async fn serve(router: Router) -> String {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    format!("http://{address}")
}

/// Words for a guard, that mean nothing here.
pub fn guard_words() -> Value {
    json!({
        "minors": ["cub", "kitten*", "\u{4ed4}"], "ages": ["moons old", "moons"], "sexual": ["red", "scarlet*", "\u{8d64}"],
    })
}

pub struct World {
    anvil: Child,
    pub rpc: String,
    pub folder: tempfile::TempDir,
    pub address: String,
    pub adapter: String,
    pub pool: Pool,
    pub provider: Played,
    pub provider_url: String,
    pub other: Played,
    pub other_url: String,
    pub service: Arc<Service>,
    /// Unlocked on the local chain: the owners from the first, the pool's server account the tenth.
    accounts: Vec<String>,
}

impl Drop for World {
    fn drop(&mut self) {
        _ = self.anvil.kill();
        _ = self.anvil.wait();
    }
}

impl World {
    pub async fn new() -> Self {
        Self::since(0).await
    }

    /// A chain that begins this many seconds ago.
    pub async fn since(seconds: u64) -> Self {
        let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port().to_string();
        let anvil = Command::new("anvil")
            .args(["--port", &port, "--chain-id", "4663", "--slots-in-an-epoch", "1", "--silent"])
            .args(["--timestamp", &(now() - seconds).to_string()])
            .stdout(Stdio::null())
            .spawn()
            .expect("anvil");
        let rpc = format!("http://127.0.0.1:{port}");
        while run("cast", &["chain-id", "--rpc-url", &rpc]).is_err() {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        let ask = |method: &str, arguments: &[&str]| {
            run("cast", &[&["rpc", "--rpc-url", &rpc, method], arguments].concat()).unwrap()
        };
        let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
        for (address, name) in [(USDG, "usdg-proxy"), (USDG_CODE, "usdg-impl"), (VERIFIER, "slh-dsa-128s")] {
            let code = std::fs::read_to_string(root.join(format!("test/fixtures/live/{name}.hex"))).unwrap();
            ask("anvil_setCode", &[address, code.trim()]);
        }
        ask("anvil_setStorageAt", &[USDG, IMPLEMENTATION, &format!("0x{:0>64}", &USDG_CODE[2..])]);
        let accounts: Vec<String> = serde_json::from_str(&ask("eth_accounts", &[])).unwrap();

        // The server's keys, and an account in a keystore with ether for gas.
        let folder = tempfile::tempdir().unwrap();
        let keys = Keys::create(&folder.path().join("seed")).unwrap();
        let (keystore, password) = (folder.path().join("sender"), folder.path().join("password"));
        std::fs::write(&password, "test").unwrap();
        run("cast", &["wallet", "new", folder.path().to_str().unwrap(), "sender", "--unsafe-password", "test"])
            .unwrap();
        for file in [&keystore, &password] {
            std::fs::set_permissions(file, std::fs::Permissions::from_mode(0o600)).unwrap();
        }
        let files = ["--keystore", keystore.to_str().unwrap(), "--password-file", password.to_str().unwrap()];
        let sender = run("cast", &[&["wallet", "address"], &files[..]].concat()).unwrap();
        ask("anvil_setBalance", &[&sender, "0xde0b6b3a7640000"]);

        let deploy = |contract: &str, terms: &str| {
            let built = std::fs::read(root.join(format!("out/{contract}.sol/{contract}.json"))).expect("forge build");
            let built: Value = serde_json::from_slice(&built).unwrap();
            let code = built["bytecode"]["object"].as_str().unwrap().to_string() + &terms[2..];
            let deploy = ["send", "--rpc-url", &rpc, "--unlocked", "--from", &accounts[8], "--json", "--create", &code];
            let made: Value = serde_json::from_str(&run("cast", &deploy).unwrap()).unwrap();
            made["contractAddress"].as_str().unwrap().to_string()
        };
        let (pool_key, proof_key) = (hex(&keys.pool_key()), hex(&to_bytes(&keys.proof_key)));
        let limits = [CAP, AMOUNT, TERM, WINDOW].map(|number| number.to_string());
        let mut terms = vec![
            "abi-encode",
            "f(address,address,address,bytes32,bytes32,uint64,uint64,uint48,uint48)",
            USDG,
            VERIFIER,
        ];
        terms.extend([&accounts[9], &pool_key, &proof_key].map(String::as_str));
        terms.extend(limits.iter().map(String::as_str));
        let address = deploy("MortiseCreditPool", &run("cast", &terms).unwrap());
        let adapter = deploy("CreditAdapter", &run("cast", &["abi-encode", "f(address)", &address]).unwrap());

        let provider = Played::default();
        let calls = Router::new()
            .route("/models", get(models))
            .route("/chat/completions", post(chat))
            .route("/generation", get(generation))
            .with_state(provider.clone());
        let provider_url = serve(calls).await;
        let other = Played::default();
        let calls = Router::new()
            .route("/api/v1/models", get(open_models))
            .route("/api/models/{model}/providers", get(routes))
            .route("/api/v1/chat/completions", post(open_chat))
            .route("/api/v1/usage/requests/{id}", get(requests))
            .with_state(other.clone());
        let other_url = format!("{}/api/v1", serve(calls).await);
        let chain = Chain::new(rpc.clone(), from_hex(&address).unwrap().try_into().unwrap()).unwrap();
        let (pool, _) = chain.pool().await.unwrap();
        let urls = [&provider_url, &other_url].map(String::as_str);
        let service = Self::server_on(folder.path(), &rpc, &address, pool, urls, TERMS);
        service.provider.read_prices().await.unwrap();
        Self { anvil, rpc, folder, address, adapter, pool, provider, provider_url, other, other_url, service, accounts }
    }

    fn server_on(
        folder: &std::path::Path,
        rpc: &str,
        address: &str,
        pool: Pool,
        urls: [&str; 2],
        terms: Terms,
    ) -> Arc<Service> {
        let sender = Sender { keystore: folder.join("sender"), password: folder.join("password") };
        let chain = Chain::new(rpc.into(), from_hex(address).unwrap().try_into().unwrap()).unwrap();
        let store = Store::open(&folder.join("credit.db"), &pool.domain).unwrap();
        let one = provider::Provider::new(Kind::Generations, "One", urls[0], PROVIDER_KEY.into(), vec![MODEL.into()]);
        let open =
            [OPEN, GUARDED, "open/unguarded", "open/kept", "open/long", "open/untold"].map(String::from).to_vec();
        let other = provider::Provider::new(Kind::Requests, "Model-Hub", urls[1], OTHER_KEY.into(), open);
        let guard = Guard::new(vec![GUARDED.into()], serde_json::from_value::<Words>(guard_words()).unwrap()).unwrap();
        let provider = Providers::new(vec![one.unwrap(), other.unwrap()], guard).unwrap();
        let keys = Keys::load(&folder.join("seed")).unwrap();
        Arc::new(Service::new(pool, terms, keys, chain, sender, provider, store).unwrap())
    }

    /// A server on other terms, or behind another RPC, with the same files.
    pub fn behind(&self, rpc: &str, terms: Terms) -> Arc<Service> {
        let urls = [&self.provider_url, &self.other_url].map(String::as_str);
        Self::server_on(self.folder.path(), rpc, &self.address, self.pool, urls, terms)
    }

    pub async fn serve_on(&mut self, rpc: &str, terms: Terms) {
        self.service = self.behind(rpc, terms);
        self.service.provider.read_prices().await.unwrap();
        self.service.follow().await.unwrap();
    }

    /// The server's file, to move a time in it.
    pub fn file(&self) -> rusqlite::Connection {
        rusqlite::Connection::open(self.folder.path().join("credit.db")).unwrap()
    }

    /// Waits until the server wrote down how every call ended, which a caller may hear first.
    pub async fn booked(&self) {
        let open = "SELECT count(*) FROM calls WHERE over IS NULL";
        while self.file().query_row(open, [], |row| row.get::<_, u64>(0)).unwrap() > 0 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }

    /// Moves a spend's time by some seconds into the past.
    pub fn age(&self, note: &Note, seconds: u64) {
        let update = "UPDATE spends SET ends = ends - ?1 WHERE nullifier = ?2";
        assert_eq!(self.file().execute(update, (seconds, bytes(note.nullifier(note.spends)))).unwrap(), 1);
    }

    /// The server after a crash, before it read the chain: everything but its files is gone.
    pub fn restarted(&self) -> Arc<Service> {
        self.behind(&self.rpc, TERMS)
    }

    /// Gives the server's account this much ether, and returns what it had.
    pub fn ether(&self, wei: &str) -> String {
        let folder = self.folder.path();
        let files = [folder.join("sender"), folder.join("password")];
        let [keystore, password] = files.each_ref().map(|file| file.to_str().unwrap());
        let sender = run("cast", &["wallet", "address", "--keystore", keystore, "--password-file", password]).unwrap();
        let had: String = serde_json::from_str(&self.ask("eth_getBalance", &[&sender, "latest"])).unwrap();
        self.ask("anvil_setBalance", &[&sender, wei]);
        had
    }

    pub async fn restart(&mut self) {
        self.service = self.restarted();
        self.service.provider.read_prices().await.unwrap();
        self.service.follow().await.unwrap();
    }

    fn ask(&self, method: &str, arguments: &[&str]) -> String {
        run("cast", &[&["rpc", "--rpc-url", &self.rpc, method], arguments].concat()).unwrap()
    }

    /// The address of one of the accounts.
    pub fn account(&self, owner: usize) -> &str {
        &self.accounts[owner]
    }

    /// Gives an owner USDG, and the pool leave to take it.
    pub fn fund(&self, owner: usize, amount: u64) {
        // USDG keeps its balances at slot 1.
        let slot = run("cast", &["index", "address", &self.accounts[owner], "1"]).unwrap();
        self.ask("anvil_setStorageAt", &[USDG, &slot, &format!("{amount:#066x}")]);
        self.send_to(USDG, owner, "approve(address,uint256)", &[&self.address, &amount.to_string()]).unwrap();
    }

    /// Sends the pool a call an agent made, once the vault's adapter was seen to make the same of it.
    pub fn call(&self, owner: usize, call: &Value) -> Result<(), String> {
        let (adapter, pool) = (call["adapter"].as_str().unwrap(), call["pool"].as_str().unwrap());
        let plan = run("cast", &["calldata", "plan(address,bytes)", &self.accounts[owner], adapter]).unwrap();
        let planned = run("cast", &["call", "--rpc-url", &self.rpc, &self.adapter, &plan]).unwrap();
        assert!(planned.contains(&pool[2..]), "the adapter makes another call");
        run(
            "cast",
            &["send", "--rpc-url", &self.rpc, "--unlocked", "--from", &self.accounts[owner], &self.address, pool],
        )
        .map(|_| ())
    }

    /// A call to the pool from an owner.
    pub fn send(&self, owner: usize, function: &str, arguments: &[&str]) -> Result<(), String> {
        self.send_to(&self.address, owner, function, arguments)
    }

    fn send_to(&self, to: &str, owner: usize, function: &str, arguments: &[&str]) -> Result<(), String> {
        let from = &self.accounts[owner];
        let call = ["send", "--rpc-url", &self.rpc, "--unlocked", "--from", from, to, function];
        run("cast", &[&call, arguments].concat()).map(|_| ())
    }

    fn read(&self, to: &str, function: &str, arguments: &[&str]) -> String {
        run("cast", &[&["call", "--rpc-url", &self.rpc, to, function], arguments].concat()).unwrap()
    }

    pub fn balance(&self, owner: usize) -> u64 {
        number(&self.read(USDG, "balanceOf(address)(uint256)", &[&self.accounts[owner]]))
    }

    pub fn earned(&self) -> u64 {
        number(&self.read(&self.address, "earned()(uint256)", &[]))
    }

    /// The note's amount on chain: 0 once it is settled.
    pub fn held(&self, note: &Note) -> u64 {
        let note = self.read(&self.address, NOTE, &[&note.index.to_string()]);
        number(note.split(", ").nth(2).unwrap())
    }

    /// When the note's escape can be finished, and what it pays. Zeros without one.
    pub fn escaped(&self, note: &Note) -> (u64, u64) {
        let escape = self.read(&self.address, ESCAPE, &[&note.index.to_string()]);
        let mut fields = escape.split(", ").map(number_or_hash);
        (fields.next().unwrap(), fields.next().unwrap())
    }

    /// Lets a time pass on the chain, and makes every block so far final.
    pub fn pass(&self, seconds: u64) {
        self.ask("evm_increaseTime", &[&seconds.to_string()]);
        self.mine(3);
    }

    pub fn mine(&self, blocks: u64) {
        self.ask("anvil_mine", &[&format!("{blocks:#x}")]);
    }

    /// An owner's note: deposited, final, and known to the server.
    pub async fn deposit(&self, owner: usize, secret: u64) -> Note {
        let account = &self.accounts[owner];
        let mut address = [0; 32];
        address[12..].copy_from_slice(&from_hex(account).unwrap());
        let (secret, amount) = (seed(&[secret, 5, 6, 7], &self.pool.domain, &words(address), 0), AMOUNT.to_string());
        self.fund(owner, AMOUNT);
        self.send(owner, "deposit(uint64,bytes32)", &[&amount, &hex(&bytes(start(&secret, &self.pool.domain)))])
            .unwrap();
        self.pass(0);
        self.service.follow().await.unwrap();
        let index = self.service.notes() - 1;
        let note = self.read(&self.address, NOTE, &[&index.to_string()]);
        let expiry = number(note.split(", ").nth(1).unwrap());
        Note::new(secret, self.pool.domain, words(address), AMOUNT, expiry, index)
    }

    /// The tree an owner builds from the chain by itself.
    pub async fn tree(&self) -> Tree {
        let chain = Chain::new(self.rpc.clone(), from_hex(&self.address).unwrap().try_into().unwrap()).unwrap();
        let (last, _) = chain.head("finalized").await.unwrap();
        let mut tree = Tree::default();
        for deposit in chain.deposits(0, 0, last).await.unwrap() {
            tree.push(deposit.leaf(&self.pool.domain));
        }
        tree
    }

    pub async fn request(&self, note: &Note) -> Result<(), Failure> {
        let (public, witness) = note.request(&self.tree().await, &self.pool, now());
        self.service.request(public, prove(&public, &witness).unwrap()).await
    }

    pub async fn close(&self, note: &Note) -> Result<Spend, Failure> {
        let (public, witness) = note.close(&self.tree().await, &self.pool);
        self.service.close(public, prove(&public, &witness).unwrap()).await
    }

    /// A session from its request to the state the server signs, with a call at what the provider says it cost.
    pub async fn session(&self, note: &mut Note, usd: f64) -> Spend {
        self.request(note).await.unwrap();
        let open = self.service.session(note.secret(note.spends)).unwrap();
        self.spent(&open, usd).await;
        self.service.end(note.secret(note.spends)).await.unwrap();
        self.settle(note).await
    }

    pub async fn spent(&self, open: &Spend, usd: f64) {
        self.spend(open.key.as_ref().unwrap(), usd).await;
    }

    /// A call on a session's key that costs this much.
    pub async fn spend(&self, key: &str, usd: f64) {
        self.provider.lock().unwrap().usd = Some(usd);
        self.say(key, json!({})).await.unwrap();
        // It may have cost more than such a call can, which takes the model out.
        self.service.provider.withdrawn.lock().unwrap().clear();
    }

    /// A call on a session's key, and the whole of its answer.
    pub async fn say(&self, key: &str, changes: Value) -> Result<String, Refused> {
        let messages = json!([{ "role": "user", "content": "hi" }]);
        let mut call = json!({ "model": MODEL, "messages": messages, "max_tokens": 10 });
        changes.as_object().unwrap().iter().for_each(|(name, value)| call[name] = value.clone());
        let mut answer = self.service.call(&self.service.enter(key)?, call.to_string()).await?;
        let (mut whole, mut cut) = (vec![], None);
        while let Some(part) = answer.body.recv().await {
            match part {
                Ok(part) => whole.extend(part),
                Err(error) => cut = Some(Refused { status: StatusCode::BAD_GATEWAY, why: error.to_string() }),
            }
        }
        if let Some(cut) = cut {
            return Err(cut);
        }
        Ok(String::from_utf8(whole).unwrap())
    }

    /// The server signs; the owner checks the signature and holds the state.
    pub async fn settle(&self, note: &mut Note) -> Spend {
        self.service.settle().await.unwrap();
        let spend = self.stage(note, Stage::Settled);
        let signature = from_bytes(spend.proof_signature.as_ref().unwrap()).unwrap();
        assert!(note.settle(&self.pool, spend.cost.unwrap(), signature), "the server signed another state");
        spend
    }

    /// The note's present spend, which must stand there.
    pub fn stage(&self, note: &Note, stage: Stage) -> Spend {
        let spend = self.service.status(&note.nullifier(note.spends)).unwrap().expect("a spend");
        assert_eq!(spend.stage, stage);
        spend
    }

    /// Has the pool pay a close the server signed.
    pub fn paid(&self, owner: usize, closed: &Spend) -> Result<(), String> {
        let [index, payout] = [closed.index, closed.payout].map(|number| number.unwrap().to_string());
        let signature = hex(closed.pool_signature.as_ref().unwrap());
        self.send(owner, "close(uint256,uint64,bytes)", &[&index, &payout, &signature])
    }

    /// Escapes from the state a note holds, with the server's signature of it but before any session.
    pub fn escape(&self, owner: usize, note: &Note, signature: Option<&Vec<u8>>) -> Result<(), String> {
        let state = note.opening();
        let [blind, current, next] = [state.blind, state.current, state.next].map(|hash: Hash| hex(&bytes(hash)));
        let opened = format!("({},{},{blind},{current},{next})", state.amount, state.cost);
        let signature = signature.map_or("0x".into(), |signature| hex(signature));
        let function = "escape(uint256,(uint64,uint64,bytes32,bytes32,bytes32),bytes)";
        self.send(owner, function, &[&note.index.to_string(), &opened, &signature])
    }

    pub async fn follow_and_act(&self) {
        self.service.follow().await.unwrap();
        self.service.act().await.unwrap();
    }
}

fn number_or_hash(field: &str) -> u64 {
    if field.starts_with("0x") { 0 } else { number(field) }
}

pub fn declined<T: std::fmt::Debug>(result: Result<T, Failure>) -> Declined {
    match result {
        Err(Failure::Declined(declined)) => declined,
        other => panic!("not declined: {other:?}"),
    }
}

/// An RPC in front of the chain's that can hang at an old block, or leave the logs of one answer out.
#[derive(Default)]
pub struct Faults {
    /// How old its latest block is, in seconds.
    pub old: u64,
    pub omit: usize,
    /// It keeps no state but the latest.
    pub forgets: bool,
}

pub async fn faulty(rpc: &str) -> (String, Arc<Mutex<Faults>>) {
    let faults = Arc::new(Mutex::new(Faults::default()));
    let (told, rpc, client) = (faults.clone(), rpc.to_string(), reqwest::Client::new());
    let relay = move |Json(body): Json<Value>| async move {
        let logs = body["method"] == "eth_getLogs";
        let mut said: Value = client.post(rpc).json(&body).send().await.unwrap().json().await.unwrap();
        let mut faults = told.lock().unwrap();
        if faults.forgets && body["method"] == "eth_call" && body["params"][1] != "latest" {
            return Json(json!({ "error": { "message": "missing trie node" } }));
        }
        if logs && faults.omit > 0 && said["result"] != json!([]) {
            faults.omit -= 1;
            said["result"] = json!([]);
        }
        if let Some(time) = said["result"]["timestamp"].as_str() {
            let time = u64::from_str_radix(&time[2..], 16).unwrap() - faults.old;
            said["result"]["timestamp"] = json!(format!("{time:#x}"));
        }
        Json(said)
    };
    (serve(Router::new().fallback(relay)).await, faults)
}
