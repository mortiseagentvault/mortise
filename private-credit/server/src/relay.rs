//! A session's calls to the models. Each is paid for out of the session before it is sent, at the most it can cost, and
//! what it did not cost comes back once its answer tells.

use crate::{
    provider::Call,
    service::{Service, lock, now},
    store::{Held, Spend, Store, Untold},
};
use anyhow::Result;
use axum::body::Bytes;
use credit_agent::terms::allowance;
use credit_host::Hash;
use reqwest::{StatusCode, header::CONTENT_TYPE};
use std::{io, sync::Arc, time::Duration};
use tokio::{
    sync::{OwnedSemaphorePermit, mpsc, oneshot},
    task::JoinSet,
    time::timeout,
};

/// The most calls the server has under way, and the most of them that are one session's.
pub const PLACES: usize = 256;
pub const CALLS: usize = 16;
/// The most calls a session has whose cost was not told yet, those under way included.
const UNPAID: u64 = 64;
/// A call that its provider knows nothing of this long after cost nothing, in seconds, if it failed before its answer began.
/// So did one whose answer came to its end, where the provider names calls: it books them within half a minute. One that
/// was cut off may run on there and be booked later. Its cost, or one that cannot be asked for, is given up after an hour.
pub const UNKNOWN: u64 = 600;
pub const GIVEN_UP: u64 = 3600;
/// How many calls the provider is asked about at once.
const ASKED: usize = 16;
/// How many parts of an answer wait for its caller, and how long. One further behind is cut off, and its call runs on.
const PARTS: usize = 32;
const PATIENCE: Duration = Duration::from_secs(20);

type Part = Result<Bytes, io::Error>;

/// Why a call is not made.
#[derive(Debug)]
pub struct Refused {
    pub status: StatusCode,
    pub why: String,
}

/// A model's answer as it comes in.
#[derive(Debug)]
pub struct Answer {
    pub kind: &'static str,
    pub body: mpsc::Receiver<Part>,
}

pub fn refused(status: StatusCode, why: impl Into<String>) -> Refused {
    Refused { status, why: why.into() }
}

fn failed(error: &anyhow::Error) -> Refused {
    eprintln!("a call to a model: {error:#}");
    refused(StatusCode::INTERNAL_SERVER_ERROR, "the server failed")
}

/// A place among the calls. It is a session's from before its caller has said what it wants until the call is over and
/// the caller gone.
pub struct Place {
    service: Arc<Service>,
    key: String,
    nullifier: Hash,
    _place: OwnedSemaphorePermit,
}

impl Drop for Place {
    fn drop(&mut self) {
        let mut taken = lock(&self.service.taken);
        let left = taken.get(&self.nullifier).map_or(0, |taken| taken - 1);
        if left == 0 {
            taken.remove(&self.nullifier)
        } else {
            taken.insert(self.nullifier, left)
        };
    }
}

/// A call that is not paid for. Dropped so, its cost was not told.
struct Unpaid {
    service: Arc<Service>,
    call: Option<i64>,
    /// Its answer came to its end.
    whole: bool,
}

impl Drop for Unpaid {
    fn drop(&mut self) {
        if let Some(Err(error)) = self.call.map(|call| lock(&self.service.store).untold(Some(call), now(), self.whole))
        {
            eprintln!("a call without a cost: {error:#}");
        }
    }
}

/// The session a key is for, while it runs.
fn running(store: &Store, key: &str) -> Result<Spend, Refused> {
    let spend = store.session_of(key).map_err(|error| failed(&error))?;
    let running = spend.filter(|spend| now() < spend.ends && !spend.named);
    running.ok_or_else(|| refused(StatusCode::UNAUTHORIZED, "no session runs on this key"))
}

impl Service {
    /// What a session's calls may still cost, and what they hold.
    pub fn left(&self, key: &str) -> Result<(Spend, u64, Held), Refused> {
        let store = lock(&self.store);
        let spend = running(&store, key)?;
        let held = store.held(&spend.nullifier).map_err(|error| failed(&error))?;
        let left = allowance(self.pool.cap, spend.fee).saturating_sub(spend.usage + held.most);
        Ok((spend, left, held))
    }

    /// Takes a place for a call on a session's key.
    pub fn enter(self: &Arc<Self>, key: &str) -> Result<Arc<Place>, Refused> {
        let nullifier = running(&lock(&self.store), key)?.nullifier;
        let mut taken = lock(&self.taken);
        let calls = taken.get(&nullifier).copied().unwrap_or_default();
        if calls >= CALLS {
            return Err(refused(StatusCode::TOO_MANY_REQUESTS, format!("{CALLS} calls are under way")));
        }
        let place = self.places.clone().try_acquire_owned();
        let place = place.map_err(|_| refused(StatusCode::SERVICE_UNAVAILABLE, "the server is busy"))?;
        taken.insert(nullifier, calls + 1);
        Ok(Arc::new(Place { service: self.clone(), key: key.into(), nullifier, _place: place }))
    }

