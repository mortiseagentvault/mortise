//! The pool on chain: what it fixes, what happens to its notes, and the transactions the server owes it.

use crate::{
    config::private,
    store::{Duty, Event},
};
use anyhow::{Context, Result, bail, ensure};
use credit_host::{Hash, Pool, PublicKey, bytes, from_bytes, from_hex, hex, words};
use serde_json::{Value, json};
use sha3::{Digest, Keccak256};
use std::{path::PathBuf, process::Stdio, time::Duration};

pub type Address = [u8; 20];
type Word = [u8; 32];

pub fn keccak(data: &[u8]) -> Word {
    Keccak256::digest(data).into()
}

/// The pool's closingOf: what the server signs to close a note.
pub fn closing(domain: &Hash, index: u64, payout: u64) -> Word {
    keccak(&[bytes(*domain), number(index), number(payout)].concat())
}

pub fn number(value: u64) -> Word {
    let mut word = [0; 32];
    word[24..].copy_from_slice(&value.to_be_bytes());
    word
}

/// A note as `Deposited` tells it: its index, owner, start, amount and expiry.
#[derive(Clone, Copy, Debug, serde::Serialize, serde::Deserialize)]
pub struct Deposited {
    pub index: u64,
    pub owner: Hash,
    pub start: Hash,
    pub amount: u64,
    pub expiry: u64,
}

impl Deposited {
    pub fn leaf(&self, domain: &Hash) -> Hash {
        credit::leaf(domain, &self.owner, &self.start, self.amount, self.expiry, self.index)
    }
}

const DEPOSITED: &str = "Deposited(uint256,address,bytes32,uint64,uint48)";
const ESCAPED: &str = "Escaped(uint256,bytes32,bytes32,uint64,uint48)";
const CUT: &str = "Cut(uint256,bytes32,uint64)";
const CANCELLED: &str = "Cancelled(uint256,bytes32,uint64)";
const SETTLED: &str = "Settled(uint256,address,uint64,uint64)";

/// The gas an answer takes, with room to spare.
const ANSWER: u128 = 200_000;

struct Log {
    topics: Vec<Word>,
    data: Vec<Word>,
}

#[derive(Clone)]
pub struct Chain {
    http: reqwest::Client,
    /// Holds the RPC provider's key, so it is in no message.
    rpc: String,
    pool: Address,
}

/// The account that sends the server's transactions: an encrypted keystore and its password, both files.
#[derive(Clone, Debug, serde::Deserialize)]
pub struct Sender {
    pub keystore: PathBuf,
    pub password: PathBuf,
}

impl Chain {
    pub fn new(rpc: String, pool: Address) -> Result<Self> {
        let http = reqwest::Client::builder().timeout(Duration::from_secs(20)).build()?;
        Ok(Self { http, rpc, pool })
    }

    async fn rpc(&self, method: &str, params: Value) -> Result<Value> {
        let body = json!({ "jsonrpc": "2.0", "id": 1, "method": method, "params": params });
        let sent = self.http.post(&self.rpc).json(&body).send().await;
        let answer = sent.map_err(reqwest::Error::without_url).with_context(|| method.to_string())?;
        let mut answer: Value = answer.json().await.map_err(reqwest::Error::without_url)?;
        ensure!(answer["error"].is_null(), "{method}: {}", answer["error"]["message"]);
        Ok(answer["result"].take())
    }

    async fn call(&self, function: &str, block: &str) -> Result<Value> {
        self.call_with(function, &[], block).await
    }

    async fn call_with(&self, function: &str, arguments: &[u8], block: &str) -> Result<Value> {
        let data = hex(&[&keccak(function.as_bytes())[..4], arguments].concat());
        self.rpc("eth_call", json!([{ "to": hex(&self.pool), "data": data }, block])).await
    }

    /// The most a note can still pay: a cap less for each escape from it that was cancelled.
    pub async fn most(&self, index: u64) -> Result<u64> {
        let note = self.call_with("noteOf(uint256)", &number(index), "latest").await?;
        let note = note.as_str().and_then(from_hex).filter(|note| note.len() == 5 * 32).context("not a note")?;
        small(note[96..128].try_into().expect("32 bytes"))
    }

