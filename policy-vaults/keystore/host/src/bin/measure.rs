//! What each part of the program costs: its cycles, its committed size, and its instructions.
//!
//! usage: measure [profile directory]

use keystore_host::fixture::{State, User};
use keystore_host::outputs;

fn main() {
    let dir = std::env::args().nth(1);
    let user = User::new();
    let program = keystore_host::program();
    for (state, name) in [(State::live(&user), "first"), (State::updated(&user), "second")] {
        let request = user.request(0, &state);
        println!("{name} policy: its proof is {} bytes", 8 * request.proof.len());
        let parts = request.parts().expect("the policy's proof stands");
        for (i, (advice, output)) in parts
            .advice
            .iter()
            .zip(outputs(&request.public, &parts.links))
            .enumerate()
        {
            let counts = program.profile(advice).expect("the program accepts");
            assert_eq!(program.output_of(advice).unwrap(), output, "part {}", i + 1);
            let size = program.measure(advice).map_or_else(
                |e| e.to_string(),
                |s| {
                    format!(
                        "{} committed words, rows {:?}",
                        s.committed,
                        s.base_counts.values().collect::<Vec<_>>()
                    )
                },
            );
            println!("  part {}: {} cycles, {size}", i + 1, counts.iter().sum::<u64>());
            if let Some(dir) = &dir {
                let text = counts.iter().map(u64::to_string).collect::<Vec<_>>().join("\n");
                std::fs::write(format!("{dir}/{name}-{}.profile", i + 1), text).unwrap();
            }
        }
    }
}
