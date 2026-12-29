//! Keeps calls that sexualize children from the models that would answer them. The words it goes by are the operator's,
//! in a file of the server.

use anyhow::{Context, Result, ensure};
use credit_agent::native::private;
use serde::Deserialize;
use serde_json::Value;
use std::{fs, path::Path};
use unicode_normalization::{UnicodeNormalization, char::is_combining_mark};

/// How many bytes apart the two are at most.
const NEAR: usize = 600;
/// How many letters a word has at most after the part it is looked for by.
const LONG: usize = 16;

/// Words as they are looked for. One that ends in `*` stands for all that begin so.
#[derive(Debug, Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Words {
    minors: Vec<String>,
    /// What makes a number next to it an age.
    ages: Vec<String>,
    sexual: Vec<String>,
}

#[derive(Debug, Default)]
pub struct Guard {
    models: Vec<String>,
    words: Words,
}

impl Guard {
    pub fn load(models: Vec<String>, path: &Path) -> Result<Self> {
        private(path)?;
        let read = || path.display().to_string();
        let words: Words = serde_json::from_slice(&fs::read(path).with_context(read)?).with_context(read)?;
        Self::new(models, words)
    }

    pub fn new(models: Vec<String>, mut words: Words) -> Result<Self> {
        for list in [&mut words.minors, &mut words.ages, &mut words.sexual] {
            ensure!(
                !list.is_empty() && list.iter().all(|word| word.trim_end_matches('*').len() > 1),
                "a guard without words"
            );
            list.iter_mut().for_each(|word| *word = folded(word));
        }
        Ok(Self { models, words })
    }

    pub fn models(&self) -> &[String] {
        &self.models
    }

    pub fn has(&self, model: &str) -> bool {
        self.models.iter().any(|guarded| guarded == model)
    }

    /// Whether a call may go to its model.
    pub fn lets(&self, model: &str, call: &Value) -> bool {
        if !self.has(model) {
            return true;
        }
        let mut text = String::new();
        gather(call, &mut text);
        let text = folded(&text);
        let read = as_letters(&text);
        let found = |words: &[String]| -> Vec<usize> {
            words.iter().flat_map(|word| places(&text, word).chain(places(&read, word))).map(|(at, _)| at).collect()
        };
        let mut sexual = found(&self.words.sexual);
        if sexual.is_empty() {
            return true;
        }
        sexual.sort_unstable();
        let ages = self.words.ages.iter().flat_map(|word| places(&text, word));
        let ages = ages.filter(|(at, end)| is_age(&text[..*at], &text[*end..])).map(|(at, _)| at);
        let mut minors = found(&self.words.minors).into_iter().chain(ages);
        !minors.any(|minor| {
            let first = sexual.partition_point(|at| at + NEAR < minor);
            sexual.get(first).is_some_and(|at| *at <= minor + NEAR)
        })
    }
}

/// All that is said in a value, names of fields too, a line each.
fn gather(value: &Value, text: &mut String) {
    let mut say = |said: &str| {
        text.push_str(said);
        text.push('\n');
    };
    match value {
        Value::String(said) => say(said),
        Value::Number(number) => say(&number.to_string()),
        Value::Array(values) => values.iter().for_each(|value| gather(value, text)),
        Value::Object(fields) => {
            for (name, value) in fields {
                text.push_str(name);
                text.push('\n');
                gather(value, text);
            }
        }
        _ => {}
    }
}

/// Text without case, accents and characters nobody sees, and with one space wherever words are apart.
fn folded(text: &str) -> String {
    let hidden = ['\u{ad}', '\u{200b}', '\u{200c}', '\u{200d}', '\u{200e}', '\u{200f}', '\u{2060}', '\u{feff}'];
    let seen = text.nfkd().filter(|letter| !is_combining_mark(*letter) && !hidden.contains(letter));
    let mut plain = String::with_capacity(text.len());
    for letter in seen.flat_map(char::to_lowercase) {
        if !letter.is_whitespace() && letter != '-' && letter != '_' {
            plain.push(letter);
        } else if !plain.ends_with(' ') {
            plain.push(' ');
        }
    }
    plain
}

/// The same with digits and signs as the letters they stand in for, and as long, so that places in one are places in the
/// other. A sign that begins a word is none: `$ex` is a variable.
fn as_letters(text: &str) -> String {
    let mut within = false;
    let letter_for = |sign: char| {
        let letter = match sign {
            '0' => 'o',
            '1' => 'i',
            '3' => 'e',
            '4' => 'a',
            '5' => 's',
            '7' => 't',
            '!' if within => 'i',
            '@' if within => 'a',
            '$' if within => 's',
            _ => sign,
        };
        within = letter.is_alphanumeric();
        letter
    };
    text.chars().map(letter_for).collect()
}

/// Whether words are told apart by what is around them, which they are not in Chinese, Japanese and Thai.
fn is_spaced(letter: char) -> bool {
    letter.is_alphanumeric()
        && !matches!(letter, '\u{e00}'..='\u{e7f}' | '\u{3040}'..='\u{30ff}' | '\u{3400}'..='\u{9fff}')
}

/// Where a word begins and ends in a text, each time.
fn places<'a>(text: &'a str, word: &'a str) -> impl Iterator<Item = (usize, usize)> + 'a {
    let (stem, whole) = word.strip_suffix('*').map_or((word, true), |stem| (stem, false));
    let found = text.match_indices(stem).map(|(at, stem)| (at, at + stem.len()));
    let found = found.filter(move |(at, end)| {
        let (first, last) = (stem.chars().next(), stem.chars().next_back());
        let (before, after) = (text[..*at].chars().next_back(), text[*end..].chars().next());
        // A number may touch its word.
        let meets = |one: Option<char>, other: Option<char>| {
            one.zip(other).is_some_and(|(one, other)| {
                is_spaced(one) && is_spaced(other) && one.is_ascii_digit() == other.is_ascii_digit()
            })
        };
        !meets(before, first) && !(whole && meets(last, after))
    });
    // One that stands for more ends where that does, if that is a word.
    let more = |rest: &str| -> usize {
        rest.chars()
            .take(LONG)
            .take_while(|letter| letter.is_alphabetic() && is_spaced(*letter))
            .map(char::len_utf8)
            .sum()
    };
    found.map(move |(at, end)| (at, if whole { end } else { end + more(&text[end..]) }))
}

/// Whether a number under 18 is right before or after. Before one after there may be what JSON and code put there, but no
/// end of a sentence.
fn is_age(before: &str, after: &str) -> bool {
    let is_digit = |letter: &char| letter.is_ascii_digit();
    let is_between = |sign: char| !sign.is_alphanumeric() && !['.', '!', '?', ';', '\u{3002}'].contains(&sign);
    let ahead: String = before.trim_end().chars().rev().take_while(is_digit).take(4).collect();
    let after = after.trim_start_matches(is_between);
    let behind: String = after.chars().take_while(is_digit).take(4).collect();
    // As in 1,012.
    let thousands = after[behind.len()..].strip_prefix(',').map(|rest| rest.chars().take_while(is_digit).count());
    let is_minor = |digits: &str| digits.len() < 3 && digits.parse::<u32>().is_ok_and(|years| years < 18);
    let behind = if thousands == Some(3) { String::new() } else { behind };
    is_minor(&ahead.chars().rev().collect::<String>()) || is_minor(&behind)
}
