//! The model providers, called with the server's own keys. A provider checks a limit against what it has booked, so
//! calls sent together pass it. This server therefore works out the most a call can cost before it sends it, and takes
//! only calls it can work that out for.

use crate::{guard::Guard, service::now};
use anyhow::{Context, Result, ensure};
use reqwest::{Response, StatusCode};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Serializer, Value, json, ser::PrettyFormatter};
use std::{
    collections::HashMap,
    io,
    sync::{Mutex, RwLock},
    time::Duration,
};
use unicode_normalization::UnicodeNormalization;

/// What a model costs at most, in dollars a token and a call, and the most tokens it answers with.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Price {
    pub prompt: f64,
    pub completion: f64,
    pub request: f64,
    pub most: u64,
    /// It can think before it answers.
    pub thinks: bool,
}

/// How a provider tells what a server has to know besides the chat completions API.
#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum Kind {
    /// It lists prices a token, takes a limit on them with a call, and tells at `/generation` what a call cost.
    Generations,
    /// It lists prices a million tokens, tells the prices of each route to a model, and at `/usage/requests` what a call
    /// cost.
    Requests,
}

pub struct Provider {
    http: reqwest::Client,
    kind: Kind,
    url: String,
    key: String,
    models: Vec<String>,
    /// Its name, as letters and digits, which callers are never told.
    label: String,
}

/// The providers, and what their models cost.
pub struct Providers {
    all: Vec<Provider>,
    guard: Guard,
    /// By the model's name, with the number of the provider that has it.
    prices: RwLock<HashMap<String, (usize, Price)>>,
    /// The models that cost more than was worked out, and when. Each stays out for a day.
    pub withdrawn: Mutex<HashMap<String, u64>>,
}

/// A call as it is sent, and the most it can cost, in millionths of a dollar.
pub struct Call {
    provider: usize,
    body: Value,
    pub model: String,
    pub most: u64,
    pub stream: bool,
}

const MILLION: f64 = 1e6;
/// Tokens a provider may put around a call's own: the chat's template, and a preamble for tools.
const AROUND: u64 = 1_000;
/// The tokens an answer may take when the call does not say.
pub const ANSWER: u64 = 4_096;
/// Room for a price that rounds the other way at the provider.
const ROUNDING: f64 = 1.001;
/// The longest a call may be once it is written out with indents.
const WRITTEN: usize = 16 << 20;
/// The fewest tokens some providers think with, whatever a call says.
const THOUGHT: u64 = 1_024;
const DAY: u64 = 86_400;

/// What a call may say. The rest is refused, since some of it costs what no one can work out before: searches, files,
/// other models to fall back on, faster service, more than one answer.
const TAKEN: [&str; 25] = [
    "model",
    "messages",
    "stream",
    "stream_options",
    "max_tokens",
    "max_completion_tokens",
    "temperature",
    "top_p",
    "top_k",
    "top_a",
    "min_p",
    "frequency_penalty",
    "presence_penalty",
    "repetition_penalty",
    "seed",
    "stop",
    "logit_bias",
    "response_format",
    "structured_outputs",
    "tools",
    "tool_choice",
    "parallel_tool_calls",
    "reasoning",
    "reasoning_effort",
    "verbosity",
];
const MESSAGE: [&str; 9] = [
    "role",
    "content",
    "name",
    "tool_calls",
    "tool_call_id",
    "refusal",
    "reasoning",
    "reasoning_content",
    "reasoning_details",
];

/// What is passed on of an answer, of its choices, and of what it used, besides what the model says. The rest is the
/// provider's own: its name, its routes, how it came to the price.
const TOLD: [&str; 7] = ["id", "object", "created", "model", "choices", "usage", "error"];
const CHOICE: [&str; 6] = ["index", "message", "delta", "finish_reason", "logprobs", "error"];
const USED: [&str; 8] = [
    "prompt_tokens",
    "completion_tokens",
    "total_tokens",
    "reasoning_tokens",
    "prompt_tokens_details",
    "completion_tokens_details",
    "cost",
    "currency",
];

