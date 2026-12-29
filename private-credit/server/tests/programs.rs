//! The two programs as they are run, with their files.

mod world;

use private_credit::config::Config;
use serde_json::{Value, json};
use std::{
    fs,
    io::Read,
    os::unix::fs::PermissionsExt,
    path::Path,
    process::{Child, Command, Output, Stdio},
    time::Duration,
};
use world::{AMOUNT, World};

struct Running(Child);

impl Drop for Running {
    fn drop(&mut self) {
        // SIGKILL: the server gets no chance to write anything.
        _ = self.0.kill();
        _ = self.0.wait();
    }
}

fn write(path: &Path, text: &str, mode: u32) {
    fs::write(path, text).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(mode)).unwrap();
}

fn text(output: &Output) -> String {
    String::from_utf8_lossy(&output.stderr).into_owned() + &String::from_utf8_lossy(&output.stdout)
}

/// The agent's program, which is in a crate of its own.
fn credit() -> Command {
    let mut command = Command::new("cargo");
    command.args(["run", "--release", "--quiet", "--manifest-path", "../agent/Cargo.toml", "--"]);
    command
}

struct Files {
    world: World,
    listen: String,
}

impl Files {
    async fn new() -> Self {
        let world = World::new().await;
        let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        let files = Self { world, listen: format!("127.0.0.1:{port}") };
        write(&files.at("rpc"), &files.world.rpc, 0o600);
        write(&files.at("provider"), "provider-key\n", 0o600);
        write(&files.at("other"), "other-key\n", 0o600);
        write(&files.at("words"), &world::guard_words().to_string(), 0o600);
        files.server_config(json!({}));
        let agent = json!({
            "server": format!("http://{}", files.listen), "pool": files.world.address,
            "vault": files.world.account(0), "fromBlock": 0, "rpc": files.at("rpc"), "seed": files.at("agent.seed"),
            "fee": 6,
            "state": files.at("agent.json"),
        });
        write(&files.at("agent.config"), &agent.to_string(), 0o600);
        files
    }

    fn at(&self, name: &str) -> std::path::PathBuf {
        self.world.folder.path().join(name)
    }

    fn server_config(&self, changes: Value) {
        let source = |kind: &str, url: &str, key: &str, model: &str| json!({ "name": key, "kind": kind, "url": url, "key": self.at(key), "models": [model] });
        let mut config = json!({
            "listen": self.listen, "pool": self.world.address, "fromBlock": 0, "store": self.at("server.db"),
            "seed": self.at("seed"), "rpc": self.at("rpc"),
            "providers": [
                source("generations", &self.world.provider_url, "provider", world::MODEL),
                source("requests", &self.world.other_url, "other", world::GUARDED),
            ],
            "guard": { "models": [world::GUARDED], "words": self.at("words") },
            "fee": 6, "poll": 1,
            "sender": { "keystore": self.at("sender"), "password": self.at("password") },
        });
        changes.as_object().unwrap().iter().for_each(|(name, value)| config[name] = value.clone());
        write(&self.at("server.config"), &config.to_string(), 0o600);
    }

