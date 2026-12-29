// MOONSHINE v0.13.0, 2026-12-29. Proactive age-tiered background VRAM trimmer
// (`LARP_VRAM_TRIM`) and calm kept-mip TTL sweeper (`LARP_KEPT_MIP_TTL_S`) adapted from
// Larp More Better v0.9.1 (8e9044a, `cardmem/trim.rs`, `trim/rules.rs`, `trim/calm.rs`),
// GPL-3.0-or-later; see ATTRIBUTION.md and LICENSE.

//! Proactive age-tiered background VRAM trimmer (`LARP_VRAM_TRIM`).
//!
//! Runs on a dedicated low-priority `larp-vram-trim` thread (raised to normal
//! priority only across brief non-blocking `try_lock` candidate scans and
//! detachments) so cold kept mip textures and empty spare heaps are shed
//! smoothly before WDDM budget overrun forces visible streaming band drops or
//! paging stalls:
//!
//! - `Calm` (`< 70%` of budget): zero pressure work (`goal == 0`); optionally ages
//!   out unused kept mip textures past `LARP_KEPT_MIP_TTL_S` (default `45 s`,
//!   capped at `8 MiB/s`, `0` disables).
//! - `Steady` (`>= 70%`): trims items idle `>= 60 s` / `1800` frames.
//! - `Warm` (`>= 80%`): trims items idle `>= 20 s` / `600` frames.
//! - `Critical` (`>= 88%`): trims items idle `>= 5 s` / `150` frames + releases empty spare heaps.
//! - `Over` (`>= 100%` or draining back to target): trims items idle `>= 2 s` / `60` frames.
//!
//! Includes 4-point downward hysteresis (`GAP = 4`), thrash-backoff (`stretch`
//! `1x -> 2x -> 4x` when recently trimmed textures are re-created within `30 s`),
//! and [`trim_urgent`] for synchronous commit-refusal recovery.

use std::any::Any;
use std::collections::VecDeque;
use std::ffi::OsStr;
use std::fmt;
use std::sync::atomic::{AtomicBool, AtomicU8, AtomicU64, Ordering};
use std::sync::{LazyLock, Mutex, OnceLock};
use std::time::{Duration, Instant};

/// Minimum margin matching `crate::cardmem::MARGIN_LEAST` (`160 MiB`).
const MARGIN_LEAST: u64 = 160 << 20;

/// Downward hysteresis margin in percentage points to prevent tier chatter.
pub(crate) const GAP: u64 = 4;

/// Background worker park interval in milliseconds.
pub(crate) const TICK_MS: u64 = 250;

/// Extra idle-age protection granted to objects that had to be re-created after a trim.
pub(crate) const PROTECT_MS: u64 = 60_000;
pub(crate) const PROTECT_FRAMES: u64 = 1_800;
/// Reduced (non-zero) protection floor at `Tier::Over`.
pub(crate) const OVER_PROTECT_MS: u64 = 15_000;
pub(crate) const OVER_PROTECT_FRAMES: u64 = 450;

/// Minimum age floor for kept mip textures below `Tier::Over` and at `Tier::Over`.
pub(crate) const KEPT_FLOOR_MS: u64 = 10_000;
pub(crate) const OVER_KEPT_FLOOR_MS: u64 = 5_000;

/// Maximum thrash-backoff multiplier (`1x -> 2x -> 4x`).
pub(crate) const STRETCH_MOST: u64 = 4;
/// Re-creation window (ms) counted as `back_soon` for thrash backoff.
pub(crate) const SOON_MS: u64 = 30_000;
/// Rolling window (seconds) over which `let_go` vs `back_soon` is evaluated.
pub(crate) const WINDOW_S: usize = 10;
/// Quiet seconds without `back_soon` events before `stretch` decays by half.
pub(crate) const EASE_S: u64 = 30;

/// Calm kept-mip age-out defaults (`LARP_KEPT_MIP_TTL_S`).
const CALM_DEFAULT_TTL_S: u64 = 45;
const CALM_EVERY: Duration = Duration::from_secs(1);
const CALM_CAP_BYTES: u64 = 8 << 20;

/// Empty-heap release cooldown backoff bounds (in 250 ms ticks: `1 s` -> `30 s`).
const EMPTY_HEAP_BASE_COOLDOWN_TICKS: u64 = 4;
const EMPTY_HEAP_MAX_COOLDOWN_TICKS: u64 = 120;

/// 5-tier VRAM pressure curve over card VRAM usage vs effective OS budget.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
#[repr(u8)]
pub(crate) enum Tier {
    /// `< 70%` of budget (below target: `goal == 0`, zero pressure work).
    Calm = 0,
    /// `>= 70%` of budget: trim items untouched for `60 s`.
    Steady,
    /// `>= 80%` of budget: trim items untouched for `20 s`.
    Warm,
    /// `>= 88%` of budget: trim items untouched for `5 s`.
    Critical,
    /// `>= 100%` of budget (or draining back to target): trim items untouched for `2 s`.
    Over,
}

impl Tier {
    pub(crate) const ALL: [Tier; 5] = [
        Tier::Calm,
        Tier::Steady,
        Tier::Warm,
        Tier::Critical,
        Tier::Over,
    ];

    pub(crate) fn of(level: u8) -> Tier {
        Tier::ALL[usize::from(level).min(Tier::ALL.len() - 1)]
    }

