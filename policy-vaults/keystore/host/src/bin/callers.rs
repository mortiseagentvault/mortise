//! Who calls a function of the program: callers <part> <address in hex>
use keystore_host::fixture::{State, User};

fn main() {
    let mut args = std::env::args().skip(1);
    let part = args.next().unwrap().parse::<usize>().unwrap() - 1;
    let target = u64::from_str_radix(args.next().unwrap().trim_start_matches("0x"), 16).unwrap();
    let user = User::new();
    let parts = user.request(0, &State::updated(&user)).parts().unwrap();
    let mut calls = keystore_host::program().callers(&parts.advice[part], target).unwrap();
    calls.sort_by_key(|c| std::cmp::Reverse(20 * c.1 + c.2));
    for (ra, n, size) in calls.iter().take(24) {
        println!("{:#x} {n} {size}", ra - 4);
    }
}