const DETAILS: [&str; 8] = [
    "cached_tokens",
    "cache_write_tokens",
    "reasoning_tokens",
    "text_tokens",
    "audio_tokens",
    "image_tokens",
    "accepted_prediction_tokens",
    "rejected_prediction_tokens",
];

/// What a call's name at a provider of the second kind begins with in the server's store.
const REQUEST: &str = "request:";

impl Provider {
    pub fn new(kind: Kind, name: &str, url: &str, key: String, models: Vec<String>) -> Result<Self> {
        let label = letters(name);
        ensure!(label.len() > 2, "a provider without a name");
        let http = reqwest::Client::builder()
            .connect_timeout(Duration::from_secs(10))
            .read_timeout(Duration::from_secs(600))
            .timeout(Duration::from_secs(1200))
            .build()?;
        Ok(Self { http, kind, url: url.trim_end_matches('/').into(), key, models, label })
    }

    pub fn told(&self, stream: bool) -> Told {
        Told::new(stream, &self.label)
    }

    async fn read(&self, url: String, with_key: bool) -> Result<Option<Value>> {
        let request = self.http.get(url).timeout(Duration::from_secs(20));
        let request = if with_key { request.bearer_auth(&self.key) } else { request };
        let answer = request.send().await.map_err(reqwest::Error::without_url)?;
        if answer.status() == StatusCode::NOT_FOUND {
            return Ok(None);
        }
        let answer = answer.error_for_status().map_err(reqwest::Error::without_url)?;
        Ok(Some(answer.json().await.map_err(reqwest::Error::without_url)?))
    }

    /// What its models cost now, and what kept it from telling all. A model that is not listed, or has no price to go by,
    /// is not offered. Nor is one that is listed as uncensored and not guarded.
    async fn prices(&self, guard: &Guard) -> Result<(Vec<(String, Price)>, Result<()>)> {
        let of_requests = self.kind == Kind::Requests;
        let detailed = if of_requests { "?detailed=true" } else { "" };
        let listed = self.read(format!("{}/models{detailed}", self.url), of_requests).await?.unwrap_or_default();
        let listed = listed["data"].as_array().context("no list of models")?;
        let (mut prices, mut all) = (vec![], Ok(()));
        for name in &self.models {
            let Some(model) = listed.iter().find(|model| model["id"] == *name) else {
                eprintln!("{name} is not offered: its provider has no such model");
                continue;
            };
            if model["category"].as_str().is_some_and(|category| category.eq_ignore_ascii_case("uncensored"))
                && !guard.has(name)
            {
                eprintln!("{name} is not offered: it is uncensored and not guarded");
                continue;
            }
            let price = match self.kind {
                Kind::Generations => price(model),
                Kind::Requests => {
                    let root = self.url.rsplit_once('/').map_or("", |(root, _)| root);
                    match self.read(format!("{root}/models/{}/providers", name.replace('/', "%2F")), true).await {
                        Ok(routes) => route_price(model, &routes.unwrap_or_default()),
                        Err(error) => {
                            all = Err(error);
                            None
                        }
                    }
                }
            };
            match price {
                Some(price) => prices.push((name.clone(), price)),
                None => eprintln!("{name} is not offered: it has no price to go by"),
            }
        }
        Ok((prices, all))
    }

    /// What a call cost, asked for afterwards. None when the provider knows of no such call.
    async fn cost_of(&self, id: &str) -> Result<Option<u64>> {
        let plain = |byte: u8| byte.is_ascii_alphanumeric() || b"-_.".contains(&byte);
        ensure!(id.bytes().all(plain), "a call's name that no address can hold");
        let path = match self.kind {
            Kind::Generations => format!("generation?id={id}"),
            Kind::Requests => format!("usage/requests/{id}"),
        };
        let Some(said) = self.read(format!("{}/{path}", self.url), true).await? else { return Ok(None) };
        let cost = match self.kind {
            Kind::Generations => millionths(&said["data"]["total_cost"]),
            Kind::Requests if said["currency"] == "USD" => millionths(&said["cost"]),
            Kind::Requests => None,
        };
        Ok(Some(cost.context("a call without a cost")?))
    }
}

