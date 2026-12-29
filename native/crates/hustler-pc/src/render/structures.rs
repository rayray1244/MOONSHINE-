// VODKA Continued, 2026-12-26. Extend ClemEsBot1's instance guard to compacted structures.
// https://git.gtahub.st/ClemEsBot1/vodka-continued/commit/d400e8dd7a39c2ddb2f8676a94e706d290329264
// VODKA Continued, 2026-12-26. Adapted from hungryshark (HungrySharkNet), Darner #1192, GPL-3.0-or-later.
// https://git.gtahub.st/TrustNo1/Darner/pulls/1192 at 483874ab00e6784d7c228a741975ae241c60a3ad
//! The recorder's part of [`super::super::rays`]: structures are built, brought up to date, made smaller, and bound.
use std::sync::OnceLock;

use super::super::rays::{self, ALLOW_COMPACTION, ALLOW_UPDATE, Built, Geometry, Inputs, NOWHERE, PACKED_HEAD, Program as Step, SMALL_HEAD, TOP};
use super::super::records;
use super::*;

/// `LARP_PC_COMPACT_FILE_BLAS=0` disables GPU-side compaction of static `of_file` BLASes.
fn compact_file_blas() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| !std::env::var("LARP_PC_COMPACT_FILE_BLAS").is_ok_and(|v| v.trim() == "0"))
}

/// Room for builds to work in, at first. A build that needs more gets it.
const BENCH: u64 = 32 << 20;
/// Idle frames after which an unused per-recorder RTAS build bench is retired under `card::short()`.
const BENCH_IDLE_FRAMES: u64 = 60;
/// Threads of a group of our programs, and what one thread of the unpacking of triangles does.
const THREADS: u32 = 64;
const TRIANGLES_A_THREAD: u32 = 2;

/// Memory of the card's for what lies between the engine's data and a structure: unpacked triangles and corners, the builder's own notes, and
/// the sizes structures can be made smaller to. What one build wrote there is of no use to the next.
pub(super) struct Bench {
    buffer: ID3D12Resource,
    va: u64,
    bytes: u64,
    used: u64,
    last_used_frame: u64,
}

/// A structure the engine wants built.
struct Job {
    of: Inputs,
    to: u64,
    /// It is there already and its corners moved.
    again: bool,
    /// The engine's buffer that takes the size it can be made smaller to (0: none).
    size_to: usize,
    of_file: bool,
}

/// One of our programs, with what it reads and writes.
struct Run {
    step: Step,
    words: Vec<u32>,
    from: [u64; 2],
    to: u64,
    /// The second thing it writes, if it does.
    beside: u64,
    groups: u32,
}

/// Builds that can run beside each other, and what has to run before them.
#[derive(Default)]
struct Batch {
    unpacking: Vec<Run>,
    /// What reads the same as the builds.
    beside: Vec<Run>,
    builds: Vec<Build>,
}

struct Build {
    to: u64,
    of: Inputs,
    again: bool,
    /// Instances, where they are on the card.
    instances: u64,
    geometries: Vec<D3D12_RAYTRACING_GEOMETRY_DESC>,
    notes: u64,
    /// Temporary uncompacted BLAS destination on the bench when compacting a static `of_file` BLAS into `to`.
    compact_from: Option<u64>,
    /// Where on the bench its smaller size goes, and the engine's buffer for that.
    size: Option<(u64, usize)>,
}

impl Batch {
    /// Instances can reference any bottom-level structure. Finish the
    /// preceding level before reading it or rebuilding what it reads.
    fn conflicts(&self, to: u64, top: bool) -> bool {
        self.builds.first().is_some_and(|b| (b.of.kind == TOP) != top) || self.builds.iter().any(|b| b.to == to)
    }
}

