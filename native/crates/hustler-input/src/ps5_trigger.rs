//! The PS5 build's trigger effects as the title builds them, and the
//! DualSense's 11 bytes for each.
//!
//! Full Normal parity: 0-20 intensity scaling & boost, exact PS5 `scePadSetTriggerEffect`
//! parameter validation (rejecting out-of-range effects rather than clamping),
//! half-to-even slope rounding, and `AlwaysOnStiffness` (`stiffness` / `stiffer`).
//! Ported from Chris346logo/dualsense-ps5-parity 1.3 (GPL-3.0-or-later) and
//! `crates/larp-hle/src/modules/gameinput/ps5_trigger.rs`.

/// How strong the adaptive trigger effects are (F10 Trigger Strength, else
/// `LARP_DS_TRIGGER_STRENGTH`): 10 as the title has them, down to 1, 0 for
/// off; 11 to 20 stronger than the title has them ([`boost`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct Intensity(u8);

impl Intensity {
    pub(super) const STRONG: Self = Self(10);
    pub(super) const MEDIUM: Self = Self(7);
    pub(super) const WEAK: Self = Self(3);
    pub(super) const OFF: Self = Self(0);
    /// The maximum: the controller's full strength wherever the title sets any.
    pub(super) const FULL: Self = Self(20);

    /// Share kept at each level 0..=10 in 36ths (`MEDIUM = 2/3`, `WEAK = 1/3`).
    const SHARE: [u16; 11] = [0, 6, 9, 12, 15, 18, 21, 24, 28, 32, 36];

    pub(super) fn parse(raw: Option<&str>) -> Self {
        let Some(val) = raw.map(str::trim) else {
            return Self::STRONG;
        };
        if val.eq_ignore_ascii_case("off")
            || val == "0"
            || val.eq_ignore_ascii_case("false")
            || val.eq_ignore_ascii_case("none")
        {
            return Self::OFF;
        }
        if val.eq_ignore_ascii_case("weak") || val.eq_ignore_ascii_case("low") {
            return Self::WEAK;
        }
        if val.eq_ignore_ascii_case("medium") || val.eq_ignore_ascii_case("mid") {
            return Self::MEDIUM;
        }
        if let Ok(level) = val.parse::<u8>() {
            return Self::from_level(level);
        }
        Self::STRONG
    }

    pub(super) fn from_level(level: u8) -> Self {
        Self(level.min(Self::FULL.0))
    }

    #[cfg(test)]
    pub(super) fn level(self) -> u8 {
        self.0
    }

    /// Scales `strength` (1..=8) to the nearest step, never below 1 while active.
    fn scale_strength(self, strength: u8) -> u8 {
        if self == Self::OFF {
            return 0;
        }
        let s = u16::from(strength.clamp(1, 8));
        ((2 * s * Self::SHARE[usize::from(self.0)] + 36) / 72).clamp(1, 8) as u8
    }
}

/// Scales an encoded 11-byte DualSense trigger payload (`0x21` Feedback,
/// `0x25` Weapon, `0x26` Vibration) by `intensity` (0..=20).
///
/// - `STRONG` (10) returns `effect` unchanged.
/// - `OFF` (0) returns `[0; 11]` so the pad loop releases any active trigger (`0x05`).
/// - 1..=9 scale each active zone's 1..=8 strength while keeping every active
///   zone >= 1 so active effects never latch at 0.
/// - 11..=20 boost active zones evenly toward full strength (`8` for resistance
///   and weapon, halfway toward `8` for vibration).
pub(super) fn scale_encoded(mut effect: [u8; 11], intensity: Intensity) -> [u8; 11] {
    if intensity == Intensity::STRONG || effect[0] == 0 {
        return effect;
    }
    if intensity == Intensity::OFF {
        return [0u8; 11];
    }
    if intensity.0 > Intensity::STRONG.0 {
        return boost(effect, intensity.0 - Intensity::STRONG.0);
    }
    match effect[0] {
        0x21 | 0x26 => {
            let active = u16::from_le_bytes([effect[1], effect[2]]);
            let packed = u32::from_le_bytes([effect[3], effect[4], effect[5], effect[6]]);
            let mut scaled = 0u32;
            for zone in 0..10 {
                if active & (1u16 << zone) != 0 {
                    let s = (((packed >> (3 * zone)) & 7) as u8) + 1;
                    let next = intensity.scale_strength(s);
                    scaled |= u32::from(next.saturating_sub(1) & 7) << (3 * zone);
                }
            }
            effect[3..7].copy_from_slice(&scaled.to_le_bytes());
        }
        0x25 => {
            let s = (effect[3] & 7) + 1;
            effect[3] = intensity.scale_strength(s).saturating_sub(1) & 7;
        }
        _ => {}
    }
    effect
}