impl Providers {
    pub fn new(all: Vec<Provider>, guard: Guard) -> Result<Self> {
        let names: Vec<_> = all.iter().flat_map(|provider| &provider.models).collect();
        ensure!((1..names.len()).all(|n| !names[..n].contains(&names[n])), "a model that two providers are named for");
        let unknown = guard.models().iter().find(|name| !names.contains(name));
        ensure!(unknown.is_none(), "the guard names {}, which no provider has", unknown.map_or("", String::as_str));
        // A call's name tells its provider by the kind.
        ensure!((1..all.len()).all(|n| all[..n].iter().all(|one| one.kind != all[n].kind)), "two providers of a kind");
        Ok(Self { all, guard, prices: RwLock::default(), withdrawn: Mutex::default() })
    }

    /// Reads what the models cost now. Those of a provider that does not tell stay as they were.
    pub async fn read_prices(&self) -> Result<()> {
        let mut told = Ok(());
        for (number, provider) in self.all.iter().enumerate() {
            match provider.prices(&self.guard).await {
                Ok((read, all)) => {
                    told = told.and(all);
                    let mut prices = self.prices.write().expect("no writer panicked");
                    prices.retain(|_, (of, _)| *of != number);
                    prices.extend(read.into_iter().map(|(name, price)| (name, (number, price))));
                }
                Err(error) => told = Err(error),
            }
        }
        told
    }

    fn offered(&self) -> Vec<(String, (usize, Price))> {
        let withdrawn = self.withdrawn.lock().expect("no holder panicked");
        let prices = self.prices.read().expect("no writer panicked");
        let offered = prices.iter().filter(|(name, _)| withdrawn.get(*name).is_none_or(|at| now() >= at + DAY));
        offered.map(|(name, price)| (name.clone(), *price)).collect()
    }

    /// The models calls may name, by name.
    pub fn prices(&self) -> Vec<(String, Price)> {
        let mut prices: Vec<_> = self.offered().into_iter().map(|(name, (_, price))| (name, price)).collect();
        prices.sort_by(|(one, _), (other, _)| one.cmp(other));
        prices
    }

    /// Whether calls to a model are looked at first.
    pub fn is_guarded(&self, model: &str) -> bool {
        self.guard.has(model)
    }

    /// Whether a call may go to its model.
    pub fn lets(&self, call: &Call) -> bool {
        self.guard.lets(&call.model, &call.body)
    }

    /// Offers a model no more for a day.
    pub fn withdraw(&self, model: &str) {
        self.withdrawn.lock().expect("no holder panicked").insert(model.into(), now());
    }

