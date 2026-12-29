//! Fast, deterministic non-cryptographic hasher for internal shader compiler tables.
//! Replaces SipHash-1-3 (`std::collections::hash_map::RandomState`) on integer,
//! instruction-ID, block-ID and small-tuple keys without adding external crates.

use std::collections::{HashMap, HashSet};
use std::hash::{BuildHasher, Hasher};

const K: u64 = 0x517cc1b727220a95;

#[derive(Default, Clone, Copy, Debug)]
pub(crate) struct FxBuildHasher;

pub(crate) struct FxHasher(u64);

impl FxHasher {
    #[inline]
    fn add(&mut self, word: u64) {
        self.0 = (self.0.rotate_left(5) ^ word).wrapping_mul(K);
    }
}

impl Hasher for FxHasher {
    #[inline]
    fn finish(&self) -> u64 {
        self.0
    }

    #[inline]
    fn write(&mut self, mut bytes: &[u8]) {
        while bytes.len() >= 8 {
            let v = u64::from_ne_bytes(bytes[..8].try_into().unwrap());
            self.add(v);
            bytes = &bytes[8..];
        }
        if bytes.len() >= 4 {
            let v = u32::from_ne_bytes(bytes[..4].try_into().unwrap()) as u64;
            self.add(v);
            bytes = &bytes[4..];
        }
        if bytes.len() >= 2 {
            let v = u16::from_ne_bytes(bytes[..2].try_into().unwrap()) as u64;
            self.add(v);
            bytes = &bytes[2..];
        }
        if let Some(&b) = bytes.first() {
            self.add(b as u64);
        }
    }

    #[inline]
    fn write_u8(&mut self, i: u8) {
        self.add(i as u64);
    }
    #[inline]
    fn write_u16(&mut self, i: u16) {
        self.add(i as u64);
    }
    #[inline]
    fn write_u32(&mut self, i: u32) {
        self.add(i as u64);
    }
    #[inline]
    fn write_u64(&mut self, i: u64) {
        self.add(i);
    }
    #[inline]
    fn write_usize(&mut self, i: usize) {
        self.add(i as u64);
    }
    #[inline]
    fn write_i32(&mut self, i: i32) {
        self.add(i as u64);
    }
    #[inline]
    fn write_i64(&mut self, i: i64) {
        self.add(i as u64);
    }
}

impl BuildHasher for FxBuildHasher {
    type Hasher = FxHasher;
    #[inline]
    fn build_hasher(&self) -> Self::Hasher {
        FxHasher(0)
    }
}

pub(crate) type FxHashMap<K, V> = HashMap<K, V, FxBuildHasher>;
pub(crate) type FxHashSet<K> = HashSet<K, FxBuildHasher>;

#[allow(dead_code)]
#[inline]
pub(crate) fn fx_map<K, V>() -> FxHashMap<K, V> {
    HashMap::with_hasher(FxBuildHasher)
}

#[allow(dead_code)]
#[inline]
pub(crate) fn fx_map_with_capacity<K, V>(cap: usize) -> FxHashMap<K, V> {
    HashMap::with_capacity_and_hasher(cap, FxBuildHasher)
}

#[allow(dead_code)]
#[inline]
pub(crate) fn fx_set<K>() -> FxHashSet<K> {
    HashSet::with_hasher(FxBuildHasher)
}

#[allow(dead_code)]
#[inline]
pub(crate) fn fx_set_with_capacity<K>(cap: usize) -> FxHashSet<K> {
    HashSet::with_capacity_and_hasher(cap, FxBuildHasher)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fx_hasher_is_deterministic_across_slice_lengths_and_integers() {
        let bh = FxBuildHasher;
        let hash_bytes = |b: &[u8]| {
            let mut h = bh.build_hasher();
            h.write(b);
            h.finish()
        };
        let buf: Vec<u8> = (0u8..33).map(|i| i.wrapping_mul(37).wrapping_add(11)).collect();
        let mut seen = fx_set_with_capacity(34);
        for len in 0..=32 {
            let h1 = hash_bytes(&buf[..len]);
            let h2 = hash_bytes(&buf[..len]);
            assert_eq!(h1, h2, "deterministic for len {len}");
            assert!(seen.insert(h1), "collision on prefix len {len}");
        }

        let mut h = bh.build_hasher();
        h.write_u8(1);
        h.write_u16(2);
        h.write_u32(3);
        h.write_u64(4);
        h.write_usize(5);
        h.write_i32(-6);
        h.write_i64(-7);
        let first = h.finish();
        let mut h2 = bh.build_hasher();
        h2.write_u8(1);
        h2.write_u16(2);
        h2.write_u32(3);
        h2.write_u64(4);
        h2.write_usize(5);
        h2.write_i32(-6);
        h2.write_i64(-7);
        assert_eq!(first, h2.finish());
    }

    #[test]
    fn fx_map_and_set_helpers_round_trip() {
        let mut m = fx_map();
        m.insert((1u32, 2u32), 42usize);
        assert_eq!(m.get(&(1, 2)), Some(&42));
        let mut mc = fx_map_with_capacity(16);
        mc.insert(7u64, "ok");
        assert_eq!(mc.get(&7), Some(&"ok"));
        let mut s = fx_set();
        assert!(s.insert(99u32));
        assert!(!s.insert(99u32));
    }
}