#[test]
fn dependent_levels_need_separate_batches() {
    for top in [false, true] {
        let mut batch = Batch::default();
        assert!(!batch.conflicts(256, top));
        batch.builds.push(Build {
            to: 256,
            of: Inputs::new(if top { TOP } else { 1 }, 0, 1, 0),
            again: false,
            instances: 0,
            geometries: Vec::new(),
            notes: 0,
            compact_from: None,
            size: None,
        });
        assert!(batch.conflicts(256, top));
        assert!(!batch.conflicts(512, top));
        assert!(batch.conflicts(512, !top));
    }
}

/// An address on the card as our programs take one: on 16 bytes, and what is left of it.
fn split(va: u64) -> (u64, u32) {
    (va & !15, (va & 15) as u32)
}

impl Recorder {
    /// The engine builds structures: for each its record (its sizes, the buffer for its smaller size, what it is made of), where it goes, and
    /// whether it is there already (empty: none of them).
    ///
    /// # Safety
    /// As [`Recorder::begin`]; records of the engine's.
    pub(crate) unsafe fn build(&mut self, records: &[usize], to: &[u64], again: &[u8]) {
        let job = |(i, (&record, &to)): (usize, (&usize, &u64))| {
            let again = again.get(i).is_some_and(|&a| a != 0);
            // SAFETY: the caller's.
            let (of, size_to) = unsafe { (get::<Inputs>(record + 0x28), get::<usize>(record + 0x20)) };
            let small = !again && of.kind != TOP && of.flags & ALLOW_COMPACTION != 0;
            Job { of, to, again, size_to: if small { size_to } else { 0 }, of_file: false }
        };
        let jobs: Vec<Job> = records.iter().zip(to).enumerate().map(job).collect();
        // SAFETY: the caller's.
        unsafe { self.structures(&jobs) };
    }

    /// The engine unpacks structures of the game's files: they are built out of the geometry that came with them.
    ///
    /// # Safety
    /// As [`Self::build`].
    pub(crate) unsafe fn unpack(&mut self, to: &[u64], records: &[usize]) {
        let known = records.iter().zip(to).filter(|(record, to)| **record != 0 && **to != 0);
        // SAFETY: the caller's.
        let jobs: Vec<Job> =
            known.map(|(&record, &to)| Job { of: unsafe { get(record + 0x28) }, to, again: false, size_to: 0, of_file: true }).collect();
        // SAFETY: the caller's.
        unsafe { self.structures(&jobs) };
    }

    /// The engine makes structures smaller: from where, to where.
    ///
    /// # Safety
    /// As [`Recorder::begin`].
    pub(crate) unsafe fn make_small(&mut self, from: &[u64], to: &[u64]) {
        // SAFETY: the caller's, all the way down.
        unsafe {
            if from.is_empty() || !self.shared().rays.on() || !self.begin() {
                return;
            }
            self.barriers();
            let r = self.shared();
            let list = self.list();
            self.mark(clock::STRUCTURES, || "structures for rays".into());
            self.tracker.memory_rtas();
            if self.tracker.emit(&list) {
                self.invalidate_views();
            }
            for (&from, &to) in from.iter().zip(to) {
                let (Some((_, Some(source))), Some((room, _))) = (r.rays.at(from), r.rays.at(to)) else {
                    r.why("a structure to be made smaller that was never built, or has no memory of ours");
                    continue;
                };
                if source.flags & ALLOW_COMPACTION == 0 || source.small {
                    r.why("a structure to be made smaller that was not built for it");
                    self.structures(&[Job { of: Inputs::of_nothing(), to, again: false, size_to: 0, of_file: false }]);
                    continue;
                }
                debug_assert!(room != 0);
                list.CopyRaytracingAccelerationStructure(to, from, D3D12_RAYTRACING_ACCELERATION_STRUCTURE_COPY_MODE_COMPACT);
                r.rays.made_small(from, to);
                r.rays.counts.made_small.fetch_add(1, Relaxed);
            }
            rays::barrier(&list);
            self.invalidate_views();
            self.worked = true;
        }
    }

