// VODKA Continued, 2026-12-27. Share processed and pending pipeline counts with the progress bar.
// VODKA Continued, 2026-12-27. Sample advisor backlog without traversing the signature cache.
// VODKA Continued, 2026-12-26. Reuse programs on native pipeline objects.
//! The pipelines of the engine's pipeline objects ([`super::pipelines`] has them by description).
//!
//! The engine draws with an object of its device's; what it described when it created the object was written down then
//! ([`super::device::program`]). An object's address is used again when it is gone, so the description decides: another one at the same address
//! is another pipeline.
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::sync::{Arc, Mutex, OnceLock, RwLock, Weak};
use std::time::{Duration, Instant};

use windows_sys::Win32::System::SystemInformation::{GlobalMemoryStatusEx, MEMORYSTATUSEX};

use super::ahead::{Drawn, Wanted};
use super::{collect, created, objects};
use super::desc::Pipeline;
use super::fast::Map;
use super::pipelines::{LONG, Made, Pipelines};
use super::slow::{self, On};
use crate::system::window;

/// Number of cache-line-aligned shards for `by_object` and per-recorder L1 `Recent` sets
/// (8 shards × 8 MRU ways = 64 hot programs per recording thread; adapted from Tequila #80,
/// recompdev, GPL-3.0-or-later).
const SHARD_BITS: u32 = 3;
const SHARDS: usize = 1 << SHARD_BITS;

#[inline]
fn object_shard(object: usize) -> usize {
    (object.wrapping_mul(0x9e37_79b9_7f4a_7c15) >> (usize::BITS - SHARD_BITS)) & (SHARDS - 1)
}

#[derive(Default)]
#[repr(align(64))]
struct Shard(RwLock<Map<usize, Known>>);

struct Seen {
    object: usize,
    freed: u64,
    program: Arc<Program>,
}

/// Per-recorder 64-entry (8×8 MRU) L1 program cache. Hits return `&Program` directly with zero
/// shared lock acquisitions and zero cross-core `Arc` refcount traffic while [`objects::freed`]
/// has not advanced (`LARP_PC_PSO_L1_CACHE=0` reverts to single-entry lookup).
pub(super) struct Recent {
    sets: Box<[[Option<Seen>; 8]]>,
    enabled: bool,
}

impl Default for Recent {
    fn default() -> Self {
        static ON: OnceLock<bool> = OnceLock::new();
        let enabled = *ON.get_or_init(|| !std::env::var("LARP_PC_PSO_L1_CACHE").is_ok_and(|v| v.trim() == "0"));
        Self::new(enabled)
    }
}

impl Recent {
    fn new(enabled: bool) -> Self {
        let sets: Box<[[Option<Seen>; 8]]> = std::iter::repeat_with(|| std::array::from_fn(|_| None)).take(if enabled { SHARDS } else { 1 }).collect();
        Self { sets, enabled }
    }

    /// Resolves `object` into the L1 cache and returns its `(bucket, index)` slot (always index 0 on hit).
    #[inline]
    pub(super) fn lookup(&mut self, programs: &Programs, object: usize) -> Option<(u8, u8)> {
        self.lookup_at(programs, object, objects::freed())
    }

    #[inline]
    fn lookup_at(&mut self, programs: &Programs, object: usize, freed: u64) -> Option<(u8, u8)> {
        let bucket = if self.enabled { object_shard(object) } else { 0 };
        let set = &mut self.sets[bucket];
        let index = set.iter().position(|entry| entry.as_ref().is_some_and(|s| s.object == object));
        let i = index.unwrap_or(set.len() - 1);
        let stale = index.is_none_or(|idx| set[idx].as_ref().is_none_or(|s| s.freed != freed));
        if stale {
            let program = programs.of(object)?;
            match index.and_then(|idx| set[idx].as_mut()) {
                Some(s) if Arc::ptr_eq(&s.program, &program) => s.freed = freed,
                _ => set[i] = Some(Seen { object, freed, program }),
            }
        }
        if i != 0 {
            set[..=i].rotate_right(1);
        }
        Some((bucket as u8, 0))
    }

    #[inline]
    pub(super) fn at(&self, bucket: u8, index: u8) -> Option<&Program> {
        self.sets.get(bucket as usize)?.get(index as usize)?.as_ref().map(|s| &*s.program)
    }
}