    async fn read(&self, function: &str) -> Result<Word> {
        word(&self.call(function, "latest").await?).with_context(|| format!("{function} is not a pool's"))
    }

    /// What the pool fixes. Its domain must be this chain's and this address's.
    pub async fn pool(&self) -> Result<(Pool, Word)> {
        let chain = quantity(&self.rpc("eth_chainId", json!([])).await?)?;
        let mut address = [0; 32];
        address[12..].copy_from_slice(&self.pool);
        let domain = self.read("DOMAIN()").await?;
        ensure!(domain == keccak(&[number(chain), address].concat()), "the pool's domain is another pool's");
        let server: PublicKey = from_bytes(&self.read("PROOF_KEY()").await?).expect("32 bytes");
        let (cap, window) = (small(&self.read("CAP()").await?)?, small(&self.read("WINDOW()").await?)?);
        Ok((Pool { domain: words(domain), server, cap, window }, self.read("SIGNING_KEY()").await?))
    }

    /// A block's number and time: `latest`, or `finalized`.
    pub async fn head(&self, tag: &str) -> Result<(u64, u64)> {
        let block = self.rpc("eth_getBlockByNumber", json!([tag, false])).await?;
        Ok((quantity(&block["number"])?, quantity(&block["timestamp"])?))
    }

    async fn logs(&self, events: &[&str], from: u64, to: u64) -> Result<Vec<Log>> {
        let topics: Vec<_> = events.iter().map(|event| hex(&keccak(event.as_bytes()))).collect();
        let filter = json!([{
            "address": hex(&self.pool), "topics": [topics],
            "fromBlock": format!("{from:#x}"), "toBlock": format!("{to:#x}"),
        }]);
        let result = self.rpc("eth_getLogs", filter).await?;
        let logs = result.as_array().context("eth_getLogs gave no list")?;
        logs.iter()
            .map(|log| {
                let topics = log["topics"].as_array().context("a log without topics")?;
                let data = log["data"].as_str().and_then(from_hex).context("a log without data")?;
                Ok(Log {
                    topics: topics.iter().map(|topic| word(topic).context("a topic")).collect::<Result<_>>()?,
                    data: data.chunks_exact(32).map(|chunk| chunk.try_into().unwrap()).collect(),
                })
            })
            .collect()
    }

    /// The deposits in a range of blocks, after the first `known`. The pool's own count at the last block says whether
    /// the RPC left one out.
    pub async fn deposits(&self, known: u64, from: u64, to: u64) -> Result<Vec<Deposited>> {
        let logs = self.logs(&[DEPOSITED], from, to).await?;
        let deposits: Vec<Deposited> = logs
            .iter()
            .map(|log| {
                let ([_, index, owner], [start, amount, expiry]) =
                    (log.topics[..].try_into()?, log.data[..].try_into()?);
                Ok(Deposited {
                    index: small(&index)?,
                    owner: words(owner),
                    start: words(start),
                    amount: small(&amount)?,
                    expiry: small(&expiry)?,
                })
            })
            .collect::<Result<_>>()?;
        let count = self.call("count()", &format!("{to:#x}")).await?;
        // A block from before the pool answers with nothing.
        let count = if count == "0x" { 0 } else { small(&word(&count).context("count() is not a pool's")?)? };
        let next = |(at, deposit): (usize, &Deposited)| deposit.index == known + at as u64;
        ensure!(
            deposits.iter().enumerate().all(next) && known + deposits.len() as u64 == count,
            "the RPC left out a deposit"
        );
        Ok(deposits)
    }

