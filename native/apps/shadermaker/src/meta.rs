// SPDX-License-Identifier: GPL-3.0-or-later
//! Sidecar metadata (`<render.pack>.meta`) for incremental `render.pack` rebuilds.
//!
//! Stores a deterministic snapshot of the core translator settings (without the per-boot
//! adapter LUID), `sun_tiles`, active `shader-replace` fingerprints, per-hash `rules_for`
//! digests, mesh/pixel `pairs` (with required-variant masks), known program hashes, and
//! final `pack_len`, protected by a trailing BLAKE3 checksum.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write;
use std::path::{Path, PathBuf};

pub const VERSION: &str = "vodka-native-meta-v1";

pub fn meta_path(pack: &Path) -> PathBuf {
    let mut os = pack.as_os_str().to_os_string();
    os.push(".meta");
    PathBuf::from(os)
}

pub fn hex_encode(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        let _ = write!(out, "{b:02x}");
    }
    out
}

pub fn hex_decode<const N: usize>(text: &str) -> Result<[u8; N], String> {
    if text.len() != N * 2 || !text.is_ascii() {
        return Err(format!("expected {} hex characters", N * 2));
    }
    let mut out = [0u8; N];
    let bytes = text.as_bytes();
    for i in 0..N {
        let pair = std::str::from_utf8(&bytes[i * 2..i * 2 + 2]).map_err(|_| "invalid hex")?;
        out[i] = u8::from_str_radix(pair, 16).map_err(|_| "invalid hex")?;
    }
    Ok(out)
}