/// After so many turns what was drawn with in them is written down ([`Drawn::lately`]).
const LATELY: u32 = 120;
/// Startup frames during which draws keep their full synchronous wait so one-time LUT/atlas init passes never drop.
const STARTUP_FRAMES: u64 = 16;
/// Default total synchronous graphics pipeline wait budget per active gameplay frame once startup completes.
/// Lowered from 250 ms to 20 ms to eliminate 100–460 ms district PSO stalls (compute/RTAS keeps full wait).
pub(super) const FRAME_WAIT: Duration = Duration::from_millis(20);

fn ahead_limit_with(most: usize, memory: u64) -> usize {
    if (memory >> 30) >= 22 { most * 7 / 8 } else { most * 3 / 4 }
}

fn total_system_memory() -> u64 {
    // SAFETY: plain Win32 query on an initialized struct.
    unsafe {
        let mut all = std::mem::zeroed::<MEMORYSTATUSEX>();
        all.dwLength = std::mem::size_of::<MEMORYSTATUSEX>() as u32;
        if GlobalMemoryStatusEx(&mut all) == 0 { 0 } else { all.ullTotalPhys }
    }
}

/// What the engine's object stands for.
pub(crate) struct Program {
    of: Pipeline,
    /// The engine's words for it.
    words: Arc<[u8]>,
    /// As drawn as a rule, and the form that leaves out pixels of each four ([`super::engine::quad_pixels`]).
    whole: Arc<Made>,
    quad: OnceLock<Arc<Made>>,
    pub(crate) samples: u32,
    pub(crate) sample_mask: u32,
}

/// Look up the engine's object while the engine holds it.
pub(crate) type Describe = Box<dyn Fn(&Programs, usize) -> Option<Arc<Program>> + Send + Sync>;

/// Each new object starts empty, including one created at a recycled address.
pub(super) struct Description {
    pub(super) words: Arc<[u8]>,
    found: OnceLock<(Arc<()>, Weak<Program>)>,
}

impl Description {
    pub(super) fn new(words: Arc<[u8]>) -> Self {
        Self { words, found: OnceLock::new() }
    }

    pub(super) fn program(&self, programs: &Programs, object: usize) -> Option<Arc<Program>> {
        remembered(&self.found, &programs.owner, || programs.resolve(object, self.words.clone()))
    }
}

/// The renderer still owns the programs. Neither its state nor the device should be kept alive by the engine's object.
fn remembered<T>(slot: &OnceLock<(Arc<()>, Weak<T>)>, owner: &Arc<()>, resolve: impl FnOnce() -> Option<Arc<T>>) -> Option<Arc<T>> {
    if let Some((from, program)) = slot.get() {
        if Arc::ptr_eq(from, owner)
            && let Some(p) = program.upgrade()
        {
            return Some(p);
        }
        return resolve();
    }
    let p = resolve()?;
    // Racing first uses resolve as before. Any subsequent miss still goes through the description check.
    let _ = slot.set((owner.clone(), Arc::downgrade(&p)));
    Some(p)
}

type Known<T = Program> = (Arc<[u8]>, Option<Arc<T>>);

/// Two recorders can resolve the same object before either publishes it. Both must remember the program the map keeps.
fn publish<T>(known: &mut Map<usize, Known<T>>, object: usize, words: Arc<[u8]>, program: Option<Arc<T>>) -> Option<Arc<T>> {
    use std::collections::hash_map::Entry;

    match known.entry(object) {
        Entry::Occupied(entry) if Arc::ptr_eq(&entry.get().0, &words) => entry.get().1.clone(),
        entry => {
            entry.insert_entry((words, program.clone()));
            program
        }
    }
}

pub(crate) struct Programs {
    pub(crate) pipelines: Pipelines,
    describe: Describe,
    /// Stable across moves and distinct even when another renderer reuses this address.
    owner: Arc<()>,
    by_object: Box<[Shard]>,
    /// Draws wait this long for a pipeline that is not made yet; then they are left out.
    wait: Duration,
    /// Total synchronous wait budget shared across all PSO misses in one active gameplay frame.
    frame_budget: Option<Duration>,
    /// Frames completed since startup; caps apply once `>= STARTUP_FRAMES`.
    frame: AtomicU64,
    /// Microseconds already waited synchronously during the current frame.
    frame_waited_us: AtomicU64,
    /// The list of what is drawn with, for the next start.
    drawn: Option<Drawn>,
    pub(crate) counts: Counts,
    failed: Mutex<Vec<String>>,
}