    pub(crate) fn name(self) -> &'static str {
        match self {
            Tier::Calm => "calm",
            Tier::Steady => "steady",
            Tier::Warm => "warm",
            Tier::Critical => "critical",
            Tier::Over => "over-budget",
        }
    }

    pub(crate) const fn entry(self) -> u64 {
        match self {
            Tier::Calm => 0,
            Tier::Steady => 70,
            Tier::Warm => 80,
            Tier::Critical => 88,
            Tier::Over => 100,
        }
    }

    pub(crate) const fn pass(self) -> Pass {
        const MB: u64 = 1 << 20;
        match self {
            Tier::Calm => Pass {
                idle_ms: 300_000,
                idle_frames: 9_000,
                most: 4,
                most_bytes: 64 * MB,
                every: 4,
            },
            Tier::Steady => Pass {
                idle_ms: 60_000,
                idle_frames: 1_800,
                most: 8,
                most_bytes: 64 * MB,
                every: 4,
            },
            Tier::Warm => Pass {
                idle_ms: 20_000,
                idle_frames: 600,
                most: 16,
                most_bytes: 128 * MB,
                every: 2,
            },
            Tier::Critical => Pass {
                idle_ms: 5_000,
                idle_frames: 150,
                most: 32,
                most_bytes: 256 * MB,
                every: 1,
            },
            Tier::Over => Pass {
                idle_ms: 2_000,
                idle_frames: 60,
                most: 64,
                most_bytes: 512 * MB,
                every: 1,
            },
        }
    }
}

/// Per-tier pass parameters.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Pass {
    pub(crate) idle_ms: u64,
    pub(crate) idle_frames: u64,
    pub(crate) most: usize,
    pub(crate) most_bytes: u64,
    pub(crate) every: u32,
}

/// Instantaneous VRAM load sample evaluated by [`tier_of`] and [`goal`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Load {
    pub(crate) used: u64,
    pub(crate) kept: u64,
    pub(crate) budget: u64,
}

impl Load {
    pub(crate) fn used_pct(&self) -> u64 {
        if self.budget == 0 {
            return 0;
        }
        (u128::from(self.used).saturating_mul(100) / u128::from(self.budget)) as u64
    }

    /// Card memory base target matching `crate::cardmem::Figures::base_target()`.
    pub(crate) fn target(&self) -> u64 {
        self.budget
            .saturating_sub((self.budget / 32).max(MARGIN_LEAST))
    }
}

#[inline]
fn pct_bytes(budget: u64, pct: u64) -> u64 {
    (u128::from(budget).saturating_mul(u128::from(pct)) / 100) as u64
}

/// Computes the next pressure tier with 4-point downward hysteresis.
pub(crate) fn tier_of(load: &Load, was: Tier) -> Tier {
    if load.budget == 0 {
        return Tier::Calm;
    }
    let target = load.target();
    if load.used >= load.budget || (was == Tier::Over && load.used > target) {
        return Tier::Over;
    }
    let pct = load.used_pct();
    let reached = [Tier::Critical, Tier::Warm, Tier::Steady]
        .into_iter()
        .find(|t| pct >= t.entry())
        .unwrap_or(Tier::Calm);
    let held = was.min(Tier::Critical);
    if reached < held && pct.saturating_add(GAP) >= held.entry() {
        held
    } else {
        reached
    }
}

/// Computes bytes to reclaim to bring usage back to the tier's hysteresis line.
/// In `Tier::Calm` below target, returns `0` (zero pressure work).
pub(crate) fn goal(load: &Load, tier: Tier) -> u64 {
    if load.budget == 0 {
        return 0;
    }
    let line = |pct: u64| load.used.saturating_sub(pct_bytes(load.budget, pct));
    let target = load.target();
    match tier {
        Tier::Calm => load.used.saturating_sub(target),
        Tier::Steady | Tier::Warm | Tier::Critical => line(tier.entry().saturating_sub(GAP)),
        Tier::Over => load
            .used
            .saturating_sub(target)
            .max(line(Tier::Critical.entry().saturating_sub(GAP))),
    }
}

/// Coordinated VRAM trim sources.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u8)]
pub(crate) enum Kind {
    Texture = 0,
    Shadow = 1,
    Mips = 2,
}

impl Kind {
    pub(crate) const ALL: [Kind; 3] = [Kind::Texture, Kind::Shadow, Kind::Mips];

    pub(crate) fn name(self) -> &'static str {
        match self {
            Kind::Texture => "textures",
            Kind::Shadow => "shadows",
            Kind::Mips => "kept-mips",
        }
    }
}

/// One candidate object offered by a trim source.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Candidate {
    pub(crate) kind: Kind,
    pub(crate) key: [u64; 2],
    pub(crate) used: u64,
    pub(crate) bytes: u64,
    pub(crate) held: bool,
    pub(crate) back: bool,
}

impl From<crate::mips::TrimCandidate> for Candidate {
    fn from(c: crate::mips::TrimCandidate) -> Self {
        Self {
            kind: Kind::Mips,
            key: c.key,
            used: c.used,
            bytes: c.bytes,
            held: c.held,
            back: c.back,
        }
    }
}

impl Candidate {
    fn to_mips(self) -> crate::mips::TrimCandidate {
        crate::mips::TrimCandidate {
            key: self.key,
            used: self.used,
            bytes: self.bytes,
            held: self.held,
            back: self.back,
        }
    }
}

/// Effective thrash-backoff multiplier (`1x..=STRETCH_MOST`).
pub(crate) fn effective_stretch(_tier: Tier, stretch: u64) -> u64 {
    stretch.clamp(1, STRETCH_MOST)
}

/// Returns whether packed `(frame << 32) | tenths` timestamp `used` is at least
/// `ms` milliseconds and `frames` frames older than `now`.
pub(crate) fn idle(now: u64, used: u64, ms: u64, frames: u64) -> bool {
    let tenths = (now & 0xffff_ffff).saturating_sub(used & 0xffff_ffff);
    (now >> 32).saturating_sub(used >> 32) >= frames && tenths.saturating_mul(100) >= ms
}

