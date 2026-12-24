//! What the first part costs as the tries grow: deep <full> <sparse> ...
use keystore_host::fixture::{State, User};
use keystore_host::heights;

fn main() {
    let user = User::new();
    let program = keystore_host::program();
    println!("{:?}", heights());
    let args: Vec<usize> = std::env::args().skip(1).map(|a| a.parse().unwrap()).collect();
    for depth in args.chunks_exact(2) {
        let state = State::deep(&user, user.second_commitment(), depth[0], depth[1]);
        let parts = user.request(0, &state).parts().unwrap();
        let stats = program.measure(&parts.advice[0]).unwrap();
        println!(
            "{} full, {} sparse: {:?}",
            depth[0],
            depth[1],
            stats.base_counts.values().collect::<Vec<_>>()
        );
    }
}