#[derive(Default)]
pub(crate) struct Counts {
    objects: AtomicU64,
    /// Objects nobody described, or whose description says something new.
    unknown: AtomicU64,
    /// Draws and dispatches left out because their pipeline was not there yet, and because there never will be one.
    pub(crate) late: AtomicU64,
    pub(crate) without: AtomicU64,
    waited_us: AtomicU64,
    /// Asked for when the engine created them during play, and those of them a draw had to wait for all the same.
    soon: AtomicU64,
    soon_late: AtomicU64,
}

/// The two pixel programs that draw the lit windows of far buildings (`PS_DistantWindowEmissives`, `PS_DistantWindowEmissivesDeferred`).
const FAR_WINDOWS: [u64; 2] = [0xb611_cae9_27f4_1d36, 0xa09d_cf11_2c93_45a7];

impl Program {
    /// It draws the lit windows of far buildings: how many there are and where was written by a dispatch just before
    /// (`CS_DistanceWindowEmissivesCulling`), and the engine does not say that the draw has to wait for it.
    #[inline]
    pub(crate) fn draws_far_windows(&self) -> bool {
        self.of.pixel.is_some_and(|p| FAR_WINDOWS.contains(&p))
    }

    /// Its programs' hashes, for people.
    pub(crate) fn names(&self) -> String {
        let of = &self.of;
        let mut names: Vec<String> = Vec::new();
        for (stage, hash) in [("cs", of.compute), ("ms", of.mesh), ("vs", of.vertex), ("ps", of.pixel)] {
            names.extend(hash.map(|h| format!("{stage}={h:016x}")));
        }
        names.join(" ")
    }
}

impl Programs {
    pub(crate) fn new(pipelines: Pipelines, describe: Describe, wait: Duration) -> Programs {
        Programs {
            pipelines,
            describe,
            owner: Arc::new(()),
            by_object: std::iter::repeat_with(Shard::default).take(SHARDS).collect(),
            wait,
            frame_budget: Some(FRAME_WAIT),
            frame: AtomicU64::new(0),
            frame_waited_us: AtomicU64::new(0),
            drawn: None,
            counts: Counts::default(),
            failed: Mutex::default(),
        }
    }

    /// Caps total synchronous PSO wait across all misses in one active gameplay frame (`None`: uncapped).
    pub(crate) fn with_frame_budget(mut self, frame_budget: Option<Duration>) -> Self {
        self.frame_budget = frame_budget;
        self
    }

    /// Advances the frame counter and replenishes the per-frame synchronous PSO wait budget.
    pub(crate) fn frame(&self) {
        self.frame.fetch_add(1, Relaxed);
        self.frame_waited_us.store(0, Relaxed);
    }

    /// Writes down from now on what is drawn with.
    pub(crate) fn noted_in(self, drawn: Option<Drawn>) -> Programs {
        Programs { drawn, ..self }
    }

    /// Makes what was drawn with in earlier runs, the first of `before` first, and leaves room for what is new. (Behind what a draw waits for.)
    pub(crate) fn ahead(&self, before: &[Wanted]) {
        let limit = ahead_limit_with(self.pipelines.most(), total_system_memory());
        before.iter().take(limit).for_each(|(of, quad)| drop(self.pipelines.prepare(of, *quad)));
    }

    /// The engine created an object with these words during play: its pipeline is made at once, before a draw waits for it.
    pub(crate) fn soon(&self, words: &[u8]) -> Option<Arc<Made>> {
        let of = created::pipeline(words).ok()?;
        self.counts.soon.fetch_add(1, Relaxed);
        Some(self.pipelines.soon(&of, false))
    }

    /// The same, and it is there afterwards, or as long as a draw would have waited is over.
    pub(crate) fn soon_and_wait(&self, words: &[u8]) {
        self.soon(words).iter().for_each(|made| _ = made.wait(self.wait));
    }

    /// Has the driver compile what is in this PC's own list ([`super::met`]) and not kept yet: some pipelines more after each run. How many that were.
    pub(crate) fn keep(&self, list: &Path) -> usize {
        let all = created::pipelines(list).unwrap_or_default();
        all.iter().filter(|of| self.pipelines.keep(of, false) == Ok(true)).count()
    }

