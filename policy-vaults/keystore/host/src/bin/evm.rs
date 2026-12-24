//! Writes what the EVM verifier's tests read, from a proof `onchain first` wrote: evm <fixture folder> <out folder>
//! [budget] [--calls-only]. With `--calls-only` it writes only what a sender's calls take: no changed inputs.
//!
//! - `code.bin`: the root's checks as code (`leanvm::aggregate::Bytecode`), its segments one after another;
//! - `meta.json`: each segment's place in the code, its message words and sums, the code's registers, its keccak, and
//!   the deployment hash (`Bytecode::deployment_hash`) that the contract checks its code and numbers against;
//! - `first.bin`: what the first segment reads besides its messages: the outputs' count and words, the statement's
//!   words and the values the opening starts with, each word 8 bytes little-endian;
//! - `seg<i>.snapshot.bin`, `seg<i>.messages.bin`, `seg<i>.sums.bin`: each segment's inputs;
//! - `batches.bin`: each batch the code leaves, the hash of its words' bytes;
//! - `cases/`: changed inputs, each a run of calls and the call that must refuse.

use keystore::Public;
use keystore_host::{keccak, outputs};
use leanvm::Output;
use leanvm::aggregate::{Bytecode, FirstInputs, Op, RootKey, SegmentInputs};
use leanvm::inside::F192;
use std::path::Path;

fn words(bytes: &[u8]) -> Vec<u64> {
    let (chunks, rest) = bytes.as_chunks::<8>();
    assert!(rest.is_empty(), "whole words");
    chunks.iter().map(|c| u64::from_le_bytes(*c)).collect()
}

fn bytes(words: &[u64]) -> Vec<u8> {
    words.iter().flat_map(|w| w.to_le_bytes()).collect()
}

fn sum_bytes(sums: &[F192]) -> Vec<u8> {
    bytes(&sums.iter().flat_map(|x| [x.c0, x.c1, x.c2]).collect::<Vec<_>>())
}

/// A segment's inputs.
#[derive(Clone)]
struct Call {
    snapshot: Vec<u8>,
    messages: Vec<u64>,
    sums: Vec<F192>,
}

/// What the first segment reads: outputs, statement words, the opening's values.
type First<'a> = (&'a [Output], &'a [u64], &'a [u64]);

/// Run one call, segment `i`: the snapshot it leaves and its batches' hashes.
fn call(code: &Bytecode, first: First<'_>, i: usize, c: &Call) -> Option<(Vec<u8>, Vec<[u8; 32]>)> {
    let inputs = SegmentInputs {
        first: (i == 0).then_some(FirstInputs {
            outputs: first.0,
            statement: first.1,
            values: first.2,
        }),
        snapshot: &c.snapshot,
        messages: &c.messages,
        sums: &c.sums,
    };
    let (left, batches) = code.run_segment(i, &inputs).ok()?;
    Some((left, batches.iter().map(|b| keccak(&bytes(&b.to_words()))).collect()))
}

/// Give the calls from `from` on the snapshots the calls before them leave, as a sender would: up to the first refusal.
fn chain(code: &Bytecode, first: First<'_>, calls: &mut [Call], from: usize) {
    for i in from..calls.len() {
        match call(code, first, i, &calls[i]) {
            Some((left, _)) if i + 1 < calls.len() => calls[i + 1].snapshot = left,
            _ => return,
        }
    }
}

/// Run the calls: the index of the one that refuses, or every batch's hash.
fn run(code: &Bytecode, first: First<'_>, calls: &[Call]) -> Result<Vec<[u8; 32]>, usize> {
    let mut hashes = Vec::new();
    let mut snapshot = Vec::new();
    for (i, c) in calls.iter().enumerate() {
        // A contract takes only the snapshot the last call left.
        if c.snapshot != snapshot {
            return Err(i);
        }
        let (left, mut h) = call(code, first, i, c).ok_or(i)?;
        snapshot = left;
        hashes.append(&mut h);
    }
    Ok(hashes)
}