/// Selects oldest, largest eligible candidates up to `goal`, `pass.most_bytes`, and `pass.most`.
pub(crate) fn choose(
    offered: &[Candidate],
    now: u64,
    tier: Tier,
    stretch: u64,
    goal: u64,
) -> Vec<Candidate> {
    if goal == 0 {
        return Vec::new();
    }
    let pass = tier.pass();
    let over = tier == Tier::Over;
    let stretch = effective_stretch(tier, stretch);
    let (ms, frames) = (
        pass.idle_ms.saturating_mul(stretch),
        pass.idle_frames.saturating_mul(stretch),
    );
    let (protect_ms, protect_frames) = if over {
        (OVER_PROTECT_MS, OVER_PROTECT_FRAMES)
    } else {
        (PROTECT_MS, PROTECT_FRAMES)
    };
    let kept_floor_ms = if over { OVER_KEPT_FLOOR_MS } else { KEPT_FLOOR_MS };
    let mut eligible: Vec<Candidate> = offered
        .iter()
        .copied()
        .filter(|c| {
            !c.held
                && idle(now, c.used, ms, frames)
                && (!c.back || idle(now, c.used, protect_ms, protect_frames))
                && (c.kind != Kind::Mips || idle(now, c.used, kept_floor_ms, 0))
        })
        .collect();
    eligible.sort_by(|a, b| a.used.cmp(&b.used).then(b.bytes.cmp(&a.bytes)));
    let (mut chosen, mut bytes) = (Vec::new(), 0u64);
    for c in eligible {
        if bytes >= goal || bytes >= pass.most_bytes || chosen.len() >= pass.most {
            break;
        }
        bytes = bytes.saturating_add(c.bytes);
        chosen.push(c);
    }
    chosen
}

/// Updates thrash-backoff multiplier (`1x -> 2x -> 4x`) from rolling 10 s counts
/// and quiet seconds. Returns `(next_stretch, eased_down)`.
pub(crate) fn next_stretch(was: u64, let_go: u64, back: u64, quiet_s: u64) -> (u64, bool) {
    let was = was.clamp(1, STRETCH_MOST);
    if back >= 4 && back.saturating_mul(4) >= let_go {
        ((was.saturating_mul(2)).min(STRETCH_MOST), false)
    } else if quiet_s >= EASE_S && was > 1 {
        ((was / 2).max(1), true)
    } else {
        (was, false)
    }
}

pub(crate) fn parse_trim_enabled(value: Option<&OsStr>) -> bool {
    !matches!(
        larp_core::switch::word_in(
            "LARP_VRAM_TRIM",
            value,
            &["0", "off", "false", "no", "1", "on", "true", "yes"],
        ),
        Some("0" | "off" | "false" | "no")
    )
}

/// Whether proactive age-tiered VRAM trimming is enabled (`LARP_VRAM_TRIM`,
/// default ON; `0|off|false|no` disables).
pub(crate) fn on() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| {
        let on = parse_trim_enabled(std::env::var_os("LARP_VRAM_TRIM").as_deref());
        tracing::info!(
            on,
            "card memory: proactive age-tiered VRAM trim {} (LARP_VRAM_TRIM: calm 45s kept-mip TTL, \
             >=70% 60s, >=80% 20s, >=88% 5s, >=100% 2s)",
            if on { "on" } else { "off" }
        );
        on
    })
}

/// Objects removed by one trim source during [`Sources::let_go`].
/// `retired` holds COM/`Arc` payloads retired via `crate::host::retire` strictly
/// outside all source table locks.
pub(crate) struct Gone {
    pub(crate) objects: u64,
    pub(crate) bytes: u64,
    pub(crate) retired: Vec<Box<dyn Any + Send>>,
}

impl Gone {
    pub(crate) fn none() -> Self {
        Self {
            objects: 0,
            bytes: 0,
            retired: Vec::new(),
        }
    }

    pub(crate) fn push(&mut self, bytes: u64, object: impl Any + Send + 'static) {
        self.objects += 1;
        self.bytes = self.bytes.saturating_add(bytes);
        self.retired.push(Box::new(object));
    }
}

fn retire_all(retired: Vec<Box<dyn Any + Send>>) {
    for obj in retired {
        crate::host::retire(obj);
    }
}

/// Abstraction over live VRAM trim sources for deterministic unit testing.
pub(crate) trait Sources {
    fn now(&self) -> u64;
    fn offer(&mut self, ms: u64, frames: u64, out: &mut Vec<Candidate>);
    fn let_go(&mut self, kind: Kind, chosen: &[Candidate]) -> Gone;
    /// Releases empty spare heaps/slabs; returns `true` if any reclaim work ran.
    fn release_empty_heaps(&mut self, _tier: Tier, _freed_bytes: u64) -> bool {
        false
    }
}

/// State machine owned by the background trimmer (or driven directly in tests).
pub(crate) struct State {
    tier: Tier,
    ticks: u64,
    stretch: u64,
    second: [u64; 2],
    window: VecDeque<[u64; 2]>,
    quiet_s: u64,
    empty_heap_next_tick: u64,
    empty_heap_noop_streak: u32,
}

impl Default for State {
    fn default() -> Self {
        Self::new()
    }
}

impl State {
    pub(crate) fn new() -> Self {
        Self {
            tier: Tier::Calm,
            ticks: 0,
            stretch: 1,
            second: [0; 2],
            window: VecDeque::new(),
            quiet_s: 0,
            empty_heap_next_tick: 0,
            empty_heap_noop_streak: 0,
        }
    }

    #[cfg(test)]
    pub(crate) fn tier(&self) -> Tier {
        self.tier
    }

    pub(crate) fn stretch(&self) -> u64 {
        self.stretch
    }
}

/// Outcome of a single [`step`] invocation.
#[derive(Debug, Default)]
pub(crate) struct Tick {
    pub(crate) tier: Option<Tier>,
    pub(crate) was: Option<Tier>,
    pub(crate) passed: bool,
    pub(crate) goal: u64,
    pub(crate) gone: [[u64; 2]; 3],
    pub(crate) order: Vec<Candidate>,
}

impl Tick {
    pub(crate) fn total_bytes(&self) -> u64 {
        self.gone.iter().map(|g| g[1]).fold(0u64, u64::saturating_add)
    }

    pub(crate) fn total_objects(&self) -> u64 {
        self.gone.iter().map(|g| g[0]).fold(0u64, u64::saturating_add)
    }
}

