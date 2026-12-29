//! The agent the tests drive: the crate's own or, with CREDIT_AGENT in the environment, a program that hosts its
//! WebAssembly module. The program is given the config, then the words of a call and the time to go by, each a line of
//! JSON, and answers each with a line: `{"done": …}` or `{"error": …}`.

use anyhow::{Result, bail};
use credit_agent::native::{Files, open};
use serde_json::{Value, json};
use std::{
    io::{BufRead, BufReader, Write},
    process::{Child, ChildStdin, ChildStdout, Command, Stdio},
};
use tokio::task::block_in_place;

pub enum Agent {
    Here(Box<credit_agent::Agent<Files>>),
    There(Program),
}

pub struct Program {
    child: Child,
    input: Option<ChildStdin>,
    output: BufReader<ChildStdout>,
}

impl Program {
    fn ask(&mut self, line: &Value) -> Result<Value> {
        let mut said = String::new();
        block_in_place(|| {
            writeln!(self.input.as_mut().unwrap(), "{line}")?;
            self.output.read_line(&mut said)
        })?;
        let mut said: Value = serde_json::from_str(&said)?;
        if let Some(error) = said["error"].as_str() {
            bail!("{error}");
        }
        Ok(said["done"].take())
    }
}

impl Drop for Program {
    fn drop(&mut self) {
        // It ends with its input, and lets go of the notes.
        self.input.take();
        _ = self.child.wait();
    }
}

impl Agent {
    pub fn elsewhere() -> bool {
        std::env::var_os("CREDIT_AGENT").is_some()
    }

    pub async fn open(config: Value) -> Result<Self> {
        let Some(program) = std::env::var_os("CREDIT_AGENT") else {
            return Ok(Self::Here(Box::new(open(serde_json::from_value(config)?).await?)));
        };
        let mut child = Command::new("node").arg(program).stdin(Stdio::piped()).stdout(Stdio::piped()).spawn()?;
        let (input, output) = (child.stdin.take(), BufReader::new(child.stdout.take().unwrap()));
        let mut program = Program { child, input, output };
        program.ask(&config)?;
        Ok(Self::There(program))
    }

    async fn act(&mut self, words: &[&str], now: u64) -> Result<Value> {
        match self {
            Self::Here(agent) if words == ["session"] => agent.session(now).await,
            Self::Here(agent) => agent.act(words).await,
            Self::There(program) => program.ask(&json!({ "words": words, "now": now * 1000 })),
        }
    }

    pub async fn session(&mut self, now: u64) -> Result<Value> {
        self.act(&["session"], now).await
    }

    pub async fn deposit(&mut self, amount: u64) -> Result<Value> {
        self.act(&["deposit", &amount.to_string()], private_credit::service::now()).await
    }

    pub async fn end(&mut self, note: u64, seen: u64) -> Result<Value> {
        self.act(&["end", &note.to_string(), &seen.to_string()], private_credit::service::now()).await
    }

    pub async fn settle(&mut self, only: Option<u64>) -> Result<Value> {
        let note = only.map(|note| note.to_string());
        let words: Vec<_> = ["settle"].into_iter().chain(note.as_deref()).collect();
        self.act(&words, private_credit::service::now()).await
    }

    pub async fn close(&mut self, note: u64) -> Result<Value> {
        self.act(&["close", &note.to_string()], private_credit::service::now()).await
    }

    pub async fn escape(&mut self, note: u64, insist: bool) -> Result<Value> {
        let note = note.to_string();
        let words = ["escape", &note, "insist"];
        self.act(&words[..if insist { 3 } else { 2 }], private_credit::service::now()).await
    }

    pub async fn recover(&mut self) -> Result<Value> {
        self.act(&["recover"], private_credit::service::now()).await
    }

    /// The notes, after a look at the chain.
    pub async fn look(&mut self) -> Result<Value> {
        self.act(&["notes"], private_credit::service::now()).await
    }

    /// The notes as the agent holds them, without a look at the chain where that can be had.
    pub fn notes(&mut self) -> Value {
        match self {
            Self::Here(agent) => agent.notes(),
            Self::There(program) => program.ask(&json!({ "words": ["notes"] })).unwrap(),
        }
    }
}