    /// Takes a call to the chat completions API, or says what is wrong with it.
    pub fn take(&self, body: &[u8]) -> Result<Call, String> {
        let mut call: Map<String, Value> = serde_json::from_slice(body).map_err(|_| "the call is no JSON object")?;
        if let Some(name) = call.keys().find(|name| !TAKEN.contains(&name.as_str())) {
            return Err(format!("{name} is not taken here"));
        }
        let name = call.get("model").and_then(Value::as_str).ok_or("the call names no model")?;
        let price = self.offered().into_iter().find(|(offered, _)| offered == name);
        let (model, (provider, price)) = price.ok_or_else(|| format!("{name} is not offered here: see /v1/models"))?;
        let kind = self.all[provider].kind;
        let messages = call.get("messages").and_then(Value::as_array).ok_or("the call has no messages")?;
        if !messages.iter().all(is_text) {
            return Err("messages are taken as text alone".into());
        }
        let tools = call.get("tools").filter(|tools| !tools.is_null());
        if !tools.is_none_or(|tools| tools.as_array().is_some_and(|tools| tools.iter().all(is_function))) {
            return Err("tools are taken as functions alone".into());
        }
        let stream = match call.get("stream") {
            None | Some(Value::Null) => false,
            Some(stream) => stream.as_bool().ok_or("stream is true or false")?,
        };

        let mut tokens = ["max_tokens", "max_completion_tokens"].into_iter().filter_map(|name| call.get(name));
        let answer = match (tokens.find(|tokens| !tokens.is_null()), tokens.any(|tokens| !tokens.is_null())) {
            (_, true) => return Err("max_tokens and max_completion_tokens are one".into()),
            (None, _) => ANSWER.min(price.most),
            (Some(tokens), _) => {
                tokens.as_u64().filter(|tokens| *tokens > 0).ok_or("max_tokens is a number")?.min(price.most)
            }
        };
        // Some providers count what a model thinks apart from what it answers, and few keep to a limit on it.
        let thought = match call.get("reasoning").and_then(|reasoning| reasoning.get("max_tokens")) {
            None | Some(Value::Null) => 0,
            Some(tokens) => tokens.as_u64().ok_or("reasoning.max_tokens is a number")?,
        };
        let thought = if price.thinks { thought.max(answer).max(THOUGHT) } else { thought };
        // A token is at least a byte of the call. Some models are given tools written out with indents.
        let written = written(&call).ok_or("the call is nested too deep")?.max(body.len());
        let (asked, answered) = (written as f64 + AROUND as f64, answer as f64 + thought as f64);
        let most = asked * price.prompt + answered * price.completion + price.request;

        call.remove("max_completion_tokens");
        call.insert("max_tokens".into(), json!(answer));
        if stream {
            call.insert("stream_options".into(), json!({ "include_usage": true }));
        } else {
            call.remove("stream_options");
        }
        // Only where nothing of the call is kept.
        let per_million = |price: f64| price * MILLION * ROUNDING;
        let bounds = match kind {
            // And where the prices hold and the limit on tokens is kept.
            Kind::Generations => json!({
                "max_price": {
                    "prompt": per_million(price.prompt), "completion": per_million(price.completion),
                    "request": price.request * ROUNDING,
                },
                "require_parameters": true,
                "data_collection": "deny",
                "zdr": true,
            }),
            // A limit on the price would add to it. The price is that of the dearest route instead.
            Kind::Requests => json!({ "zdr": true }),
        };
        call.insert("provider".into(), bounds);
        if kind == Kind::Requests && !stream {
            call.insert("include_usage".into(), json!(true));
        }
        let most = (most * MILLION * ROUNDING).ceil() as u64;
        Ok(Call { provider, body: Value::Object(call), model, most, stream })
    }

    pub async fn send(&self, call: &Call) -> reqwest::Result<Response> {
        let provider = &self.all[call.provider];
        let request = provider.http.post(format!("{}/chat/completions", provider.url)).bearer_auth(&provider.key);
        request.json(&call.body).send().await.map_err(reqwest::Error::without_url)
    }

    /// The name to ask by what a call cost, as its answer begins.
    pub fn name(&self, call: &Call, answer: &Response) -> Option<String> {
        let said = |name: &str| answer.headers().get(name).and_then(|said| said.to_str().ok());
        match self.all[call.provider].kind {
            Kind::Generations => said("x-generation-id").map(String::from),
            Kind::Requests => said("x-request-id").map(|id| format!("{REQUEST}{id}")),
        }
    }

    /// Whether the call's provider names calls in their answers, so that one it fails on without a name cost nothing, and
    /// tells of any that did cost within minutes.
    pub fn names_calls(&self, call: &Call) -> bool {
        self.all[call.provider].kind == Kind::Generations
    }