/// Trigger strength above 10 (`step` in `1..=10`).
fn boost(mut effect: [u8; 11], step: u8) -> [u8; 11] {
    let step = step.min(10);
    match effect[0] {
        0x21 | 0x26 => {
            let active = u16::from_le_bytes([effect[1], effect[2]]);
            let mut packed = u32::from_le_bytes([effect[3], effect[4], effect[5], effect[6]]);
            let zones: Vec<(u32, u8)> = (0..10)
                .filter(|z| active & (1 << z) != 0)
                .map(|z| (z, (((packed >> (3 * z)) & 7) as u8) + 1))
                .collect();
            let room: Vec<u8> = zones
                .iter()
                .map(|&(_, s)| {
                    if effect[0] == 0x21 {
                        8 - s
                    } else {
                        (8 - s).div_ceil(2)
                    }
                })
                .collect();
            for (&(z, s), add) in zones.iter().zip(spread(&room, step)) {
                packed &= !(7 << (3 * z));
                packed |= u32::from((s + add - 1) & 7) << (3 * z);
            }
            effect[3..7].copy_from_slice(&packed.to_le_bytes());
        }
        0x25 => {
            let s = (effect[3] & 7) + 1;
            let add = spread(&[8 - s], step)[0];
            effect[3] = (effect[3] & !7) | ((s + add - 1) & 7);
        }
        _ => {}
    }
    effect
}

/// Distributes `step` tenths of each zone's headroom monotonically across zones.
fn spread(room: &[u8], step: u8) -> Vec<u8> {
    let total: u32 = room.iter().map(|&r| u32::from(r)).sum();
    let step = u32::from(step.min(10));
    let add = if total >= 10 {
        (total * step + 5) / 10
    } else {
        step.min(total)
    };
    let mut given = vec![0u8; room.len()];
    for _ in 0..add {
        let next = (0..room.len())
            .filter(|&i| given[i] < room[i])
            .min_by(|&a, &b| {
                let behind = |x: usize, y: usize| (u32::from(given[x]) + 1) * u32::from(room[y]);
                behind(a, b).cmp(&behind(b, a)).then(a.cmp(&b))
            });
        match next {
            Some(i) => given[i] += 1,
            None => break,
        }
    }
    given
}

/// Each zone's strength (0 free, 1..=8) of a resistance or vibration effect.
pub(super) fn zone_levels(effect: &[u8; 11]) -> [u8; 10] {
    let mut levels = [0u8; 10];
    if matches!(effect[0], 0x21 | 0x26) {
        let active = u16::from_le_bytes([effect[1], effect[2]]);
        let packed = u32::from_le_bytes([effect[3], effect[4], effect[5], effect[6]]);
        for (z, level) in levels.iter_mut().enumerate() {
            if active & (1 << z) != 0 {
                *level = (((packed >> (3 * z)) & 7) as u8) + 1;
            }
        }
    }
    levels
}

/// Merges `stiffness` under a title resistance (`0x21`) taking the stronger
/// level per zone. Weapon (`0x25`) and vibration (`0x26`) effects stay whole.
pub(super) fn stiffer(game: [u8; 11], stiffness: [u8; 11]) -> [u8; 11] {
    if game[0] != 0x21 || stiffness[0] != 0x21 {
        return game;
    }
    let (a, b) = (zone_levels(&game), zone_levels(&stiffness));
    let mut levels = [0u8; 10];
    for z in 0..10 {
        levels[z] = a[z].max(b[z]);
    }
    encode(Trigger::MultiFeedback(levels)).unwrap_or(game)
}

/// A trigger effect as the title describes it (PS5 build's modes).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Trigger {
    Off,
    /// Resistance from `position` (0..=9) on, `strength` 1..=8.
    Feedback {
        position: u8,
        strength: u8,
    },
    /// Resistance between `start` (2..=7) and `end` (`start + 1..=8`) that snaps.
    Weapon {
        start: u8,
        end: u8,
        strength: u8,
    },
    /// Vibration from `position` (0..=9) on.
    Vibration {
        position: u8,
        amplitude: u8,
        frequency: u8,
    },
    /// Resistance per zone, 0..=8 each.
    MultiFeedback([u8; 10]),
    /// Vibration per zone, amplitude 0..=8 each, at `frequency` Hz.
    MultiVibration {
        frequency: u8,
        amplitudes: [u8; 10],
    },
    /// Resistance rising or falling from `start` to `end`.
    Slope {
        start: u8,
        end: u8,
        start_strength: u8,
        end_strength: u8,
    },
}

/// The DualSense trigger-release payload (`0x05`).
pub(super) const OFF: [u8; 11] = [0x05, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];

