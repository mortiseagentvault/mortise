//! Values as bytes: words little-endian, a hash as its digest.

use credit::Hash;
use leanvm_guest::as_words_unchecked;

/// A type made of words alone, any of which make one.
///
/// # Safety
///
/// `repr(C)` or an array, of `u64` only, with no padding.
pub unsafe trait Plain: Sized {}
// SAFETY: `repr(C)` structs of words, as their definitions say.
unsafe impl Plain for credit::Public {}
unsafe impl Plain for leansphincs::PublicKey {}
unsafe impl Plain for leansphincs::Signature {}

pub fn to_bytes<T: Plain>(value: &T) -> Vec<u8> {
    // SAFETY: words, by `Plain`.
    unsafe { as_words_unchecked(value) }.iter().flat_map(|word| word.to_le_bytes()).collect()
}

/// The value these bytes are, if they are as many as it has.
pub fn from_bytes<T: Plain>(bytes: &[u8]) -> Option<T> {
    if bytes.len() != size_of::<T>() {
        return None;
    }
    let words: Vec<u64> = bytes.chunks_exact(8).map(|word| u64::from_le_bytes(word.try_into().unwrap())).collect();
    // SAFETY: as many aligned words as `T`, and any words make one, by `Plain`.
    Some(unsafe { words.as_ptr().cast::<T>().read() })
}

pub fn bytes(hash: Hash) -> [u8; 32] {
    let mut out = [0; 32];
    out.chunks_mut(8).zip(hash).for_each(|(chunk, word)| chunk.copy_from_slice(&word.to_le_bytes()));
    out
}

pub fn words(bytes: [u8; 32]) -> Hash {
    core::array::from_fn(|k| u64::from_le_bytes(bytes[8 * k..8 * k + 8].try_into().unwrap()))
}

pub fn hex(bytes: &[u8]) -> String {
    bytes.iter().fold(String::from("0x"), |text, byte| text + &format!("{byte:02x}"))
}

pub fn from_hex(text: &str) -> Option<Vec<u8>> {
    let text = text.strip_prefix("0x").unwrap_or(text);
    if !text.len().is_multiple_of(2) || !text.bytes().all(|digit| digit.is_ascii_hexdigit()) {
        return None;
    }
    (0..text.len()).step_by(2).map(|at| u8::from_str_radix(&text[at..at + 2], 16).ok()).collect()
}