    /// The structure an entry of a table names. One that was never built is one with nothing in it, or `None` where the card may hang in that
    /// ([`Rays::waits_for_built`](super::super::rays::Rays)).
    ///
    /// # Safety
    /// As [`Recorder::begin`].
    pub(super) unsafe fn structure_of(&mut self, n: usize, i: usize, entry: u32) -> Option<u64> {
        let r = self.shared();
        // SAFETY: the caller's.
        match unsafe { self.structure_named(n, i, entry) } {
            Some(at) if r.rays.at(at).is_some_and(|(_, built)| built.is_some()) => Some(at),
            // (Nothing is shown there, or nobody built it.)
            other => {
                if let Some(at) = other
                    && r.rays.on()
                {
                    r.why_of("a structure for rays that was not built", || format!("{at:#x}"));
                    if r.rays.waits_for_built && r.rays.holds(at) {
                        return None;
                    }
                }
                Some(r.rays.nothing)
            }
        }
    }

    /// The address in the record there, whether something is built at it or not.
    ///
    /// # Safety
    /// As [`Recorder::begin`].
    pub(super) unsafe fn structure_named(&mut self, n: usize, i: usize, entry: u32) -> Option<u64> {
        // SAFETY: the caller's; a record of ours has eight words.
        let at = unsafe {
            let record = self.cell(n, i, entry).record;
            if record == 0 { None } else { records::structure_of(&get::<records::Words>(record as usize)) }
        };
        at.filter(|&at| at != 0)
    }

    unsafe fn structures(&mut self, jobs: &[Job]) {
        // SAFETY: the caller's, all the way down.
        unsafe {
            if jobs.is_empty() || !self.shared().rays.on() || !self.begin() {
                return;
            }
            self.barriers();
            let r = self.shared();
            let mut batch = Batch::default();
            for job in jobs {
                if let Err(why) = self.prepare(&mut batch, job) {
                    r.why(&why);
                    // Rays may come to it nevertheless: then there is nothing in it.
                    if let Some((room, None)) = r.rays.at(job.to)
                        && room >= r.rays.least
                        && job.of.count != 0
                    {
                        let _ = self.prepare(&mut batch, &Job { of: Inputs::of_nothing(), to: job.to, again: false, size_to: 0, of_file: false });
                    }
                }
            }
            self.finish(&mut batch);
            if jobs.iter().any(|j| j.of.kind == TOP) {
                r.views.show_structures();
            }
            if listing::rays() {
                for job in jobs.iter().filter(|j| j.of.kind == TOP) {
                    let mut instances = vec![0u8; 64 * job.of.count as usize];
                    if r.space.read(r.space.title_address(job.of.at), instances.as_mut_ptr(), instances.len() as u64) {
                        listing::lay(format!("-top-{:x}.bin", job.to), instances);
                    }
                }
            }
            if listing::on() {
                let pipe = if self.compute_queue { Pipe::Async } else { Pipe::Compute };
                let what: Vec<String> = jobs.iter().map(|j| format!("{:#x}{} of {}", j.to, if j.again { " again" } else { "" }, j.of.count)).collect();
                self.write_down(pipe, &format!("structures {}", what.join(", ")), None, None, None);
            }
        }
    }

    /// Keeps all that rays can hit for files beside the frame's list, if it is wanted ([`listing::rays`]).
    ///
    /// # Safety
    /// As [`Recorder::begin`].
    pub(crate) unsafe fn keep_rays(&mut self) {
        // SAFETY: the caller's; buffers that live as long as the renderer.
        unsafe {
            if !listing::rays() || !self.begin() {
                return;
            }
            self.barriers();
            let (list, r) = (self.list(), self.shared());
            self.tracker.memory();
            self.tracker.emit(&list);
            for (end, buffer, bytes) in r.rays.all() {
                listing::keep(&list, &r.device, end.into(), buffer, 0, bytes);
            }
            listing::lay("-structures.txt".into(), r.rays.text().into_bytes());
            listing::lay("-past.txt".into(), r.rays.past().into_bytes());
            self.tracker.memory();
            self.worked = true;
        }
    }