/// Encodes `effect` into the DualSense's 11-byte payload, matching PS5
/// `scePadSetTriggerEffect` validation (`None` rejects out-of-range inputs so
/// the trigger retains its previous effect instead of clamping garbage).
pub(super) fn encode(effect: Trigger) -> Option<[u8; 11]> {
    let zones = |mode: u8, levels: &[u8; 10], frequency: u8| {
        let (mut active, mut packed) = (0u16, 0u32);
        for (i, &level) in levels.iter().enumerate() {
            if level > 0 {
                active |= 1 << i;
                packed |= u32::from((level - 1) & 7) << (3 * i);
            }
        }
        let mut out = [0u8; 11];
        out[0] = mode;
        out[1..3].copy_from_slice(&active.to_le_bytes());
        out[3..7].copy_from_slice(&packed.to_le_bytes());
        out[9] = frequency;
        out
    };
    let from = |position: u8, level: u8| {
        let mut levels = [0u8; 10];
        for z in levels.iter_mut().skip(usize::from(position)) {
            *z = level;
        }
        levels
    };
    Some(match effect {
        Trigger::Off => OFF,
        Trigger::Feedback { position, strength } => {
            if position > 9 || strength > 8 {
                return None;
            }
            if strength == 0 {
                OFF
            } else {
                zones(0x21, &from(position, strength), 0)
            }
        }
        Trigger::Weapon {
            start,
            end,
            strength,
        } => {
            if !(2..=7).contains(&start) || end > 8 || end <= start || strength > 8 {
                return None;
            }
            if strength == 0 {
                OFF
            } else {
                let mut out = [0u8; 11];
                out[0] = 0x25;
                out[1..3].copy_from_slice(&((1u16 << start) | (1u16 << end)).to_le_bytes());
                out[3] = (strength - 1) & 7;
                out
            }
        }
        Trigger::Vibration {
            position,
            amplitude,
            frequency,
        } => {
            if position > 9 || amplitude > 8 {
                return None;
            }
            if amplitude == 0 || frequency == 0 {
                OFF
            } else {
                zones(0x26, &from(position, amplitude), frequency)
            }
        }
        Trigger::MultiFeedback(levels) => {
            if levels.iter().any(|&l| l > 8) {
                return None;
            }
            if levels.iter().all(|&l| l == 0) {
                OFF
            } else {
                zones(0x21, &levels, 0)
            }
        }
        Trigger::MultiVibration {
            frequency,
            amplitudes,
        } => {
            if frequency == 0 {
                OFF
            } else if amplitudes.iter().any(|&a| a > 8) {
                return None;
            } else if amplitudes.iter().all(|&a| a == 0) {
                OFF
            } else {
                zones(0x26, &amplitudes, frequency)
            }
        }
        Trigger::Slope {
            start,
            end,
            start_strength,
            end_strength,
        } => {
            if start > 8
                || end > 9
                || end <= start
                || !(1..=8).contains(&start_strength)
                || !(1..=8).contains(&end_strength)
            {
                return None;
            }
            let slope =
                (f32::from(end_strength) - f32::from(start_strength)) / f32::from(end - start);
            let mut levels = [0u8; 10];
            for (x, z) in levels.iter_mut().enumerate().skip(usize::from(start)) {
                let x = x as u8;
                *z = if x <= end {
                    f64::from(f32::from(start_strength) + slope * f32::from(x - start))
                        .round_ties_even() as u8
                } else {
                    end_strength
                };
            }
            zones(0x21, &levels, 0)
        }
    })
}

/// Decodes a title trigger effect (`kind`, bytes from `+0x10`); `None` for
/// non-trigger kinds.
pub(super) fn decode(kind: i32, v: &[u8; 16]) -> Option<Trigger> {
    Some(match kind {
        2 => Trigger::Off,
        3 => Trigger::Feedback {
            position: v[0],
            strength: v[1],
        },
        4 => Trigger::Weapon {
            start: v[0],
            end: v[1],
            strength: v[2],
        },
        5 => Trigger::Vibration {
            position: v[0],
            amplitude: v[1],
            frequency: v[2],
        },
        7 => Trigger::MultiFeedback(v[..10].try_into().unwrap()),
        8 => Trigger::Slope {
            start: v[0],
            end: v[1],
            start_strength: v[2],
            end_strength: v[3],
        },
        9 => Trigger::MultiVibration {
            frequency: v[0],
            amplitudes: v[1..11].try_into().unwrap(),
        },
        _ => return None,
    })
}

