//! Lock-free dynamic descriptor slot pool (`LARP_V2_DESC_FAST`, default on).
//!
//! Adapted from Larp More Better v0.9.1 (commit `8e9044a`), distributed under
//! the GNU General Public License v3.0 or later (see `ATTRIBUTION.md` and
//! `LICENSE`).

#![deny(unsafe_code)]

use std::sync::{
    OnceLock,
    atomic::{
        AtomicU8, AtomicU32, AtomicU64,
        Ordering::{Acquire, Relaxed, Release},
    },
};

static ENV_STATE: AtomicU8 = AtomicU8::new(0);

#[inline(always)]
pub(crate) fn env_enabled() -> bool {
    match ENV_STATE.load(Relaxed) {
        1 => false,
        2 => true,
        _ => init_env_enabled(),
    }
}

#[cold]
#[inline(never)]
fn init_env_enabled() -> bool {
    static ENABLED: OnceLock<bool> = OnceLock::new();
    let enabled = *ENABLED.get_or_init(|| {
        let enabled = crate::enabled_by_default("LARP_V2_DESC_FAST");
        tracing::info!(enabled, "descriptors: v2 fast lock-free dynamic slot pool (LARP_V2_DESC_FAST)");
        enabled
    });
    ENV_STATE.store(if enabled { 2 } else { 1 }, Relaxed);
    enabled
}

#[inline(always)]
pub(crate) fn enabled() -> bool {
    #[cfg(test)]
    match TEST_DESC_FAST_OVERRIDE.load(Relaxed) {
        1 => return false,
        2 => return true,
        _ => {}
    }
    env_enabled()
}

#[cfg(test)]
pub(crate) static TEST_DESC_FAST_OVERRIDE: AtomicU8 = AtomicU8::new(0);

#[cfg(test)]
#[allow(dead_code)]
pub(crate) struct DescFastOverride {
    previous: u8,
    _guard: std::sync::MutexGuard<'static, ()>,
}

#[cfg(test)]
#[allow(dead_code)]
impl DescFastOverride {
    pub(crate) fn new(enabled: bool) -> Self {
        Self::set(if enabled { 2 } else { 1 })
    }

    pub(crate) fn use_env() -> Self {
        Self::set(0)
    }

    fn set(mode: u8) -> Self {
        static LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());
        let guard = LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let previous = TEST_DESC_FAST_OVERRIDE.swap(mode, Relaxed);
        Self { previous, _guard: guard }
    }
}

#[cfg(test)]
impl Drop for DescFastOverride {
    fn drop(&mut self) {
        TEST_DESC_FAST_OVERRIDE.store(self.previous, Relaxed);
    }
}

#[repr(align(64))]
struct CachePaddedCursor(AtomicU32);

/// Each claimed bit belongs to its allocator until that owner gives it back.
/// Bits acquired during a multiword claim stay private until the claim succeeds.
pub(crate) struct AtomicSlotPool {
    total: u32,
    bits: Box<[AtomicU64]>,
    kept_mask: Box<[AtomicU64]>,
    cursor: CachePaddedCursor,
    run_cursor: CachePaddedCursor,
    free: AtomicU32,
}

fn low_bits(len: u32) -> u64 {
    if len == 64 { u64::MAX } else { (1 << len) - 1 }
}

/// The mask of a nonempty interval within word `w`.
fn word_mask(w: usize, start: u32, end: u32) -> u64 {
    let base = w as u32 * 64;
    let first = start.saturating_sub(base);
    let last = (end - base).min(64);
    low_bits(last) & !low_bits(first)
}

impl AtomicSlotPool {
    pub(crate) fn new(total: u32) -> Self {
        let words = total.div_ceil(64) as usize;
        let padding = if total.is_multiple_of(64) { 0 } else { !low_bits(total % 64) };
        Self {
            total,
            bits: (0..words)
                .map(|w| AtomicU64::new(if w + 1 == words { padding } else { 0 }))
                .collect(),
            kept_mask: (0..words).map(|_| AtomicU64::new(0)).collect(),
            cursor: CachePaddedCursor(AtomicU32::new(0)),
            run_cursor: CachePaddedCursor(AtomicU32::new(0)),
            free: AtomicU32::new(total),
        }
    }

    /// Includes in-flight allocations and releases until their accounting is
    /// complete. Callers use the bitmap itself to decide slot ownership.
    pub(crate) fn free(&self) -> u32 {
        let free = self.free.load(Relaxed);
        // A taker can debit a slot before its releaser credits it.
        if free <= self.total { free } else { 0 }
    }