/// Advances the proactive trim state machine by one tick (250 ms nominal).
pub(crate) fn step(
    state: &mut State,
    load: Option<Load>,
    sources: &mut impl Sources,
    at_once: bool,
    back: u64,
) -> Tick {
    state.ticks = state.ticks.saturating_add(1);
    state.second[1] = state.second[1].saturating_add(back);
    if state.ticks.is_multiple_of(1000 / TICK_MS) {
        state.window.push_back(state.second);
        if state.window.len() > WINDOW_S {
            state.window.pop_front();
        }
        state.quiet_s = if state.second[1] > 0 {
            0
        } else {
            state.quiet_s.saturating_add(1)
        };
        let [let_go, back_soon] = state.window.iter().fold([0u64, 0u64], |s, w| {
            [s[0].saturating_add(w[0]), s[1].saturating_add(w[1])]
        });
        let (stretch_now, eased) = next_stretch(state.stretch, let_go, back_soon, state.quiet_s);
        state.stretch = stretch_now;
        if eased {
            state.quiet_s = 0;
        }
        state.second = [0; 2];
    }

    let was = state.tier;
    let tier = load.map_or(Tier::Calm, |l| tier_of(&l, was));
    state.tier = tier;
    if tier < Tier::Critical {
        state.empty_heap_noop_streak = 0;
        state.empty_heap_next_tick = 0;
    }
    let mut out = Tick {
        tier: Some(tier),
        was: Some(was),
        ..Tick::default()
    };
    let Some(load) = load else { return out };

    let regular = state.ticks.is_multiple_of(u64::from(tier.pass().every));
    let due = at_once || tier > was || regular;
    if !due {
        return out;
    }

    let goal = goal(&load, tier);
    out.goal = goal;
    if goal == 0 {
        return out;
    }

    out.passed = true;
    let pass = tier.pass();
    let stretch = effective_stretch(tier, state.stretch);
    let mut offered = Vec::new();
    sources.offer(
        pass.idle_ms.saturating_mul(stretch),
        pass.idle_frames.saturating_mul(stretch),
        &mut offered,
    );
    let chosen = choose(&offered, sources.now(), tier, state.stretch, goal);
    let mut freed_bytes = 0u64;
    for kind in Kind::ALL {
        let of_kind: Vec<Candidate> = chosen.iter().copied().filter(|c| c.kind == kind).collect();
        if of_kind.is_empty() {
            continue;
        }
        let gone = sources.let_go(kind, &of_kind);
        out.gone[kind as usize] = [gone.objects, gone.bytes];
        freed_bytes = freed_bytes.saturating_add(gone.bytes);
        state.second[0] = state.second[0].saturating_add(gone.objects);
        if !gone.retired.is_empty() {
            retire_all(gone.retired);
        }
    }
    let escalated = tier > was && tier >= Tier::Critical;
    let should_release = if freed_bytes > 0 || escalated {
        true
    } else if tier >= Tier::Critical {
        state.ticks >= state.empty_heap_next_tick
    } else {
        false
    };
    if should_release {
        let reclaimed = sources.release_empty_heaps(tier, freed_bytes);
        if freed_bytes > 0 || reclaimed {
            state.empty_heap_noop_streak = 0;
            state.empty_heap_next_tick = state.ticks.saturating_add(EMPTY_HEAP_BASE_COOLDOWN_TICKS);
        } else {
            state.empty_heap_noop_streak = state.empty_heap_noop_streak.saturating_add(1).min(5);
            let backoff = (EMPTY_HEAP_BASE_COOLDOWN_TICKS << state.empty_heap_noop_streak)
                .min(EMPTY_HEAP_MAX_COOLDOWN_TICKS);
            state.empty_heap_next_tick = state.ticks.saturating_add(backoff);
        }
    }
    out.order = chosen;
    out
}

/// Calm kept-mip age-out controller (`LARP_KEPT_MIP_TTL_S`, default `45 s`, `8 MiB/s` cap).
struct CalmKeptMips {
    idle_ms: Option<u64>,
    last: Instant,
}

impl Default for CalmKeptMips {
    fn default() -> Self {
        Self {
            idle_ms: parse_calm_ttl_ms(std::env::var("LARP_KEPT_MIP_TTL_S").ok().as_deref()),
            last: Instant::now(),
        }
    }
}

fn parse_calm_ttl_ms(asked: Option<&str>) -> Option<u64> {
    let seconds = asked
        .and_then(|s| s.trim().parse::<u64>().ok())
        .unwrap_or(CALM_DEFAULT_TTL_S);
    (seconds > 0).then(|| seconds.saturating_mul(1000))
}

fn select_calm_mips(offered: &mut Vec<Candidate>, now: u64, idle_ms: u64) {
    offered.retain(|c| {
        !c.held
            && c.bytes != 0
            && idle(now, c.used, idle_ms, 0)
            && (!c.back || idle(now, c.used, PROTECT_MS, PROTECT_FRAMES))
    });
    offered.sort_unstable_by_key(|c| (c.used, std::cmp::Reverse(c.bytes)));
    let mut left = CALM_CAP_BYTES;
    offered.retain(|c| {
        let fits = c.bytes <= left;
        if fits {
            left -= c.bytes;
        }
        fits
    });
}

impl CalmKeptMips {
    fn due(&self, now: Instant) -> Option<u64> {
        self.idle_ms
            .filter(|_| now.saturating_duration_since(self.last) >= CALM_EVERY)
    }

    fn sweep(&mut self, tick: &mut Tick, live: &mut Live, now: Instant) {
        let Some(idle_ms) = self.due(now) else { return };
        tick.passed = true;
        let mut raw = Vec::new();
        {
            let _raised = Raised::enter();
            crate::mips::trim_offer(idle_ms, 0, &mut raw);
        }
        let mut offered: Vec<Candidate> = raw.into_iter().map(Candidate::from).collect();
        select_calm_mips(&mut offered, live.now(), idle_ms);
        if !offered.is_empty() {
            let gone = live.let_go(Kind::Mips, &offered);
            tick.gone[Kind::Mips as usize] = [gone.objects, gone.bytes];
            CALM_EVICTED.fetch_add(gone.bytes, Ordering::Relaxed);
            if !gone.retired.is_empty() {
                retire_all(gone.retired);
            }
        }
        self.last = Instant::now();
    }
}