/// Always On Stiffness table (1..=10): `(start_position, strength)`.
const STIFFNESS: [(u8, u8); 10] = [
    (6, 1),
    (3, 1),
    (0, 1),
    (0, 2),
    (0, 3),
    (0, 4),
    (0, 5),
    (0, 6),
    (0, 7),
    (0, 8),
];

/// Steady baseline feedback payload for Always On Stiffness `level` (`0` = off, `1..=10`).
pub(super) fn stiffness(level: u8) -> [u8; 11] {
    if level == 0 {
        return [0u8; 11];
    }
    let (position, strength) = STIFFNESS[usize::from(level.min(10)) - 1];
    encode(Trigger::Feedback { position, strength }).unwrap_or([0u8; 11])
}

#[cfg(test)]
mod tests {
    use super::*;

    fn strengths(e: &[u8; 11]) -> [u8; 10] {
        if e[0] == 0x25 {
            let mut one = [0u8; 10];
            one[0] = (e[3] & 7) + 1;
            return one;
        }
        zone_levels(e)
    }

    #[test]
    fn trigger_encodings_and_validation() {
        assert_eq!(encode(Trigger::Off), Some(OFF));
        assert_eq!(
            encode(Trigger::Weapon {
                start: 2,
                end: 6,
                strength: 8
            }),
            Some([0x25, 0x44, 0x00, 0x07, 0, 0, 0, 0, 0, 0, 0])
        );
        assert_eq!(encode(Trigger::Weapon { start: 1, end: 6, strength: 8 }), None);
        assert_eq!(encode(Trigger::Weapon { start: 5, end: 5, strength: 8 }), None);
        assert_eq!(encode(Trigger::Feedback { position: 10, strength: 3 }), None);
        assert_eq!(encode(Trigger::Slope { start: 0, end: 7, start_strength: 0, end_strength: 8 }), None);
        // Slope half-to-even rounding: 1..4 over 0..2 -> 1, 2.5 -> 2, 4.
        let s = encode(Trigger::Slope {
            start: 0,
            end: 2,
            start_strength: 1,
            end_strength: 4,
        })
        .unwrap();
        assert_eq!(&zone_levels(&s)[..4], &[1, 2, 4, 4]);
    }

    #[test]
    fn intensity_0_to_20_scales_and_boosts_monotonically() {
        assert_eq!(Intensity::parse(None), Intensity::STRONG);
        assert_eq!(Intensity::parse(Some(" Medium ")), Intensity::MEDIUM);
        assert_eq!(Intensity::parse(Some("LOW")), Intensity::WEAK);
        assert_eq!(Intensity::parse(Some("0")), Intensity::OFF);
        assert_eq!(Intensity::parse(Some("15")).level(), 15);

        let weapon = encode(Trigger::Weapon {
            start: 2,
            end: 6,
            strength: 8,
        })
        .unwrap();
        assert_eq!(scale_encoded(weapon, Intensity::STRONG), weapon);
        assert_eq!(scale_encoded(weapon, Intensity::MEDIUM)[3], 4);
        assert_eq!(scale_encoded(weapon, Intensity::WEAK)[3], 2);
        assert_eq!(scale_encoded(weapon, Intensity::OFF), [0u8; 11]);

        let brake = encode(Trigger::Feedback {
            position: 0,
            strength: 1,
        })
        .unwrap();
        let sums: Vec<u32> = (10..=20)
            .map(|l| {
                strengths(&scale_encoded(brake, Intensity::from_level(l)))
                    .iter()
                    .map(|&v| u32::from(v))
                    .sum()
            })
            .collect();
        assert_eq!(sums, [10, 17, 24, 31, 38, 45, 52, 59, 66, 73, 80]);

        let gun = encode(Trigger::Weapon {
            start: 2,
            end: 6,
            strength: 1,
        })
        .unwrap();
        let forces: Vec<u8> = (10..=20)
            .map(|l| (scale_encoded(gun, Intensity::from_level(l))[3] & 7) + 1)
            .collect();
        assert_eq!(forces, [1, 2, 3, 4, 5, 6, 7, 8, 8, 8, 8]);
    }

    #[test]
    fn stiffness_merges_over_resistance_and_leaves_weapon_whole() {
        assert_eq!(stiffness(0), [0u8; 11]);
        assert_eq!(zone_levels(&stiffness(10)), [8; 10]);
        let brake = encode(Trigger::Feedback {
            position: 4,
            strength: 3,
        })
        .unwrap();
        let merged = stiffer(brake, stiffness(4));
        assert_eq!(zone_levels(&merged), [2, 2, 2, 2, 3, 3, 3, 3, 3, 3]);
        let gun = encode(Trigger::Weapon {
            start: 2,
            end: 6,
            strength: 2,
        })
        .unwrap();
        assert_eq!(stiffer(gun, stiffness(10)), gun);
    }
}