fn parse_hash(text: &str) -> Result<u64, String> {
    if text.len() != 16 || !text.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(format!("invalid 16-hex hash: {text}"));
    }
    u64::from_str_radix(text, 16).map_err(|_| format!("invalid 16-hex hash: {text}"))
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PackMeta {
    pub core_settings: String,
    pub pack_len: usize,
    pub sun_tiles: BTreeSet<u64>,
    pub replacements: BTreeMap<(u64, u8), [u8; 16]>,
    pub rules: BTreeMap<u64, [u8; 8]>,
    /// Mesh/pixel pairs mapped to a 2-bit required mask: bit 0 = `!quad`, bit 1 = `quad`.
    pub pairs: BTreeMap<(u64, u64), u8>,
    pub programs: BTreeSet<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MetaDiff {
    /// Program hashes that must be excluded from `base` (and translated if in `current.programs`).
    pub dirty_hashes: BTreeSet<u64>,
    /// Pairs in `current` whose joined halves must be built.
    pub pairs_to_build: BTreeSet<(u64, u64)>,
    /// Pairs from `base` that were removed, invalidated by a dirty shader, or changed requirement.
    /// Non-empty means all joined halves in `base` must be dropped and replaced by `pairs_to_build`.
    pub invalidated_pairs: BTreeSet<(u64, u64)>,
    /// Count of distinct changed pairs (added + invalidated) for logging.
    pub changed_pairs: usize,
}

impl PackMeta {
    pub fn pairs_with_flags(
        pairs: &BTreeSet<(u64, u64)>,
        required: &BTreeSet<(u64, u64, bool)>,
    ) -> BTreeMap<(u64, u64), u8> {
        pairs
            .iter()
            .map(|&(mesh, pixel)| {
                let mask = u8::from(required.contains(&(mesh, pixel, false)))
                    | (u8::from(required.contains(&(mesh, pixel, true))) << 1);
                ((mesh, pixel), mask)
            })
            .collect()
    }

    pub fn encode(&self) -> String {
        assert!(
            !self.core_settings.is_empty()
                && !self.core_settings.contains('\n')
                && !self.core_settings.contains('\r'),
            "core_settings must be a non-empty single line"
        );
        let approx = 256
            + self.core_settings.len()
            + self.sun_tiles.len() * 21
            + self.replacements.len() * 58
            + self.rules.len() * 40
            + self.pairs.len() * 42
            + self.programs.len() * 22;
        let mut out = String::with_capacity(approx);
        let _ = writeln!(out, "{VERSION}");
        let _ = writeln!(out, "core {}", self.core_settings);
        let _ = writeln!(out, "pack_len {}", self.pack_len);
        for &h in &self.sun_tiles {
            let _ = writeln!(out, "sun {h:016x}");
        }
        for (&(h, stage), digest) in &self.replacements {
            let _ = writeln!(out, "rep {h:016x} {stage} {}", hex_encode(digest));
        }
        for (&h, digest) in &self.rules {
            let _ = writeln!(out, "rule {h:016x} {}", hex_encode(digest));
        }
        for (&(mesh, pixel), &mask) in &self.pairs {
            let _ = writeln!(out, "pair {mesh:016x} {pixel:016x} {mask}");
        }
        for &h in &self.programs {
            let _ = writeln!(out, "prog {h:016x}");
        }
        let checksum = blake3::hash(out.as_bytes()).to_hex();
        let _ = writeln!(out, "blake3 {checksum}");
        out
    }

    pub fn decode(text: &str) -> Result<Self, String> {
        let trimmed = text.strip_suffix('\n').ok_or("missing trailing newline")?;
        let (body_no_nl, last_line) = trimmed.rsplit_once('\n').ok_or("metadata too short")?;
        let want_hex = last_line
            .strip_prefix("blake3 ")
            .ok_or("missing trailing blake3 checksum")?;
        if want_hex.len() != 64 || !want_hex.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err("invalid trailing blake3 checksum".to_owned());
        }
        let body = &text[..=body_no_nl.len()];
        let got_hex = blake3::hash(body.as_bytes()).to_hex();
        if got_hex.as_str() != want_hex {
            return Err("metadata checksum mismatch".to_owned());
        }

        let mut lines = body.lines();
        let version = lines.next().ok_or("missing metadata version")?;
        if version != VERSION {
            return Err(format!("unsupported metadata version: {version}"));
        }

        let mut core_settings: Option<String> = None;
        let mut pack_len: Option<usize> = None;
        let mut sun_tiles = BTreeSet::new();
        let mut replacements = BTreeMap::new();
        let mut rules = BTreeMap::new();
        let mut pairs = BTreeMap::new();
        let mut programs = BTreeSet::new();

        for line in lines {
            if let Some(rest) = line.strip_prefix("core ") {
                if rest.is_empty() || core_settings.replace(rest.to_owned()).is_some() {
                    return Err("invalid or duplicate core line".to_owned());
                }
            } else if let Some(rest) = line.strip_prefix("pack_len ") {
                let len: usize = rest.parse().map_err(|_| "invalid pack_len")?;
                if pack_len.replace(len).is_some() {
                    return Err("duplicate pack_len line".to_owned());
                }
            } else if let Some(rest) = line.strip_prefix("sun ") {
                let h = parse_hash(rest)?;
                if !sun_tiles.insert(h) {
                    return Err("duplicate sun entry".to_owned());
                }
            } else if let Some(rest) = line.strip_prefix("rep ") {
                let parts: Vec<&str> = rest.split(' ').collect();
                let [h_s, stage_s, digest_s] = parts.as_slice() else {
                    return Err("malformed rep line".to_owned());
                };
                let h = parse_hash(h_s)?;
                let stage: u8 = stage_s.parse().map_err(|_| "invalid rep stage")?;
                if stage >= 5 {
                    return Err("rep stage out of range".to_owned());
                }
                let digest = hex_decode::<16>(digest_s)?;
                if replacements.insert((h, stage), digest).is_some() {
                    return Err("duplicate rep entry".to_owned());
                }
            } else if let Some(rest) = line.strip_prefix("rule ") {
                let parts: Vec<&str> = rest.split(' ').collect();
                let [h_s, digest_s] = parts.as_slice() else {
                    return Err("malformed rule line".to_owned());
                };
                let h = parse_hash(h_s)?;
                let digest = hex_decode::<8>(digest_s)?;
                if rules.insert(h, digest).is_some() {
                    return Err("duplicate rule entry".to_owned());
                }
            } else if let Some(rest) = line.strip_prefix("pair ") {
                let parts: Vec<&str> = rest.split(' ').collect();
                let [m_s, p_s, mask_s] = parts.as_slice() else {
                    return Err("malformed pair line".to_owned());
                };
                let mesh = parse_hash(m_s)?;
                let pixel = parse_hash(p_s)?;
                let mask: u8 = mask_s.parse().map_err(|_| "invalid pair mask")?;
                if mask > 3 {
                    return Err("pair mask out of range".to_owned());
                }
                if pairs.insert((mesh, pixel), mask).is_some() {
                    return Err("duplicate pair entry".to_owned());
                }
            } else if let Some(rest) = line.strip_prefix("prog ") {
                let h = parse_hash(rest)?;
                if !programs.insert(h) {
                    return Err("duplicate prog entry".to_owned());
                }
            } else {
                return Err(format!("unknown metadata line: {line}"));
            }
        }

        Ok(Self {
            core_settings: core_settings.ok_or("missing core settings")?,
            pack_len: pack_len.ok_or("missing pack_len")?,
            sun_tiles,
            replacements,
            rules,
            pairs,
            programs,
        })
    }

    pub fn load(path: &Path) -> Result<Self, String> {
        let text = std::fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))?;
        Self::decode(&text)
    }

    /// Computes exact per-shader and per-pair invalidation between `base` and `current`.
    /// Caller must already have verified `base.core_settings == current.core_settings`.
    pub fn diff(base: &Self, current: &Self) -> MetaDiff {
        let mut dirty_hashes = BTreeSet::new();

        // Programs added to or removed from the game/wanted set.
        for &h in base.programs.symmetric_difference(&current.programs) {
            dirty_hashes.insert(h);
        }

        // SUN_TILES additions or removals.
        for &h in base.sun_tiles.symmetric_difference(&current.sun_tiles) {
            dirty_hashes.insert(h);
        }

        // Active shader-replace additions, edits, or removals.
        for (&(h, stage), digest) in &base.replacements {
            if current.replacements.get(&(h, stage)) != Some(digest) {
                dirty_hashes.insert(h);
            }
        }
        for (&(h, stage), digest) in &current.replacements {
            if base.replacements.get(&(h, stage)) != Some(digest) {
                dirty_hashes.insert(h);
            }
        }

        // Per-hash rules_for additions, edits, or removals.
        for (&h, digest) in &base.rules {
            if current.rules.get(&h) != Some(digest) {
                dirty_hashes.insert(h);
            }
        }
        for (&h, digest) in &current.rules {
            if base.rules.get(&h) != Some(digest) {
                dirty_hashes.insert(h);
            }
        }

        // Ignore hashes that exist in neither base nor current program sets (e.g. an unused
        // replacement file for a shader absent from this title build).
        dirty_hashes.retain(|h| base.programs.contains(h) || current.programs.contains(h));

        // Pair diff:
        // - `added_pairs`: pairs in `current` absent from `base`.
        // - `invalidated_pairs`: pairs in `base` that were removed, reference a dirty shader,
        //   or changed required-variant mask.
        let mut added_pairs = BTreeSet::new();
        for &pair in current.pairs.keys() {
            if !base.pairs.contains_key(&pair) {
                added_pairs.insert(pair);
            }
        }
        let mut invalidated_pairs = BTreeSet::new();
        for (&(mesh, pixel), &base_mask) in &base.pairs {
            let current_mask = current.pairs.get(&(mesh, pixel)).copied();
            if current_mask != Some(base_mask)
                || dirty_hashes.contains(&mesh)
                || dirty_hashes.contains(&pixel)
            {
                invalidated_pairs.insert((mesh, pixel));
            }
        }

        let changed_pairs = added_pairs.len() + invalidated_pairs.len();
        let pairs_to_build = if !invalidated_pairs.is_empty() {
            // Because joined mesh halves are stored under `mesh ^ link_key`, any removed or
            // invalidated pair drops all joined halves from `base` and rebuilds all current pairs.
            current.pairs.keys().copied().collect()
        } else {
            added_pairs
        };

        MetaDiff {
            dirty_hashes,
            pairs_to_build,
            invalidated_pairs,
            changed_pairs,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample() -> PackMeta {
        PackMeta {
            core_settings: "sources 1234abcd loops 4096 views 999999/606783 wave32 true".to_owned(),
            pack_len: 12345,
            sun_tiles: BTreeSet::from([0x2f03_a2df_1050_3cef, 0x9991_e29f_eaa2_6e3e]),
            replacements: BTreeMap::from([
                ((0x1111_2222_3333_4444, 3), [0xaa; 16]),
                ((0x5555_6666_7777_8888, 2), [0xbb; 16]),
            ]),
            rules: BTreeMap::from([(0x9999_aaaa_bbbb_cccc, [0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0])]),
            pairs: BTreeMap::from([
                ((0x0000_0000_0000_0010, 0x0000_0000_0000_0020), 3),
                ((0x0000_0000_0000_0030, 0x0000_0000_0000_0040), 0),
            ]),
            programs: BTreeSet::from([
                0x0000_0000_0000_0010,
                0x0000_0000_0000_0020,
                0x0000_0000_0000_0030,
                0x0000_0000_0000_0040,
                0x1111_2222_3333_4444,
                0x2f03_a2df_1050_3cef,
                0x5555_6666_7777_8888,
                0x9991_e29f_eaa2_6e3e,
                0x9999_aaaa_bbbb_cccc,
            ]),
        }
    }

    #[test]
    fn pack_meta_round_trips_and_handles_empty_tables() {
        let full = sample();
        let encoded = full.encode();
        assert!(encoded.starts_with(&format!("{VERSION}\n")));
        assert_eq!(PackMeta::decode(&encoded), Ok(full));

        let empty = PackMeta {
            core_settings: "sources deadbeef".to_owned(),
            pack_len: 0,
            sun_tiles: BTreeSet::new(),
            replacements: BTreeMap::new(),
            rules: BTreeMap::new(),
            pairs: BTreeMap::new(),
            programs: BTreeSet::new(),
        };
        assert_eq!(PackMeta::decode(&empty.encode()), Ok(empty));
    }

    #[test]
    fn pack_meta_rejects_corruption_truncation_and_malformed_lines() {
        let encoded = sample().encode();
        // Flip a byte in the body.
        let mut flipped_body = encoded.clone().into_bytes();
        let core_pos = encoded.find("4096").unwrap();
        flipped_body[core_pos] = b'5';
        assert!(PackMeta::decode(&String::from_utf8(flipped_body).unwrap()).is_err());

        // Flip a byte in the trailing blake3 checksum.
        let mut flipped_sum = encoded.clone().into_bytes();
        let last = flipped_sum.len() - 2;
        flipped_sum[last] = if flipped_sum[last] == b'0' { b'1' } else { b'0' };
        assert!(PackMeta::decode(&String::from_utf8(flipped_sum).unwrap()).is_err());

        // Truncated or appended garbage.
        assert!(PackMeta::decode(&encoded[..encoded.len() - 10]).is_err());
        assert!(PackMeta::decode(&format!("{encoded}extra\n")).is_err());
        assert!(PackMeta::decode(&encoded[..encoded.len() - 1]).is_err());

        // Helper that re-signs a crafted body with a valid checksum to test parser checks.
        let sign = |body: &str| {
            let sum = blake3::hash(body.as_bytes()).to_hex();
            format!("{body}blake3 {sum}\n")
        };
        assert!(PackMeta::decode(&sign("vodka-native-meta-v2\ncore ok\npack_len 1\n")).is_err());
        assert!(PackMeta::decode(&sign(&format!("{VERSION}\npack_len 1\n"))).is_err());
        assert!(PackMeta::decode(&sign(&format!("{VERSION}\ncore ok\n"))).is_err());
        assert!(PackMeta::decode(&sign(&format!("{VERSION}\ncore ok\npack_len 1\nunknown x\n"))).is_err());
        assert!(PackMeta::decode(&sign(&format!("{VERSION}\ncore ok\npack_len 1\nsun 0000000000000001\nsun 0000000000000001\n"))).is_err());
        assert!(PackMeta::decode(&sign(&format!("{VERSION}\ncore ok\npack_len 1\nrep 0000000000000001 5 {}\n", "00".repeat(16)))).is_err());
        assert!(PackMeta::decode(&sign(&format!("{VERSION}\ncore ok\npack_len 1\npair 0000000000000001 0000000000000002 4\n"))).is_err());
    }

    #[test]
    fn pack_meta_diff_computes_exact_dirty_hashes_and_pairs() {
        let base = sample();
        // Identical -> zero dirty hashes, zero changed pairs.
        let same = PackMeta::diff(&base, &base);
        assert!(same.dirty_hashes.is_empty());
        assert!(same.pairs_to_build.is_empty());
        assert!(same.invalidated_pairs.is_empty());
        assert_eq!(same.changed_pairs, 0);

        // 1. Replacement edited, replacement deleted, rule added, sun tile removed, program added & removed.
        let mut next = base.clone();
        next.replacements.insert((0x1111_2222_3333_4444, 3), [0xcc; 16]); // edited
        next.replacements.remove(&(0x5555_6666_7777_8888, 2)); // deleted
        next.replacements.insert((0xdead_beef_cafe_babe, 3), [0xee; 16]); // unrelated hash not in programs
        next.rules.insert(0x9999_aaaa_bbbb_cccc, [0xff; 8]); // edited rule
        next.sun_tiles.remove(&0x9991_e29f_eaa2_6e3e); // removed sun tile
        next.programs.insert(0x0000_0000_0000_0099); // added program
        next.programs.remove(&0x0000_0000_0000_0030); // removed mesh program used in pair (0x30, 0x40)
        next.pairs.remove(&(0x0000_0000_0000_0030, 0x0000_0000_0000_0040));

        let diff = PackMeta::diff(&base, &next);
        assert_eq!(
            diff.dirty_hashes,
            BTreeSet::from([
                0x0000_0000_0000_0030,
                0x0000_0000_0000_0099,
                0x1111_2222_3333_4444,
                0x5555_6666_7777_8888,
                0x9991_e29f_eaa2_6e3e,
                0x9999_aaaa_bbbb_cccc,
            ])
        );
        // Unrelated replacement hash must NOT pollute dirty_hashes.
        assert!(!diff.dirty_hashes.contains(&0xdead_beef_cafe_babe));
        // Pair (0x30, 0x40) was removed -> invalidated_pairs non-empty -> rebuild all remaining current pairs.
        assert_eq!(diff.invalidated_pairs, BTreeSet::from([(0x30, 0x40)]));
        assert_eq!(diff.pairs_to_build, BTreeSet::from([(0x10, 0x20)]));
        assert_eq!(diff.changed_pairs, 1);

        // 2. Purely additive pair with no dirty hashes -> only build the new pair, keep base halves!
        let mut add_pair = base.clone();
        add_pair.pairs.insert((0x10, 0x40), 1);
        let diff_add = PackMeta::diff(&base, &add_pair);
        assert!(diff_add.dirty_hashes.is_empty());
        assert!(diff_add.invalidated_pairs.is_empty());
        assert_eq!(diff_add.pairs_to_build, BTreeSet::from([(0x10, 0x40)]));
        assert_eq!(diff_add.changed_pairs, 1);

        // 3. Pair referencing a dirty shader (replacement added for pixel 0x20) invalidates that pair.
        let mut dirty_pixel = base.clone();
        dirty_pixel.replacements.insert((0x20, 2), [0x77; 16]);
        let diff_px = PackMeta::diff(&base, &dirty_pixel);
        assert_eq!(diff_px.dirty_hashes, BTreeSet::from([0x20]));
        assert_eq!(diff_px.invalidated_pairs, BTreeSet::from([(0x10, 0x20)]));
        assert_eq!(diff_px.pairs_to_build, BTreeSet::from([(0x10, 0x20), (0x30, 0x40)]));
        assert_eq!(diff_px.changed_pairs, 1);

        // 4. Requirement change on an existing pair (speculative 0 -> required 1) invalidates it.
        let mut req_change = base.clone();
        req_change.pairs.insert((0x30, 0x40), 1);
        let diff_req = PackMeta::diff(&base, &req_change);
        assert!(diff_req.dirty_hashes.is_empty());
        assert_eq!(diff_req.invalidated_pairs, BTreeSet::from([(0x30, 0x40)]));
        assert_eq!(diff_req.pairs_to_build, BTreeSet::from([(0x10, 0x20), (0x30, 0x40)]));
        assert_eq!(diff_req.changed_pairs, 1);
    }
}