    fn creditd(&self, arguments: &[&str]) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_creditd"));
        command.args(arguments).stdin(Stdio::null());
        command
    }

    async fn serve(&self) -> Running {
        let config = self.at("server.config");
        let mut running = Running(self.creditd(&["serve", config.to_str().unwrap()]).spawn().unwrap());
        while reqwest::get(format!("http://{}/v1/pool", self.listen)).await.is_err() {
            assert!(running.0.try_wait().unwrap().is_none(), "the server stopped");
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        running
    }

    fn credit(&self, arguments: &[&str]) -> Result<Value, String> {
        let config = self.at("agent.config");
        let done = credit().arg(config).args(arguments).output().unwrap();
        if done.status.success() { Ok(serde_json::from_slice(&done.stdout).unwrap()) } else { Err(text(&done)) }
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_session_outlives_a_killed_server() {
    let files = Files::new().await;
    let seed = files.at("agent.seed");
    assert!(credit().args(["seed", seed.to_str().unwrap()]).status().unwrap().success());
    let server = files.serve().await;
    files.world.fund(0, AMOUNT);
    let deposit = files.credit(&["deposit", &AMOUNT.to_string()]).unwrap();
    files.world.call(0, &deposit["call"]).unwrap();
    files.world.pass(0);

    // The server reads the chain every second.
    let mut opened = files.credit(&["session"]);
    for _ in 0..40 {
        if opened.is_ok() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(500)).await;
        opened = files.credit(&["session"]);
    }
    let opened = opened.unwrap();
    let say = async || {
        let messages = json!([{ "role": "user", "content": "hi" }]);
        let call = json!({ "model": world::MODEL, "messages": messages, "max_tokens": 30_000 });
        let to = format!("{}/chat/completions", opened["url"].as_str().unwrap());
        let sent = reqwest::Client::new().post(to).bearer_auth(opened["key"].as_str().unwrap()).json(&call).send();
        sent.await.unwrap().json::<Value>().await.unwrap()
    };
    files.world.provider.lock().unwrap().usd = Some(0.25);
    assert_eq!(say().await["usage"]["cost"], 0.25);
    drop(server);
    assert!(files.credit(&["session"]).is_err());
    let server = files.serve().await;
    assert_eq!(files.credit(&["session"]).unwrap(), opened);

    // An answer that breaks off, and a server that is down for hours after: it asks for the cost before it gives it up.
    files.world.provider.lock().unwrap().breaks = true;
    assert_eq!(say().await["usage"], Value::Null);
    drop(server);
    let store = rusqlite::Connection::open(files.at("server.db")).unwrap();
    assert_eq!(store.execute("UPDATE calls SET over = over - 7200", []).unwrap(), 1);
    files.world.provider.lock().unwrap().slow = 1000;
    let server = files.serve().await;
    assert_eq!(files.credit(&["end", "0", "500000"]).unwrap()["stage"], "settled");
    drop(server);
    let _server = files.serve().await;
    let settled = files.credit(&["settle"]).unwrap();
    assert_eq!((&settled[0]["cost"], &settled[0]["overcharged"]), (&json!(530_000), &json!(false)));
    let notes = files.credit(&["notes"]).unwrap();
    assert_eq!((&notes["notes"][0]["step"], &notes["poolNotes"]), (&Value::Null, &json!(1)));
}

/// Without its provider a server offers no model, and does all else. Told to stop, it does.
#[tokio::test(flavor = "multi_thread")]
async fn a_server_without_its_provider() {
    let files = Files::new().await;
    let gone = json!({ "name": "gone", "kind": "generations", "url": "http://127.0.0.1:1", "key": files.at("provider"), "models": [world::MODEL] });
    files.server_config(json!({ "providers": [gone], "guard": null }));
    let mut server = files.serve().await;
    let models = reqwest::get(format!("http://{}/v1/models", files.listen)).await.unwrap();
    assert_eq!(models.json::<Value>().await.unwrap()["data"], json!([]));
    assert!(Command::new("kill").arg(server.0.id().to_string()).status().unwrap().success());
    assert!(server.0.wait().unwrap().success());
}

#[tokio::test(flavor = "multi_thread")]
async fn a_server_that_must_not_start() {
    let files = Files::new().await;
    let refused = |why: &str| {
        let mut serve = files.creditd(&["serve", files.at("server.config").to_str().unwrap()]);
        let mut server = Running(serve.stderr(Stdio::piped()).spawn().unwrap());
        let ended = (0..400).find_map(|_| {
            std::thread::sleep(Duration::from_millis(50));
            server.0.try_wait().unwrap()
        });
        assert!(!ended.expect("the server started").success());
        let mut said = String::new();
        server.0.stderr.take().unwrap().read_to_string(&mut said).unwrap();
        assert!(said.contains(why), "{said}");
    };
    files.server_config(json!({ "providers": [] }));
    refused("no models to call");
    let one = json!({ "name": "other", "kind": "requests", "url": files.world.other_url, "key": files.at("other"), "models": [world::MODEL] });
    files.server_config(json!({ "providers": [one, one] }));
    refused("a model that two providers are named for");
    files.server_config(json!({ "guard": { "models": [world::GUARDED], "words": files.at("none") } }));
    refused("none");
    files.server_config(json!({ "guard": { "models": ["open/uncensord"], "words": files.at("words") } }));
    refused("the guard names open/uncensord, which no provider has");
    files.server_config(json!({ "fee": 600 }));
    refused("a fee of 600 percent");
    files.server_config(json!({ "poll": 60 }));
    refused("poll is 1 to 20 seconds");
    files.server_config(json!({ "sesion": 60 }));
    refused("unknown field");
    let other = files.at("other.seed");
    let made = files.creditd(&["keygen", other.to_str().unwrap()]).output().unwrap();
    assert!(
        text(&made).contains("SIGNING_KEY 0x") && fs::metadata(&other).unwrap().permissions().mode() & 0o777 == 0o600
    );
    assert!(!files.creditd(&["keygen", other.to_str().unwrap()]).status().unwrap().success(), "over another seed");
    files.server_config(json!({ "seed": other }));
    refused("other keys than the seed's");
    files.server_config(json!({ "sender": { "keystore": files.at("sender"), "password": files.at("rpc") } }));
    refused("does not open the sender's keystore");
    let gas = files.world.ether("0x0");
    files.server_config(json!({}));
    refused("too few");
    files.world.ether(&gas);
    for secret in ["provider", "other", "words", "rpc", "seed", "sender", "password"] {
        fs::set_permissions(files.at(secret), fs::Permissions::from_mode(0o644)).unwrap();
        refused(&format!("{secret} can be read by others"));
        fs::set_permissions(files.at(secret), fs::Permissions::from_mode(0o600)).unwrap();
    }
    assert!(Config::load(&files.at("server.config")).is_ok());
}