    /// A turn of the pipelines is over ([`Pipelines::turn`]). Now and then it is written down what was drawn with lately.
    ///
    /// # Safety
    /// As there.
    pub(crate) unsafe fn turn(&self, through: &dyn Fn(Instant) -> bool) {
        // SAFETY: the caller's.
        let now = unsafe { self.pipelines.turn(through) };
        if now.is_multiple_of(LATELY)
            && let Some(d) = &self.drawn
        {
            d.lately(&self.pipelines.wanted_since(now - LATELY));
        }
    }

    fn note(&self, of: &Pipeline, quad: bool, words: &[u8]) {
        if let Some(d) = &self.drawn {
            d.note(of, quad, words);
        }
    }

    /// What an API object of the engine's draws with. `None`: nobody knows it.
    pub(crate) fn of(&self, object: usize) -> Option<Arc<Program>> {
        (self.describe)(self, object)
    }

    fn resolve(&self, object: usize, words: Arc<[u8]>) -> Option<Arc<Program>> {
        let shard = &self.by_object[object_shard(object)].0;
        if let Some((w, p)) = shard.read().unwrap_or_else(|e| e.into_inner()).get(&object)
            && Arc::ptr_eq(w, &words)
        {
            return p.clone();
        }
        let program = match created::pipeline(&words) {
            Ok(of) => {
                let whole = self.pipelines.get(&of, false);
                self.note(&of, false, &words);
                let (samples, sample_mask) = of.graphics.as_ref().map_or((1, 1), |g| (g.samples.Count.max(1), g.sample_mask));
                self.counts.objects.fetch_add(1, Relaxed);
                Some(Arc::new(Program { of, words: words.clone(), whole, quad: OnceLock::new(), samples, sample_mask }))
            }
            Err(why) => {
                self.counts.unknown.fetch_add(1, Relaxed);
                self.say(&format!("a pipeline's description: {why}"));
                None
            }
        };
        publish(&mut shard.write().unwrap_or_else(|e| e.into_inner()), object, words, program)
    }