    /// The card's address of bytes of the engine's (0: they are nowhere).
    fn on_card(&self, address: u64, len: u64) -> u64 {
        let space = &self.shared().space;
        let address = space.title_address(address);
        self.reach("a ray structure's input", address, len);
        space.va(address)
    }

    /// Room on the bench, which was seen to have it.
    fn bench(&mut self, bytes: u64) -> u64 {
        let b = self.bench.as_mut().expect("a bench");
        let at = b.used;
        b.used = (at + bytes).next_multiple_of(256);
        debug_assert!(b.used <= b.bytes);
        b.va + at
    }

    /// Adds a job to those that can run beside each other. What is in the way of it runs first.
    unsafe fn prepare(&mut self, batch: &mut Batch, job: &Job) -> Result<(), String> {
        let r = self.shared();
        let all = &r.rays;
        let (room, before) = all.at(job.to).ok_or("a structure without memory of ours")?;
        let top = job.of.kind == TOP;
        // SAFETY: the caller's: geometry the engine has described.
        let geometries = unsafe { job.of.geometries() };
        let sum = job.of.sum(&geometries);
        let again = job.again && before.is_some_and(|b| b.sum == sum && b.flags & ALLOW_UPDATE != 0);
        // Static file-backed BLASes are built into a temporary bench region with ALLOW_COMPACTION and
        // immediately GPU-compacted into `job.to` (improving RT L2 cache density with zero CPU readback).
        let mut effective_of = job.of;
        let mut compact_file = job.of_file && !again && !top && compact_file_blas() && (effective_of.wanted() & ALLOW_UPDATE == 0);
        if compact_file {
            effective_of.flags |= ALLOW_COMPACTION;
        }
        // (Asked now: what the engine was told once may have been for fewer instances.)
        let mut sizes = all.sizes(&effective_of, &geometries);
        if compact_file && sizes[0] > room {
            // Fall back to direct uncompacted build if adding ALLOW_COMPACTION exceeds the caller's slot.
            compact_file = false;
            effective_of = job.of;
            sizes = all.sizes(&effective_of, &geometries);
        }
        if !again && sizes[0] > room {
            return Err("a structure that takes more than its memory".into());
        }
        let notes = sizes[if again { 2 } else { 1 }].max(256).next_multiple_of(256);
        let compact_bytes = if compact_file { sizes[0].max(256).next_multiple_of(256) } else { 0 };

        // Where everything is, before anything is written down of it.
        let instances = if top { self.on_card(job.of.at, 64 * u64::from(job.of.count)) } else { 0 };
        if top && job.of.count != 0 && instances == 0 {
            return Err("a structure whose instances are nowhere".into());
        }
        let mut places = Vec::with_capacity(geometries.len());
        for g in &geometries {
            let [numbers, corners] = g.bytes();
            let numbers_at = if g.counts().0 != 0 { self.on_card(g.numbers_at(), numbers) } else { 0 };
            // (What says how to read small corners lies in front of them.)
            let head = if g.small() { SMALL_HEAD } else { 0 };
            let corners_at = match if corners != 0 { self.on_card(g.corners_at() - head, head + corners) } else { 0 } {
                0 => 0,
                at => at + head,
            };
            if numbers != 0 && g.counts().0 != 0 && numbers_at == 0 || corners != 0 && corners_at == 0 {
                return Err("a structure whose triangles are nowhere".into());
            }
            places.push([numbers_at, corners_at]);
        }

        if top && crash::on() {
            // SAFETY: the caller's.
            unsafe { self.look_at(job) };
        }
        let descriptions = if top { 64 * u64::from(job.of.count) } else { 0 };
        let needs = notes + compact_bytes + 512 + descriptions + geometries.iter().map(|g| g.unpacked().iter().sum::<u64>()).sum::<u64>();
        // SAFETY: the caller's.
        unsafe { self.make_room(batch, needs, job.to, top) }?;
        let mut build = Build {
            to: job.to,
            of: effective_of,
            again,
            instances,
            geometries: Vec::with_capacity(geometries.len()),
            notes: 0,
            compact_from: None,
            size: None,
        };
        let triangles: u32 = geometries.iter().map(Geometry::triangles).sum();
        let kept = if top { 4 * u64::from(job.of.count) } else { 4 * (geometries.len() as u64 + 2) + 36 * u64::from(triangles) };
        let is = Built { flags: effective_of.wanted(), sum, top, small: compact_file || (again && before.is_some_and(|b| b.small)) };
        let place = all.built(job.to, is, kept);

        let mut first = 0;
        for (i, (g, &[mut numbers_at, mut corners_at])) in geometries.iter().zip(&places).enumerate() {
            let [numbers, corners] = g.unpacked();
            if numbers != 0 {
                let to = self.bench(numbers);
                let (from, at) = split(numbers_at);
                let end = self.end_of(g.numbers_at(), at);
                let words = vec![g.triangles(), at, end, g.counts().1, u32::from(g.turned())];
                batch.unpacking.push(Run { step: Step::Triangles, words, from: [from; 2], to, beside: 0, groups: g.triangles().div_ceil(THREADS * TRIANGLES_A_THREAD) });
                numbers_at = to;
            } else if g.turned() {
                r.why("a geometry whose triangles are turned and not packed");
            }
            if corners != 0 {
                let to = self.bench(corners);
                let (from, at) = split(corners_at - SMALL_HEAD);
                let end = self.end_of(g.corners_at() - SMALL_HEAD, at);
                let words = vec![g.counts().1, at, end, g.stride() as u32, 0];
                batch.unpacking.push(Run { step: Step::Corners, words, from: [from; 2], to, beside: 0, groups: g.counts().1.div_ceil(THREADS) });
                corners_at = to;
            }
            // (Rows of four floats, in the record itself.)
            let rows = match g.transform() {
                0 => [1.0f32, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0],
                // SAFETY: the caller's.
                at => unsafe { get(at as usize) },
            };
            let moved = if g.transform() == 0 {
                0
            } else {
                let (at, to) = self.room(48, 16);
                // SAFETY: room for them.
                unsafe { to.cast::<[f32; 12]>().write_unaligned(rows) };
                r.views.tables.va + at
            };
            build.geometries.push(g.for_card([moved, numbers_at, corners_at]));
            if place != NOWHERE {
                let ((from, at), (others, numbers_from)) = (split(corners_at), split(numbers_at));
                let here = if g.counts().1 == 0 { 0 } else { g.triangles() };
                let mut words: Vec<u32> = rows.iter().map(|f| f.to_bits()).collect();
                words.extend([here, first, i as u32, geometries.len() as u32]);
                words.extend([g.corners_format(), if g.small() { 12 } else { g.stride() as u32 }, at, g.counts().1]);
                words.extend([g.number_bytes(), numbers_from, place, triangles]);
                let of_nothing = r.nothing.va;
                let from = [if from == 0 { of_nothing } else { from }, if others == 0 { of_nothing } else { others }];
                batch.beside.push(Run { step: Step::Positions, words, from, to: all.pool(), beside: 0, groups: here.div_ceil(THREADS).max(1) });
            }
            first += g.triangles();
        }
        if top && job.of.count != 0 {
            let (table, [low, high, entries]) = all.places();
            let (from, at) = split(instances);
            let words = vec![job.of.count, at, place, low, high, entries];
            let beside = self.bench(descriptions);
            build.instances = beside;
            batch.unpacking.push(Run { step: Step::Instances, words, from: [from, table], to: all.pool(), beside, groups: job.of.count.div_ceil(THREADS) });
        }
        build.notes = self.bench(notes);
        if compact_file {
            build.compact_from = Some(self.bench(compact_bytes));
        }
        if job.size_to != 0 {
            build.size = Some((self.bench(8), job.size_to));
        }
        batch.builds.push(build);

        let c = &all.counts;
        if top {
            c.of_instances.fetch_add(1, Relaxed);
            c.instances.fetch_add(job.of.count.into(), Relaxed);
        } else {
            if again { &c.updated } else { &c.built }.fetch_add(1, Relaxed);
            c.anew.fetch_add(u64::from(job.again && !again), Relaxed);
            c.of_files.fetch_add(u64::from(job.of_file), Relaxed);
            c.triangles.fetch_add(triangles.into(), Relaxed);
        }
        Ok(())
    }