    /// What a call cost, asked for afterwards. None when its provider knows of no such call.
    pub async fn cost_of(&self, name: &str) -> Result<Option<u64>> {
        let (kind, id) = name.strip_prefix(REQUEST).map_or((Kind::Generations, name), |id| (Kind::Requests, id));
        let provider = self.all.iter().find(|provider| provider.kind == kind);
        provider.context("a call to a provider that is no longer named")?.cost_of(id).await
    }

    pub fn told(&self, call: &Call, stream: bool) -> Told {
        self.all[call.provider].told(stream)
    }

    /// What the provider of a call says of an error.
    pub fn plain(&self, call: &Call, message: &Value) -> String {
        plain(message, &self.all[call.provider].label)
    }
}

/// A call's name at the provider and its cost, read out of its answer as that comes in. What is to be passed on comes
/// back: all of it but for what an error says of the server's account and what the provider adds of its own. A stream is
/// not kept.
#[derive(Debug, Default)]
pub struct Told {
    pub id: Option<String>,
    pub cost: Option<u64>,
    /// It told of an error.
    pub failed: bool,
    /// It told of an answer.
    pub answered: bool,
    stream: bool,
    label: String,
    rest: Vec<u8>,
}

impl Told {
    pub fn new(stream: bool, label: &str) -> Self {
        Self { stream, label: label.into(), ..Self::default() }
    }

    pub fn take(&mut self, part: &[u8]) -> Vec<u8> {
        if !self.stream && self.rest.is_empty() && part.iter().all(u8::is_ascii_whitespace) {
            // Sent while a model is slow, to keep the connection open.
            return part.to_vec();
        }
        let end = part.iter().rposition(|byte| *byte == b'\n').filter(|_| self.stream).map_or(0, |end| end + 1);
        self.rest.extend_from_slice(&part[..end]);
        let lines = if end > 0 { std::mem::take(&mut self.rest) } else { vec![] };
        self.rest.extend_from_slice(&part[end..]);
        lines.split_inclusive(|byte| *byte == b'\n').flat_map(|line| self.read(line)).collect()
    }

    /// The answer is whole.
    pub fn end(&mut self) -> Vec<u8> {
        let rest = std::mem::take(&mut self.rest);
        self.read(&rest)
    }

    /// Takes a line of a stream, or a whole answer. What is neither blank, the end, nor a JSON object may be anything the
    /// provider remarks, so it is not passed on.
    fn read(&mut self, text: &[u8]) -> Vec<u8> {
        let said = if self.stream { text.strip_prefix(b"data:").unwrap_or_default() } else { text };
        if text.iter().all(u8::is_ascii_whitespace) || (self.stream && said.trim_ascii() == b"[DONE]") {
            return text.to_vec();
        }
        let parse = |text: &[u8]| serde_json::from_slice::<Value>(text).ok().filter(Value::is_object);
        let (read, halves) = parse(said).map_or_else(|| (parse(&mended(said)), true), |said| (Some(said), false));
        self.id = self.id.take().or_else(|| read.as_ref()?["id"].as_str().map(String::from));
        let Some(mut said) = read.and_then(shaped) else {
            return match self.stream {
                // Sent while a model is slow, to keep the connection open.
                true if text.starts_with(b":") => b": waiting\n".into(),
                true => vec![],
                false => {
                    json!({ "error": { "message": "the model provider's answer makes no sense" } }).to_string().into()
                }
            };
        };
        if said["usage"]["currency"].as_str().is_none_or(|currency| currency == "USD") {
            self.cost = millionths(&said["usage"]["cost"]).or(self.cost);
        }
        let no_error = said["error"].is_null();
        let is_answer = |choice: &Value| says(choice) || (no_error && choice["error"].is_null());
        self.answered |= said["choices"].as_array().is_some_and(|choices| choices.iter().any(is_answer));

        let label = &self.label;
        let mut changed = keep(&mut said, &TOLD) | unname(&mut said, label);
        let mut failed = clean(&mut said, label);
        for choice in said.get_mut("choices").and_then(Value::as_array_mut).into_iter().flatten() {
            changed |= keep(choice, &CHOICE) | unname(choice, label);
            changed |=
                ["message", "delta"].iter().any(|name| choice.get_mut(*name).is_some_and(|said| keep(said, &MESSAGE)));
            failed |= clean(choice, label);
        }
        if let Some(used) = said.get_mut("usage") {
            changed |= keep(used, &USED) | unname(used, label);
            for details in used.as_object_mut().into_iter().flat_map(Map::values_mut) {
                changed |= keep(details, &DETAILS);
            }
        }
        self.failed |= failed;
        if !failed && !changed {
            return text.to_vec();
        }
        let said = if halves { with_halves(&said.to_string()) } else { said.to_string() };
        if self.stream { format!("data: {said}\n").into() } else { said.into() }
    }
}