static TIER: AtomicU8 = AtomicU8::new(Tier::Calm as u8);
static STRETCH_NOW: AtomicU64 = AtomicU64::new(1);
static STATE: LazyLock<Mutex<State>> = LazyLock::new(|| Mutex::new(State::new()));
static AT_ONCE: AtomicBool = AtomicBool::new(false);
static STOP: AtomicBool = AtomicBool::new(false);
static THREAD: OnceLock<std::thread::Thread> = OnceLock::new();
static CALM_EVICTED: AtomicU64 = AtomicU64::new(0);

const LET_GO: usize = 0;
const LET_GO_BYTES: usize = 1;
const MADE_AGAIN: usize = 2;
const BACK_SOON: usize = 3;
static TOTAL: [[AtomicU64; 4]; 3] = [const { [const { AtomicU64::new(0) }; 4] }; 3];
static BACK_PENDING: AtomicU64 = AtomicU64::new(0);
/// `[total_passes, immediate_wakes, max_pass_us]`.
static PASSES: [AtomicU64; 3] = [const { AtomicU64::new(0) }; 3];

/// Snapshot of proactive VRAM trimmer counters for diagnostics & tests.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct TrimStats {
    pub(crate) tier: Tier,
    pub(crate) stretch: u64,
    pub(crate) passes: u64,
    pub(crate) wakes: u64,
    pub(crate) max_pass_us: u64,
    pub(crate) trimmed_objects: [u64; 3],
    pub(crate) trimmed_bytes: [u64; 3],
    pub(crate) made_again: [u64; 3],
    pub(crate) back_soon: [u64; 3],
}

#[allow(dead_code)]
#[derive(Default)]
pub(crate) struct CalmSummary {
    evicted_bytes: u64,
    made_again: u64,
}

#[allow(dead_code)]
pub(crate) fn calm_summary() -> CalmSummary {
    CalmSummary {
        evicted_bytes: CALM_EVICTED.load(Ordering::Relaxed),
        made_again: TOTAL[Kind::Mips as usize][MADE_AGAIN].load(Ordering::Relaxed),
    }
}

impl fmt::Display for CalmSummary {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "calm_kept_evicted_mib={:.3} kept_made_again={}",
            self.evicted_bytes as f64 / (1024.0 * 1024.0),
            self.made_again
        )
    }
}

pub(crate) fn tier() -> Tier {
    Tier::of(TIER.load(Ordering::Relaxed))
}

pub(crate) fn stats() -> TrimStats {
    TrimStats {
        tier: tier(),
        stretch: STRETCH_NOW.load(Ordering::Relaxed),
        passes: PASSES[0].load(Ordering::Relaxed),
        wakes: PASSES[1].load(Ordering::Relaxed),
        max_pass_us: PASSES[2].load(Ordering::Relaxed),
        trimmed_objects: std::array::from_fn(|i| TOTAL[i][LET_GO].load(Ordering::Relaxed)),
        trimmed_bytes: std::array::from_fn(|i| TOTAL[i][LET_GO_BYTES].load(Ordering::Relaxed)),
        made_again: std::array::from_fn(|i| TOTAL[i][MADE_AGAIN].load(Ordering::Relaxed)),
        back_soon: std::array::from_fn(|i| TOTAL[i][BACK_SOON].load(Ordering::Relaxed)),
    }
}

/// Starts the dedicated `larp-vram-trim` background thread once when `LARP_VRAM_TRIM` is enabled.
pub(crate) fn start() {
    if !on() || THREAD.get().is_some() {
        return;
    }
    STOP.store(false, Ordering::Release);
    let made = std::thread::Builder::new()
        .name("larp-vram-trim".to_owned())
        .spawn(|| {
            use windows_sys::Win32::System::Threading::{
                GetCurrentThread, SetThreadPriority, THREAD_PRIORITY_BELOW_NORMAL,
            };
            // SAFETY: setting our own background worker thread priority.
            unsafe { SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_BELOW_NORMAL) };
            let mut said = Said::default();
            while !STOP.load(Ordering::Acquire) {
                std::thread::park_timeout(Duration::from_millis(TICK_MS));
                if STOP.load(Ordering::Acquire) {
                    break;
                }
                live_tick(AT_ONCE.swap(false, Ordering::AcqRel), &mut said);
            }
        });
    match made {
        Ok(handle) => {
            let _ = THREAD.set(handle.thread().clone());
        }
        Err(e) => {
            tracing::warn!(error = %e, "card memory: could not spawn larp-vram-trim worker");
        }
    }
}

/// Signals the background trimmer thread to exit cleanly.
#[allow(dead_code)]
pub(crate) fn stop() {
    STOP.store(true, Ordering::Release);
    if let Some(thread) = THREAD.get() {
        thread.unpark();
    }
}

/// Unparks `larp-vram-trim` immediately on budget pressure or allocation refusal.
pub(crate) fn wake() {
    if !on() {
        return;
    }
    AT_ONCE.store(true, Ordering::Release);
    if let Some(thread) = THREAD.get() {
        thread.unpark();
    }
}

/// Records external `made_again` feedback if additional trim sources opt in later.
#[allow(dead_code)]
pub(crate) fn made_again(kind: Kind, trimmed: u64) {
    made_again_at(kind, trimmed, crate::host::moment());
}

#[allow(dead_code)]
pub(crate) fn made_again_at(kind: Kind, trimmed: u64, now: u64) {
    let t = &TOTAL[kind as usize];
    t[MADE_AGAIN].fetch_add(1, Ordering::Relaxed);
    if !idle(now, trimmed, SOON_MS, 0) {
        t[BACK_SOON].fetch_add(1, Ordering::Relaxed);
        BACK_PENDING.fetch_add(1, Ordering::Relaxed);
    }
}