    pub(crate) fn alloc(&self, n: u32) -> Option<u32> {
        if n == 0 || n > self.total {
            return None;
        }
        let words = self.bits.len();
        let cursor = self.cursor.0.load(Relaxed) as usize % words;
        for offset in 0..words {
            let w = (cursor + offset) % words;
            let word = &self.bits[w];
            let mut bits = word.load(Relaxed);
            match n {
                1 => {
                    while bits != u64::MAX {
                        let bit = (!bits).trailing_zeros();
                        let mask = 1 << bit;
                        let prev = word.fetch_or(mask, Acquire);
                        bits = prev | mask;
                        if prev & mask == 0 {
                            self.claimed(n, w, bits == u64::MAX);
                            return Some(w as u32 * 64 + bit);
                        }
                    }
                }
                64 => {
                    if bits == 0 && word.compare_exchange(0, u64::MAX, Acquire, Relaxed).is_ok() {
                        self.claimed(n, w, true);
                        return Some(w as u32 * 64);
                    }
                }
                _ => break,
            }
        }
        if n == 1 {
            return None;
        }

        let hint = self.run_cursor.0.load(Relaxed);
        self.claim_run(hint, n).or_else(|| (hint != 0).then(|| self.claim_run(0, n)).flatten())
    }

    fn claim_run(&self, mut from: u32, n: u32) -> Option<u32> {
        while let Some(start) = self.find_run(from, n) {
            let end = start + n;
            let first = (start / 64) as usize;
            let last = ((end - 1) / 64) as usize;
            let mut w = first;
            while w <= last {
                let mask = word_mask(w, start, end);
                let old = self.bits[w].load(Relaxed);
                if old & mask != 0 || self.bits[w].compare_exchange(old, old | mask, Acquire, Relaxed).is_err() {
                    break;
                }
                w += 1;
            }
            if w > last {
                self.free.fetch_sub(n, Relaxed);
                self.run_cursor.0.store(end % self.total, Relaxed);
                return Some(start);
            }
            for claimed in first..w {
                self.bits[claimed].fetch_and(!word_mask(claimed, start, end), Release);
            }
            from = start + 1;
        }
        None
    }

    fn claimed(&self, n: u32, word: usize, full: bool) {
        self.free.fetch_sub(n, Relaxed);
        if full {
            self.cursor.0.store(((word + 1) % self.bits.len()) as u32, Relaxed);
        }
    }

    fn find_run(&self, mut at: u32, n: u32) -> Option<u32> {
        let mut len = 0;
        while at < self.total {
            let offset = at % 64;
            let bits = self.bits[(at / 64) as usize].load(Relaxed) >> offset;
            if bits & 1 != 0 {
                at += bits.trailing_ones().min(self.total - at);
                len = 0;
            } else {
                let clear = bits.trailing_zeros().min(64 - offset);
                let start = at - len;
                len += clear;
                if len >= n {
                    return Some(start);
                }
                at += clear;
            }
        }
        None
    }

    pub(crate) fn mark_kept(&self, rel_slot: u32) {
        if rel_slot < self.total {
            self.kept_mask[(rel_slot / 64) as usize].fetch_or(1 << (rel_slot % 64), Release);
        }
    }

    pub(crate) fn clear_kept(&self, rel_slot: u32) {
        if rel_slot < self.total {
            self.kept_mask[(rel_slot / 64) as usize].fetch_and(!(1 << (rel_slot % 64)), Release);
        }
    }

    #[cfg_attr(not(test), allow(dead_code))]
    pub(crate) fn is_kept(&self, rel_slot: u32) -> bool {
        rel_slot < self.total
            && self.kept_mask[(rel_slot / 64) as usize].load(Acquire) & (1 << (rel_slot % 64)) != 0
    }