    /// Waits until no call is under way, and lets none in from then on.
    pub async fn quiet(&self) {
        self.places.acquire_many(PLACES as u32).await.expect("never closed").forget();
    }

    fn hold(self: &Arc<Self>, key: &str, most: u64) -> Result<Unpaid, Refused> {
        // Held from the look at the session to the end, which another call or the session's end would change.
        let mut store = lock(&self.store);
        let spend = running(&store, key)?;
        let room = allowance(self.pool.cap, spend.fee);
        if store.held(&spend.nullifier).map_err(|error| failed(&error))?.calls >= UNPAID {
            return Err(refused(StatusCode::TOO_MANY_REQUESTS, format!("{UNPAID} calls wait for their cost")));
        }
        if let call @ Some(_) = store.hold(&spend.nullifier, most, room).map_err(|error| failed(&error))? {
            return Ok(Unpaid { service: self.clone(), call, whole: false });
        }
        let held = store.held(&spend.nullifier).map_err(|error| failed(&error))?.most;
        let why = format!(
            "the call may cost {most} millionths of a dollar and the session has {} left, with {held} held by other calls: \
             lower max_tokens",
            room.saturating_sub(spend.usage + held)
        );
        Err(refused(StatusCode::PAYMENT_REQUIRED, why))
    }

    /// Makes a call.
    pub async fn call(self: &Arc<Self>, place: &Arc<Place>, body: impl Into<Bytes>) -> Result<Answer, Refused> {
        let (head, answer) = oneshot::channel();
        // It runs to its end even if the caller hangs up, since the provider charges for it all the same.
        let (service, place, body) = (self.clone(), place.clone(), body.into());
        tokio::spawn(async move {
            let last = match service.admit(&place, body).await {
                // It was not sent yet, and nobody waits for it.
                Ok((call, mut unpaid)) if head.is_closed() => {
                    service.pay(&call, &mut unpaid, 0);
                    None
                }
                Ok((call, unpaid)) => service.carry(&call, unpaid, head).await,
                Err(refused) => {
                    _ = head.send(Err(refused));
                    None
                }
            };
            if let Err(error) = service.finish(&place.nullifier).await {
                eprintln!("finishing a session: {error:#}");
            }
            // The answer ends only now, so that a caller that has it whole finds its session up to date.
            drop((last, place));
        });
        answer.await.unwrap_or_else(|_| Err(refused(StatusCode::BAD_GATEWAY, "the server failed")))
    }

    /// Reads a call, and has its session hold the most it can cost. A call takes many times its size once it is read, and
    /// a long one takes a while to look through, so few are at once, whether their callers wait or not.
    async fn admit(self: &Arc<Self>, place: &Place, body: Bytes) -> Result<(Call, Unpaid), Refused> {
        let reading = self.reading.clone().acquire_owned().await.expect("never closed");
        let (service, key) = (self.clone(), place.key.clone());
        let admitted = tokio::task::spawn_blocking(move || {
            let _reading = reading;
            let call = service.provider.take(&body).map_err(|why| refused(StatusCode::BAD_REQUEST, why))?;
            let mut unpaid = service.hold(&key, call.most)?;
            if service.provider.lets(&call) {
                return Ok((call, unpaid));
            }
            service.pay(&call, &mut unpaid, 0);
            eprintln!("the guard refused a call");
            let why = "this model's guard refused the call: it reads as sexualizing children";
            Err(refused(StatusCode::FORBIDDEN, why))
        });
        admitted.await.map_err(|error| failed(&error.into()))?
    }

