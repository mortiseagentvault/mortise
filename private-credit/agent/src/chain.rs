//! The pool on chain, as an RPC tells it.

use crate::Web;
use anyhow::{Context, Error, Result, ensure};
use credit_host::{Hash, Pool, PublicKey, bytes, from_bytes, from_hex, hex, words};
use serde_json::{Value, json};
use sha3::{Digest, Keccak256};
use std::{fmt, time::Duration};

pub type Address = [u8; 20];
pub type Word = [u8; 32];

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
/// How long an RPC may take.
const LIMIT: Duration = Duration::from_secs(20);

pub struct Log {
    pub block: u64,
    pub topics: Vec<Word>,
    pub data: Vec<Word>,
}

/// What an RPC says is wrong with a call.
#[derive(Debug)]
struct Refused {
    why: String,
    status: u16,
}

impl fmt::Display for Refused {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        self.why.fmt(f)
    }
}

impl std::error::Error for Refused {}

/// Whether a call for logs may have failed because it spans too many blocks. RPCs word that each in its own way, but one
/// that is asked too often says so with a status.
pub fn too_long(error: &Error) -> bool {
    error.downcast_ref::<Refused>().is_some_and(|refused| refused.status != 429)
}

#[derive(Clone)]
pub struct Chain<W> {
    web: W,
    /// Holds the RPC provider's key, so it is in no message.
    pub rpc: String,
    pub pool: Address,
}

impl<W: Web> Chain<W> {
    pub fn new(web: W, rpc: String, pool: Address) -> Self {
        Self { web, rpc, pool }
    }

    pub async fn rpc(&self, method: &str, params: Value) -> Result<Value> {
        self.rpc_within(LIMIT, method, params).await
    }

    async fn rpc_within(&self, limit: Duration, method: &str, params: Value) -> Result<Value> {
        let body = json!({ "jsonrpc": "2.0", "id": 1, "method": method, "params": params }).to_string();
        let sent = self.web.post(&self.rpc, "application/json", body.into(), limit).await;
        let (status, answer) = sent.with_context(|| method.to_string())?;
        let refused = |why| Refused { why: format!("{method}: {why}"), status };
        let answer: Result<Value, _> = serde_json::from_slice(&answer);
        let mut answer = answer.map_err(|_| refused(format!("the RPC answered {status}")))?;
        if !answer["error"].is_null() {
            return Err(refused(answer["error"]["message"].to_string()).into());
        }
        Ok(answer["result"].take())
    }

    async fn call(&self, function: &str, arguments: &[u8], block: &str, limit: Duration) -> Result<Value> {
        let data = hex(&[&keccak(function.as_bytes())[..4], arguments].concat());
        self.rpc_within(limit, "eth_call", json!([{ "to": hex(&self.pool), "data": data }, block])).await
    }

    /// The most a note can still pay: a cap less for each escape from it that was cancelled.
    pub async fn most(&self, index: u64, limit: Duration) -> Result<u64> {
        let note = self.call("noteOf(uint256)", &number(index), "latest", limit).await?;
        let note = note.as_str().and_then(from_hex).filter(|note| note.len() == 5 * 32).context("not a note")?;
        small(note[96..128].try_into().expect("32 bytes"))
    }

    async fn read(&self, function: &str) -> Result<Word> {
        word(&self.call(function, &[], "latest", LIMIT).await?).with_context(|| format!("{function} is not a pool's"))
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

    /// How many notes the pool had at a block.
    pub async fn count(&self, block: u64) -> Result<u64> {
        let count = self.call("count()", &[], &format!("{block:#x}"), LIMIT).await?;
        // A block from before the pool answers with nothing.
        if count == "0x" { Ok(0) } else { small(&word(&count).context("count() is not a pool's")?) }
    }

    pub async fn logs(&self, events: &[&str], from: u64, to: u64) -> Result<Vec<Log>> {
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
                    block: quantity(&log["blockNumber"])?,
                    topics: topics.iter().map(|topic| word(topic).context("a topic")).collect::<Result<_>>()?,
                    data: data.chunks_exact(32).map(|chunk| chunk.try_into().unwrap()).collect(),
                })
            })
            .collect()
    }

    /// The deposits in a range of blocks, each with its own block. That none is left out is for the caller to see to.
    pub async fn deposits(&self, from: u64, to: u64) -> Result<Vec<(u64, Deposited)>> {
        let logs = self.logs(&[DEPOSITED], from, to).await?;
        logs.iter()
            .map(|log| {
                let ([_, index, owner], [start, amount, expiry]) =
                    (log.topics[..].try_into()?, log.data[..].try_into()?);
                let deposit = Deposited {
                    index: small(&index)?,
                    owner: words(owner),
                    start: words(start),
                    amount: small(&amount)?,
                    expiry: small(&expiry)?,
                };
                Ok((log.block, deposit))
            })
            .collect()
    }
}

pub fn word(value: &Value) -> Option<Word> {
    from_hex(value.as_str()?)?.try_into().ok()
}

pub fn quantity(value: &Value) -> Result<u64> {
    let text = value.as_str().and_then(|text| text.strip_prefix("0x")).context("not a quantity")?;
    Ok(u64::from_str_radix(text, 16)?)
}

/// A word as a number, if it fits.
pub fn small(word: &Word) -> Result<u64> {
    ensure!(word[..24].iter().all(|byte| *byte == 0), "a number past 64 bits");
    Ok(u64::from_be_bytes(word[24..].try_into().unwrap()))
}