fn absorb_mips_feedback() -> u64 {
    let (made, soon) = crate::mips::trim_take_feedback();
    if made != 0 {
        TOTAL[Kind::Mips as usize][MADE_AGAIN].fetch_add(made, Ordering::Relaxed);
    }
    if soon != 0 {
        TOTAL[Kind::Mips as usize][BACK_SOON].fetch_add(soon, Ordering::Relaxed);
    }
    BACK_PENDING.swap(0, Ordering::Relaxed).saturating_add(soon)
}

/// RAII thread-priority bump during brief `try_lock` scans/detachments to avoid priority inversion.
struct Raised;

impl Raised {
    fn enter() -> Self {
        use windows_sys::Win32::System::Threading::{
            GetCurrentThread, SetThreadPriority, THREAD_PRIORITY_NORMAL,
        };
        // SAFETY: plain call on the current thread.
        unsafe { SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_NORMAL) };
        Self
    }
}

impl Drop for Raised {
    fn drop(&mut self) {
        use windows_sys::Win32::System::Threading::{
            GetCurrentThread, SetThreadPriority, THREAD_PRIORITY_BELOW_NORMAL,
        };
        // SAFETY: restoring background worker priority.
        unsafe { SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_BELOW_NORMAL) };
    }
}

struct Live {
    raise_priority: bool,
}

impl Sources for Live {
    fn now(&self) -> u64 {
        crate::host::moment()
    }

    fn offer(&mut self, ms: u64, frames: u64, out: &mut Vec<Candidate>) {
        let _raised = self.raise_priority.then(Raised::enter);
        let mut mips_raw = Vec::new();
        crate::mips::trim_offer(ms, frames, &mut mips_raw);
        out.extend(mips_raw.into_iter().map(Candidate::from));
    }

    fn let_go(&mut self, kind: Kind, chosen: &[Candidate]) -> Gone {
        let _raised = self.raise_priority.then(Raised::enter);
        match kind {
            Kind::Mips => {
                let req: Vec<crate::mips::TrimCandidate> =
                    chosen.iter().copied().map(Candidate::to_mips).collect();
                let evicted = crate::mips::trim_let_go(&req);
                let mut gone = Gone::none();
                for (bytes, hosted) in evicted {
                    gone.push(bytes, hosted);
                }
                gone
            }
            Kind::Texture | Kind::Shadow => Gone::none(),
        }
    }

    fn release_empty_heaps(&mut self, tier: Tier, freed_bytes: u64) -> bool {
        if tier >= Tier::Warm || freed_bytes > 0 {
            crate::heaps::trim_idle_card_spare();
            crate::directslab::reclaim();
            return true;
        }
        false
    }
}

#[derive(Default)]
struct Said {
    kept_mips: CalmKeptMips,
    ticks: u64,
    totals: [[u64; 2]; 3],
    made: [u64; 2],
}

fn record_tick(tick: &Tick, stretch: u64, at_once: bool, elapsed_us: u64) {
    let tier = tick.tier.unwrap_or(Tier::Calm);
    TIER.store(tier as u8, Ordering::Relaxed);
    STRETCH_NOW.store(stretch, Ordering::Relaxed);
    if tick.passed {
        PASSES[0].fetch_add(1, Ordering::Relaxed);
        PASSES[2].fetch_max(elapsed_us, Ordering::Relaxed);
    }
    if at_once {
        PASSES[1].fetch_add(1, Ordering::Relaxed);
    }
    for kind in Kind::ALL {
        let [n, bytes] = tick.gone[kind as usize];
        if n != 0 {
            TOTAL[kind as usize][LET_GO].fetch_add(n, Ordering::Relaxed);
            TOTAL[kind as usize][LET_GO_BYTES].fetch_add(bytes, Ordering::Relaxed);
        }
    }
}

fn live_tick(at_once: bool, said: &mut Said) {
    if !on() {
        return;
    }
    let figures = if at_once {
        crate::cardmem::fresh_figures()
    } else {
        crate::cardmem::figures()
    };
    let kept = crate::mips::kept_bytes();
    let load = figures.map(|f| Load {
        used: f.used,
        kept: kept.min(f.used),
        budget: f.budget,
    });
    let back = absorb_mips_feedback();
    let began = Instant::now();
    let (tick, stretch) = {
        let mut state = STATE
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut sources = Live {
            raise_priority: true,
        };
        let mut tick = step(&mut state, load, &mut sources, at_once, back);
        if state.tier == Tier::Calm
            && load.is_some_and(|l| l.budget != 0 && goal(&l, Tier::Calm) == 0)
        {
            said.kept_mips.sweep(&mut tick, &mut sources, began);
            state.second[0] = state.second[0].saturating_add(tick.total_objects());
        }
        (tick, state.stretch())
    };
    record_tick(&tick, stretch, at_once, began.elapsed().as_micros() as u64);

    said.ticks += 1;
    let tier = tick.tier.unwrap_or(Tier::Calm);
    let was = tick.was.unwrap_or(Tier::Calm);
    let changed = tick.was != tick.tier;
    let anything = Kind::ALL
        .iter()
        .any(|&k| TOTAL[k as usize][LET_GO].load(Ordering::Relaxed) != said.totals[k as usize][0]);
    if changed || (said.ticks >= 30_000 / TICK_MS && (anything || tier != Tier::Calm)) {
        said.ticks = 0;
        log_periodic(tier, was, load, stretch, said);
    }
}