    /// The pipeline to draw with now. `None`: not yet, or never (counted).
    pub(crate) fn ready<'a>(&self, p: &'a Program, quad: bool) -> Option<&'a Arc<Made>> {
        let with_mask = || {
            self.note(&p.of, true, &p.words);
            self.pipelines.get(&p.of, true)
        };
        let made = if quad { p.quad.get_or_init(with_mask) } else { &p.whole };
        if self.pipelines.want(made) {
            return Some(made);
        }
        if let Some(why) = made.failed() {
            self.counts.without.fetch_add(1, Relaxed);
            self.say(why);
            return None;
        }
        // (It may only have been asked for ahead of its time, or its state went because nobody wanted it for long: now it is wanted.)
        let _ = self.pipelines.get(&p.of, quad);
        let began = Instant::now();
        let is_compute = p.of.compute.is_some();
        let there = self.comes(made, is_compute);
        let waited = began.elapsed();
        let waited_us = waited.as_micros() as u64;
        self.counts.waited_us.fetch_add(waited_us, Relaxed);
        if !is_compute && self.frame.load(Relaxed) >= STARTUP_FRAMES {
            self.frame_waited_us.fetch_add(waited_us, Relaxed);
        }
        slow::spent(On::Programs, waited);
        if let Some(asked) = made.asked_soon() {
            self.counts.soon_late.fetch_add(1, Relaxed);
            if waited >= LONG {
                let (before, waited) = (began.saturating_duration_since(asked), waited);
                let [before, waited] = [before, waited].map(|t| t.as_secs_f64() * 1000.0);
                tracing::info!("PC renderer: {}: created during play {before:.0} ms before its first draw, which waited {waited:.0} ms more", p.names());
            }
        }
        if !there {
            self.counts.late.fetch_add(1, Relaxed);
        }
        there.then_some(made)
    }

    /// Maximum synchronous wait allowed for this draw or dispatch right now.
    /// Compute pipelines keep the full wait so GI/RT/lighting dispatches never drop; post-startup
    /// graphics draws share the per-frame stall budget so entering new districts stays smooth.
    fn wait_limit(&self, is_compute: bool) -> Duration {
        if collect::all_is_named() {
            return Duration::ZERO;
        }
        if is_compute {
            return self.wait;
        }
        let Some(budget) = self.frame_budget.filter(|_| self.frame.load(Relaxed) >= STARTUP_FRAMES) else {
            return self.wait;
        };
        let spent = Duration::from_micros(self.frame_waited_us.load(Relaxed));
        self.wait.min(budget.saturating_sub(spent))
    }

    /// Whether it is there within the time a draw waits. The engine takes a frame of half a minute for the end of all things, and the first one of the world
    /// may well wait that long for its pipelines, one after the other: meanwhile it is told that somebody works.
    fn comes(&self, made: &Made, is_compute: bool) -> bool {
        const SAYS_SO: Duration = Duration::from_secs(1);
        let mut left = self.wait_limit(is_compute);
        while !left.is_zero() {
            window::goes_on();
            let (began, time) = (Instant::now(), left.min(SAYS_SO));
            if made.wait(time).is_some() {
                return true;
            }
            // (Sooner than that: there will be none.)
            if began.elapsed() < time {
                return false;
            }
            left -= time;
        }
        false
    }

    fn say(&self, why: &str) {
        let mut f = self.failed.lock().unwrap_or_else(|e| e.into_inner());
        if f.len() < 40 && !f.iter().any(|w| w == why) {
            tracing::warn!(why, "PC renderer: a pipeline that will not draw");
            f.push(why.to_owned());
        }
    }

    pub(crate) fn progress(&self) -> (u64, u64) {
        self.pipelines.progress()
    }

    pub(crate) fn line(&self) -> String {
        let (c, s) = (&self.counts, self.pipelines.stats());
        let n = |v: &AtomicU64| v.load(Relaxed);
        format!(
            "pipelines: {} objects of the engine's ({} not understood), {} made in {:.0} ms of threads (longest {:.0} ms), {} of them from disk in {:.0} ms, {} gone again and {} of those wanted once more ({} \
             may stay), {} waiting, {} failed; \
             {} draws left out until theirs is there, {} for good; waited {} ms; {} created during play and made at once, {} draws waited for one of them; {} root signatures; {}; {} drawn with so far, in all runs",
            n(&c.objects),
            n(&c.unknown),
            s.made,
            s.milliseconds,
            s.longest_milliseconds,
            s.from_disk,
            s.from_disk_milliseconds,
            s.gone,
            s.again,
            self.pipelines.most(),
            s.waiting,
            s.failed,
            n(&c.late),
            n(&c.without),
            n(&c.waited_us) / 1000,
            n(&c.soon),
            n(&c.soon_late),
            s.signatures,
            self.pipelines.kept(),
            self.drawn.as_ref().map_or(0, Drawn::len)
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reuse_is_limited_to_a_live_program_in_the_same_renderer() {
        let slot = OnceLock::new();
        let owner = Arc::new(());
        assert!(remembered(&slot, &owner, || None).is_none());
        let first = remembered(&slot, &owner, || Some(Arc::new(1))).unwrap();
        assert!(Arc::ptr_eq(&first, &remembered(&slot, &owner, || panic!("resolved twice")).unwrap()));
        let other = Arc::new(());
        assert_eq!(*remembered(&slot, &other, || Some(Arc::new(2))).unwrap(), 2);
        let gone = Arc::downgrade(&first);
        drop(first);
        assert!(gone.upgrade().is_none());
        assert!(remembered(&slot, &owner, || None).is_none());
        assert_eq!(*remembered(&slot, &owner, || Some(Arc::new(3))).unwrap(), 3);
    }

    #[test]
    fn competing_misses_keep_the_same_program_until_the_address_is_reused() {
        let mut known = Map::default();
        let words: Arc<[u8]> = Arc::from([1]);
        let owner = Arc::new(());
        let slot = OnceLock::new();
        let first = remembered(&slot, &owner, || publish(&mut known, 1, words.clone(), Some(Arc::new(42)))).unwrap();
        let other = publish(&mut known, 1, words, Some(Arc::new(42))).unwrap();
        assert!(Arc::ptr_eq(&first, &other));
        drop((first, other));
        assert_eq!(*remembered(&slot, &owner, || panic!("lost winner")).unwrap(), 42);
        let next = publish(&mut known, 1, Arc::from([2]), Some(Arc::new(43))).unwrap();
        assert_eq!(*next, 43);
        assert!(remembered(&slot, &owner, || None).is_none());
    }

    #[test]
    fn recorders_share_the_first_live_result() {
        let slot = OnceLock::new();
        let owner = Arc::new(());
        let first = Arc::new(42);
        let start = std::sync::Barrier::new(4);
        std::thread::scope(|scope| {
            for _ in 0..4 {
                scope.spawn(|| {
                    start.wait();
                    let p = remembered(&slot, &owner, || Some(first.clone())).unwrap();
                    assert!(Arc::ptr_eq(&p, &first));
                    assert!(Arc::ptr_eq(&p, &remembered(&slot, &owner, || panic!("miss")).unwrap()));
                });
            }
        });
        assert_eq!(Arc::strong_count(&first), 1);
    }

    #[test]
    fn frame_wait_budget_caps_active_gameplay_stalls_and_resets_each_frame() {
        let _card_test = crate::d3d::tests::one_at_a_time();
        let Some(device) = crate::d3d::tests::device() else { return };
        let pack = Arc::new(crate::render::pack::tests::pack("programs-budget", &[]));
        let pipelines = Pipelines::new(&device, pack, 0).unwrap();
        let programs = Programs::new(pipelines, Box::new(|_, _| None), Duration::from_secs(5))
            .with_frame_budget(Some(Duration::from_millis(40)));
        // During startup frames, the full per-draw wait is preserved.
        assert_eq!(programs.wait_limit(false), Duration::from_secs(5));
        assert_eq!(programs.wait_limit(true), Duration::from_secs(5));
        for _ in 0..STARTUP_FRAMES {
            programs.frame();
        }
        // Once active gameplay begins, graphics waits are capped by the shared per-frame budget while compute keeps full wait.
        assert_eq!(programs.wait_limit(false), Duration::from_millis(40));
        assert_eq!(programs.wait_limit(true), Duration::from_secs(5));
        programs.frame_waited_us.fetch_add(25_000, Relaxed);
        assert_eq!(programs.wait_limit(false), Duration::from_millis(15));
        programs.frame_waited_us.fetch_add(20_000, Relaxed);
        assert_eq!(programs.wait_limit(false), Duration::ZERO);
        assert_eq!(programs.wait_limit(true), Duration::from_secs(5));
        // Advancing to the next frame replenishes the budget cleanly.
        programs.frame();
        assert_eq!(programs.wait_limit(false), Duration::from_millis(40));
        assert_eq!(ahead_limit_with(16_384, 16 << 30), 12_288);
        assert_eq!(ahead_limit_with(16_384, 32 << 30), 14_336);
    }

    #[test]
    fn recent_l1_cache_hits_without_relookup_and_revalidates_on_object_free() {
        let _card_test = crate::d3d::tests::one_at_a_time();
        let Some(device) = crate::d3d::tests::device() else { return };
        let pack = Arc::new(crate::render::pack::tests::pack("programs-recent", &[]));
        let pipelines = Pipelines::new(&device, pack, 0).unwrap();
        let asked = Arc::new(AtomicU64::new(0));
        let asked_cb = asked.clone();
        let words: Arc<[u8]> = [&[1, 5][..], &17u64.to_le_bytes(), &[1]].concat().into();
        let words_cb = words.clone();
        let programs = Programs::new(
            pipelines,
            Box::new(move |programs, obj| {
                asked_cb.fetch_add(1, Relaxed);
                programs.resolve(obj, words_cb.clone())
            }),
            Duration::from_secs(5),
        );
        let mut recent = Recent::new(true);
        let (b0, i0) = recent.lookup_at(&programs, 0x1000, 1).unwrap();
        let p0 = recent.at(b0, i0).unwrap() as *const Program;
        assert_eq!(asked.load(Relaxed), 1);
        // Same generation: hit directly in L1 without calling describe again.
        for _ in 0..8 {
            let (b, i) = recent.lookup_at(&programs, 0x1000, 1).unwrap();
            assert_eq!(recent.at(b, i).unwrap() as *const Program, p0);
        }
        assert_eq!(asked.load(Relaxed), 1);
        // Generation bump forces one revalidation check, keeping the same Program Arc.
        let (b1, i1) = recent.lookup_at(&programs, 0x1000, 2).unwrap();
        assert_eq!(recent.at(b1, i1).unwrap() as *const Program, p0);
        assert_eq!(asked.load(Relaxed), 2);
        // Live `objects::freed()` integration.
        recent.lookup(&programs, 0x1000).unwrap();
        let before = asked.load(Relaxed);
        objects::bump_freed();
        recent.lookup(&programs, 0x1000).unwrap();
        assert_eq!(asked.load(Relaxed), before + 1);
    }
}
