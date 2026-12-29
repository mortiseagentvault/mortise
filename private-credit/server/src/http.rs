//! The server's calls. Secrets come in bodies, never in a path, and no call is logged.

use crate::{
    provider::ANSWER,
    relay::{Refused, refused},
    service::{Failure, Service},
    store::{Declined, Spend, Stage},
};
use axum::{
    Extension, Json, Router,
    body::{self, Body, Bytes},
    extract::{DefaultBodyLimit, Request, State},
    http::{HeaderMap, StatusCode, header},
    middleware::{Next, from_fn},
    response::{IntoResponse, Response},
    routing::{get, post},
};
use credit_agent::terms::allowance;
use credit_host::{CLOSE, Hash, Public, REQUEST, bytes, from_bytes, from_hex, hex, to_bytes, words};
use hyper::server::conn::http1;
use hyper_util::{
    rt::{TokioIo, TokioTimer},
    service::TowerToHyperService,
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::{
    net::TcpListener,
    sync::{OwnedSemaphorePermit, Semaphore},
    time::timeout,
};

type App = State<Arc<Service>>;

/// How many callers are heard at once, how long one has to say what it wants, how long an answer may take, and how long
/// a model's may. Silent callers must not use up the files the server needs to reach the chain.
const CALLERS: usize = 256;
const HEAD: Duration = Duration::from_secs(10);
const CALL: Duration = Duration::from_secs(60);
const MODEL: Duration = Duration::from_secs(1800);

/// A caller's place. One that calls a model gives it back for a place among those calls, which take long.
type Caller = Arc<Mutex<Option<OwnedSemaphorePermit>>>;

/// Answers calls, one a connection. A caller that is silent or slow loses its place in time.
pub async fn serve(listener: TcpListener, service: Arc<Service>) {
    let (places, router) = (Arc::new(Semaphore::new(CALLERS)), router(service));
    loop {
        let place = places.clone().acquire_owned().await.expect("never closed");
        let Ok((stream, _)) = listener.accept().await else {
            // Out of files, most likely. Some are given back soon.
            tokio::time::sleep(Duration::from_secs(1)).await;
            continue;
        };
        let place: Caller = Arc::new(Mutex::new(Some(place)));
        let router = router.clone().layer(Extension(place.clone()));
        let connection = http1::Builder::new()
            .timer(TokioTimer::new())
            .header_read_timeout(HEAD)
            .keep_alive(false)
            .serve_connection(TokioIo::new(stream), TowerToHyperService::new(router));
        tokio::spawn(async move {
            _ = timeout(MODEL, connection).await;
            drop(place);
        });
    }
}

/// A proof is 274 KB at the rate every spend is proven at. A call to a model may be longer.
const MOST: usize = 512 * 1024;
const MOST_CALL: usize = 1024 * 1024;

pub fn router(service: Arc<Service>) -> Router {
    Router::new()
        .route("/v1/pool", get(pool))
        .route("/v1/spend", post(spend))
        .route("/v1/session", post(session))
        .route("/v1/session/end", post(end))
        .route("/v1/status", post(status))
        .route("/v1/models", get(models))
        .route("/v1/key", get(key))
        .layer(DefaultBodyLimit::max(MOST))
        .layer(from_fn(in_time))
        .route("/v1/chat/completions", post(chat))
        .with_state(service)
}

async fn in_time(request: Request, next: Next) -> Response {
    timeout(CALL, next.run(request)).await.unwrap_or_else(|_| StatusCode::REQUEST_TIMEOUT.into_response())
}

/// In the form the models' own clients read.
impl IntoResponse for Refused {
    fn into_response(self) -> Response {
        let error = json!({ "message": self.why, "code": self.status.as_u16() });
        (self.status, Json(json!({ "error": error }))).into_response()
    }
}

impl IntoResponse for Failure {
    fn into_response(self) -> Response {
        let (status, error) = match self {
            Self::Declined(declined) => match declined {
                Declined::Statement => (StatusCode::BAD_REQUEST, "statement"),
                Declined::Proof => (StatusCode::BAD_REQUEST, "proof"),
                Declined::Spent => (StatusCode::CONFLICT, "spent"),
                Declined::Secret => (StatusCode::BAD_REQUEST, "secret"),
                Declined::Note => (StatusCode::CONFLICT, "note"),
                Declined::Unavailable => (StatusCode::SERVICE_UNAVAILABLE, "unavailable"),
            },
            Self::Internal(error) => {
                eprintln!("a call failed: {error:#}");
                (StatusCode::BAD_GATEWAY, "server")
            }
        };
        (status, Json(json!({ "error": error }))).into_response()
    }
}

async fn pool(State(service): App) -> Json<Value> {
    Json(json!({
        "domain": hex(&bytes(service.pool.domain)),
        "proofKey": hex(&to_bytes(&service.pool.server)),
        "cap": service.pool.cap,
        "fee": service.terms.fee,
        "window": service.pool.window,
        "session": service.terms.session,
        "notes": service.notes(),
    }))
}

/// A statement's words, then its proof.
async fn spend(State(service): App, body: Bytes) -> Result<Json<Value>, Failure> {
    let (public, proof) = body.split_at_checked(size_of::<Public>()).ok_or(Declined::Statement)?;
    let public: Public = from_bytes(public).expect("as many bytes");
    match public.kind {
        REQUEST => service.request(public, proof.to_vec()).await.map(|()| Json(json!({ "stage": "accepted" }))),
        CLOSE => service.close(public, proof.to_vec()).await.map(|spend| told(&spend)),
        _ => Err(Declined::Statement.into()),
    }
}

#[derive(Deserialize)]
struct Shown {
    secret: String,
}

#[derive(Deserialize)]
struct Asked {
    nullifier: String,
}

fn hash(text: &str) -> Result<Hash, Failure> {
    from_hex(text).and_then(|bytes| bytes.try_into().ok()).map(words).ok_or(Declined::Secret.into())
}

async fn session(State(service): App, Json(shown): Json<Shown>) -> Result<Json<Value>, Failure> {
    let spend = service.session(hash(&shown.secret)?)?;
    let mut answer = told(&spend);
    // Only whoever has the secret gets the key, and learns when the session was.
    (answer["key"], answer["ends"]) = (json!(spend.key), json!(spend.ends));
    Ok(answer)
}

async fn end(State(service): App, Json(shown): Json<Shown>) -> Result<Json<Value>, Failure> {
    Ok(told(&service.end(hash(&shown.secret)?).await?))
}

/// Where a spend stands, by its nullifier. An owner that lost its states finds the signatures again here.
async fn status(State(service): App, Json(asked): Json<Asked>) -> Result<Json<Value>, Failure> {
    let spend = service.status(&hash(&asked.nullifier)?)?;
    Ok(spend.map_or_else(|| Json(json!({ "stage": "unknown" })), |spend| told(&spend)))
}

fn key_of(headers: &HeaderMap) -> &str {
    let said = headers.get(header::AUTHORIZATION).and_then(|said| said.to_str().ok());
    said.and_then(|said| said.strip_prefix("Bearer ")).unwrap_or_default()
}

/// The models a session may call, and what they cost at most, in dollars a token and a call.
async fn models(State(service): App) -> Json<Value> {
    let model = |(name, price): (String, crate::provider::Price)| {
        json!({
            "id": name, "object": "model", "guarded": service.provider.is_guarded(&name), "max_completion_tokens": price.most, "max_tokens_unless_said": ANSWER,
            "pricing": { "prompt": price.prompt, "completion": price.completion, "request": price.request },
        })
    };
    Json(json!({ "object": "list", "data": service.provider.prices().into_iter().map(model).collect::<Vec<_>>() }))
}

/// Where the session of a key stands, in millionths of a dollar.
async fn key(State(service): App, headers: HeaderMap) -> Result<Json<Value>, Refused> {
    let (spend, left, held) = service.left(key_of(&headers))?;
    Ok(Json(json!({
        "limit": allowance(service.pool.cap, spend.fee), "spent": spend.usage, "held": held.most, "left": left,
        "calls": held.calls, "ends": spend.ends,
    })))
}

/// A call to a model, as the chat completions API takes it.
async fn chat(
    State(service): App,
    caller: Option<Extension<Caller>>,
    headers: HeaderMap,
    body: Body,
) -> Result<Response, Refused> {
    // A stranger's body is not read.
    let place = service.enter(key_of(&headers))?;
    drop(caller.and_then(|Extension(caller)| caller.lock().expect("no holder panicked").take()));
    let body = timeout(CALL, body::to_bytes(body, MOST_CALL)).await;
    let body = body.map_err(|_| refused(StatusCode::REQUEST_TIMEOUT, "the call took too long to come"))?;
    let body = body.map_err(|_| refused(StatusCode::PAYLOAD_TOO_LARGE, "a call is at most 1 MiB"))?;
    let mut answer = service.call(&place, body).await?;
    let rest = futures_util::stream::poll_fn(move |context| {
        let _place = &place;
        answer.body.poll_recv(context)
    });
    Ok(([(header::CONTENT_TYPE, answer.kind)], Body::from_stream(rest)).into_response())
}

fn told(spend: &Spend) -> Json<Value> {
    let stage = match spend.stage {
        Stage::Accepted => "accepted",
        Stage::Open => "open",
        Stage::Ended => "ended",
        Stage::Settled => "settled",
        Stage::Closed => "closed",
        Stage::Escaped => "escaped",
    };
    let signature = |signature: &Option<Vec<u8>>| signature.as_deref().map(hex);
    Json(json!({
        "stage": stage,
        "evidence": spend.evidence.map(|evidence| hex(&evidence)),
        "cost": spend.cost,
        "proofSignature": signature(&spend.proof_signature),
        "poolSignature": signature(&spend.pool_signature),
        "index": spend.index,
        "payout": spend.payout,
    }))
}