/// Runs one synchronous urgent (`at_once`, `Tier::Over`) trim pass for OS/D3D12
/// commit-refusal recovery. Returns total bytes evicted.
#[allow(dead_code)]
pub(crate) fn trim_urgent() -> u64 {
    if !on() {
        return 0;
    }
    crate::mips::trim_kept_now();
    let figures = crate::cardmem::fresh_figures();
    let kept = crate::mips::kept_bytes();
    let load = match figures {
        Some(f) if f.budget > 0 => Load {
            used: f.used.max(f.budget),
            kept: kept.min(f.used.max(f.budget)),
            budget: f.budget,
        },
        _ => Load {
            used: 1 << 30,
            kept: 0,
            budget: 1 << 30,
        },
    };
    let back = absorb_mips_feedback();
    let began = Instant::now();
    let Ok(mut state) = STATE.try_lock() else {
        wake();
        return 0;
    };
    let mut sources = Live {
        raise_priority: false,
    };
    let tick = step(&mut state, Some(load), &mut sources, true, back);
    let stretch = state.stretch();
    drop(state);
    record_tick(&tick, stretch, true, began.elapsed().as_micros() as u64);
    tick.total_bytes()
}

fn log_periodic(tier: Tier, was: Tier, load: Option<Load>, stretch: u64, said: &mut Said) {
    let mb = |b: u64| b >> 20;
    let pass = tier.pass();
    let eff_stretch = effective_stretch(tier, stretch);
    let mut since = Vec::with_capacity(Kind::ALL.len());
    for kind in Kind::ALL {
        let t = &TOTAL[kind as usize];
        let now = [
            t[LET_GO].load(Ordering::Relaxed),
            t[LET_GO_BYTES].load(Ordering::Relaxed),
        ];
        let before = said.totals[kind as usize];
        since.push(format!(
            "{} {} ({} MB)",
            kind.name(),
            now[0].saturating_sub(before[0]),
            mb(now[1].saturating_sub(before[1]))
        ));
        said.totals[kind as usize] = now;
    }
    let made = [MADE_AGAIN, BACK_SOON].map(|i| {
        Kind::ALL
            .iter()
            .map(|&k| TOTAL[k as usize][i].load(Ordering::Relaxed))
            .sum::<u64>()
    });
    let l = load.unwrap_or(Load {
        used: 0,
        kept: 0,
        budget: 0,
    });
    tracing::info!(
        "vram trim: tier {}{}; use {}% ({} / {} MB); idle {} s / {} f (stretch x{}); \
         evicted: {}; remade {} ({} soon) [total {} / {} soon]",
        tier.name(),
        if tier != was {
            format!(" (was {})", was.name())
        } else {
            String::new()
        },
        l.used_pct(),
        mb(l.used),
        mb(l.budget),
        pass.idle_ms.saturating_mul(eff_stretch) / 1000,
        pass.idle_frames.saturating_mul(eff_stretch),
        stretch,
        since.join(", "),
        made[0].saturating_sub(said.made[0]),
        made[1].saturating_sub(said.made[1]),
        made[0],
        made[1],
    );
    said.made = made;
}