    /// What the instances of a structure name that the builder must not see ([`crash`]): read from the card's memory, slowly.
    unsafe fn look_at(&self, job: &Job) {
        let r = self.shared();
        for i in 0..job.of.count {
            let mut d = [0u32; 16];
            // SAFETY: our own words; memory that was seen to be there.
            if !unsafe { r.space.read(r.space.title_address(job.of.at + 64 * u64::from(i)), d.as_mut_ptr().cast(), 64) } {
                r.why("instances that cannot be read");
                return;
            }
            let at = u64::from(d[14]) | u64::from(d[15]) << 32;
            let bad = match r.rays.at(at) {
                _ if at == job.to => Some("an instance of the structure being built"),
                Some((_, Some(built))) if built.top => Some("an instance of another top-level structure"),
                Some((_, Some(built))) if built.flags & !0x3f == 0 => None,
                Some((_, Some(_))) => Some("an instance of a structure with odd flags"),
                Some((_, None)) => Some("an instance of a structure nobody built"),
                None if at == 0 => Some("an instance of no structure"),
                None if r.rays.holds(at) => Some("an instance of a structure that was given back or never taken"),
                None => Some("an instance of a structure that is not ours"),
            };
            if let Some(why) = bad {
                r.why_of(why, || format!("{i} of {} for {:#x}: {d:x?}", job.of.count, job.to));
            }
            if d[..12].iter().any(|f| f & 0x7f80_0000 == 0x7f80_0000) {
                r.why_of("an instance that lies nowhere", || format!("{i} of {} for {:#x}: {d:x?}", job.of.count, job.to));
            }
        }
    }