/// An answer, or a part of one, if it is one. An error may be told without being named so.
fn shaped(mut said: Value) -> Option<Value> {
    if said["error"].is_null() && said["choices"].is_null() && said["message"].is_string() {
        said = json!({ "error": { "code": said["code"], "message": said["message"] } });
    }
    let fields = said.as_object_mut()?;
    fields.retain(|name, value| match name.as_str() {
        "choices" => value.is_null() || value.as_array().is_some_and(|all| all.iter().all(Value::is_object)),
        "usage" => value.is_null() || value.is_object(),
        _ => true,
    });
    ["choices", "usage", "error"].iter().any(|name| !said[*name].is_null()).then_some(said)
}

/// Whether a choice has something of the model's.
fn says(choice: &Value) -> bool {
    let is_said = |value: &Value| match value {
        Value::String(text) => !text.is_empty(),
        Value::Array(all) => !all.is_empty(),
        _ => false,
    };
    let names = ["content", "refusal", "reasoning", "reasoning_content", "reasoning_details", "tool_calls"];
    ["message", "delta"].iter().any(|part| names.iter().any(|name| is_said(&choice[*part][*name])))
}

/// Takes a provider's name out of a value's own fields. Tells whether it was there.
fn unname(value: &mut Value, label: &str) -> bool {
    let fields = value.as_object_mut().into_iter().flat_map(Map::values_mut);
    let named = fields.filter(|value| value.as_str().is_some_and(|text| names(text, label)));
    named.map(|value| *value = json!("answer")).count() > 0
}

/// Leaves only these of a value's fields. Tells whether it had others.
fn keep(value: &mut Value, names: &[&str]) -> bool {
    let Some(fields) = value.as_object_mut() else { return false };
    let all = fields.len();
    fields.retain(|name, _| names.contains(&name.as_str()));
    fields.len() < all
}

/// The letter that stands for the first half of a UTF-16 pair, among those that are nobody's.
const HALVES: u32 = 0x10_0000;

/// JSON whose strings hold one half of a UTF-16 pair, as some models' answers do between two parts of a stream, which no
/// string here can. Each half becomes a letter of nobody's.
fn mended(text: &[u8]) -> Vec<u8> {
    let code = |at: usize| {
        let digits = text.get(at..at + 6)?.strip_prefix(b"\\u")?;
        u32::from_str_radix(std::str::from_utf8(digits).ok()?, 16).ok()
    };
    let (mut whole, mut at) = (Vec::with_capacity(text.len()), 0);
    while at < text.len() {
        let size = match (code(at), code(at + 6)) {
            (Some(0xd800..=0xdbff), Some(0xdc00..=0xdfff)) => 12,
            (Some(half @ 0xd800..=0xdfff), _) => {
                let letter = char::from_u32(HALVES + half).expect("one of nobody's");
                whole.extend_from_slice(letter.encode_utf8(&mut [0; 4]).as_bytes());
                at += 6;
                continue;
            }
            _ if text[at] == b'\\' => 2,
            _ => 1,
        };
        whole.extend_from_slice(&text[at..text.len().min(at + size)]);
        at += size;
    }
    whole
}

