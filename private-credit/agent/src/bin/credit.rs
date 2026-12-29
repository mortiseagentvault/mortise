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

#[cfg(target_arch = "wasm32")]
fn main() {}

#[cfg(not(target_arch = "wasm32"))]
#[tokio::main(flavor = "current_thread")]
async fn main() -> anyhow::Result<()> {
    use anyhow::{Context, bail};
    use credit_agent::{USAGE, native};
    use std::path::Path;

    let arguments: Vec<_> = std::env::args().skip(1).collect();
    let arguments: Vec<_> = arguments.iter().map(String::as_str).collect();
    let (config, words) = match &arguments[..] {
        ["seed", path] => return native::create_seed(Path::new(path)).with_context(|| path.to_string()),
        [config, words @ ..] if !words.is_empty() => (config, words),
        _ => bail!("credit seed <file>, or credit <config.json> {USAGE}"),
    };
    let config = std::fs::read(config).with_context(|| config.to_string())?;
    let mut agent = native::open(serde_json::from_slice(&config)?).await?;
    println!("{}", agent.act(words).await?);
    Ok(())
}