    pub async fn events(&self, from: u64, to: u64) -> Result<Vec<Event>> {
        let logs = self.logs(&[ESCAPED, CUT, CANCELLED, SETTLED], from, to).await?;
        logs.iter()
            .map(|log| {
                let (kind, index) = (log.topics[0], small(log.topics.get(1).context("no index")?)?);
                Ok(match kind {
                    kind if kind == keccak(CUT.as_bytes()) => Event::Cut { index },
                    kind if kind == keccak(CANCELLED.as_bytes()) => {
                        let [_, most] = log.data[..].try_into()?;
                        Event::Cancelled { index, most: small(&most)? }
                    }
                    kind if kind == keccak(SETTLED.as_bytes()) => Event::Settled { index },
                    kind if kind == keccak(ESCAPED.as_bytes()) => {
                        let ([_, _, current, next], [_, due]) = (log.topics[..].try_into()?, log.data[..].try_into()?);
                        Event::Escaped { index, current: words(current), next: words(next), due: small(&due)? }
                    }
                    _ => bail!("a log that was not asked for"),
                })
            })
            .collect()
    }

    /// The sender's address, once `cast` is here and opens its keystore.
    pub async fn sender(&self, sender: &Sender) -> Result<String> {
        [&sender.keystore, &sender.password].into_iter().try_for_each(|file| private(file))?;
        let mut cast = tokio::process::Command::new("cast");
        cast.args(["wallet", "address", "--keystore"]).arg(&sender.keystore);
        let done = cast.arg("--password-file").arg(&sender.password).stdin(Stdio::null()).output().await;
        let done = done.context("cast, which sends the server's transactions")?;
        ensure!(done.status.success(), "cast does not open the sender's keystore");
        Ok(String::from_utf8(done.stdout)?.trim().to_string())
    }

    /// How many escapes the sender's ether answers at the present price of gas.
    pub async fn answers(&self, sender: &str) -> Result<u128> {
        let balance = wei(&self.rpc("eth_getBalance", json!([sender, "latest"])).await?)?;
        Ok(balance / (wei(&self.rpc("eth_gasPrice", json!([])).await?)?.max(1) * ANSWER))
    }

    /// Does one duty with `cast`, which reads the key from its keystore, and waits for the receipt.
    pub async fn send(&self, sender: &Sender, duty: &Duty) -> Result<()> {
        let (function, arguments) = match duty {
            Duty::Answer { index, secret } => {
                ("answer(uint256,bytes32)", vec![index.to_string(), hex(&bytes(*secret))])
            }
            Duty::Finish { index } => ("finish(uint256)", vec![index.to_string()]),
            Duty::Expire { index } => ("expire(uint256)", vec![index.to_string()]),
        };
        let mut cast = tokio::process::Command::new("cast");
        cast.args(["send", "--json", "--timeout", "60", "--keystore"]).arg(&sender.keystore);
        cast.arg("--password-file").arg(&sender.password);
        cast.arg(hex(&self.pool)).arg(function).args(arguments);
        cast.env("ETH_RPC_URL", &self.rpc).stdin(Stdio::null()).kill_on_drop(true);
        let done =
            tokio::time::timeout(Duration::from_secs(90), cast.output()).await.context("cast took too long")??;
        // With --json, cast may say what went wrong on either.
        let said = [&done.stderr[..], b" ", &done.stdout].concat();
        let said = String::from_utf8_lossy(&said).replace(&self.rpc, "<rpc>");
        let said: Vec<_> = said.split_whitespace().collect();
        ensure!(done.status.success(), "cast: {}", said.join(" ").chars().take(400).collect::<String>());
        let receipt: Value = serde_json::from_slice(&done.stdout)?;
        ensure!(receipt["status"] == "0x1", "transaction {} reverted", receipt["transactionHash"]);
        Ok(())
    }
}

fn wei(value: &Value) -> Result<u128> {
    let text = value.as_str().and_then(|text| text.strip_prefix("0x")).context("not an amount")?;
    Ok(u128::from_str_radix(text, 16)?)
}

fn word(value: &Value) -> Option<Word> {
    from_hex(value.as_str()?)?.try_into().ok()
}

fn quantity(value: &Value) -> Result<u64> {
    let text = value.as_str().and_then(|text| text.strip_prefix("0x")).context("not a quantity")?;
    Ok(u64::from_str_radix(text, 16)?)
}

/// A word as a number, if it fits.
fn small(word: &Word) -> Result<u64> {
    ensure!(word[..24].iter().all(|byte| *byte == 0), "a number past 64 bits");
    Ok(u64::from_be_bytes(word[24..].try_into().unwrap()))
}
