//! Writes the VM's compiled circuits, which the program keeps in its image; `tests/keystore.rs` compares them.
fn main() {
    let words = leanvm::inside::Tapes::compile();
    let _checked = leanvm::inside::Tapes::check(&words);
    let bytes: Vec<u8> = words.iter().flat_map(|w| w.to_le_bytes()).collect();
    std::fs::write(std::env::args().nth(1).expect("a path"), &bytes).unwrap();
    println!("{} bytes", bytes.len());
}
