//! What a session costs, as the server charges it and the agent checks it.

use anyhow::{Result, ensure};

/// Costs are whole cents, so a note's total does not tell which sessions it paid.
pub const CENT: u64 = 10_000;

/// What a session pays for what its calls cost: that and `fee` percent of it, in whole cents, rounded up.
pub fn price(usage: u64, fee: u64) -> u64 {
    usage.saturating_mul(100 + fee).div_ceil(100).div_ceil(CENT).saturating_mul(CENT)
}

/// The most a session's calls may cost for its price to stay within the cap.
pub fn allowance(cap: u64, fee: u64) -> u64 {
    cap * 100 / (100 + fee) / CENT * CENT
}

/// Whether sessions can be charged at a pool's cap and a fee. A cost is whole cents, so the cap must be too.
pub fn chargeable(cap: u64, fee: u64) -> Result<()> {
    ensure!(fee <= 100, "a fee of {fee} percent is more than what is spent");
    ensure!(cap.is_multiple_of(CENT) && allowance(cap, fee) > 0, "the pool's cap of {cap} is no whole number of cents");
    Ok(())
}