    /// How far a program of ours may read from an address of the engine's on, counted from the 16 bytes it lies in (`at` behind them).
    fn end_of(&self, address: u64, at: u32) -> u32 {
        let space = &self.shared().space;
        (space.room(space.title_address(address)) + u64::from(at)).min(0xffff_fff0) as u32 & !3
    }

    /// Sees to it that the bench has room for a build. (`to`: what is built there twice is built one after the other.)
    unsafe fn make_room(&mut self, batch: &mut Batch, bytes: u64, to: u64, top: bool) -> Result<(), String> {
        let full = self.bench.as_ref().is_none_or(|b| b.used + bytes > b.bytes);
        if full || batch.conflicts(to, top) {
            // SAFETY: the caller's.
            unsafe { self.finish(batch) };
        }
        if self.bench.as_ref().is_none_or(|b| bytes > b.bytes) {
            let r = self.shared();
            let bytes = bytes.next_power_of_two().max(BENCH);
            let buffer = rays::own_buffer(&r.device, bytes)?;
            // SAFETY: a plain query.
            let va = unsafe { buffer.GetGPUVirtualAddress() };
            if let Some(old) = self.bench.replace(Bench { buffer, va, bytes, used: 0, last_used_frame: self.frame }) {
                r.rays.no_longer(old.buffer);
            }
        }
        if let Some(b) = &mut self.bench {
            b.last_used_frame = self.frame;
        }
        Ok(())
    }

    /// Under VRAM pressure (`card::short()`), retire idle per-recorder RTAS scratch benches
    /// (32+ MiB each across recorder threads) after [`BENCH_IDLE_FRAMES`] unused frames.
    pub(super) fn trim_idle_bench(&mut self, frame: u64) {
        if super::super::card::short()
            && self.bench.as_ref().is_some_and(|b| frame.saturating_sub(b.last_used_frame) >= BENCH_IDLE_FRAMES)
            && let Some(old) = self.bench.take()
        {
            self.shared().rays.no_longer(old.buffer);
        }
    }