    /// Gives back slots from an owned allocation. The callback runs before
    /// the slot can be claimed again, so it can take the old resource safely.
    pub(crate) fn release_with(&self, at: u32, n: u32, mut on_taken_kept: impl FnMut(u32)) -> u32 {
        let end = at.saturating_add(n).min(self.total);
        if at >= end {
            return 0;
        }
        let first = (at / 64) as usize;
        let mut freed = 0;
        for w in first..=((end - 1) / 64) as usize {
            let taken = self.bits[w].load(Acquire) & word_mask(w, at, end);
            if taken == 0 {
                continue;
            }
            let kept = self.kept_mask[w].load(Acquire) & taken;
            let mut pending = kept;
            while pending != 0 {
                let bit = pending.trailing_zeros();
                on_taken_kept(w as u32 * 64 + bit);
                pending &= pending - 1;
            }
            if kept != 0 {
                self.kept_mask[w].fetch_and(!kept, Release);
            }
            let prev = self.bits[w].fetch_and(!taken, Release);
            freed += (prev & taken).count_ones();
        }
        if freed != 0 && self.free.fetch_add(freed, Relaxed) == 0 {
            self.cursor.0.store(first as u32, Relaxed);
        }
        freed
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{
        Barrier,
        atomic::{AtomicBool, Ordering::AcqRel},
    };

    #[test]
    fn v2_desc_fast_defaults_on_and_honors_opt_out() {
        crate::perf_flags::check_default_on(
            concat!(module_path!(), "::v2_desc_fast_defaults_on_and_honors_opt_out"),
            ["LARP_V2_DESC_FAST"],
            || [env_enabled()],
        );
    }

    #[test]
    fn atomic_slot_pool_packs_runs_that_do_not_divide_a_word() {
        let total = (1 << 17) - 256;
        for n in 2..=80 {
            let pool = AtomicSlotPool::new(total);
            let runs: Vec<_> = std::iter::from_fn(|| pool.alloc(n)).collect();
            assert_eq!(runs.len() as u32, total / n, "runs of {n}");
            for at in runs {
                assert_eq!(pool.release_with(at, n, |_| {}), n);
            }
            assert_eq!(pool.free(), total);
        }
    }

    #[test]
    fn atomic_slot_pool_places_a_long_run_beside_shorter_ones() {
        let pool = AtomicSlotPool::new((1 << 17) - 256);
        for _ in 0..2044 {
            assert!(pool.alloc(34).is_some());
        }
        assert!(pool.alloc(60).is_some());
    }

    #[test]
    fn atomic_slot_pool_finds_a_run_across_the_run_cursor() {
        let pool = AtomicSlotPool::new(256);
        let runs: Vec<_> = (0..7).map(|_| pool.alloc(34).unwrap()).collect();
        assert_eq!(pool.alloc(34), None);
        pool.release_with(runs[2], 34, |_| {});
        pool.release_with(runs[3], 34, |_| {});
        assert_eq!(pool.alloc(60), Some(runs[2]));
    }

    #[test]
    fn atomic_slot_pool_8thread_no_duplicates_and_exact_reclaim() {
        let total = 2048 + 13;
        let pool = AtomicSlotPool::new(total);
        let live: Vec<_> = (0..total).map(|_| AtomicBool::new(false)).collect();
        let barrier = Barrier::new(8);
        std::thread::scope(|scope| {
            for worker in 0..8 {
                let (pool, live, barrier) = (&pool, &live, &barrier);
                scope.spawn(move || {
                    barrier.wait();
                    for turn in 0..512 {
                        let n = [1, 16, 34, 47, 60, 64, 80, 128][(turn + worker) % 8];
                        let at = (0..1000)
                            .find_map(|_| {
                                let found = pool.alloc(n);
                                if found.is_none() {
                                    std::thread::yield_now();
                                }
                                found
                            })
                            .expect("room for all eight owners");
                        assert!(at + n <= total);
                        let mark = |slot: u32| (slot as usize + worker + turn).is_multiple_of(3);
                        for slot in at..at + n {
                            assert!(!live[slot as usize].swap(true, AcqRel), "overlap at {slot}");
                            assert!(!pool.is_kept(slot));
                            if mark(slot) {
                                pool.mark_kept(slot);
                            }
                        }

                        let mut next = (at..at + n).filter(|&slot| mark(slot));
                        for slot in at..at + n {
                            assert!(live[slot as usize].swap(false, AcqRel));
                        }
                        let freed = pool.release_with(at, n, |slot| {
                            assert_eq!(next.next(), Some(slot));
                            assert!(pool.is_kept(slot));
                            assert_ne!(pool.bits[(slot / 64) as usize].load(Acquire) & (1 << (slot % 64)), 0);
                        });
                        assert_eq!(freed, n);
                        assert_eq!(next.next(), None);
                    }
                });
            }
        });
        assert!(live.iter().all(|slot| !slot.load(Relaxed)));
        assert_eq!(pool.free(), total);
        assert_eq!(pool.alloc(total), Some(0));
        assert_eq!(pool.alloc(1), None);
        assert_eq!(pool.release_with(0, u32::MAX, |_| panic!("stale kept bit")), total);
        assert_eq!(pool.release_with(0, total, |_| panic!("already free")), 0);
        assert_eq!(pool.free(), total);

        let short = AtomicSlotPool::new(70);
        assert_eq!(short.alloc(1), Some(0));
        assert_eq!(short.alloc(64), Some(1), "64 slots across the word boundary");
        assert_eq!(short.alloc(16), None, "the last word is padded");
        short.mark_kept(2);
        short.clear_kept(2);
        assert_eq!(short.release_with(1, 64, |_| panic!("cleared kept bit")), 64);
    }
}
