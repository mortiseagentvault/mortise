# Private credit

Prepaid AI credit for the agent of a vault. The vault deposits USDG once and the agent pays for many sessions with it.
What the agent shows the server for a session does not tell which deposit pays. The credit rests on hash functions: the
deposits' tree, the proof, and both of the server's signatures.

| | |
|---|---|
| Note | A deposit in [`MortiseCreditPool`](../src/MortiseCreditPool.sol). The vault owns it, and the pool pays it back to no other address. The vault's agent buys and closes notes through the Gate with [`CreditAdapter`](../src/adapters/CreditAdapter.sol), within the cap the owner gave it |
| State | What is left of a note, held by the agent and signed by the server. Each state has a one-time secret, and is spent once |
| Proof | A zero-knowledge proof in leanVM that some note of the pool, in a state the server signed, covers a session. It takes about 0.3 s on two cores and is about 274 KB. Every request is proven at the same shape and names the same cap and hour, so none stands out |
| Session | A key the server gives, good for an hour and for the pool's cap. The agent calls the models with it at the server's chat completions API. The server passes each call on, keeps neither prompt nor answer, and does not know whose note pays |
| Signatures | The server signs what is left twice: with leanSPHINCS, which the next proof checks, and with SLH-DSA-SHA2-128s (FIPS 205), which the pool checks if the vault leaves without the server |