    /// Records everything of a batch.
    unsafe fn finish(&mut self, batch: &mut Batch) {
        let batch = std::mem::take(batch);
        if let Some(b) = &mut self.bench {
            b.used = 0;
        }
        if batch.builds.is_empty() {
            return;
        }
        debug_assert!(batch.builds.iter().all(|b| b.of.kind == batch.builds[0].of.kind), "mixed build levels without a barrier");
        let r = self.shared();
        let list = self.list();
        self.mark(clock::STRUCTURES, || "structures for rays".into());
        self.tracker.memory_rtas();
        if self.tracker.emit(&list) {
            self.invalidate_views();
        }
        // SAFETY: the caller's list; buffers that live as long as it runs; programs of ours, whose root signature has these parameters.
        unsafe {
            let run = |runs: &[Run]| {
                let mut last = None;
                for step in runs {
                    if last != Some(step.step) {
                        last = Some(step.step);
                        list.SetPipelineState(r.rays.program(step.step));
                    }
                    list.SetComputeRoot32BitConstants(0, step.words.len() as u32, step.words.as_ptr().cast(), 0);
                    list.SetComputeRootShaderResourceView(1, step.from[0]);
                    list.SetComputeRootShaderResourceView(2, step.from[1]);
                    list.SetComputeRootUnorderedAccessView(3, step.to);
                    list.SetComputeRootUnorderedAccessView(4, if step.beside != 0 { step.beside } else { step.to });
                    list.Dispatch(step.groups, 1, 1);
                }
            };
            if !batch.unpacking.is_empty() || !batch.beside.is_empty() {
                list.SetComputeRootSignature(&r.rays.signature);
                self.state = 0;
                self.sets[1].anew(0);
            }
            if !batch.unpacking.is_empty() {
                run(&batch.unpacking);
                rays::barrier_after_unpack(&list);
                r.rays.counts.unpacked.fetch_add(batch.unpacking.iter().filter(|r| r.step != Step::Instances).count() as u64, Relaxed);
            }
            run(&batch.beside);
            let mut any_compact = false;
            for b in &batch.builds {
                self.crumb(|| format!("build {:#x} kind {} of {} flags {:#x}{}", b.to, b.of.kind, b.of.count, b.of.wanted(), if b.again { " again" } else { "" }));
                let flags = if b.again { r.rays.again(b.of.wanted()) } else { b.of.wanted() };
                let count = if b.of.kind == TOP { b.of.count } else { b.geometries.len() as u32 };
                let desc = D3D12_BUILD_RAYTRACING_ACCELERATION_STRUCTURE_DESC {
                    DestAccelerationStructureData: b.compact_from.unwrap_or(b.to),
                    Inputs: rays::inputs(b.of.kind, flags, count, b.instances, &b.geometries),
                    SourceAccelerationStructureData: if b.again { b.to } else { 0 },
                    ScratchAccelerationStructureData: b.notes,
                };
                any_compact |= b.compact_from.is_some();
                let size = b.size.map(|(at, _)| D3D12_RAYTRACING_ACCELERATION_STRUCTURE_POSTBUILD_INFO_DESC {
                    DestBuffer: at,
                    InfoType: D3D12_RAYTRACING_ACCELERATION_STRUCTURE_POSTBUILD_INFO_COMPACTED_SIZE,
                });
                list.BuildRaytracingAccelerationStructure(&desc, size.as_ref().map(std::slice::from_ref));
            }
            if any_compact {
                rays::barrier_before_compact(&list);
                for b in &batch.builds {
                    if let Some(src) = b.compact_from {
                        list.CopyRaytracingAccelerationStructure(b.to, src, D3D12_RAYTRACING_ACCELERATION_STRUCTURE_COPY_MODE_COMPACT);
                        r.rays.counts.made_small.fetch_add(1, Relaxed);
                    }
                }
            }
            rays::barrier_after_build(&list);
            self.invalidate_views();
            // The engine's processor reads the sizes some frames from now via queue fence,
            // so no extra full-GPU pipeline stall is required after CopyBufferRegion.
            for (at, object) in batch.builds.iter().filter_map(|b| b.size) {
                let address = r.space.title_address(self.arguments_in(object, 0));
                self.reach("a ray structure's size", address, 8);
                if let Some(p) = r.space.pointer(address) {
                    p.cast::<u64>().write_unaligned(0);
                }
                let (Some((buffer, to)), Some(bench)) = (r.space.place(address), &self.bench) else {
                    r.why("a structure's smaller size has nowhere to go");
                    continue;
                };
                list.CopyBufferRegion(buffer, to, &bench.buffer, at - bench.va, 8);
            }
        }
        self.worked = true;
    }
}

