//! What the server reads from the chain besides the pool, and the transactions it owes it.

use crate::store::{Duty, Event};
use anyhow::{Context, Result, bail, ensure};
use credit_agent::{
    chain::{self, Address, Deposited, keccak, small},
    native::{Http, private},
};
use credit_host::{bytes, hex, words};
use serde_json::{Value, json};
use std::{ops::Deref, path::PathBuf, process::Stdio, time::Duration};

const ESCAPED: &str = "Escaped(uint256,bytes32,bytes32,uint64,uint48)";
const CUT: &str = "Cut(uint256,bytes32,uint64)";
const CANCELLED: &str = "Cancelled(uint256,bytes32,uint64)";
const SETTLED: &str = "Settled(uint256,address,uint64,uint64)";

/// The gas an answer takes, with room to spare.
const ANSWER: u128 = 200_000;

#[derive(Clone)]
pub struct Chain(chain::Chain<Http>);

impl Deref for Chain {
    type Target = chain::Chain<Http>;

    fn deref(&self) -> &Self::Target {
        &self.0
    }
}

/// The account that sends the server's transactions: an encrypted keystore and its password, both files.
#[derive(Clone, Debug, serde::Deserialize)]
pub struct Sender {
    pub keystore: PathBuf,
    pub password: PathBuf,
}

impl Chain {
    pub fn new(rpc: String, pool: Address) -> Result<Self> {
        Ok(Self(chain::Chain::new(Http::new()?, rpc, pool)))
    }

    /// The deposits in a range of blocks, after the first `known`. The pool's own count at the last block says whether
    /// the RPC left one out.
    pub async fn deposits(&self, known: u64, from: u64, to: u64) -> Result<Vec<Deposited>> {
        let deposits: Vec<_> = self.0.deposits(from, to).await?.into_iter().map(|(_, deposit)| deposit).collect();
        let next = |(at, deposit): (usize, &Deposited)| deposit.index == known + at as u64;
        ensure!(
            deposits.iter().enumerate().all(next) && known + deposits.len() as u64 == self.count(to).await?,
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