    /// Sends a call, passes its answer on, and has the session pay what it cost. Returns what keeps the answer open.
    async fn carry(
        &self,
        call: &Call,
        mut unpaid: Unpaid,
        head: oneshot::Sender<Result<Answer, Refused>>,
    ) -> Option<mpsc::OwnedPermit<Part>> {
        let mut answer = match self.provider.send(call).await {
            Ok(answer) => answer,
            Err(error) => {
                eprintln!("a call to the provider: {error}");
                if error.is_connect() {
                    self.pay(call, &mut unpaid, 0);
                }
                _ = head.send(Err(refused(StatusCode::BAD_GATEWAY, "the model provider did not answer")));
                return None;
            }
        };
        let name = self.provider.name(call, &answer);
        // Kept at once, so that the cost can be asked for even after a crash.
        name.iter().for_each(|name| self.name(&unpaid, name));
        let status = answer.status();
        if !status.is_success() {
            // One the provider failed on, or that took too long, may have cost something. It is asked if it gave the call a
            // name. One without a name cost nothing, unless what is in front of the provider gave up on it: it may run on
            // there.
            let runs_on = matches!(status.as_u16(), 504 | 520 | 524);
            let failed = status.is_server_error() || status == StatusCode::REQUEST_TIMEOUT;
            if !failed || (name.is_none() && !runs_on) {
                self.pay(call, &mut unpaid, 0);
            }
            let text = answer.text().await;
            unpaid.whole = text.is_ok();
            _ = head.send(Err(self.told(call, status, &text.unwrap_or_default())));
            return None;
        }
        // An error may come whole where a stream was asked for.
        let kind = answer.headers().get(CONTENT_TYPE).and_then(|kind| kind.to_str().ok());
        let stream = call.stream && kind.is_some_and(|kind| !kind.contains("json"));
        let kind = if stream { "text/event-stream" } else { "application/json" };
        let (send, body) = mpsc::channel(PARTS + 1);
        // A place kept for the last word, so that a caller learns of an answer cut short however far behind it is.
        let mut last = send.clone().try_reserve_owned().ok();
        let mut cut = || _ = last.take().map(|last| last.send(Err(io::ErrorKind::ConnectionReset.into())));
        _ = head.send(Ok(Answer { kind, body }));
        let (mut told, mut caller) = (self.provider.told(call, stream), Some(send));
        loop {
            let (part, over) = match answer.chunk().await {
                Ok(Some(part)) => (told.take(&part), false),
                Ok(None) => {
                    let last = told.end();
                    // One that names every request does not tell so that a call it answered cost nothing.
                    unpaid.whole = self.provider.names_calls(call) || (told.failed && !told.answered);
                    (last, true)
                }
                Err(error) => {
                    eprintln!("an answer of the provider: {}", error.without_url());
                    cut();
                    break;
                }
            };
            if let Some(send) = caller.as_ref().filter(|_| !part.is_empty())
                && timeout(PATIENCE, send.send(Ok(part.into()))).await.is_err()
            {
                cut();
                caller = None;
            }
            if over {
                break;
            }
        }
        let names_calls = self.provider.names_calls(call);
        // One that says so with an error may not have reckoned it yet.
        let cost = told.cost.filter(|cost| *cost > 0 || !told.failed || names_calls);
        match (cost, told.id) {
            (Some(cost), _) => self.pay(call, &mut unpaid, cost),
            _ if !names_calls => {}
            (None, Some(id)) if name.is_none() => self.name(&unpaid, &id),
            (None, None) if name.is_none() && told.failed => self.pay(call, &mut unpaid, 0),
            _ => {}
        }
        last
    }

    /// What a caller is told of the provider's refusal. What concerns the server's own account stays here.
    fn told(&self, call: &Call, status: StatusCode, text: &str) -> Refused {
        let said: serde_json::Value = serde_json::from_str(text).unwrap_or_default();
        let why = self.provider.plain(call, &said["error"]["message"]);
        match status.as_u16() {
            400 | 404 | 408 | 413 | 422 | 429 => refused(status, format!("the model provider: {why}")),
            _ => {
                eprintln!("the provider of {} answered {status}: {why}", call.model);
                refused(StatusCode::BAD_GATEWAY, "the model provider failed")
            }
        }
    }

    fn name(&self, unpaid: &Unpaid, name: &str) {
        if let Some(Err(error)) = unpaid.call.map(|call| lock(&self.store).named(call, name)) {
            eprintln!("naming a call: {error:#}");
        }
    }

    fn pay(&self, call: &Call, unpaid: &mut Unpaid, cost: u64) {
        if cost > call.most {
            // What is worked out for the next would be wrong too.
            eprintln!("a call to {} cost {cost} where {} was the most: it is offered no more", call.model, call.most);
            self.provider.withdraw(&call.model);
        }
        match unpaid.call.map(|call| lock(&self.store).paid(call, cost)) {
            Some(Err(error)) => eprintln!("paying for a call: {error:#}"),
            _ => unpaid.call = None,
        }
    }

    /// Asks the provider what the calls cost that broke off before they told, and has their sessions pay it.
    pub async fn ask(self: &Arc<Self>) -> Result<()> {
        let calls = lock(&self.store).asked()?;
        for some in calls.chunks(ASKED) {
            let mut asking = JoinSet::new();
            for Untold { call, name, over, whole } in some.iter().cloned() {
                let service = self.clone();
                asking.spawn(async move {
                    let cost = match service.provider.cost_of(&name).await? {
                        None if whole && now() >= over + UNKNOWN => 0,
                        None => return Ok(()),
                        Some(cost) => cost,
                    };
                    lock(&service.store).paid(call, cost)
                });
            }
            while let Some(asked) = asking.join_next().await {
                if let Err(error) = asked? {
                    eprintln!("the cost of a call: {error:#}");
                }
            }
        }
        Ok(())
    }
}
