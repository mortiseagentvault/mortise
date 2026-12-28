//! Links the program where leanVM runs it.
fn main() {
    println!("cargo::rustc-link-arg-bins=-T{}/../../policy-vaults/leanvm/sdk/link.ld", env!("CARGO_MANIFEST_DIR"));
}