/// The same with the halves as they were.
fn with_halves(text: &str) -> String {
    let mut whole = String::with_capacity(text.len());
    for letter in text.chars() {
        match u32::from(letter).checked_sub(HALVES) {
            Some(half @ 0xd800..=0xdfff) => whole.push_str(&format!("\\u{half:04x}")),
            _ => whole.push(letter),
        }
    }
    whole
}

/// Leaves of an error in a value its code and what it says. Tells whether there was one.
fn clean(value: &mut Value, label: &str) -> bool {
    let Some(error) = value.get_mut("error").filter(|error| !error.is_null()) else { return false };
    *error = json!({ "code": error["code"].as_u64(), "message": plain(&error["message"], label) });
    true
}

/// What the provider says of an error, without its name and the addresses in it, which are the server's account's.
fn plain(message: &Value, label: &str) -> String {
    let words = message.as_str().unwrap_or("no reason given").split_whitespace();
    let said = words.filter(|word| !word.contains("://") && !names(word, label)).collect::<Vec<_>>().join(" ");
    // Its name may be written as more than one word.
    if names(&said, label) { "no reason that can be told".into() } else { said.chars().take(300).collect() }
}

/// Whether a text names a provider.
fn names(text: &str, label: &str) -> bool {
    !label.is_empty() && letters(text).contains(label)
}

fn letters(text: &str) -> String {
    text.chars().filter(char::is_ascii_alphanumeric).map(|letter| letter.to_ascii_lowercase()).collect()
}

/// How long a call is when written out with indents, if that is not past all bounds. Some models are given text in a
/// form of Unicode that is longer.
fn written(call: &Map<String, Value>) -> Option<usize> {
    struct Count(usize);
    impl io::Write for Count {
        fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
            self.0 += match std::str::from_utf8(bytes) {
                Ok(text) if !text.is_ascii() => bytes.len().max(text.nfkc().map(char::len_utf8).sum()),
                _ => bytes.len(),
            };
            if self.0 > WRITTEN { Err(io::ErrorKind::FileTooLarge.into()) } else { Ok(bytes.len()) }
        }

        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }
    let mut count = Count(0);
    call.serialize(&mut Serializer::with_formatter(&mut count, PrettyFormatter::with_indent(b"    "))).ok()?;
    Some(count.0)
}

/// A sum in dollars as millionths, rounded up past what the number itself is off by.
fn millionths(usd: &Value) -> Option<u64> {
    let usd = usd.as_f64().or_else(|| usd.as_str()?.parse().ok()).filter(|usd: &f64| usd.is_finite() && *usd >= 0.0)?;
    Some((usd * MILLION - 1e-3).ceil().max(0.0) as u64)
}

/// A model's highest prices: some rise with the length of a prompt or the hour, and some for a prompt that is kept.
fn price(model: &Value) -> Option<Price> {
    let pricing = &model["pricing"];
    let is_prompt = |name: &str| name == "prompt" || name.starts_with("input_cache_write");
    let is_completion = |name: &str| name == "completion" || name == "internal_reasoning";
    let entries: Vec<_> = [pricing]
        .into_iter()
        .chain(pricing["overrides"].as_array().into_iter().flatten())
        .filter_map(Value::as_object)
        .collect();
    // An entry that prices nothing known here may price a call in a way that is not.
    let is_known = |name: &String| is_prompt(name) || is_completion(name) || name == "request";
    if !entries.iter().all(|entry| entry.keys().any(is_known)) {
        return None;
    }
    let highest = |counts: &dyn Fn(&str) -> bool| {
        let prices = entries.iter().flat_map(|entry| entry.iter()).filter(|(name, _)| counts(name));
        let mut most = None;
        for (_, price) in prices {
            let price = price.as_f64().or_else(|| price.as_str()?.parse().ok());
            let price = price.filter(|price: &f64| price.is_finite() && *price >= 0.0)?;
            most = Some(price.max(most.unwrap_or(0.0)));
        }
        most
    };
    let prompt = highest(&is_prompt)?;
    let completion = highest(&is_completion)?;
    let request = if entries.iter().any(|entry| entry.contains_key("request")) {
        highest(&|name| name == "request")?
    } else {
        0.0
    };
    let most = model["top_provider"]["max_completion_tokens"].as_u64().unwrap_or(u64::MAX);
    let thinks = model["supported_parameters"].as_array().is_some_and(|named| named.contains(&json!("reasoning")));
    (completion > 0.0).then_some(Price { prompt, completion, request, most, thinks })
}