/// (The least a packed buffer is, for a source that says nothing.)
const _: () = assert!(PACKED_HEAD == 12 && NOWHERE == u32::MAX);

#[cfg(test)]
mod compact_tests {
    use super::super::super::rays::{ALLOW_COMPACTION, Geometry, Inputs, Rays, barrier_after_build, barrier_before_compact, inputs, own_buffer};
    use super::super::super::testgpu::{Gpu, committed};
    use super::*;

    /// Verifies GPU-side static file BLAS compaction (`BuildRaytracingAccelerationStructure` into `bench`
    /// -> `barrier_before_compact` -> `CopyRaytracingAccelerationStructure(COMPACT)` into `Field`)
    /// executes with zero D3D12 Debug Layer errors on real hardware.
    #[test]
    fn bench_build_and_compact_into_field_validates_cleanly() {
        let _card_test = crate::d3d::tests::one_at_a_time();
        let Some(gpu) = Gpu::get() else { return };
        let mapper = crate::render::mapper::Mapper::new(&gpu.device).unwrap();
        let rays = Rays::new(&gpu.device, &mapper).unwrap();
        let verts: [f32; 9] = [0.0, 0.0, 5.0, 1.0, 0.0, 5.0, 0.0, 1.0, 5.0];
        let vb = committed(&gpu.device, D3D12_HEAP_TYPE_DEFAULT, 256, D3D12_RESOURCE_FLAG_NONE);
        let vb_bytes: Vec<u8> = verts.iter().flat_map(|f| f.to_le_bytes()).collect();
        gpu.write_buffer(&vb, 0, &vb_bytes);
        // SAFETY: plain query on a live buffer.
        let vb_va = unsafe { vb.GetGPUVirtualAddress() };
        let geom = Geometry([1 << 32, 0, u64::from(6u32) << 32, u64::from(3u32) << 32, 0, vb_va, 12]);
        let of_compact = Inputs::new(1, ALLOW_COMPACTION, 1, 0);
        let sizes = rays.sizes(&of_compact, &[geom]);
        let dest = rays.take(sizes[0]).expect("field slot");
        let bench = own_buffer(&gpu.device, (sizes[0] + sizes[1] + 512).next_power_of_two().max(4096)).unwrap();
        // SAFETY: plain query on a live bench buffer.
        let bench_va = unsafe { bench.GetGPUVirtualAddress() };
        let temp_dest = bench_va;
        let scratch = (bench_va + sizes[0]).next_multiple_of(256);
        let desc_geom = [geom.for_card([0, 0, vb_va])];
        let build_desc = D3D12_BUILD_RAYTRACING_ACCELERATION_STRUCTURE_DESC {
            DestAccelerationStructureData: temp_dest,
            Inputs: inputs(1, of_compact.wanted(), 1, 0, &desc_geom),
            SourceAccelerationStructureData: 0,
            ScratchAccelerationStructureData: scratch,
        };
        gpu.run(|list| {
            // SAFETY: valid buffers and barriers alive through gpu.run synchronization.
            unsafe {
                list.BuildRaytracingAccelerationStructure(&build_desc, None);
                barrier_before_compact(list);
                list.CopyRaytracingAccelerationStructure(dest, temp_dest, D3D12_RAYTRACING_ACCELERATION_STRUCTURE_COPY_MODE_COMPACT);
                barrier_after_build(list);
            }
        });
        let said = gpu.complaints();
        assert!(said.is_empty(), "{}", said.join(" | "));
    }
}