The pool is live on Robinhood Chain at [`0xBf9D8893432b55744c4B5bd6447C76D421b7B8e7`](https://robinhoodchain.blockscout.com/address/0xBf9D8893432b55744c4B5bd6447C76D421b7B8e7),
and its server at `https://credit.mortiseagentvault.xyz`. A session costs at most 2 USDG, a note holds up to 25.

## A session

1. The agent proves that a note covers a session. The server checks the proof and accepts the state, once.
2. The agent shows the state's secret. The server now has evidence that the state was spent, and opens the session.
3. The agent calls the models with the session's key. Before a call goes out the server holds the most it can cost, so
   calls sent together cannot pass the cap. What a call did not cost comes back with its answer.
4. The agent ends the session, or lets it run out. Once its calls are over the server adds the fee, rounds the cost up
   to a cent, and signs what is left. The note is then good for the next session.
5. The agent checks both signatures and the cost, and holds the new state.

## Leaving

With the server: the agent asks to close the note, the server signs what is left, and the vault takes it from the pool.
A closing names its note, so an agent leaves some hours between the last session and it.

Without it: the vault opens its latest state at the pool, and is paid after the pool's window. In that window the
server can answer with a secret it was shown. The secret of a later state cancels the escape, and the secret of the
same state takes one session's cap off the payout. What a cancelled escape cost stays off whatever the note pays later:
the server closes such a note only once less than that is left of it.

## Layout

| | |
|---|---|
| `rules` | What a spend proves: every hash and every rule |
| `program` | The leanVM program that checks the rules, built into `elf/program.elf` by `build.sh` |
| `host` | The proof, the pool's tree and a note's states, shared by both sides |
| `agent` | The agent that holds a vault's notes, makes the proofs and checks what the server signs: the program `credit`, and `credit.wasm`, the same code as a WebAssembly module |
| `server` | `creditd`, the pool's server |

## Running

The proofs need leanVM, which `../policy-vaults/setup-leanvm.sh` puts in place, and Rust 1.97.0. The server's tests run
against a pool on a local chain with the code USDG and the SLH-DSA verifier have on Robinhood Chain. They need Foundry,
and `forge build` at the repository's root.

```sh
. ../policy-vaults/env.sh
(cd host && cargo test --release)
(cd server && cargo test --release)
```

An agent needs none of this. The SDK's [`credit`](../sdk#private-ai-credit) and the
[MCP server](../mcp#private-ai-credit) carry `credit.wasm`, which runs wherever Node does. `agent/build-wasm.sh` builds
it from these sources at one fixed place and checks that it is the file whose hash `agent/credit.wasm.sha256` holds. For
a machine without vector instructions of its own, `agent/leanvm-simd128.patch` gives leanVM those of WebAssembly: a
proof takes about 7 s of one core instead of 15. The module asks its host for four things: to post to the server or the
RPC, the time, randomness, and to keep its state. The agent's tests run on it with
`CREDIT_AGENT=$PWD/../sdk/test/creditAgent.ts cargo test --release --test agent` in `server`.

`creditd keygen <seed file>` makes the server's keys and prints the two the pool's constructor takes.
`creditd serve <config.json>` runs the server. Its config names the files of its secrets and holds none:

```json
{
  "listen": "127.0.0.1:8790",
  "pool": "0x…",
  "fromBlock": 147000000,
  "store": "/var/lib/creditd/credit.db",
  "seed": "/etc/creditd/seed",
  "rpc": "/etc/creditd/rpc",
  "providers": [
    { "name": "one", "kind": "generations", "url": "https://…/v1", "key": "/etc/creditd/provider", "models": ["openai/gpt-4o-mini"] },
    { "name": "other", "kind": "requests", "url": "https://…/v1", "key": "/etc/creditd/provider-open", "models": ["z-ai/glm-5.3-uncensored"] }
  ],
  "guard": { "models": ["z-ai/glm-5.3-uncensored"], "words": "/etc/creditd/guard.json" },
  "sender": { "keystore": "/etc/creditd/sender.json", "password": "/etc/creditd/sender.pass" },
  "fee": 6
}
```

`providers` are the model providers' chat completions APIs, each with its name, which no caller is told, a file that
holds the server's own key there and the models sessions may call. `kind` is how one tells prices and costs:
`generations` prices a token, takes a limit on the price with a call, and tells what a call cost at `/generation`;
`requests` prices a million tokens and each route to a model, and tells it at `/usage/requests`. `guard` names the
models whose calls are looked at first, and a file with the words that is done by: `{"minors": […], "ages": […],
"sexual": […]}`, where a word that ends in `*` stands for all that begin so. A model its provider lists as uncensored is
not offered without it, and the server does not start when the guard names a model that no provider has.

`fromBlock` is a block no later than the pool's own. The server refuses to start when its keys are not the pool's, a
secret's file can be read by others, `cast` is missing, or the sender has ether for fewer than ten answers to escapes.
`fee` is what a session pays on top of what its calls cost, in percent, since a provider may take a part of each payment
to it. The calls may cost what the cap leaves room for: 1.88 USD at a cap of 2 and a fee of 6. A session keeps the fee
it began with. The pool's cap must be a whole number of cents, and cannot be changed once the pool is there. Three
things are its operator's to see to:

- The server's RPC must serve the pool's state at past blocks: that is how a deposit it leaves out is noticed.
  The server looks at the chain every `poll` seconds, 20 unless the config says otherwise. A deposit counts once its
  block is final on Ethereum, about 17 minutes later on Robinhood Chain.
- The server speaks plain HTTP, to 256 callers and as many calls to models at once, for a proxy in front of it that does
  TLS, limits callers and takes in a call whole before it passes it on. The server may have a thousand files open.
  [`front/`](front) is that proxy: nginx as the service `creditd-front`, reached through a Cloudflare Tunnel with
  post-quantum key exchange, the service `creditd-tunnel`. nginx passes to `creditd` what a call says and the key it is
  made with, and nothing that tells who made it. Cloudflare gives up on an answer that does not begin within about two
  minutes, so ask for a stream where one may take longer, and do not have a client repeat a call by itself: the first
  one is paid for.
- What calls cost past the cap, or never tell, is the server's loss. While it lost `mostLost` in a day it accepts no
  more requests. Open sessions, settling, closing and escaping go on. `mostLost` is in millionths of a dollar, and
  20000000, or 20 USDG, unless the config says otherwise.

Without a provider the server starts all the same, offers its models once it can read their prices, and does all else.
Told to stop, it takes no more calls and waits up to 75 seconds for those under way. What the others cost it asks for
after it is started again.

### The pool and its server on Robinhood Chain

`script/CreditDeploy.s.sol` deploys the pool and its adapter: a cap of 2 USDG a session, 25 USDG a note, notes that live
30 days, and a window of 7 days, which is longer than the four days for which the chain's sequencer can keep a
transaction out: an answer it holds back can still be sent through Ethereum in time. A note opens sessions in about its
first 23 days. Close it, or escape from it, before its 30 days are over: the pool then gives what is left of it to the
server.

```sh
CREDIT_SIGNING_KEY=<key> CREDIT_PROOF_KEY=<key> CREDIT_SERVER=<the vault that receives what notes spend> \
  forge script script/CreditDeploy.s.sol --rpc-url <rpc-url> --broadcast
```

[`creditd.service`](creditd.service) runs the server under systemd as a user of its own, `creditd`, with its store in
`/var/lib/creditd`. `creditd` and Foundry's `cast` go into `/opt/creditd`, which root owns. The config and the files of
its secrets go into `/etc/creditd`, which only that user can open. Back up the seed once, and the store as long as notes
are out, with SQLite's own `.backup`, since a copy of the file alone misses the latest writes. The store holds every
state that was spent, so do not serve from a copy older than the last session or closing.

### Calls to the models

`POST /v1/chat/completions` takes text and function tools, streamed or whole, for the models in the config. It refuses
what costs an amount no one can work out before the call: searches, images, files, other models to fall back on. A call
that does not say `max_tokens` gets 4096. It goes out from the server's own account to a model provider, which is told
to pass it only to inference providers that keep nothing of it, and refuses it if there is none.

Models that `/v1/models` marks as `guarded` are open weights that were made not to refuse. They are for adults, and for
lawful work that stock models turn down, such as security research. A call to one is refused when its words read as
sexualizing children, before it is sent. The server keeps nothing of it.

A call is up to 1 MiB. A session has up to 16 under way, and up to 64 whose cost is not told yet. A caller that does not
read its answer for 20 seconds is cut off, and pays for the call all the same. One that is refused costs nothing, and
one that fails without an answer what the provider says it did.

An answer that breaks off may not tell what it cost. The server then asks the provider for it, and signs the session
once it is told, or after an hour at most. What was not told by then is the server's loss. A call that failed before its
answer began cost nothing if the provider does not know it ten minutes later, and so did one to a provider of
`generations` whose answer came to its end. The agent did not hear of a cost told so, and `settle` may tell of it as
more than was seen. A model whose call cost more than was worked out is not offered for a day.

What a model says is passed on as it is, and besides that what the chat completions API has: the tokens it used, what it
cost, and what went wrong.

`GET /v1/models` lists the models and their prices, and `GET /v1/key` tells what a session has left.

`credit` prints the calls the vault makes, both as the adapter takes them and as the pool does, and does the rest with
the server:

```sh
credit seed /etc/agent/credit.seed
credit config.json deposit 25000000   # the call that buys a 25 USDG note
credit config.json session            # {"note":0,"url":"https://…/v1","key":"sk-mortise-…","ends":…,"limit":1880000}
credit config.json end 0 734200       # what the answers said they cost, in millionths
credit config.json settle 0           # takes the server's signature of what is left
credit config.json close 0            # the call that closes the note at what is left
credit config.json escape 0           # the call that leaves without the server
credit config.json recover            # finds every note again from the seed
```

### Using the live pool

With Node, use the [SDK or the MCP server](#running). What follows is for the program `credit`, which `cargo build
--release` makes in `agent`.

The vault's owner allows the agent to use the pool. These are owner commands to the Gate,
`0x5713DF62cFa2dACe935fc207543817dd6348b567`, and the SDK has each of them under `gate`:

```
setAgent(<agent>, <until>)
setAdapterAccess(<agent>, 0xCb8Edf7506D51c80A49F55738EeE19c44f37c245, true)
setMarket(0xCb8Edf7506D51c80A49F55738EeE19c44f37c245, 0x000000000000000000000000Bf9D8893432b55744c4B5bd6447C76D421b7B8e7, true)
setCap(<agent>, 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168, 25000000, 86400)
```

The last one is what the agent may spend in a day, here 25 USDG. The agent's config:

```json
{
  "server": "https://credit.mortiseagentvault.xyz",
  "pool": "0xBf9D8893432b55744c4B5bd6447C76D421b7B8e7",
  "vault": "<vault>",
  "fromBlock": 148319439,
  "rpc": "/etc/agent/rpc",
  "seed": "/etc/agent/credit.seed",
  "state": "/etc/agent/credit.state",
  "fee": 6
}
```

`seed` is the file `credit seed` makes. `rpc` is a file with the URL of an RPC, for which the chain's
public one, `https://rpc.mainnet.chain.robinhood.com`, will do. Only the agent's own user may read either.

`deposit` and `close` print a call as `call.adapter`. The agent sends it to the Gate:
`execute(<vault>, [(0xCb8Edf7506D51c80A49F55738EeE19c44f37c245, <call.adapter>)])`. Once the deposit is final on Ethereum
the agent can open a session, and any client of the chat completions API works with what `credit config.json session`
prints:

```python
import json, subprocess
from openai import OpenAI

session = json.loads(subprocess.check_output(["credit", "config.json", "session"]))
client = OpenAI(base_url=session["url"], api_key=session["key"], max_retries=0)
stream = client.chat.completions.create(
    model="openai/gpt-4o-mini", messages=[{"role": "user", "content": "Hello"}], stream=True)
for part in stream:
    if part.choices:
        print(part.choices[0].delta.content or "", end="")
```

The agent's state file holds the server's signatures. Back it up with the seed after every `settle`: from both, a note
can be left without the server. An escape from an older state costs a cap, so `escape` first asks the server, if it
still answers, for what it signed since. The agent takes a charge from the server only with evidence that the server
has the secret of the session it is for, so one that refused a session cannot charge for it.

When the state is lost, `recover` finds the notes from the seed. One the server does not answer for is held as unsure:
it can still be escaped from, as it was deposited, and asked for again. How far a note found this way was spent rests on
the server's word, so compare its `sessions` with your own records, which `settle` tells each time. If an escape from it
is cancelled there is a later state, and `escape` does not give the same call again unless told to with `insist`.