/// Compact summary suitable for appending to periodic memory logs.
#[allow(dead_code)]
pub(crate) fn summary_line() -> String {
    if !on() {
        return "; vram trim (LARP_VRAM_TRIM): off".to_owned();
    }
    let s = stats();
    let kinds = Kind::ALL
        .iter()
        .map(|&k| {
            let i = k as usize;
            format!(
                "{} {} ({} MB, remade {} / {} soon)",
                k.name(),
                s.trimmed_objects[i],
                s.trimmed_bytes[i] >> 20,
                s.made_again[i],
                s.back_soon[i],
            )
        })
        .collect::<Vec<_>>()
        .join(", ");
    format!(
        "; vram trim (LARP_VRAM_TRIM): tier {}, stretch x{}, {} passes ({} wakes, max {} us), evicted: {kinds}",
        s.tier.name(),
        s.stretch,
        s.passes,
        s.wakes,
        s.max_pass_us,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    const GB: u64 = 1 << 30;
    const MB: u64 = 1 << 20;

    struct FakeSources {
        now: u64,
        offered: Vec<Candidate>,
        offer_calls: u64,
        let_go_calls: u64,
        heap_releases: u64,
        reclaim_returns: bool,
    }

    impl Sources for FakeSources {
        fn now(&self) -> u64 {
            self.now
        }

        fn offer(&mut self, _ms: u64, _frames: u64, out: &mut Vec<Candidate>) {
            self.offer_calls += 1;
            out.extend_from_slice(&self.offered);
        }

        fn let_go(&mut self, _kind: Kind, chosen: &[Candidate]) -> Gone {
            self.let_go_calls += 1;
            let mut gone = Gone::none();
            for c in chosen {
                gone.objects += 1;
                gone.bytes = gone.bytes.saturating_add(c.bytes);
            }
            gone
        }

        fn release_empty_heaps(&mut self, _tier: Tier, _freed_bytes: u64) -> bool {
            self.heap_releases += 1;
            self.reclaim_returns
        }
    }

    #[test]
    fn trim_switch_defaults_on_and_honors_off_words() {
        assert!(parse_trim_enabled(None));
        for on_word in ["1", "on", "TRUE", "yes", " 1 "] {
            assert!(parse_trim_enabled(Some(OsStr::new(on_word))), "{on_word}");
        }
        for off_word in ["0", "off", "FALSE", "no", " off "] {
            assert!(!parse_trim_enabled(Some(OsStr::new(off_word))), "{off_word}");
        }
    }

    #[test]
    fn tiers_escalate_and_hold_with_downward_hysteresis() {
        let budget = 100 * GB;
        let load = |pct: u64| Load {
            used: (budget / 100) * pct,
            kept: 0,
            budget,
        };
        assert_eq!(tier_of(&load(69), Tier::Calm), Tier::Calm);
        assert_eq!(tier_of(&load(70), Tier::Calm), Tier::Steady);
        assert_eq!(tier_of(&load(80), Tier::Steady), Tier::Warm);
        assert_eq!(tier_of(&load(88), Tier::Warm), Tier::Critical);
        assert_eq!(tier_of(&load(100), Tier::Critical), Tier::Over);

        // 4-point downward hysteresis prevents chatter around thresholds.
        assert_eq!(tier_of(&load(85), Tier::Critical), Tier::Critical);
        assert_eq!(tier_of(&load(83), Tier::Critical), Tier::Warm);
        assert_eq!(tier_of(&load(77), Tier::Warm), Tier::Warm);
        assert_eq!(tier_of(&load(75), Tier::Warm), Tier::Steady);
        assert_eq!(tier_of(&load(67), Tier::Steady), Tier::Steady);
        assert_eq!(tier_of(&load(65), Tier::Steady), Tier::Calm);
    }

    #[test]
    fn calm_below_target_performs_zero_pressure_work() {
        let mut state = State::new();
        let mut src = FakeSources {
            now: (10_000u64 << 32) | 50_000,
            offered: vec![Candidate {
                kind: Kind::Mips,
                key: [1, 0],
                used: 0,
                bytes: 16 * MB,
                held: false,
                back: false,
            }],
            offer_calls: 0,
            let_go_calls: 0,
            heap_releases: 0,
            reclaim_returns: false,
        };
        let load = Load {
            used: 8 * GB,
            kept: 256 * MB,
            budget: 16 * GB,
        };
        for _ in 0..8 {
            let tick = step(&mut state, Some(load), &mut src, true, 0);
            assert_eq!(tick.tier, Some(Tier::Calm));
            assert_eq!(tick.goal, 0);
            assert!(!tick.passed);
        }
        assert_eq!(src.offer_calls, 0);
        assert_eq!(src.let_go_calls, 0);
    }

    #[test]
    fn choose_respects_kept_floor_back_protection_and_oldest_largest_order() {
        let now = (2_000u64 << 32) | 1_000; // frame 2000, t = 100.0 s
        let mk = |key: u64, age_s: u64, bytes: u64, held: bool, back: bool| Candidate {
            kind: Kind::Mips,
            key: [key, 0],
            used: (100u64 << 32) | (1_000 - age_s * 10),
            bytes,
            held,
            back,
        };
        let offered = [
            mk(1, 3, 8 * MB, false, false),  // too young for Over kept floor (5 s)
            mk(2, 10, 8 * MB, true, false),  // held
            mk(3, 10, 8 * MB, false, true),  // back-protected (needs 15 s at Over)
            mk(4, 20, 4 * MB, false, true),  // eligible back-protected (20 s >= 15 s)
            mk(5, 20, 12 * MB, false, false), // same age as 4, larger -> picked before 4
            mk(6, 30, 6 * MB, false, false), // oldest -> picked first
        ];
        let picked = choose(&offered, now, Tier::Over, 1, 20 * MB);
        let keys: Vec<u64> = picked.iter().map(|c| c.key[0]).collect();
        assert_eq!(keys, [6, 5, 4]);
    }

    #[test]
    fn thrash_backoff_doubles_and_eases_after_quiet_stretch() {
        assert_eq!(next_stretch(1, 10, 4, 0), (2, false));
        assert_eq!(next_stretch(2, 10, 4, 0), (4, false));
        assert_eq!(next_stretch(4, 10, 4, 0), (4, false));
        assert_eq!(next_stretch(4, 10, 0, EASE_S - 1), (4, false));
        assert_eq!(next_stretch(4, 10, 0, EASE_S), (2, true));
        assert_eq!(next_stretch(2, 10, 0, EASE_S), (1, true));
    }

    #[test]
    fn calm_kept_mips_ttl_parsing_and_cap_selection() {
        for unset in [None, Some(""), Some("x"), Some("-1")] {
            assert_eq!(parse_calm_ttl_ms(unset), Some(45_000), "{unset:?}");
        }
        assert_eq!(parse_calm_ttl_ms(Some("0")), None);
        assert_eq!(parse_calm_ttl_ms(Some(" 7 ")), Some(7_000));

        let cold = Candidate {
            kind: Kind::Mips,
            key: [1, 0],
            used: 0,
            bytes: MB,
            held: false,
            back: false,
        };
        let mut offered = vec![
            Candidate { bytes: CALM_CAP_BYTES + 1, ..cold },
            Candidate { held: true, bytes: CALM_CAP_BYTES, ..cold },
            Candidate { used: 1, bytes: CALM_CAP_BYTES, ..cold },
            Candidate { back: true, bytes: CALM_CAP_BYTES, ..cold },
            Candidate { bytes: CALM_CAP_BYTES - cold.bytes, ..cold },
            cold,
            cold,
        ];
        select_calm_mips(&mut offered, 70, 7_000);
        let sizes: Vec<u64> = offered.iter().map(|c| c.bytes).collect();
        assert_eq!(sizes, [CALM_CAP_BYTES - cold.bytes, cold.bytes]);
    }

    #[test]
    fn critical_empty_heap_reclaim_backs_off_on_noop_streaks() {
        let mut state = State::new();
        let mut src = FakeSources {
            now: (5_000u64 << 32) | 5_000,
            offered: Vec::new(),
            offer_calls: 0,
            let_go_calls: 0,
            heap_releases: 0,
            reclaim_returns: false,
        };
        let load = Load {
            used: 9 * GB,
            kept: 0,
            budget: 10 * GB,
        };
        // First tick escalates Calm -> Critical and triggers one release check (noop -> backoff 8 ticks).
        let _ = step(&mut state, Some(load), &mut src, false, 0);
        assert_eq!(state.tier(), Tier::Critical);
        assert_eq!(src.heap_releases, 1);
        // Next 7 ticks stay in cooldown (no redundant empty-heap sweeps).
        for _ in 0..7 {
            let _ = step(&mut state, Some(load), &mut src, false, 0);
        }
        assert_eq!(src.heap_releases, 1);
        // Tick 9 reaches `empty_heap_next_tick` and sweeps once more.
        let _ = step(&mut state, Some(load), &mut src, false, 0);
        assert_eq!(src.heap_releases, 2);
    }
}
