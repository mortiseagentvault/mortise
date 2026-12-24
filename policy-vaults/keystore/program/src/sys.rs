//! What `std` asks of its host: memory, copies, and a stop.
//!
//! A run ends before its memory does, so nothing is ever freed.

use core::alloc::{GlobalAlloc, Layout};
use core::arch::{asm, global_asm};
use core::ptr::addr_of_mut;

unsafe extern "C" {
    /// The first byte past the program's own data, and the first one the heap leaves to the stack (`link.ld`).
    static mut __heap: u8;
    static __heap_end: u8;
}

/// The end of the last block handed out; zero before the first.
static mut END: usize = 0;

/// Blocks one after another, the last of which grows in place.
struct Bump;

#[global_allocator]
static HEAP: Bump = Bump;

impl Bump {
    /// Take the end of the heap to `end`, unless the stack's part starts there: a prover's advice may ask for any size.
    unsafe fn grow(end: usize) {
        if end > &raw const __heap_end as usize {
            stop();
        }
        // SAFETY: the static is this type's alone, and the machine has one thread.
        unsafe { END = end };
    }
}

// SAFETY: every block starts past the one before it, aligned as asked, and ends before the stack's part of RAM.
unsafe impl GlobalAlloc for Bump {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        // SAFETY: the static is this type's alone, and the machine has one thread.
        unsafe {
            let end = if END == 0 { addr_of_mut!(__heap) as usize } else { END };
            let start = end.next_multiple_of(layout.align());
            // A layout's size is below 2^63, so the sum does not wrap.
            Self::grow(start + layout.size());
            start as *mut u8
        }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        // SAFETY: the caller's. Memory never written is zero, and none is handed out twice: the heap's end only grows.
        unsafe { self.alloc(layout) }
    }

    unsafe fn dealloc(&self, _: *mut u8, _: Layout) {}

    unsafe fn realloc(&self, block: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        // A smaller block stays where it is: were the heap's end moved back, a later block would not start as zeros.
        if size <= layout.size() {
            return block;
        }
        // SAFETY: the caller's: the block is `layout`'s, and its bytes are what both blocks hold.
        unsafe {
            if block as usize + layout.size() == END {
                Self::grow(block as usize + size);
                return block;
            }
            let new = self.alloc(Layout::from_size_align_unchecked(size, layout.align()));
            core::ptr::copy_nonoverlapping(block, new, layout.size());
            new
        }
    }
}

// `memcpy` on whole words, eight at a time; anything else goes byte by byte.
//
// Every buffer here is words, so the bytes' path is for messages of panics alone.
global_asm!(
    ".globl memcpy",
    ".type memcpy, @function",
    "memcpy:",
    "    mv a3, a0",
    "    or a4, a0, a1",
    "    or a4, a4, a2",
    "    andi a4, a4, 7",
    "    bnez a4, 5f",
    "    andi a4, a2, -64",
    "    beqz a4, 2f",
    "    add a4, a1, a4",
    "1:",
    "    ld t0, 0(a1)",
    "    ld t1, 8(a1)",
    "    ld t2, 16(a1)",
    "    ld t3, 24(a1)",
    "    ld t4, 32(a1)",
    "    ld t5, 40(a1)",
    "    ld t6, 48(a1)",
    "    ld a5, 56(a1)",
    "    sd t0, 0(a3)",
    "    sd t1, 8(a3)",
    "    sd t2, 16(a3)",
    "    sd t3, 24(a3)",
    "    sd t4, 32(a3)",
    "    sd t5, 40(a3)",
    "    sd t6, 48(a3)",
    "    sd a5, 56(a3)",
    "    addi a1, a1, 64",
    "    addi a3, a3, 64",
    "    bne a1, a4, 1b",
    "2:",
    "    andi a4, a2, 56",
    "    beqz a4, 4f",
    "    add a4, a1, a4",
    "3:",
    "    ld t0, 0(a1)",
    "    addi a1, a1, 8",
    "    sd t0, 0(a3)",
    "    addi a3, a3, 8",
    "    bne a1, a4, 3b",
    "4:",
    "    ret",
    "5:",
    "    beqz a2, 4b",
    "    add a2, a1, a2",
    "6:",
    "    lbu t0, 0(a1)",
    "    addi a1, a1, 1",
    "    sb t0, 0(a3)",
    "    addi a3, a3, 1",
    "    bne a1, a2, 6b",
    "    ret",
    ".size memcpy, . - memcpy",
);

/// Stop the run, which has then no output and no proof.
fn stop() -> ! {
    // SAFETY: an illegal instruction traps.
    unsafe { asm!("unimp", options(noreturn)) }
}

/// The message stays where it is, `at` and `len` in the registers a host's debugger reads.
#[unsafe(no_mangle)]
extern "C" fn sys_panic(at: *const u8, len: usize) -> ! {
    // SAFETY: as above.
    unsafe { asm!("unimp", in("a0") at, in("a1") len, options(noreturn)) }
}

#[unsafe(no_mangle)]
extern "C" fn sys_halt() -> ! {
    stop()
}

/// Only `HashMap` asks, for its iteration order: no result depends on it, and a run must be repeatable.
#[unsafe(no_mangle)]
unsafe extern "C" fn sys_rand(to: *mut u32, words: usize) {
    // SAFETY: the caller's.
    unsafe { core::ptr::write_bytes(to, 0x5A, words) }
}

// What follows is linked by `std` or by a prover's dependencies, and never reached: each stops the run.

#[unsafe(no_mangle)]
extern "Rust" fn __getrandom_v03_custom(_: *mut u8, _: usize) -> Result<(), ()> {
    stop()
}

#[unsafe(no_mangle)]
extern "C" fn sys_alloc_aligned(_: usize, _: usize) -> *mut u8 {
    stop()
}

#[unsafe(no_mangle)]
extern "C" fn sys_alloc_words(_: usize) -> *mut u32 {
    stop()
}

#[unsafe(no_mangle)]
extern "C" fn sys_read(_: u32, _: *mut u8, _: usize) -> usize {
    stop()
}

/// A panic's message goes to the standard error, which there is none of.
#[unsafe(no_mangle)]
extern "C" fn sys_write(_: u32, _: *const u8, _: usize) {}

/// No variable is set.
#[unsafe(no_mangle)]
extern "C" fn sys_getenv(_: *mut u32, _: usize, _: *const u8, _: usize) -> usize {
    usize::MAX
}

#[unsafe(no_mangle)]
extern "C" fn sys_argc() -> usize {
    0
}

#[unsafe(no_mangle)]
extern "C" fn sys_argv(_: *mut u32, _: usize, _: usize) -> usize {
    stop()
}
