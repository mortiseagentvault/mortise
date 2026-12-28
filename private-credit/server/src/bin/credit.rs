//! The agent of a vault's private credit. Every answer is one JSON value. Amounts are in millionths of a dollar.
//!
//! credit seed <file>                      makes the seed of a vault's notes
//! credit <config.json> deposit <amount>   the vault's call that buys a note
//! credit <config.json> session            opens a session and prints its key, and where to call the models with it
//! credit <config.json> end <note> <seen>  ends it, at what its calls said they cost
//! credit <config.json> settle [note]      takes the server's signature of a session that ended, or of all
//! credit <config.json> close <note>       the vault's call that closes a note at what is left
//! credit <config.json> escape <note>      the vault's call that leaves without the server; with `insist` after it, also
//!                                         from a state that an escape was cancelled from
//! credit <config.json> notes              what the vault holds
//! credit <config.json> recover            finds the notes again from the seed

use anyhow::{Context, Result, bail};
use private_credit::{
    agent::{Agent, Settings, create_seed},
    service::now,
};
use std::path::Path;

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<()> {
    let arguments: Vec<_> = std::env::args().skip(1).collect();
    let arguments: Vec<_> = arguments.iter().map(String::as_str).collect();
    let (config, act) = match &arguments[..] {
        ["seed", path] => return create_seed(Path::new(path)).with_context(|| path.to_string()),
        [config, act @ ..] if !act.is_empty() => (config, act),
        _ => bail!("credit seed <file> | credit <config.json> deposit|session|end|settle|close|escape|notes|recover"),
    };
    let settings: Settings = serde_json::from_slice(&std::fs::read(config).with_context(|| config.to_string())?)?;
    let mut agent = Agent::open(settings).await?;
    let answer = match act {
        ["deposit", amount] => agent.deposit(amount.parse()?).await?,
        ["session"] => agent.session(now()).await?,
        ["end", note, seen] => agent.end(note.parse()?, seen.parse()?).await?,
        ["settle"] => agent.settle(None).await?,
        ["settle", note] => agent.settle(Some(note.parse()?)).await?,
        ["close", note] => agent.close(note.parse()?).await?,
        ["escape", note] => agent.escape(note.parse()?, false).await?,
        ["escape", note, "insist"] => agent.escape(note.parse()?, true).await?,
        ["notes"] => {
            agent.sync().await?;
            agent.notes()
        }
        ["recover"] => agent.recover().await?,
        _ => bail!("no such call: {}", act.join(" ")),
    };
    println!("{answer}");
    Ok(())
}