/// What a model costs on the dearest of the routes that keep nothing of a call. None when a long prompt is dearer in a
/// way that is not worked out here, or when there is no such route.
fn route_price(model: &Value, routes: &Value) -> Option<Price> {
    let listed = model["pricing"].as_object()?;
    if model["pricing"]["unit"] != "per_million_tokens" || model["pricing"]["currency"] != "USD" {
        return None;
    }
    let tells = |route: &Value| {
        ["inputPer1kTokens", "outputPer1kTokens"].iter().all(|name| route["pricing"][*name].is_number())
    };
    // One that is down may not tell its price.
    let keeps_nothing = |route: &&Value| {
        matches!(route["privacy"]["classification"].as_str(), Some("zdr" | "zdr_on_request"))
            && (route["available"] != false || tells(route))
    };
    let routes: Vec<_> = routes["providers"].as_array()?.iter().filter(keeps_nothing).collect();
    let (mut prompt, mut completion) =
        (listed.get("prompt")?.as_f64()? / MILLION, listed.get("completion")?.as_f64()? / MILLION);
    if routes.is_empty() {
        return None;
    }
    // A route that does not tell both prices, or asks for something besides tokens, has none to go by.
    if !routes.iter().all(|route| tells(route)) {
        return None;
    }
    for prices in routes.iter().filter_map(|route| route["pricing"].as_object()).chain([listed]) {
        for (name, price) in prices {
            let price = price.as_f64().map(|price| price / 1e3);
            match name.as_str() {
                name if name.starts_with("highContext") => return None,
                name if ["request", "call", "minute", "second", "fee"]
                    .iter()
                    .any(|per| name.to_lowercase().contains(per)) =>
                {
                    return None;
                }
                name if name.starts_with("input") || name.starts_with("cacheWrite") => prompt = prompt.max(price?),
                name if name.starts_with("output") => completion = completion.max(price?),
                _ => {}
            }
        }
    }
    let most = model["max_output_tokens"].as_u64().unwrap_or(u64::MAX);
    let thinks = model["capabilities"]["reasoning"] != false;
    let is_price = prompt.is_finite() && prompt >= 0.0 && completion.is_finite() && completion > 0.0;
    is_price.then_some(Price { prompt, completion, request: 0.0, most, thinks })
}

/// Whether a value has these fields alone, but for some that say nothing.
fn has_only(value: &Value, names: &[&str]) -> bool {
    value
        .as_object()
        .is_some_and(|fields| fields.iter().all(|(name, value)| value.is_null() || names.contains(&name.as_str())))
}

fn is_text(message: &Value) -> bool {
    let is_part = |part: &Value| part["type"] == "text" && has_only(part, &["type", "text"]);
    has_only(message, &MESSAGE)
        && match &message["content"] {
            Value::Null | Value::String(_) => true,
            Value::Array(parts) => parts.iter().all(is_part),
            _ => false,
        }
}

fn is_function(tool: &Value) -> bool {
    tool["type"] == "function" && has_only(tool, &["type", "function"])
}