fn main() {
    let all_args: Vec<String> = std::env::args().collect();
    let calls_only = all_args.iter().any(|a| a == "--calls-only");
    let args: Vec<&String> = all_args.iter().filter(|a| *a != "--calls-only").collect();
    let (from, to) = (Path::new(args[1]), Path::new(args[2]));
    let budget: u64 = args.get(3).map_or(26_000_000, |b| b.parse().expect("a budget"));
    let read = |name: &str| words(&std::fs::read(from.join(name)).expect("a fixture file"));

    let key = RootKey::from_words(&read("key.bin").try_into().expect("the key's words"));
    let public = read("public.bin");
    let (public, links) = public.split_at(Public::WORDS);
    let public = Public::from_words(&public.try_into().expect("the public words")).expect("public words");
    let links: [[u64; 4]; 2] = [0, 1].map(|i| links[4 * i..4 * i + 4].try_into().expect("a link"));
    let outputs = outputs(&public, &links).map(Output::new);
    let (root, opening) = (read("root.bin"), read("opening.bin"));

    let parts = key.split(&outputs, &root, &opening).expect("an honest root");
    let sums = [&parts.sums[0][..], &parts.sums[1]];
    let program = key.program(&outputs, parts.messages, sums).expect("an honest root");
    let code = program.bytecode(budget);
    let batches = code.run(&outputs, parts.messages, sums).expect("the code holds");
    assert_eq!(batches, key.check(&outputs, parts.messages, sums).expect("the checks hold"));
    let hashes: Vec<[u8; 32]> = batches.iter().map(|b| keccak(&bytes(&b.to_words()))).collect();

    // The calls a sender makes: the statement and the opening's values to the first, each segment its messages and sums.
    let statement_words = 3 * code.statement as usize;
    let n_values = program.ops().iter().filter(|op| matches!(op, Op::OpeningValue { .. })).count();
    let statement = &parts.messages[0][..statement_words];
    let values = &parts.messages[1][1..1 + 3 * n_values];
    let messages: Vec<u64> = [&parts.messages[0][statement_words..], parts.messages[1]].concat();
    let all_sums: Vec<F192> = [sums[0], sums[1]].concat();
    let (mut m, mut s) = (&messages[..], &all_sums[..]);
    let mut calls: Vec<Call> = Vec::new();
    for segment in &code.segments {
        let (mine, rest) = m.split_at(segment.messages as usize);
        let (my_sums, rest_sums) = s.split_at(segment.sums as usize);
        calls.push(Call {
            snapshot: Vec::new(),
            messages: mine.to_vec(),
            sums: my_sums.to_vec(),
        });
        (m, s) = (rest, rest_sums);
    }
    assert!(m.is_empty() && s.is_empty(), "the segments take every message and sum");
    let first: First<'_> = (&outputs[..], statement, values);
    chain(&code, first, &mut calls, 0);
    assert_eq!(run(&code, first, &calls), Ok(hashes.clone()));

    std::fs::create_dir_all(to).expect("the folder");
    let all_code: Vec<u8> = code.segments.iter().flat_map(|s| s.code.clone()).collect();
    std::fs::write(to.join("code.bin"), &all_code).expect("code.bin");
    let mut first_words = vec![outputs.len() as u64];
    first_words.extend(outputs.iter().flat_map(|o| *o.words()));
    first_words.extend(statement);
    first_words.extend(values);
    let write_calls = |dir: &Path, first_words: &[u64], calls: &[Call]| {
        std::fs::write(dir.join("first.bin"), bytes(first_words)).expect("first.bin");
        for (i, c) in calls.iter().enumerate() {
            std::fs::write(dir.join(format!("seg{i}.snapshot.bin")), &c.snapshot).expect("a snapshot");
            std::fs::write(dir.join(format!("seg{i}.messages.bin")), bytes(&c.messages)).expect("messages");
            std::fs::write(dir.join(format!("seg{i}.sums.bin")), sum_bytes(&c.sums)).expect("sums");
        }
    };
    write_calls(to, &first_words, &calls);
    std::fs::write(to.join("batches.bin"), hashes.concat()).expect("batches.bin");
    for name in ["public.bin", "statement.bin"] {
        std::fs::copy(from.join(name), to.join(name)).expect("the public words and the statement");
    }
    // Each batch's words and its rows' hint after its number, then changed rows and whether the batch settles them.
    let settle = to.join("settle");
    let _ = std::fs::remove_dir_all(&settle);
    std::fs::create_dir_all(&settle).expect("the settle folder");
    let mut settle_cases = 0;
    for (i, (batch, rows)) in parts.batches.iter().enumerate() {
        assert_eq!(batch, &batches[i], "the code leaves the split's batches");
        assert_eq!(batch.settle(rows), Ok(()));
        std::fs::write(settle.join(format!("batch{i}.bin")), bytes(&batch.to_words())).expect("a batch");
        std::fs::write(settle.join(format!("rows{i}.bin")), bytes(&rows[1..])).expect("rows");
        if calls_only {
            continue;
        }
        let hint = &rows[1..];
        let mut wrongs: Vec<Vec<u64>> = [1, hint.len() / 3, hint.len() / 2, hint.len() - 1]
            .into_iter()
            .map(|at| {
                let mut w = hint.to_vec();
                w[at] ^= 1 << (at % 64);
                w
            })
            .collect();
        wrongs.push(hint[..hint.len() - 1].to_vec());
        wrongs.push([hint, &[0]].concat());
        for wrong in wrongs {
            let holds = batch.settle(&[&[wrong.len() as u64][..], &wrong].concat()).is_ok();
            std::fs::write(settle.join(format!("case{settle_cases}.bin")), bytes(&wrong)).expect("a case");
            std::fs::write(
                settle.join(format!("case{settle_cases}.json")),
                serde_json::json!({ "batch": i, "holds": holds }).to_string(),
            )
            .expect("a case's result");
            settle_cases += 1;
        }
    }
    std::fs::write(settle.join("cases.json"), serde_json::json!({ "cases": settle_cases }).to_string()).expect("cases");
    let mut starts = vec![0];
    for s in &code.segments {
        starts.push(starts[starts.len() - 1] + s.code.len());
    }
    let segments: Vec<serde_json::Value> = (code.segments.iter())
        .map(|s| {
            serde_json::json!({
                "length": s.code.len(),
                "messages": s.messages,
                "sums": s.sums,
                "load": s.load.len(),
                "save": s.save.len(),
                "estimate": s.estimate,
            })
        })
        .collect();
    let hex = |h: &[u8]| h.iter().map(|b| format!("{b:02x}")).collect::<String>();
    let values_count = u32::try_from(n_values).expect("a values count");
    let meta = serde_json::json!({
        "code_hash": format!("0x{}", hex(&keccak(&all_code))),
        "deployment_hash": format!("0x{}", hex(&code.deployment_hash(values_count))),
        "registers": code.registers,
        "statement": code.statement,
        "values": n_values,
        "code_bytes": all_code.len(),
        "ops": program.ops().len(),
        "batches": batches.len(),
        "starts": starts,
        "segments": segments,
        "batch_shapes": batches.iter().zip(&parts.batches).map(|(b, (_, rows))| {
            let w = b.to_words();
            serde_json::json!({"depth": w[4], "lanes": w[5], "leaf": w[6], "queries": w[7], "point": w[8], "rows": rows.len()})
        }).collect::<Vec<_>>(),
    });
    std::fs::write(to.join("meta.json"), serde_json::to_string_pretty(&meta).expect("json")).expect("meta.json");
    println!("{meta}");
    if calls_only {
        return;
    }

    // Changed inputs: a word of the first segment's inputs, of a segment's messages or sums, or of a snapshot. In each
    // case the snapshots after the changed call are the ones the calls leave, and the expected result is the code's.
    let cases = to.join("cases");
    let _ = std::fs::remove_dir_all(&cases);
    std::fs::create_dir_all(&cases).expect("the cases' folder");
    let parse_first = |w: &[u64]| -> Option<(Vec<Output>, Vec<u64>, Vec<u64>)> {
        let n_out = usize::try_from(*w.first()?).ok()?;
        let (outs, rest) = w.get(1..)?.split_at_checked(n_out.checked_mul(4)?)?;
        let (st, vals) = rest.split_at_checked(statement_words)?;
        if vals.len() != values.len() {
            return None;
        }
        let outs = outs.chunks(4).map(|c| Output::new(c.try_into().expect("four words"))).collect();
        Some((outs, st.to_vec(), vals.to_vec()))
    };
    let mut n = 0;
    let mut case = |first_words: Vec<u64>, mut calls: Vec<Call>, from: usize, keep_snapshot: bool| {
        let expect = match parse_first(&first_words) {
            None => Err(0),
            Some((outs, st, vals)) => {
                let first: First<'_> = (&outs, &st, &vals);
                if !keep_snapshot {
                    chain(&code, first, &mut calls, from);
                }
                run(&code, first, &calls)
            }
        };
        let dir = cases.join(n.to_string());
        std::fs::create_dir_all(&dir).expect("a case");
        write_calls(&dir, &first_words, &calls);
        let hex = |h: &[u8; 32]| h.iter().map(|b| format!("{b:02x}")).collect::<String>();
        let json = match &expect {
            Err(i) => serde_json::json!({ "refuses": i }),
            Ok(h) => serde_json::json!({ "refuses": -1, "batches": h.iter().map(hex).collect::<Vec<_>>() }),
        };
        std::fs::write(dir.join("expect.json"), json.to_string()).expect("expect.json");
        n += 1;
    };
    let step = (first_words.len() / 24).max(1);
    for at in (0..first_words.len()).step_by(step) {
        let mut wrong = first_words.clone();
        wrong[at] ^= 1 << (at % 64);
        case(wrong, calls.clone(), 0, false);
    }
    for i in 0..calls.len() {
        let step = (calls[i].messages.len() / 12).max(1);
        for at in (0..calls[i].messages.len()).step_by(step) {
            let mut changed = calls.clone();
            changed[i].messages[at] ^= 1 << (at % 64);
            case(first_words.clone(), changed, i, false);
        }
        for at in 0..calls[i].sums.len() {
            let mut changed = calls.clone();
            changed[i].sums[at] += F192::ONE;
            case(first_words.clone(), changed, i, false);
        }
        if i > 0 {
            // A snapshot not the last call's: refused before anything runs.
            let mut changed = calls.clone();
            let at = changed[i].snapshot.len() / 2;
            changed[i].snapshot[at] ^= 1;
            case(first_words.clone(), changed, i, true);
        }
    }
    std::fs::write(to.join("cases.json"), serde_json::json!({ "cases": n }).to_string()).expect("cases.json");
    println!("{n} cases");
}
