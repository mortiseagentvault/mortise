//! The model provider: OpenRouter, called with the server's own key. OpenRouter checks a key's limit against what it has
//! booked, so calls sent together pass it. This server therefore works out the most a call can cost before it sends it,
//! and takes only calls it can work that out for.

use crate::service::now;
use anyhow::{Context, Result, ensure};
use reqwest::{Response, StatusCode};
use serde::Serialize;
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

pub struct OpenRouter {
    http: reqwest::Client,
    url: String,
    key: String,
    models: Vec<String>,
    prices: RwLock<HashMap<String, Price>>,
    /// The models that cost more than was worked out, and when. Each stays out for a day.
    pub withdrawn: Mutex<HashMap<String, u64>>,
}

/// A call as it is sent, and the most it can cost, in millionths of a dollar.
pub struct Call {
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

impl OpenRouter {
    pub fn new(url: &str, key: String, models: Vec<String>) -> Result<Self> {
        let http = reqwest::Client::builder()
            .connect_timeout(Duration::from_secs(10))
            .read_timeout(Duration::from_secs(600))
            .timeout(Duration::from_secs(1200))
            .build()?;
        Ok(Self {
            http,
            url: url.trim_end_matches('/').into(),
            key,
            models,
            prices: RwLock::default(),
            withdrawn: Mutex::default(),
        })
    }

    /// Reads what the models cost now. One that is not listed, or has no price to go by, is not offered.
    pub async fn read_prices(&self) -> Result<()> {
        let request = self.http.get(format!("{}/models", self.url)).timeout(Duration::from_secs(30));
        let answer = request.send().await.and_then(Response::error_for_status).map_err(reqwest::Error::without_url)?;
        let listed: Value = answer.json().await.map_err(reqwest::Error::without_url)?;
        let listed = listed["data"].as_array().context("no list of models")?;
        let mut prices = HashMap::new();
        for name in &self.models {
            let model = listed.iter().find(|model| model["id"] == *name);
            match model.map(price) {
                Some(Some(price)) => _ = prices.insert(name.clone(), price),
                Some(None) => eprintln!("{name} is not offered: it has no price to go by"),
                None => eprintln!("{name} is not offered: OpenRouter has no such model"),
            }
        }
        *self.prices.write().expect("no writer panicked") = prices;
        Ok(())
    }

    /// The models calls may name, by name.
    pub fn prices(&self) -> Vec<(String, Price)> {
        let withdrawn = self.withdrawn.lock().expect("no holder panicked");
        let prices = self.prices.read().expect("no writer panicked");
        let offered = prices.iter().filter(|(name, _)| withdrawn.get(*name).is_none_or(|at| now() >= at + DAY));
        let mut prices: Vec<_> = offered.map(|(name, price)| (name.clone(), *price)).collect();
        prices.sort_by(|(one, _), (other, _)| one.cmp(other));
        prices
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
        let price = self.prices().into_iter().find(|(offered, _)| offered == name);
        let (model, price) = price.ok_or_else(|| format!("{name} is not offered here: see /v1/models"))?;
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
        // Only where the prices hold, where the limit on tokens is kept, and where nothing of the call is.
        let per_million = |price: f64| price * MILLION * ROUNDING;
        call.insert(
            "provider".into(),
            json!({
                "max_price": {
                    "prompt": per_million(price.prompt), "completion": per_million(price.completion),
                    "request": price.request * ROUNDING,
                },
                "require_parameters": true,
                "data_collection": "deny",
                "zdr": true,
            }),
        );
        Ok(Call { body: Value::Object(call), model, most: (most * MILLION * ROUNDING).ceil() as u64, stream })
    }

    pub async fn send(&self, call: &Call) -> reqwest::Result<Response> {
        let request = self.http.post(format!("{}/chat/completions", self.url)).bearer_auth(&self.key);
        request.json(&call.body).send().await.map_err(reqwest::Error::without_url)
    }

    /// What a call cost, asked for afterwards. None when the provider knows of no such call.
    pub async fn cost_of(&self, id: &str) -> Result<Option<u64>> {
        let plain = |byte: u8| byte.is_ascii_alphanumeric() || b"-_.".contains(&byte);
        ensure!(id.bytes().all(plain), "a call's name that no address can hold");
        let request = self.http.get(format!("{}/generation?id={id}", self.url)).bearer_auth(&self.key);
        let answer = request.timeout(Duration::from_secs(20)).send().await.map_err(reqwest::Error::without_url)?;
        if answer.status() == StatusCode::NOT_FOUND {
            return Ok(None);
        }
        ensure!(answer.status().is_success(), "OpenRouter answered {} to what a call cost", answer.status());
        let said: Value = answer.json().await.map_err(reqwest::Error::without_url)?;
        Ok(Some(millionths(&said["data"]["total_cost"]).context("a call without a cost")?))
    }
}

/// A call's name at the provider and its cost, read out of its answer as that comes in. What is to be passed on comes
/// back: all of it but for what an error says of the server's account. A stream is not kept.
#[derive(Debug, Default)]
pub struct Told {
    pub id: Option<String>,
    pub cost: Option<u64>,
    /// It told of an error.
    pub failed: bool,
    stream: bool,
    rest: Vec<u8>,
}

impl Told {
    pub fn new(stream: bool) -> Self {
        Self { stream, ..Self::default() }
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

    fn read(&mut self, text: &[u8]) -> Vec<u8> {
        let said = if self.stream { text.strip_prefix(b"data:").unwrap_or_default() } else { text };
        let Ok(mut said) = serde_json::from_slice::<Value>(said) else { return text.to_vec() };
        self.id = self.id.take().or_else(|| said["id"].as_str().map(String::from));
        self.cost = millionths(&said["usage"]["cost"]).or(self.cost);
        let choices = said.get_mut("choices").and_then(Value::as_array_mut).into_iter().flatten();
        let mut failed = choices.fold(false, |failed, choice| clean(choice) | failed);
        failed |= clean(&mut said);
        if !failed {
            return text.to_vec();
        }
        self.failed = true;
        said.as_object_mut().map(|said| said.remove("user_id"));
        if self.stream { format!("data: {said}\n").into() } else { said.to_string().into() }
    }
}

/// Leaves of an error in a value its code and what it says. Tells whether there was one.
fn clean(value: &mut Value) -> bool {
    let Some(error) = value.get_mut("error").filter(|error| !error.is_null()) else { return false };
    *error = json!({ "code": error["code"].as_u64(), "message": plain(&error["message"]) });
    true
}

/// What the provider says of an error, without the addresses in it, which are the server's account's.
pub fn plain(message: &Value) -> String {
    let words = message.as_str().unwrap_or("no reason given").split_whitespace();
    words.filter(|word| !word.contains("://")).collect::<Vec<_>>().join(" ").chars().take(300).collect()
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
    let usd = usd.as_f64().filter(|usd| usd.is_finite() && *usd >= 0.0)?;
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
