// VODKA Continued, 2026-12-27. Native rendering and settings integration for PR #340. See native/NOTICE.md for credits.
// VODKA Continued, 2026-12-26. Skip redundant searches within disjoint texture transitions.
// VODKA Continued, 2026-12-26. Isolate tests sharing the renderer device and counters.
// VODKA Continued, 2026-12-26. Adapted from hungryshark (HungrySharkNet), Darner #1191, GPL-3.0-or-later.
// https://git.gtahub.st/TrustNo1/Darner/pulls/1191 at dfbda9677450976d766a3a41e59728d37e3bfb73
//! The layouts of our textures in the list being recorded, and the barriers between its commands (`docs/PC_RENDER.md`, "Barriers").
//!
//! The rule that keeps lists independent of each other: every texture is at **home** (`COMMON`) when a list begins and when it ends. Home
//! is good for reading and copying on any queue, so only three things leave it: what shaders write, targets, and depth.
//!
//! * What shaders write is what the engine says: its barriers, and its note of the first state it wants a texture in in a segment
//!   ([`Tracker::state`]). That is remembered over the ends of our lists ([`Tracker::enter`]).
//! * A target is one as long as it is bound ([`Tracker::bind`]): the next draw into something else, a dispatch or a copy takes it back to
//!   what the engine said of it. So the engine's own barriers for its targets are not needed, and neither is its book-keeping of them.
//!
//! What a barrier waits for is everything in front of it: the engine's own lists do that too where it counts (its caches are flushed whole),
//! and it is right for every case. It costs this card 1 us, and no less with fewer stages. What does count is that a texture's barrier says
//! exactly what is done in the layout it is written in ([`Layout::uses`]): "anything by anybody" on both sides took 2.6 us instead of a half
//! (measured in `barriers_cost.rs`), and there are some hundred in a frame.
use std::sync::{Arc, OnceLock};

use windows::Win32::Graphics::Direct3D12::*;

use super::decode::Part;
use super::fast::Map;
use super::textures::Tex;

/// `LARP_PC_SCOPED_BARRIERS=0` reverts to legacy `SYNC_ALL / ACCESS_COMMON` global & home barriers.
pub(crate) fn scoped_barriers() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| !std::env::var("LARP_PC_SCOPED_BARRIERS").is_ok_and(|v| v.trim() == "0"))
}

/// `LARP_PC_SLIM_LIST_BARRIERS=0` forces an unconditional global `Scope::SHADING` barrier at every list `leave()`.
pub(crate) fn slim_list_barriers() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| !std::env::var("LARP_PC_SLIM_LIST_BARRIERS").is_ok_and(|v| v.trim() == "0"))
}

/// What kinds of GPU writes must be made visible before subsequent work.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Scope(u8);

impl Scope {
    pub(crate) const NONE: Scope = Scope(0);
    /// Shader UAV writes and ClearUnorderedAccessView (draws, dispatches, clears).
    pub(crate) const SHADING: Scope = Scope(1 << 0);
    /// Copy commands and query resolves (`CopyBufferRegion`, `CopyTextureRegion`, `CopyResource`, `ResolveQueryData`).
    pub(crate) const COPY: Scope = Scope(1 << 1);
    /// Raytracing acceleration structure builds / copies.
    pub(crate) const RAYTRACING: Scope = Scope(1 << 2);
    /// Both shading and copy writes.
    pub(crate) const SHADING_AND_COPY: Scope = Scope(Self::SHADING.0 | Self::COPY.0);
    /// Shading, copy, and raytracing writes/reads.
    pub(crate) const RTAS: Scope = Scope(Self::SHADING.0 | Self::COPY.0 | Self::RAYTRACING.0);
    /// Explicit full-pipe fallback.
    pub(crate) const ALL: Scope = Scope(1 << 3);

    #[inline]
    pub(crate) fn is_empty(self) -> bool {
        self.0 == 0
    }

    #[inline]
    pub(crate) fn merge(&mut self, other: Scope) {
        self.0 |= other.0;
    }

    #[inline]
    fn has(self, flag: Scope) -> bool {
        self.0 & flag.0 != 0
    }
}

/// A layout a texture of ours can have.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[repr(u8)]
pub(crate) enum Layout {
    Home,
    /// Shaders write it.
    Written,
    Target,
    Depth,
    /// Depth that is tested against and may be read by shaders at the same time.
    DepthRead,
}

impl Layout {
    fn api(self) -> D3D12_BARRIER_LAYOUT {
        match self {
            Layout::Home => D3D12_BARRIER_LAYOUT_COMMON,
            Layout::Written => D3D12_BARRIER_LAYOUT_UNORDERED_ACCESS,
            Layout::Target => D3D12_BARRIER_LAYOUT_RENDER_TARGET,
            Layout::Depth => D3D12_BARRIER_LAYOUT_DEPTH_STENCIL_WRITE,
            Layout::DepthRead => D3D12_BARRIER_LAYOUT_DIRECT_QUEUE_GENERIC_READ,
        }
    }

    /// Who does something with a texture in this layout, and what.
    fn uses(self, scoped: bool, compute_queue: bool) -> (D3D12_BARRIER_SYNC, D3D12_BARRIER_ACCESS) {
        let shading = if compute_queue { D3D12_BARRIER_SYNC_COMPUTE_SHADING } else { D3D12_BARRIER_SYNC_ALL_SHADING };
        match self {
            // Read by shaders, or copied from/into. Scoped access avoids full-pipe SYNC_ALL / ACCESS_COMMON stalls.
            Layout::Home if scoped => (
                D3D12_BARRIER_SYNC(shading.0 | D3D12_BARRIER_SYNC_COPY.0),
                D3D12_BARRIER_ACCESS(
                    D3D12_BARRIER_ACCESS_SHADER_RESOURCE.0
                        | D3D12_BARRIER_ACCESS_COPY_SOURCE.0
                        | D3D12_BARRIER_ACCESS_COPY_DEST.0,
                ),
            ),
            Layout::Home => (D3D12_BARRIER_SYNC_ALL, D3D12_BARRIER_ACCESS_COMMON),
            Layout::Written => (
                D3D12_BARRIER_SYNC(shading.0 | D3D12_BARRIER_SYNC_CLEAR_UNORDERED_ACCESS_VIEW.0),
                D3D12_BARRIER_ACCESS_UNORDERED_ACCESS,
            ),
            Layout::Target => (D3D12_BARRIER_SYNC_RENDER_TARGET, D3D12_BARRIER_ACCESS_RENDER_TARGET),
            Layout::Depth => (D3D12_BARRIER_SYNC_DEPTH_STENCIL, D3D12_BARRIER_ACCESS_DEPTH_STENCIL_WRITE),
            Layout::DepthRead => (
                D3D12_BARRIER_SYNC(D3D12_BARRIER_SYNC_DEPTH_STENCIL.0 | D3D12_BARRIER_SYNC_ALL_SHADING.0),
                D3D12_BARRIER_ACCESS(D3D12_BARRIER_ACCESS_DEPTH_STENCIL_READ.0 | D3D12_BARRIER_ACCESS_SHADER_RESOURCE.0),
            ),
        }
    }
}

fn global_barrier(scope: Scope, compute_queue: bool, scoped: bool) -> D3D12_GLOBAL_BARRIER {
    if !scoped || scope.has(Scope::ALL) {
        return D3D12_GLOBAL_BARRIER {
            SyncBefore: D3D12_BARRIER_SYNC_ALL,
            SyncAfter: D3D12_BARRIER_SYNC_ALL,
            AccessBefore: D3D12_BARRIER_ACCESS_COMMON,
            AccessAfter: D3D12_BARRIER_ACCESS_COMMON,
        };
    }
    let shading = if compute_queue { D3D12_BARRIER_SYNC_COMPUTE_SHADING.0 } else { D3D12_BARRIER_SYNC_ALL_SHADING.0 };
    let mut sync_before = 0i32;
    let mut access_before = 0i32;
    if scope.has(Scope::SHADING) {
        sync_before |= shading | D3D12_BARRIER_SYNC_CLEAR_UNORDERED_ACCESS_VIEW.0 | D3D12_BARRIER_SYNC_RAYTRACING.0;
        access_before |= D3D12_BARRIER_ACCESS_UNORDERED_ACCESS.0;
    }
    if scope.has(Scope::COPY) {
        sync_before |= D3D12_BARRIER_SYNC_COPY.0;
        access_before |= D3D12_BARRIER_ACCESS_COPY_DEST.0;
    }
    if scope.has(Scope::RAYTRACING) {
        sync_before |= D3D12_BARRIER_SYNC_BUILD_RAYTRACING_ACCELERATION_STRUCTURE.0
            | D3D12_BARRIER_SYNC_COPY_RAYTRACING_ACCELERATION_STRUCTURE.0;
        access_before |= D3D12_BARRIER_ACCESS_RAYTRACING_ACCELERATION_STRUCTURE_WRITE.0;
    }
    let mut sync_after = shading | D3D12_BARRIER_SYNC_EXECUTE_INDIRECT.0 | D3D12_BARRIER_SYNC_RAYTRACING.0 | D3D12_BARRIER_SYNC_COPY.0;
    let mut access_after = D3D12_BARRIER_ACCESS_SHADER_RESOURCE.0
        | D3D12_BARRIER_ACCESS_UNORDERED_ACCESS.0
        | D3D12_BARRIER_ACCESS_CONSTANT_BUFFER.0
        | D3D12_BARRIER_ACCESS_INDIRECT_ARGUMENT.0
        | D3D12_BARRIER_ACCESS_COPY_SOURCE.0
        | D3D12_BARRIER_ACCESS_COPY_DEST.0;
    if !compute_queue {
        sync_after |= D3D12_BARRIER_SYNC_INDEX_INPUT.0;
        access_after |= D3D12_BARRIER_ACCESS_VERTEX_BUFFER.0 | D3D12_BARRIER_ACCESS_INDEX_BUFFER.0;
    }
    if scope.has(Scope::RAYTRACING) {
        sync_after |= D3D12_BARRIER_SYNC_BUILD_RAYTRACING_ACCELERATION_STRUCTURE.0
            | D3D12_BARRIER_SYNC_COPY_RAYTRACING_ACCELERATION_STRUCTURE.0;
        access_after |= D3D12_BARRIER_ACCESS_RAYTRACING_ACCELERATION_STRUCTURE_READ.0
            | D3D12_BARRIER_ACCESS_RAYTRACING_ACCELERATION_STRUCTURE_WRITE.0;
    }
    D3D12_GLOBAL_BARRIER {
        SyncBefore: D3D12_BARRIER_SYNC(sync_before),
        SyncAfter: D3D12_BARRIER_SYNC(sync_after),
        AccessBefore: D3D12_BARRIER_ACCESS(access_before),
        AccessAfter: D3D12_BARRIER_ACCESS(access_after),
    }
}

#[inline]
fn is_compute_list(list: &ID3D12GraphicsCommandList7) -> bool {
    // SAFETY: plain COM getter on a live command list.
    unsafe { list.GetType() == D3D12_COMMAND_LIST_TYPE_COMPUTE }
}

/// A part of a texture: levels, slices and planes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Range {
    pub(crate) mips: [u32; 2],
    pub(crate) slices: [u32; 2],
    pub(crate) planes: [u32; 2],
}

/// `[mips, slices, planes]` of a texture.
fn shape(tex: &Tex) -> [u32; 3] {
    [tex.title.mips.max(1), tex.title.slices(), tex.planes.max(1)]
}

impl Range {
    pub(crate) fn whole(tex: &Tex) -> Range {
        let [m, s, p] = shape(tex);
        Range { mips: [0, m], slices: [0, s], planes: [0, p] }
    }

    /// The engine's short form of a part (`+0x4dbe170`): first level, plane and slice; their numbers; the texture's levels, or everything.
    pub(crate) fn of_engine(words: [u16; 3], tex: &Tex) -> Range {
        if words[2] >= 0xf000 {
            return Range::whole(tex);
        }
        let [first, count, _] = words.map(u32::from);
        Range { mips: [first & 0xf, count & 0xf], slices: [first >> 5, count >> 5], planes: [first >> 4 & 1, 1 + (count >> 4 & 1)] }.within(tex)
    }

    /// A barrier's `D3D12_BARRIER_SUBRESOURCE_RANGE`.
    pub(crate) fn of_barrier(sub: [u32; 6], tex: &Tex) -> Range {
        let [mips, slices, _] = shape(tex);
        if sub[1] != 0 {
            return Range { mips: [sub[0], sub[1]], slices: [sub[2], sub[3]], planes: [sub[4], sub[5]] }.within(tex);
        }
        if sub[0] == u32::MAX {
            return Range::whole(tex);
        }
        Range::one(sub[0], mips, slices).within(tex)
    }

    /// The subresource of number `n`.
    pub(crate) fn one(n: u32, mips: u32, slices: u32) -> Range {
        Range { mips: [n % mips, 1], slices: [n / mips % slices, 1], planes: [n / (mips * slices), 1] }
    }

    /// What a target view names, of plane `plane`.
    pub(crate) fn of_part(part: &Part, plane: u32) -> Range {
        Range { mips: [part.first_mip, part.mips], slices: [part.first_slice, part.slices], planes: [plane, 1] }
    }

    fn within(self, tex: &Tex) -> Range {
        let cut = |[first, count]: [u32; 2], of: u32| {
            let first = first.min(of);
            [first, count.min(of - first)]
        };
        let [m, s, p] = shape(tex);
        Range { mips: cut(self.mips, m), slices: cut(self.slices, s), planes: cut(self.planes, p) }
    }

    /// The numbers of its subresources in a texture of `mips` levels and `slices` slices.
    fn each(self, mips: u32, slices: u32) -> impl Iterator<Item = usize> {
        let run = |[first, count]: [u32; 2]| first..first + count;
        run(self.planes).flat_map(move |p| run(self.slices).flat_map(move |s| run(self.mips).map(move |m| (m + mips * (s + slices * p)) as usize)))
    }

    fn api(self) -> D3D12_BARRIER_SUBRESOURCE_RANGE {
        D3D12_BARRIER_SUBRESOURCE_RANGE {
            IndexOrFirstMipLevel: self.mips[0],
            NumMipLevels: self.mips[1],
            FirstArraySlice: self.slices[0],
            NumArraySlices: self.slices[1],
            FirstPlane: self.planes[0],
            NumPlanes: self.planes[1],
        }
    }
}

struct Subresources {
    /// Of each subresource: the layout it has, and the one the engine said.
    now: Box<[Layout]>,
    want: Box<[Layout]>,
    /// Number of subresources in `now` that are not [`Layout::Home`].
    non_home_now: u32,
    /// Number of subresources in `want` that are not [`Layout::Home`].
    non_home_want: u32,
    /// Number of subresources in `now` that are [`Layout::Written`].
    written_now: u32,
    /// The list being recorded may write it.
    wrote: bool,
}

impl Subresources {
    fn new(n: usize) -> Self {
        Self {
            now: vec![Layout::Home; n].into(),
            want: vec![Layout::Home; n].into(),
            non_home_now: 0,
            non_home_want: 0,
            written_now: 0,
            wrote: false,
        }
    }

    #[inline]
    fn set_now(&mut self, i: usize, to: Layout) {
        let from = self.now[i];
        if from != to {
            self.now[i] = to;
            if from == Layout::Home {
                self.non_home_now += 1;
            } else if to == Layout::Home {
                self.non_home_now -= 1;
            }
            if from == Layout::Written {
                self.written_now -= 1;
            } else if to == Layout::Written {
                self.written_now += 1;
            }
        }
    }

    #[inline]
    fn set_want(&mut self, range: Range, mips: u32, slices: u32, to: Layout) {
        debug_assert!(matches!(to, Layout::Home | Layout::Written));
        for i in range.each(mips, slices) {
            let prev = self.want[i];
            if prev != to {
                self.want[i] = to;
                if prev == Layout::Home {
                    self.non_home_want += 1;
                } else if to == Layout::Home {
                    self.non_home_want -= 1;
                }
            }
        }
    }

    /// Changes the layout of a part: one barrier where all of it was in one layout, else one for each subresource.
    /// Fuses the uniformity check, `wrote` tracking, and mixed transition pass into a single walk over `range`.
    #[expect(clippy::too_many_arguments, reason = "pure-CPU helper shared by Tracker::turn and unit tests")]
    fn turn(
        &mut self,
        pending: &mut Disjoint<'_>,
        memory: &mut Scope,
        resource: usize,
        twins: [usize; 2],
        [mips, slices, planes]: [u32; 3],
        range: Range,
        to: impl Fn(&[Layout], usize) -> Layout,
    ) {
        let count = range.mips[1] * range.slices[1] * range.planes[1];
        if count == 0 {
            return;
        }
        let of = [mips, slices];
        let first = (range.mips[0] + mips * (range.slices[0] + slices * range.planes[0])) as usize;
        let (from, target) = (self.now[first], to(&self.want, first));
        if target != Layout::Home {
            self.wrote = true;
        }
        // Fast path: single-subresource transition (90%+ of draws and barriers).
        if count == 1 {
            if from != target {
                let whole = range == Range { mips: [0, mips], slices: [0, slices], planes: [0, planes] };
                if pending.push(Change { resource, twins, of, from, to: target, range: (!whole).then_some(range) }) {
                    memory.merge(Scope::SHADING);
                }
                self.set_now(first, target);
            }
            return;
        }
        let mut each = range.each(mips, slices);
        let _ = each.next(); // `first` already inspected above
        let mut prefix = 1usize;
        let mut mismatch = None;
        for i in each.by_ref() {
            let (f, t) = (self.now[i], to(&self.want, i));
            if f != from || t != target {
                mismatch = Some((i, f, t));
                break;
            }
            prefix += 1;
        }
        let Some((first_diff, diff_from, diff_to)) = mismatch else {
            if from != target {
                let whole = range == Range { mips: [0, mips], slices: [0, slices], planes: [0, planes] };
                if pending.push(Change { resource, twins, of, from, to: target, range: (!whole).then_some(range) }) {
                    memory.merge(Scope::SHADING);
                }
                for i in range.each(mips, slices) {
                    self.now[i] = target;
                }
                if from == Layout::Home {
                    self.non_home_now += count;
                } else if target == Layout::Home {
                    self.non_home_now -= count;
                }
                if from == Layout::Written {
                    self.written_now -= count;
                } else if target == Layout::Written {
                    self.written_now += count;
                }
            }
            return;
        };
        if from != target {
            for i in range.each(mips, slices).take(prefix) {
                if pending.push(Change { resource, twins, of, from, to: target, range: Some(Range::one(i as u32, mips, slices)) }) {
                    memory.merge(Scope::SHADING);
                }
                self.set_now(i, target);
            }
        }
        if diff_to != Layout::Home {
            self.wrote = true;
        }
        if diff_from != diff_to {
            if pending.push(Change { resource, twins, of, from: diff_from, to: diff_to, range: Some(Range::one(first_diff as u32, mips, slices)) }) {
                memory.merge(Scope::SHADING);
            }
            self.set_now(first_diff, diff_to);
        }
        for i in each {
            let (f, t) = (self.now[i], to(&self.want, i));
            if t != Layout::Home {
                self.wrote = true;
            }
            if f != t {
                if pending.push(Change { resource, twins, of, from: f, to: t, range: Some(Range::one(i as u32, mips, slices)) }) {
                    memory.merge(Scope::SHADING);
                }
                self.set_now(i, t);
            }
        }
    }
}

struct State {
    tex: Arc<Tex>,
    sub: Subresources,
}

/// A bound target: the texture, its part and the layout it must have.
#[derive(Clone)]
pub(crate) struct Bound {
    pub(crate) tex: Arc<Tex>,
    pub(crate) range: Range,
    pub(crate) layout: Layout,
}

impl Bound {
    /// For people.
    pub(crate) fn says(&self) -> String {
        format!("tex{}:{:?}", self.tex.id, self.layout)
    }
}

/// One texture barrier to come. Of a depth texture whose twins shaders write ([`Tex::twins`]), [`Layout::Written`] is the twins': the texture
/// itself is at home meanwhile, and the texels go to the other side when that one is next.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Change {
    resource: usize,
    /// What shaders write in place of each of its planes (0: the texture has none such).
    twins: [usize; 2],
    /// The levels and slices there are.
    of: [u32; 2],
    from: Layout,
    to: Layout,
    /// `None`: all of it.
    range: Option<Range>,
}

/// The texture barriers to come. Those of one batch go into one call, in no order; what changes a part a second time waits for the next.
#[derive(Default)]
struct Pending {
    changes: Vec<Change>,
    /// Where the last batch begins, and those before it.
    batch: usize,
    before: Vec<usize>,
}

/// Changes in this group affect disjoint subresources. Only older pending changes can overlap.
struct Disjoint<'a> {
    pending: &'a mut Pending,
    earlier: usize,
}

impl Pending {
    fn disjoint(&mut self) -> Disjoint<'_> {
        Disjoint { earlier: self.changes.len(), pending: self }
    }
}

impl Disjoint<'_> {
    /// `true`: two changes of a part took each other back, but what was written between must still be seen.
    fn push(&mut self, c: Change) -> bool {
        let p = &mut *self.pending;
        if p.batch < self.earlier
            && let Some(i) = p.changes[p.batch..self.earlier].iter().position(|o| o.resource == c.resource && o.meets(&c))
        {
            let i = p.batch + i;
            if p.changes[i].range == c.range {
                debug_assert_eq!(p.changes[i].to, c.from);
                p.changes[i].to = c.to;
                if p.changes[i].from == c.to {
                    p.changes.swap_remove(i);
                    // The last entry can move into the prefix. Keep searching it if it was older.
                    self.earlier = self.earlier.min(p.changes.len());
                    return true;
                }
                return false;
            }
            p.before.push(p.batch);
            p.batch = p.changes.len();
            self.earlier = p.batch;
        }
        p.changes.push(c);
        false
    }
}

/// One texture barrier.
fn barrier(resource: usize, from: Layout, to: Layout, range: Option<Range>, compute_queue: bool) -> D3D12_TEXTURE_BARRIER {
    let scoped = scoped_barriers();
    let ((before, wrote), (after, does)) = (from.uses(scoped, compute_queue), to.uses(scoped, compute_queue));
    D3D12_TEXTURE_BARRIER {
        SyncBefore: before,
        SyncAfter: after,
        AccessBefore: wrote,
        AccessAfter: does,
        LayoutBefore: from.api(),
        LayoutAfter: to.api(),
        // SAFETY: the texture's own pointer, which its state keeps alive; it is only lent (nothing counts it).
        pResource: unsafe { std::mem::transmute::<usize, std::mem::ManuallyDrop<Option<ID3D12Resource>>>(resource) },
        Subresources: range.map_or(D3D12_BARRIER_SUBRESOURCE_RANGE { IndexOrFirstMipLevel: u32::MAX, ..Default::default() }, Range::api),
        Flags: D3D12_TEXTURE_BARRIER_FLAG_NONE,
    }
}

/// A whole texture that is at home becomes one that shaders write (`begins`), or comes home from that.
pub(crate) fn to_write(list: &ID3D12GraphicsCommandList7, tex: &Tex, begins: bool) {
    writable(list, &[&tex.resource], begins);
}

/// Private compute outputs return to COMMON, the renderer's shader-readable layout.
pub(super) fn writable<const N: usize>(list: &ID3D12GraphicsCommandList7, resources: &[&ID3D12Resource; N], begins: bool) {
    let (from, to) = if begins { (Layout::Home, Layout::Written) } else { (Layout::Written, Layout::Home) };
    let compute = is_compute_list(list);
    put(list, Scope::NONE, &resources.map(|r| barrier(windows::core::Interface::as_raw(r) as usize, from, to, None, compute)), compute);
}

/// One call's barriers: scoped writes so far are made visible (`memory`), and these layouts change.
fn put(list: &ID3D12GraphicsCommandList7, memory: Scope, textures: &[D3D12_TEXTURE_BARRIER], compute_queue: bool) -> bool {
    let has_memory = !memory.is_empty();
    if !has_memory && textures.is_empty() {
        return false;
    }
    let all = global_barrier(memory, compute_queue, scoped_barriers());
    let group = |kind, n, anonymous| D3D12_BARRIER_GROUP { Type: kind, NumBarriers: n, Anonymous: anonymous };
    let global = group(D3D12_BARRIER_TYPE_GLOBAL, 1, D3D12_BARRIER_GROUP_0 { pGlobalBarriers: &all });
    let texture = group(D3D12_BARRIER_TYPE_TEXTURE, textures.len() as u32, D3D12_BARRIER_GROUP_0 { pTextureBarriers: textures.as_ptr() });
    let groups = [global, texture];
    // SAFETY: the arrays live for the call, the textures in the tracker's states.
    unsafe {
        match (has_memory, !textures.is_empty()) {
            (true, true) => list.Barrier(&groups),
            (true, false) => list.Barrier(&groups[..1]),
            (false, true) => list.Barrier(&groups[1..]),
            (false, false) => unreachable!(),
        }
    }
    true
}

/// Copies the parts of a texture whose twins take over, or give back.
fn hand_over(list: &ID3D12GraphicsCommandList7, c: &Change) {
    let [mips, slices] = c.of;
    for i in c.parts().each(mips, slices) {
        let (plane, of_plane) = (i as u32 / (mips * slices), i as u32 % (mips * slices));
        let place = |resource: usize, part: u32| D3D12_TEXTURE_COPY_LOCATION {
            // SAFETY: as in [`barrier`].
            pResource: unsafe { std::mem::transmute::<usize, std::mem::ManuallyDrop<Option<ID3D12Resource>>>(resource) },
            Type: D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX,
            Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 { SubresourceIndex: part },
        };
        // (A twin has the one plane it stands for.)
        let (own, twin) = (place(c.resource, i as u32), place(c.twins[plane as usize], of_plane));
        let (to, from) = if c.to == Layout::Written { (twin, own) } else { (own, twin) };
        // SAFETY: a plane and a texture of the same shape and family, both at home.
        unsafe { list.CopyTextureRegion(&to, 0, 0, 0, &from, None) };
    }
}

impl Change {
    /// It hands the texels to the twins or back.
    fn hands_over(&self) -> bool {
        self.twins[0] != 0 && (self.from == Layout::Written) != (self.to == Layout::Written)
    }

    /// The part it is of, of a texture with twins.
    fn parts(&self) -> Range {
        let planes = 1 + u32::from(self.twins[1] != 0);
        self.range.unwrap_or(Range { mips: [0, self.of[0]], slices: [0, self.of[1]], planes: [0, planes] })
    }

    /// The barriers of the twins for its part.
    fn of_twins(&self, from: Layout, to: Layout, compute_queue: bool) -> impl Iterator<Item = D3D12_TEXTURE_BARRIER> {
        let (twins, of, parts) = (self.twins, self.range, self.parts());
        (parts.planes[0]..parts.planes[0] + parts.planes[1])
            .map(move |plane| barrier(twins[plane as usize], from, to, of.map(|r| Range { planes: [0, 1], ..r }), compute_queue))
    }

    /// Whether the two have a subresource in common (of the same texture).
    fn meets(&self, other: &Change) -> bool {
        let (Some(a), Some(b)) = (self.range, other.range) else { return true };
        let runs = [(a.mips, b.mips), (a.slices, b.slices), (a.planes, b.planes)];
        runs.iter().all(|(x, y)| x[0] < y[0] + y[1] && y[0] < x[0] + x[1])
    }
}

/// Since the start (one recorder's).
#[derive(Clone, Copy, Debug, Default)]
pub(crate) struct Counts {
    pub(crate) emitted: u64,
    pub(crate) textures: u64,
    pub(crate) entered: u64,
    /// Parts of depth textures copied to what shaders write, or back.
    pub(crate) handed: u64,
}

/// Keep ordinary barrier storage between calls. A burst must not pin more
/// than 64 KiB per scratch vector for the rest of the context's lifetime.
pub(super) fn clear_scratch<T>(items: &mut Vec<T>) {
    items.clear();
    if items.capacity() * std::mem::size_of::<T>() > 64 * 1024 {
        *items = Vec::new();
    }
}

/// See the module. One for each context.
#[derive(Default)]
pub(crate) struct Tracker {
    states: Map<u32, State>,
    bound: Vec<Bound>,
    /// Scratch buffer reused across [`Self::bind`] calls to avoid per-bind heap allocations.
    bound_scratch: Vec<Bound>,
    /// The bound targets are in their layouts.
    settled: bool,
    /// Whether this tracker records onto a compute queue (avoids COM `list.GetType()` on every barrier).
    compute_queue: bool,
    pending: Pending,
    /// What kinds of writes before must be seen by what comes.
    memory: Scope,
    /// Programs ran in the list behind the last barrier of memory.
    ran: bool,
    /// Conservative flag: true if any command in this list may have written a UAV or RTAS/copy memory
    /// that requires a global `Scope::SHADING` flush at `leave()`. Pure RTV/DSV/SRV graphics lists
    /// keep this false so `leave()` emits only their exact texture layout transitions.
    may_write_uav: bool,
    /// Borrowed resource pointers only live through the current batch.
    before: Vec<D3D12_TEXTURE_BARRIER>,
    after: Vec<D3D12_TEXTURE_BARRIER>,
    pub(crate) counts: Counts,
}

impl Tracker {
    pub(crate) fn new(compute_queue: bool) -> Self {
        Self { compute_queue, ..Default::default() }
    }

    /// Changes the layout of a part: one barrier where all of it was in one layout, else one for each subresource.
    /// A single turn visits each subresource at most once.
    /// Read the engine requests separately from the current layouts being changed.
    fn turn(pending: &mut Disjoint<'_>, memory: &mut Scope, state: &mut State, range: Range, to: impl Fn(&[Layout], usize) -> Layout) {
        let s = shape(&state.tex);
        let resource = windows::core::Interface::as_raw(&state.tex.resource) as usize;
        let twins = state.tex.twins.each_ref().map(|t| t.as_ref().map_or(0, |t| windows::core::Interface::as_raw(t) as usize));
        state.sub.turn(pending, memory, resource, twins, s, range, to);
    }

    fn entry(&mut self, tex: &Arc<Tex>) -> &mut State {
        self.states.entry(tex.id).or_insert_with(|| {
            let n = shape(tex).iter().product::<u32>() as usize;
            State { tex: tex.clone(), sub: Subresources::new(n) }
        })
    }

    /// The engine says how a part of a texture is used from here on: shaders write it, or not. `now`: the change is due (a list of ours is
    /// being recorded, and it is no target the part becomes, which binding it sees to).
    pub(crate) fn state(&mut self, tex: &Arc<Tex>, range: Range, written: bool, now: bool) {
        let to = if written && tex.written() { Layout::Written } else { Layout::Home };
        if to == Layout::Written {
            self.may_write_uav = true;
        }
        if to == Layout::Home && !self.states.contains_key(&tex.id) {
            return;
        }
        let [mips, slices, _] = shape(tex);
        let state = self.entry(tex);
        state.sub.set_want(range, mips, slices, to);
        if now {
            Self::turn(&mut self.pending.disjoint(), &mut self.memory, self.states.get_mut(&tex.id).expect("just there"), range, |_, _| to);
        }
        if self.bound.iter().any(|b| b.tex.id == tex.id) {
            self.settled = false;
        }
    }

    /// What was written before (shading or copy) is seen by what comes.
    pub(crate) fn memory(&mut self) {
        self.may_write_uav = true;
        self.memory.merge(Scope::SHADING_AND_COPY);
    }

    /// Shader UAV / ClearUAV writes before are seen by subsequent shaders, indirect draws, and copies.
    pub(crate) fn memory_shading(&mut self) {
        self.may_write_uav = true;
        self.memory.merge(Scope::SHADING);
    }

    /// Copy / ResolveQueryData writes before are seen by subsequent commands.
    pub(crate) fn memory_copy(&mut self) {
        self.memory.merge(Scope::COPY);
    }

    /// Shading, copy, and raytracing writes before are seen by subsequent RTAS builds/copies or shaders.
    pub(crate) fn memory_rtas(&mut self) {
        self.may_write_uav = true;
        self.memory.merge(Scope::RTAS);
    }

    /// A dispatch is recorded.
    pub(crate) fn dispatched(&mut self) {
        self.ran = true;
        self.may_write_uav = true;
    }

    /// A graphics draw ran with a pipeline that can write UAVs or heap-indexed views.
    #[inline]
    pub(crate) fn drew_uav(&mut self) {
        self.may_write_uav = true;
    }

    /// Dispatches of this list wrote something the next draw does not wait for, as far as anybody said.
    pub(crate) fn unsaid(&self) -> bool {
        self.ran && self.memory.is_empty()
    }

    /// The next draw's targets. (Told again for every draw: nothing to do as long as they are the same and nothing moved them.)
    pub(crate) fn bind(&mut self, targets: &[Bound]) {
        let same = self.bound.len() == targets.len()
            && self.bound.iter().zip(targets).all(|(a, b)| a.tex.id == b.tex.id && a.range == b.range && a.layout == b.layout);
        if same && self.settled {
            return;
        }
        if !same {
            // What is no target any more goes back; what stays one keeps its layout.
            // Swap with `bound_scratch` so we refill `self.bound` without heap allocation.
            std::mem::swap(&mut self.bound, &mut self.bound_scratch);
            self.bound.clear();
            self.bound.extend_from_slice(targets);
            let mut before = std::mem::take(&mut self.bound_scratch);
            for b in before.iter().filter(|b| !targets.iter().any(|t| t.tex.id == b.tex.id && t.range == b.range)) {
                self.back(b);
            }
            before.clear();
            self.bound_scratch = before;
        }
        for b in targets {
            self.entry(&b.tex);
            let state = self.states.get_mut(&b.tex.id).expect("just there");
            Self::turn(&mut self.pending.disjoint(), &mut self.memory, state, b.range, |_, _| b.layout);
        }
        self.settled = true;
    }

    /// Nothing is drawn into for now: targets go back to what the engine said of them.
    #[cfg(test)]
    pub(crate) fn unbind(&mut self) {
        for b in std::mem::take(&mut self.bound) {
            self.back(&b);
        }
        self.settled = false;
    }

    fn back(&mut self, b: &Bound) {
        if let Some(state) = self.states.get_mut(&b.tex.id) {
            Self::turn(&mut self.pending.disjoint(), &mut self.memory, state, b.range, |want, i| want[i]);
        }
    }

    /// A command of ours (a copy) takes the part at home; [`Self::after_visit`] says that it is over.
    pub(crate) fn visit(&mut self, tex: &Arc<Tex>, range: Range) {
        if let Some(state) = self.states.get_mut(&tex.id) {
            Self::turn(&mut self.pending.disjoint(), &mut self.memory, state, range, |_, _| Layout::Home);
        }
    }

    /// What was at home for a command goes back to what the engine said.
    pub(crate) fn after_visit(&mut self, tex: &Arc<Tex>, range: Range) {
        if let Some(state) = self.states.get_mut(&tex.id) {
            Self::turn(&mut self.pending.disjoint(), &mut self.memory, state, range, |want, i| want[i]);
        }
        if self.bound.iter().any(|b| b.tex.id == tex.id) {
            self.settled = false;
        }
    }

    /// The list being recorded copies something into the texture.
    pub(crate) fn wrote(&mut self, tex: &Arc<Tex>) {
        if tex.in_place.is_some() {
            self.entry(tex).sub.wrote = true;
        }
    }

    /// The textures the list may have written so far (since this was last asked) that the title's processor reads in place ([`Tex::in_place`]).
    pub(crate) fn written(&mut self) -> Vec<Arc<Tex>> {
        let read = |s: &mut State| (std::mem::take(&mut s.sub.wrote) && s.tex.in_place.is_some()).then(|| s.tex.clone());
        self.states.values_mut().filter_map(read).collect()
    }

    /// A list begins: what the engine said of textures in this segment holds for it too.
    pub(crate) fn enter(&mut self) {
        (self.memory, self.ran, self.may_write_uav) = (Scope::SHADING_AND_COPY, false, false);
        self.settled = false;
        debug_assert!(self.pending.changes.is_empty());
        // Each state owns a distinct live resource (Textures::make), visited once per list boundary.
        let mut pending = self.pending.disjoint();
        for state in self.states.values_mut() {
            if state.sub.non_home_want != 0 {
                // `want` only ever holds `Layout::Home` or `Layout::Written`.
                self.may_write_uav = true;
                self.counts.entered += 1;
                let whole = Range::whole(&state.tex);
                Self::turn(&mut pending, &mut self.memory, state, whole, |want, i| want[i]);
            }
        }
    }

    /// A list ends: everything goes home with scoped sync/access (avoiding full-pipe SYNC_ALL / ACCESS_COMMON). Its [`Self::written`].
    pub(crate) fn leave(&mut self) -> Vec<Arc<Tex>> {
        let written = self.written();
        self.bound.clear();
        self.settled = false;
        // Preserve any pending COPY/RTAS scope from the last command while ensuring shader UAV writes flush cleanly.
        // Skip the unconditional global Scope::SHADING merge on pure RTV/DSV/SRV graphics lists that never bound UAVs.
        let needs_shading = !slim_list_barriers()
            || self.may_write_uav
            || self.ran
            || self.states.values().any(|s| s.sub.written_now != 0);
        if needs_shading {
            self.memory.merge(Scope::SHADING);
        }
        let mut pending = self.pending.disjoint();
        for state in self.states.values_mut() {
            if state.sub.non_home_now != 0 {
                let whole = Range::whole(&state.tex);
                Self::turn(&mut pending, &mut self.memory, state, whole, |_, _| Layout::Home);
            }
        }
        written
    }

    /// Clears queued barrier records for the current emit without resetting list-lifetime UAV tracking.
    fn clear_pending(&mut self) {
        clear_scratch(&mut self.pending.changes);
        clear_scratch(&mut self.pending.before);
        self.pending.batch = 0;
        self.memory = Scope::NONE;
    }

    /// Nothing recorded in the list is worth running: it is as if it had not begun (nothing was sent, everything is at home).
    pub(crate) fn forget(&mut self) {
        self.clear_pending();
        self.ran = false;
        self.may_write_uav = false;
    }

    /// The textures that left home in this segment.
    pub(crate) fn seen(&self) -> Vec<Arc<Tex>> {
        self.states.values().map(|s| s.tex.clone()).collect()
    }

    /// A segment of the engine's ended (no list is open): it says anew what it wants of a texture from here on.
    pub(crate) fn segment(&mut self) {
        debug_assert!(self.states.values().all(|s| s.sub.non_home_now == 0 && s.sub.written_now == 0 && s.sub.now.iter().all(|l| *l == Layout::Home)));
        self.states.clear();
        self.bound.clear();
        self.bound_scratch.clear();
    }

    /// Whether a texture is written by shaders as far as the engine said (for the log).
    #[cfg(test)]
    fn layout(&self, tex: &Tex, subresource: usize) -> Layout {
        self.states.get(&tex.id).map_or(Layout::Home, |s| s.sub.now[subresource])
    }

    /// Puts the barriers that wait into the list using this tracker's queue kind. Returns `true` when a global memory barrier was emitted.
    #[inline]
    pub(crate) fn emit(&mut self, list: &ID3D12GraphicsCommandList7) -> bool {
        self.emit_for(list, self.compute_queue)
    }

    /// Puts the barriers that wait into the list for an explicit queue kind, avoiding COM `list.GetType()`.
    /// Returns `true` when a global memory barrier was emitted.
    #[inline]
    pub(crate) fn emit_for(&mut self, list: &ID3D12GraphicsCommandList7, compute_queue: bool) -> bool {
        debug_assert_eq!(is_compute_list(list), compute_queue);
        let flushed_memory = !self.memory.is_empty();
        let flushed_shading = self.memory.has(Scope::SHADING) || self.memory.has(Scope::ALL);
        if flushed_memory {
            self.ran = false;
        }
        if self.pending.changes.is_empty() {
            if flushed_memory {
                self.counts.emitted += u64::from(put(list, self.memory, &[], compute_queue));
                self.clear_pending();
                if flushed_shading {
                    self.may_write_uav = false;
                }
            }
            return flushed_memory;
        }
        self.emit_textures(list, compute_queue)
    }

    fn emit_textures(&mut self, list: &ID3D12GraphicsCommandList7, compute: bool) -> bool {
        let changes = &self.pending.changes;
        let starts = &mut self.pending.before;
        starts.push(self.pending.batch);
        let (before, after) = (&mut self.before, &mut self.after);
        let mut emitted_memory = false;
        let mut flushed_shading = false;
        for (n, &from) in starts.iter().enumerate() {
            let of = &changes[from..starts.get(n + 1).copied().unwrap_or(changes.len())];
            // What hands texels to twins or back has the copy between two barriers: both sides at home, then where they go.
            // Large batches can exceed the retention limit every time.
            before.reserve(of.len());
            for c in of {
                if !c.hands_over() {
                    before.push(barrier(c.resource, c.from, c.to, c.range, compute));
                    continue;
                }
                match (c.from, c.to) {
                    (Layout::Written, to) => {
                        before.extend(c.of_twins(Layout::Written, Layout::Home, compute));
                        if to != Layout::Home {
                            after.push(barrier(c.resource, Layout::Home, to, c.range, compute));
                        }
                    }
                    (from, _) => {
                        if from != Layout::Home {
                            before.push(barrier(c.resource, from, Layout::Home, c.range, compute));
                        }
                        after.extend(c.of_twins(Layout::Home, Layout::Written, compute));
                    }
                }
            }
            let hands = of.iter().filter(|c| c.hands_over()).count() as u64;
            let mut mem = if n == 0 { self.memory } else { Scope::NONE };
            if hands != 0 {
                mem.merge(Scope::SHADING_AND_COPY);
            }
            emitted_memory |= !mem.is_empty();
            flushed_shading |= mem.has(Scope::SHADING) || mem.has(Scope::ALL);
            self.counts.emitted += u64::from(put(list, mem, before, compute));
            before.clear();
            if hands != 0 {
                of.iter().filter(|c| c.hands_over()).for_each(|c| hand_over(list, c));
                self.counts.handed += hands;
                emitted_memory = true;
                self.counts.emitted += u64::from(put(list, Scope::COPY, after, compute));
                after.clear();
            }
        }
        self.counts.textures += changes.len() as u64;
        clear_scratch(before);
        clear_scratch(after);
        self.clear_pending();
        if flushed_shading {
            self.may_write_uav = false;
        }
        emitted_memory
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A draw behind a dispatch has nothing to wait for as long as the engine does not say so; a barrier is over once it is recorded.
    #[test]
    fn a_dispatch_nobody_waits_for_is_known() {
        let _card_test = crate::d3d::tests::one_at_a_time();
        let Some(gpu) = Gpu::get() else { return };
        gpu.run(|list| {
            let mut t = Tracker::default();
            t.enter();
            t.dispatched();
            assert!(!t.unsaid(), "the list's own first barrier still waits");
            t.enter();
            t.emit(list);
            assert!(!t.unsaid());
            t.dispatched();
            assert!(t.unsaid());
            t.emit(list);
            assert!(t.unsaid(), "no barrier went out");
            t.memory();
            assert!(!t.unsaid());
            t.emit(list);
            assert!(!t.unsaid());
        });
    }
    use crate::render::testgpu::Gpu;
    use crate::render::textures::{DEPTH, Shape, TARGET, Textures, UNORDERED};

    fn texture(textures: &Textures, mips: u32, slices: u32, format: u32, flags: u32) -> Arc<Tex> {
        Arc::new(textures.make(Shape { dimension: 3, width: 64, height: 64, depth: slices, mips, format, samples: 1, flags }).expect("a texture"))
    }

    #[test]
    fn the_engines_short_ranges_and_barriers_name_the_same_parts() {
        let _card_test = crate::d3d::tests::one_at_a_time();
        let Some(gpu) = Gpu::get() else { return };
        let textures = Textures::new(&gpu.device).expect("textures");
        let t = texture(&textures, 5, 3, 28, TARGET);
        let r = |mips, slices, planes| Range { mips, slices, planes };
        assert_eq!(Range::of_engine([0xffff, 0xffff, 0xffff], &t), r([0, 5], [0, 3], [0, 1]));
        // Level 2 to 3 of slice 1.
        assert_eq!(Range::of_engine([2 | 1 << 5, 2 | 1 << 5, 0x5003], &t), r([2, 2], [1, 1], [0, 1]));
        assert_eq!(Range::of_barrier([2, 2, 1, 1, 0, 1], &t), r([2, 2], [1, 1], [0, 1]));
        assert_eq!(Range::of_barrier([u32::MAX, 0, 0, 0, 0, 0], &t), Range::whole(&t));
        assert_eq!(Range::of_barrier([7, 0, 0, 0, 0, 0], &t), r([2, 1], [1, 1], [0, 1]));
        // Past the end: what there is of it.
        assert_eq!(Range::of_barrier([4, 9, 2, 9, 0, 9], &t), r([4, 1], [2, 1], [0, 1]));
        assert_eq!(r([1, 2], [1, 2], [0, 1]).each(5, 3).collect::<Vec<_>>(), [6, 7, 11, 12]);
    }

    #[test]
    fn disjoint_changes_find_older_entries_after_cancellations() {
        let change = |resource| Change { resource, twins: [0; 2], of: [1, 1], from: Layout::Home, to: Layout::Target, range: None };
        let home = |resource| Change { from: Layout::Target, to: Layout::Home, ..change(resource) };
        let mut p = Pending::default();
        {
            let mut group = p.disjoint();
            for resource in 1..=3 {
                assert!(!group.push(change(resource)));
            }
            assert_eq!(group.earlier, 0);
        }
        {
            let mut next = p.disjoint();
            // The last entry moves into the first slot and can still cancel.
            assert!(next.push(home(1)));
            assert!(next.push(home(3)));
            assert!(next.push(home(2)));
        }
        assert!(p.changes.is_empty());
        for resource in 1..=3 {
            p.disjoint().push(change(resource));
        }
        let mut next = p.disjoint();
        assert!(!next.push(change(4)));
        // A newer entry moves into the prefix. Its last older neighbour still matters.
        assert!(next.push(home(1)));
        assert!(next.push(home(3)));
        assert_eq!(p.changes, [change(4), change(2)]);
        assert!(p.before.is_empty());
    }

    #[test]
    fn disjoint_mips_split_from_a_whole_texture_only_once() {
        let whole = Change { resource: 7, twins: [8, 0], of: [4, 1], from: Layout::Home, to: Layout::Written, range: None };
        let mip = |i| Change { range: Some(Range::one(i, 4, 1)), from: Layout::Written, to: Layout::Home, ..whole };
        let mut p = Pending::default();
        p.disjoint().push(whole);
        let mut group = p.disjoint();
        assert!(!group.push(mip(0)));
        assert!(!group.push(mip(2)));
        assert_eq!(p.before, [0]);
        assert_eq!(p.batch, 1);
        assert_eq!(p.changes, [whole, mip(0), mip(2)]);
        // A separate request can touch a mip from the previous group.
        assert!(!p.disjoint().push(Change { from: Layout::Home, to: Layout::Depth, ..mip(0) }));
        assert_eq!(p.changes, [whole, Change { to: Layout::Depth, ..mip(0) }, mip(2)]);
    }

    #[test]
    fn discarding_a_batch_keeps_only_bounded_empty_storage() {
        let mut t = Tracker::default();
        let c = Change { resource: 1, twins: [0; 2], of: [1, 1], from: Layout::Home, to: Layout::Target, range: None };
        t.pending.disjoint().push(c);
        t.pending.disjoint().push(Change { range: Some(Range::one(0, 1, 1)), from: Layout::Target, to: Layout::Home, ..c });
        t.memory();
        let sizes = (t.pending.changes.capacity(), t.pending.before.capacity());
        assert!(t.pending.batch > 0 && !t.pending.before.is_empty());
        t.forget();
        assert_eq!(sizes, (t.pending.changes.capacity(), t.pending.before.capacity()));
        assert!(t.pending.changes.is_empty() && t.pending.before.is_empty() && t.pending.batch == 0 && t.memory.is_empty());
        t.pending.changes.resize(65537 / std::mem::size_of::<Change>() + 1, c);
        t.forget();
        assert_eq!(t.pending.changes.capacity(), 0);
    }

    #[test]
    fn restoring_a_target_and_copy_keeps_each_requested_mip_across_lists() {
        let _card_test = crate::d3d::tests::one_at_a_time();
        let Some(gpu) = Gpu::get() else { return };
        let textures = Textures::new(&gpu.device).expect("textures");
        let tex = texture(&textures, 3, 2, 28, TARGET | UNORDERED);
        let mut t = Tracker::default();
        let slice = Range { mips: [0, 3], slices: [1, 1], planes: [0, 1] };
        let middle = Range::one(4, 3, 2);
        let layouts = |t: &Tracker| [3, 4, 5].map(|i| t.layout(&tex, i));
        let requested = [Layout::Home, Layout::Written, Layout::Home];
        t.state(&tex, middle, true, false);
        t.enter();
        assert_eq!(layouts(&t), requested);
        t.bind(&[Bound { tex: tex.clone(), range: slice, layout: Layout::Target }]);
        assert_eq!(layouts(&t), [Layout::Target; 3]);
        t.unbind();
        assert_eq!(layouts(&t), requested);
        t.visit(&tex, middle);
        assert_eq!(layouts(&t), [Layout::Home; 3]);
        t.after_visit(&tex, middle);
        assert_eq!(layouts(&t), requested);
        t.leave();
        assert_eq!(layouts(&t), [Layout::Home; 3]);
        t.forget();
        t.enter();
        assert_eq!(layouts(&t), requested);
        assert_eq!(t.counts.entered, 2);
        assert_eq!(t.pending.changes.len(), 1);
        assert_eq!(t.pending.changes[0].range, Some(middle));
    }

    /// Goes through what a frame does to textures; the debug layer checks every barrier against the ones before it.
    #[test]
    fn textures_leave_home_and_come_back_with_barriers_the_card_takes() {
        let _card_test = crate::d3d::tests::one_at_a_time();
        let Some(gpu) = Gpu::get() else { return };
        let textures = Textures::new(&gpu.device).expect("textures");
        let colour = texture(&textures, 4, 2, 28, TARGET | UNORDERED);
        let other = texture(&textures, 1, 1, 10, TARGET);
        let depth = texture(&textures, 1, 1, 45, DEPTH);
        let mut t = Tracker::default();
        let target = |tex: &Arc<Tex>, range, layout| Bound { tex: tex.clone(), range, layout };
        let level = |m| Range { mips: [m, 1], slices: [0, 1], planes: [0, 1] };
        let work = crate::render::testgpu::committed(&gpu.device, D3D12_HEAP_TYPE_DEFAULT, 256, D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS);
        // (The second time level 3 is written already, so its neighbours change one by one, and level 2 in the barrier that waits for it.)
        for calls in [4, 2] {
            t.enter();
            gpu.run(|l| {
                // (A list of barriers alone is something the debug layer remarks on.)
                // SAFETY: a buffer of ours that outlives the run.
                unsafe { l.WriteBufferImmediate(1, &D3D12_WRITEBUFFERIMMEDIATE_PARAMETER { Dest: work.GetGPUVirtualAddress(), Value: 1 }, None) };
                // Shaders write two levels, one is then drawn into and back.
                t.state(&colour, Range { mips: [1, 2], slices: [0, 2], planes: [0, 1] }, true, true);
                t.emit(l);
                assert_eq!((t.layout(&colour, 0), t.layout(&colour, 1), t.layout(&colour, 6)), (Layout::Home, Layout::Written, Layout::Written));
                let planes = |p| Range { mips: [0, 1], slices: [0, 1], planes: [p, 1] };
                let first = [target(&colour, level(1), Layout::Target), target(&depth, planes(0), Layout::DepthRead), target(&depth, planes(1), Layout::Depth)];
                t.bind(&first);
                t.emit(l);
                let before = t.counts.textures;
                t.bind(&first);
                t.emit(l);
                assert_eq!((t.counts.textures, t.layout(&colour, 1)), (before, Layout::Target), "the same targets again cost nothing");
                // The engine reads the level while it is still bound; the next draw takes it back.
                t.state(&colour, level(1), false, true);
                t.emit(l);
                assert_eq!(t.layout(&colour, 1), Layout::Home);
                t.bind(&first);
                t.emit(l);
                assert_eq!(t.layout(&colour, 1), Layout::Target);
                // Another target: the first goes to what was said last, depth stays.
                t.bind(&[target(&other, Range::whole(&other), Layout::Target), first[1].clone(), first[2].clone()]);
                t.emit(l);
                assert_eq!((t.layout(&colour, 1), t.layout(&colour, 2), t.layout(&depth, 0)), (Layout::Home, Layout::Written, Layout::DepthRead));
                t.unbind();
                t.emit(l);
                assert_eq!((t.layout(&other, 0), t.layout(&depth, 1)), (Layout::Home, Layout::Home));
                // Changed twice before a command: one barrier where it is the same part, two calls where it is not.
                let before = (t.counts.emitted, t.counts.textures);
                t.state(&colour, level(2), false, true);
                t.bind(&[target(&colour, level(2), Layout::Target)]);
                t.emit(l);
                assert!(t.before.is_empty() && t.after.is_empty() && t.before.capacity() > 0);
                assert!(t.pending.changes.is_empty() && t.pending.before.is_empty() && t.pending.changes.capacity() > 0);
                assert_eq!((t.counts.emitted - before.0, t.counts.textures - before.1), (1, 1));
                t.unbind();
                t.state(&colour, Range { mips: [1, 3], slices: [0, 1], planes: [0, 1] }, true, true);
                t.visit(&colour, level(2));
                t.emit(l);
                assert_eq!((t.counts.emitted - before.0, t.layout(&colour, 2), t.layout(&colour, 3)), (calls, Layout::Home, Layout::Written));
                t.after_visit(&colour, level(2));
                t.emit(l);
                assert_eq!(t.layout(&colour, 2), Layout::Written);
                t.leave();
                t.emit(l);
            });
            assert!((0..8).all(|i| t.layout(&colour, i) == Layout::Home), "everything is home at the end of a list");
        }
        // The second list began with what shaders write; a new segment does not.
        assert_eq!(t.counts.entered, 1);
        t.segment();
        t.enter();
        assert!(t.pending.changes.is_empty() && !t.memory.is_empty());
        // Without a list only the wish is noted.
        t.state(&colour, level(3), true, false);
        assert!(t.pending.changes.is_empty());
        t.enter();
        assert_eq!(t.pending.changes.len(), 1);
        let said = gpu.complaints();
        assert!(said.is_empty(), "{}", said.join(" | "));
    }

    /// The card has no depth texture that shaders write: the texels go to another one, and come back when something else is next.
    #[test]
    fn what_shaders_write_of_a_depth_texture_goes_there_and_comes_back() {
        let _card_test = crate::d3d::tests::one_at_a_time();
        const ROW: u64 = 256;
        const SLICE: u64 = 64 * ROW;
        let Some(gpu) = Gpu::get() else { return };
        let device = &gpu.device;
        let textures = Textures::new(device).expect("textures");
        let tex = texture(&textures, 1, 3, 53, DEPTH | UNORDERED);
        let twin = tex.twins[0].clone().expect("one for shaders to write");
        let bytes = crate::render::testgpu::committed(device, D3D12_HEAP_TYPE_DEFAULT, 6 * SLICE, D3D12_RESOURCE_FLAG_NONE);
        let texels: Vec<u8> = (0..3 * SLICE / 2).flat_map(|i| ((i * 37 + 11) as u16).to_le_bytes()).collect();
        gpu.write_buffer(&bytes, 0, &texels);
        let slice = |s| Range { mips: [0, 1], slices: [s, 1], planes: [0, 1] };
        let lent = |r: &ID3D12Resource| std::mem::ManuallyDrop::new(Some(r.clone()));
        let texel_side = |s: u32| D3D12_TEXTURE_COPY_LOCATION {
            pResource: lent(&tex.resource),
            Type: D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX,
            Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 { SubresourceIndex: s },
        };
        let byte_side = |at: u64| D3D12_TEXTURE_COPY_LOCATION {
            pResource: lent(&bytes),
            Type: D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT,
            Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 {
                PlacedFootprint: D3D12_PLACED_SUBRESOURCE_FOOTPRINT {
                    Offset: at,
                    Footprint: D3D12_SUBRESOURCE_FOOTPRINT { Format: windows::Win32::Graphics::Dxgi::Common::DXGI_FORMAT(53), Width: 64, Height: 64, Depth: 1, RowPitch: ROW as u32 },
                },
            },
        };
        // Views of what shaders write, one for each slice: where the processor finds them, and where the card does.
        // SAFETY: heaps of our own, views of a live texture.
        let (seen, plain, step) = unsafe {
            let heap = |flags| -> ID3D12DescriptorHeap {
                let desc = D3D12_DESCRIPTOR_HEAP_DESC { Type: D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV, NumDescriptors: 3, Flags: flags, NodeMask: 0 };
                device.CreateDescriptorHeap(&desc).expect("a heap")
            };
            let (seen, plain) = (heap(D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE), heap(D3D12_DESCRIPTOR_HEAP_FLAG_NONE));
            let step = device.GetDescriptorHandleIncrementSize(D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV);
            for s in 0..3 {
                let asked = [57, 5, 0, s, 1, 0, 0, 0, 0, 0];
                let (w, _) = tex.view(Some(&asked), true).expect("a view for shaders to write");
                let w = crate::render::textures::as_desc::<D3D12_UNORDERED_ACCESS_VIEW_DESC, 10>(&w);
                for h in [&seen, &plain] {
                    let at = D3D12_CPU_DESCRIPTOR_HANDLE { ptr: h.GetCPUDescriptorHandleForHeapStart().ptr + (s * step) as usize };
                    device.CreateUnorderedAccessView(tex.viewed(true, 0), None, Some(&w), at);
                }
            }
            (seen, plain, step)
        };
        let write = |l: &ID3D12GraphicsCommandList7, s: u32, value: u32| {
            // SAFETY: the views just made; the heap stays until the work is done.
            unsafe {
                l.SetDescriptorHeaps(&[Some(seen.clone())]);
                let card = D3D12_GPU_DESCRIPTOR_HANDLE { ptr: seen.GetGPUDescriptorHandleForHeapStart().ptr + u64::from(s * step) };
                let here = D3D12_CPU_DESCRIPTOR_HANDLE { ptr: plain.GetCPUDescriptorHandleForHeapStart().ptr + (s * step) as usize };
                l.ClearUnorderedAccessViewUint(card, here, &twin, &[value; 4], &[]);
            }
        };
        let mut t = Tracker::default();
        t.enter();
        gpu.run(|l| {
            t.emit(l);
            // SAFETY: whole slices, both sides at home.
            (0..3).for_each(|s| unsafe { l.CopyTextureRegion(&texel_side(s), 0, 0, 0, &byte_side(u64::from(s) * SLICE), None) });
            t.memory();
            // Slice 1: from home and home again.
            t.state(&tex, slice(1), true, true);
            t.emit(l);
            assert_eq!((t.counts.handed, t.layout(&tex, 1), t.layout(&tex, 0)), (1, Layout::Written, Layout::Home));
            write(l, 1, 0x1234);
            // Said twice before a command, there and back: nothing to do.
            t.state(&tex, slice(1), false, true);
            t.state(&tex, slice(1), true, true);
            t.memory();
            t.emit(l);
            assert_eq!(t.counts.handed, 1);
            t.state(&tex, slice(1), false, true);
            // Slice 2: a target, then written, then a target again, and home with the list's end.
            let target = [Bound { tex: tex.clone(), range: slice(2), layout: Layout::Depth }];
            t.bind(&target);
            t.emit(l);
            t.unbind();
            t.state(&tex, slice(2), true, true);
            t.emit(l);
            write(l, 2, 0x4321);
            t.state(&tex, slice(2), false, false);
            t.bind(&target);
            t.emit(l);
            assert_eq!((t.counts.handed, t.layout(&tex, 2)), (4, Layout::Depth));
            t.leave();
            t.emit(l);
        });
        let read_back = || {
            gpu.run(|l| {
                // SAFETY: as above.
                (0..3).for_each(|s| unsafe { l.CopyTextureRegion(&byte_side((3 + u64::from(s)) * SLICE), 0, 0, 0, &texel_side(s), None) });
            });
            let all = gpu.read_buffer(&bytes, 3 * SLICE, 3 * SLICE);
            // (Of each row what the texture has: 128 bytes.)
            move |s: u64, y: u64| all[(s * SLICE + y * ROW) as usize..][..128].to_vec()
        };
        let of = |value: u16| value.to_le_bytes().repeat(64);
        let row = read_back();
        for y in [0, 63] {
            assert_eq!(row(0, y), texels[(y * ROW) as usize..][..128], "nobody wrote the first slice");
            assert_eq!((row(1, y), row(2, y)), (of(0x1234), of(0x4321)));
        }
        // On a compute queue too.
        // SAFETY: objects of our own; the wait returns when the queue is done.
        unsafe {
            let queue: ID3D12CommandQueue =
                device.CreateCommandQueue(&D3D12_COMMAND_QUEUE_DESC { Type: D3D12_COMMAND_LIST_TYPE_COMPUTE, ..Default::default() }).expect("a queue");
            let allocator: ID3D12CommandAllocator = device.CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE_COMPUTE).expect("an allocator");
            let l: ID3D12GraphicsCommandList7 = device.CreateCommandList(0, D3D12_COMMAND_LIST_TYPE_COMPUTE, &allocator, None).expect("a list");
            t.segment();
            t.enter();
            t.state(&tex, slice(0), true, true);
            t.emit_for(&l, true);
            write(&l, 0, 0x777);
            t.leave();
            t.emit_for(&l, true);
            l.Close().expect("closed");
            queue.ExecuteCommandLists(&[Some(windows::core::Interface::cast(&l).expect("a list"))]);
            let fence: ID3D12Fence = device.CreateFence(0, D3D12_FENCE_FLAG_NONE).expect("a fence");
            queue.Signal(&fence, 1).expect("a signal");
            fence.SetEventOnCompletion(1, Default::default()).expect("done");
        }
        let row = read_back();
        assert_eq!((row(0, 0), row(0, 63), row(1, 5), row(2, 5)), (of(0x777), of(0x777), of(0x1234), of(0x4321)));
        let said = gpu.complaints();
        assert!(said.is_empty(), "{}", said.join(" | "));
    }
    /// Depth with a stencil: compute programs write each half on its own, and the other one keeps what it has.
    #[test]
    fn both_halves_of_depth_with_a_stencil_go_there_and_come_back() {
        let _card_test = crate::d3d::tests::one_at_a_time();
        const ROW: u64 = 256;
        const PART: u64 = 64 * ROW;
        let Some(gpu) = Gpu::get() else { return };
        let device = &gpu.device;
        let textures = Textures::new(device).expect("textures");
        // Two slices; the parts in the buffer as the texture numbers them: depth, depth, stencil, stencil.
        let tex = texture(&textures, 1, 2, 118, DEPTH | UNORDERED);
        let bytes = crate::render::testgpu::committed(device, D3D12_HEAP_TYPE_DEFAULT, 8 * PART, D3D12_RESOURCE_FLAG_NONE);
        let mut first = vec![0u8; 4 * PART as usize];
        for i in 0..2 * PART as usize / 4 {
            first[4 * i..][..4].copy_from_slice(&((i % 9973) as f32 / 9973.0).to_le_bytes());
        }
        for (i, b) in first[2 * PART as usize..].iter_mut().enumerate() {
            *b = if i % 256 < 64 { (i * 7 / 3) as u8 } else { 0 };
        }
        gpu.write_buffer(&bytes, 0, &first);
        let lent = |r: &ID3D12Resource| std::mem::ManuallyDrop::new(Some(r.clone()));
        let texels = |part: u32| D3D12_TEXTURE_COPY_LOCATION {
            pResource: lent(&tex.resource),
            Type: D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX,
            Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 { SubresourceIndex: part },
        };
        let place = |at: u64, part: u32| D3D12_TEXTURE_COPY_LOCATION {
            pResource: lent(&bytes),
            Type: D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT,
            Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 {
                PlacedFootprint: D3D12_PLACED_SUBRESOURCE_FOOTPRINT {
                    Offset: at + u64::from(part) * PART,
                    Footprint: D3D12_SUBRESOURCE_FOOTPRINT {
                        Format: windows::Win32::Graphics::Dxgi::Common::DXGI_FORMAT(if part < 2 { 39 } else { 60 }),
                        Width: 64,
                        Height: 64,
                        Depth: 1,
                        RowPitch: ROW as u32,
                    },
                },
            },
        };
        // The views compute programs write through: 16-bit numbers and bytes, as the engine asks for them.
        // SAFETY: heaps of our own, views of a live texture.
        let (seen, plain, step) = unsafe {
            let heap = |flags| -> ID3D12DescriptorHeap {
                let desc = D3D12_DESCRIPTOR_HEAP_DESC { Type: D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV, NumDescriptors: 4, Flags: flags, NodeMask: 0 };
                device.CreateDescriptorHeap(&desc).expect("a heap")
            };
            let (seen, plain) = (heap(D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE), heap(D3D12_DESCRIPTOR_HEAP_FLAG_NONE));
            let step = device.GetDescriptorHandleIncrementSize(D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV);
            for part in 0..4 {
                let (slice, plane) = (part % 2, part / 2);
                let (w, of) = tex.view(Some(&[[56, 62][plane as usize], 5, 0, slice, 1, plane, 0, 0, 0, 0]), true).expect("a view");
                assert_eq!(of.plane, plane);
                let w = crate::render::textures::as_desc::<D3D12_UNORDERED_ACCESS_VIEW_DESC, 10>(&w);
                for h in [&seen, &plain] {
                    let at = D3D12_CPU_DESCRIPTOR_HANDLE { ptr: h.GetCPUDescriptorHandleForHeapStart().ptr + (part * step) as usize };
                    device.CreateUnorderedAccessView(tex.viewed(true, plane), None, Some(&w), at);
                }
            }
            (seen, plain, step)
        };
        // A kind of light, as the engine writes it down and compares it, and bits beside it.
        let kind = |k: u32| k as f32 * 1.525_902_2e-5;
        let write = |l: &ID3D12GraphicsCommandList7, part: u32, value: u32| {
            // SAFETY: the views just made; the heap stays until the work is done.
            unsafe {
                l.SetDescriptorHeaps(&[Some(seen.clone())]);
                let card = D3D12_GPU_DESCRIPTOR_HANDLE { ptr: seen.GetGPUDescriptorHandleForHeapStart().ptr + u64::from(part * step) };
                let here = D3D12_CPU_DESCRIPTOR_HANDLE { ptr: plain.GetCPUDescriptorHandleForHeapStart().ptr + (part * step) as usize };
                if part < 2 {
                    l.ClearUnorderedAccessViewFloat(card, here, tex.viewed(true, 0), &[kind(value); 4], &[]);
                } else {
                    l.ClearUnorderedAccessViewUint(card, here, tex.viewed(true, 1), &[value; 4], &[]);
                }
            }
        };
        let read_back = || {
            gpu.run(|l| {
                // SAFETY: whole parts, both sides at home.
                (0..4).for_each(|p| unsafe { l.CopyTextureRegion(&place(4 * PART, p), 0, 0, 0, &texels(p), None) });
            });
            let all = gpu.read_buffer(&bytes, 4 * PART, 4 * PART);
            // (Of each row what the part has.)
            move |part: usize, y: usize| all[part * PART as usize + y * ROW as usize..][..if part < 2 { 256 } else { 64 }].to_vec()
        };
        let before = |part: usize, y: usize| first[part * PART as usize + y * ROW as usize..][..if part < 2 { 256 } else { 64 }].to_vec();
        let depth = |k: u32| kind(k).to_le_bytes().repeat(64);
        let mut t = Tracker::default();
        t.enter();
        gpu.run(|l| {
            t.emit(l);
            // SAFETY: whole parts, both sides at home.
            (0..4).for_each(|p| unsafe { l.CopyTextureRegion(&texels(p), 0, 0, 0, &place(0, p), None) });
            t.memory();
            // The stencil of the second slice alone, then both halves of the first.
            t.state(&tex, Range { mips: [0, 1], slices: [1, 1], planes: [1, 1] }, true, true);
            t.emit(l);
            assert_eq!((t.counts.handed, t.layout(&tex, 3), t.layout(&tex, 1)), (1, Layout::Written, Layout::Home));
            write(l, 3, 0x85);
            t.state(&tex, Range { mips: [0, 1], slices: [0, 1], planes: [0, 2] }, true, true);
            t.emit(l);
            write(l, 0, 3);
            write(l, 2, 7);
            t.leave();
            t.emit(l);
        });
        let row = read_back();
        for y in [0, 31, 63] {
            assert_eq!((row(0, y), row(2, y)), (depth(3), vec![7; 64]), "row {y}: both halves written");
            assert_eq!((row(1, y), row(3, y)), (before(1, y), vec![0x85; 64]), "row {y}: the stencil alone");
        }
        // All of it at once, of which one part is written, on its way to be a target that is only compared.
        t.segment();
        t.enter();
        gpu.run(|l| {
            t.state(&tex, Range::whole(&tex), true, true);
            t.emit(l);
            write(l, 1, 254);
            t.state(&tex, Range::whole(&tex), false, false);
            t.bind(&[Bound { tex: tex.clone(), range: Range::whole(&tex), layout: Layout::DepthRead }]);
            t.emit(l);
            assert_eq!(t.layout(&tex, 1), Layout::DepthRead);
            t.leave();
            t.emit(l);
        });
        let row = read_back();
        for y in [0, 63] {
            assert_eq!((row(0, y), row(1, y), row(2, y), row(3, y)), (depth(3), depth(254), vec![7; 64], vec![0x85; 64]), "row {y}");
        }
        let said = gpu.complaints();
        assert!(said.is_empty(), "{}", said.join(" | "));
    }

    #[test]
    fn scoped_global_and_home_barriers_avoid_sync_all_and_validate_on_direct_and_compute() {
        let _card_test = crate::d3d::tests::one_at_a_time();
        // Verify scoped home uses exact shader/copy masks (never SYNC_ALL / ACCESS_COMMON).
        let (home_sync, home_access) = Layout::Home.uses(true, false);
        assert_ne!(home_sync, D3D12_BARRIER_SYNC_ALL);
        assert_ne!(home_access, D3D12_BARRIER_ACCESS_COMMON);
        assert_eq!(home_sync.0 & D3D12_BARRIER_SYNC_ALL_SHADING.0, D3D12_BARRIER_SYNC_ALL_SHADING.0);
        assert_eq!(home_sync.0 & D3D12_BARRIER_SYNC_COPY.0, D3D12_BARRIER_SYNC_COPY.0);
        assert_eq!(Layout::Home.uses(false, false), (D3D12_BARRIER_SYNC_ALL, D3D12_BARRIER_ACCESS_COMMON));

        // Direct queue includes IA index/vertex access; compute queue omits them cleanly.
        let direct = global_barrier(Scope::SHADING, false, true);
        assert_ne!(direct.SyncBefore, D3D12_BARRIER_SYNC_ALL);
        assert_ne!(direct.AccessBefore, D3D12_BARRIER_ACCESS_COMMON);
        assert_ne!(direct.SyncAfter.0 & D3D12_BARRIER_SYNC_INDEX_INPUT.0, 0);
        assert_ne!(direct.AccessAfter.0 & D3D12_BARRIER_ACCESS_VERTEX_BUFFER.0, 0);
        assert_ne!(direct.AccessAfter.0 & D3D12_BARRIER_ACCESS_INDEX_BUFFER.0, 0);

        let compute = global_barrier(Scope::SHADING, true, true);
        assert_eq!(compute.SyncAfter.0 & D3D12_BARRIER_SYNC_INDEX_INPUT.0, 0);
        assert_eq!(compute.AccessAfter.0 & (D3D12_BARRIER_ACCESS_VERTEX_BUFFER.0 | D3D12_BARRIER_ACCESS_INDEX_BUFFER.0), 0);

        // Escape hatch reverts to SYNC_ALL / ACCESS_COMMON.
        let legacy = global_barrier(Scope::SHADING, false, false);
        assert_eq!((legacy.SyncBefore, legacy.SyncAfter, legacy.AccessBefore, legacy.AccessAfter), (
            D3D12_BARRIER_SYNC_ALL,
            D3D12_BARRIER_SYNC_ALL,
            D3D12_BARRIER_ACCESS_COMMON,
            D3D12_BARRIER_ACCESS_COMMON,
        ));

        // Execute every scope on BOTH Direct and Compute queues under the live D3D12 Debug Layer.
        let Some(gpu) = Gpu::get() else { return };
        gpu.run(|l| {
            let mut t = Tracker::default();
            t.enter();
            assert!(t.emit(l));
            assert!(!t.emit(l));
            t.memory_shading();
            assert!(t.emit(l));
            t.memory_copy();
            assert!(t.emit(l));
            t.memory_rtas();
            assert!(t.emit(l));
            // With all prior writes flushed and no subsequent UAV draw, slim leave() skips the redundant SHADING barrier.
            t.leave();
            assert_eq!(t.emit(l), !slim_list_barriers());
            // A UAV draw (even followed by a copy-only barrier) must still emit a SHADING flush at leave().
            t.drew_uav();
            t.memory_copy();
            assert!(t.emit(l));
            t.leave();
            assert!(t.emit(l));
        });
        // SAFETY: dedicated compute queue & list for debug-layer validation of compute-queue scopes.
        unsafe {
            let device = &gpu.device;
            let queue: ID3D12CommandQueue =
                device.CreateCommandQueue(&D3D12_COMMAND_QUEUE_DESC { Type: D3D12_COMMAND_LIST_TYPE_COMPUTE, ..Default::default() }).expect("compute queue");
            let allocator: ID3D12CommandAllocator = device.CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE_COMPUTE).expect("allocator");
            let l: ID3D12GraphicsCommandList7 = device.CreateCommandList(0, D3D12_COMMAND_LIST_TYPE_COMPUTE, &allocator, None).expect("compute list");
            let mut t = Tracker::new(true);
            t.enter();
            assert!(t.emit(&l));
            t.memory_shading();
            assert!(t.emit(&l));
            t.memory_copy();
            assert!(t.emit(&l));
            t.memory_rtas();
            assert!(t.emit(&l));
            t.dispatched();
            t.leave();
            assert!(t.emit(&l));
            l.Close().expect("closed");
            queue.ExecuteCommandLists(&[Some(windows::core::Interface::cast(&l).expect("list"))]);
            let fence: ID3D12Fence = device.CreateFence(0, D3D12_FENCE_FLAG_NONE).expect("fence");
            queue.Signal(&fence, 1).expect("signal");
            fence.SetEventOnCompletion(1, Default::default()).expect("wait");
        }
        let said = gpu.complaints();
        assert!(said.is_empty(), "{}", said.join(" | "));
    }

    #[test]
    fn subresource_non_home_counters_and_fused_turn_stay_exact_across_enter_turn_leave() {
        let shape = [4u32, 2, 1]; // 8 subresources (4 mips × 2 slices)
        let whole = Range { mips: [0, 4], slices: [0, 2], planes: [0, 1] };
        let mut sub = Subresources::new(8);
        let mut pending = Pending::default();
        let mut memory = Scope::NONE;

        let check_counts = |sub: &Subresources| {
            let now_nh = sub.now.iter().filter(|&&l| l != Layout::Home).count() as u32;
            let want_nh = sub.want.iter().filter(|&&l| l != Layout::Home).count() as u32;
            let now_w = sub.now.iter().filter(|&&l| l == Layout::Written).count() as u32;
            assert_eq!((sub.non_home_now, sub.non_home_want, sub.written_now), (now_nh, want_nh, now_w));
        };

        check_counts(&sub);
        assert_eq!((sub.non_home_now, sub.non_home_want, sub.written_now, sub.wrote), (0, 0, 0, false));

        // 1. Mark mips 1..3 of both slices as Written in `want`, then simulate `enter()`.
        let mips_1_2 = Range { mips: [1, 2], slices: [0, 2], planes: [0, 1] };
        sub.set_want(mips_1_2, shape[0], shape[1], Layout::Written);
        check_counts(&sub);
        assert_eq!((sub.non_home_now, sub.non_home_want), (0, 4));
        // Duplicate set_want is a no-op on counters.
        sub.set_want(mips_1_2, shape[0], shape[1], Layout::Written);
        check_counts(&sub);

        // `enter()` transitions `whole` from Home to `want` (mixed: prefix i=0 is Home->Home, then 1,2,5,6 Written).
        sub.turn(&mut pending.disjoint(), &mut memory, 0x100, [0; 2], shape, whole, |want, i| want[i]);
        check_counts(&sub);
        assert_eq!((sub.non_home_now, sub.written_now, sub.wrote), (4, 4, true));
        assert_eq!(pending.changes.len(), 4);
        assert!(pending.changes.iter().all(|c| c.from == Layout::Home && c.to == Layout::Written));
        pending.changes.clear();

        // 2. Single-subresource fast path: bind mip 1 of slice 0 as Target (Written -> Target).
        let mip1_s0 = Range::one(1, shape[0], shape[1]);
        sub.turn(&mut pending.disjoint(), &mut memory, 0x100, [0; 2], shape, mip1_s0, |_, _| Layout::Target);
        check_counts(&sub);
        assert_eq!((sub.non_home_now, sub.written_now), (4, 3));
        assert_eq!(pending.changes.len(), 1);
        assert_eq!((pending.changes[0].from, pending.changes[0].to, pending.changes[0].range), (Layout::Written, Layout::Target, Some(mip1_s0)));
        pending.changes.clear();

        // Re-binding the exact same layout emits nothing and preserves counters.
        sub.turn(&mut pending.disjoint(), &mut memory, 0x100, [0; 2], shape, mip1_s0, |_, _| Layout::Target);
        assert!(pending.changes.is_empty());
        check_counts(&sub);

        // 3. Mixed transition where prefix has `from != target`: transition whole slice 0 to Depth.
        // Slice 0 has: i=0 Home, i=1 Target, i=2 Written, i=3 Home.
        let slice0 = Range { mips: [0, 4], slices: [0, 1], planes: [0, 1] };
        sub.turn(&mut pending.disjoint(), &mut memory, 0x100, [0; 2], shape, slice0, |_, _| Layout::Depth);
        check_counts(&sub);
        assert_eq!((sub.non_home_now, sub.written_now), (6, 2));
        assert_eq!(pending.changes.len(), 4);
        assert_eq!(
            pending.changes.iter().map(|c| (c.from, c.to, c.range)).collect::<Vec<_>>(),
            vec![
                (Layout::Home, Layout::Depth, Some(Range::one(0, 4, 2))),
                (Layout::Target, Layout::Depth, Some(Range::one(1, 4, 2))),
                (Layout::Written, Layout::Depth, Some(Range::one(2, 4, 2))),
                (Layout::Home, Layout::Depth, Some(Range::one(3, 4, 2))),
            ]
        );
        pending.changes.clear();

        // 4. Uniform multi-subresource transition: all of slice 0 (Depth) -> Target in one barrier.
        sub.turn(&mut pending.disjoint(), &mut memory, 0x100, [0; 2], shape, slice0, |_, _| Layout::Target);
        check_counts(&sub);
        assert_eq!((sub.non_home_now, sub.written_now), (6, 2));
        assert_eq!(pending.changes.len(), 1);
        assert_eq!((pending.changes[0].from, pending.changes[0].to, pending.changes[0].range), (Layout::Depth, Layout::Target, Some(slice0)));
        pending.changes.clear();

        // 5. Simulate `leave()`: whole texture returns to Home; counters return to 0.
        sub.turn(&mut pending.disjoint(), &mut memory, 0x100, [0; 2], shape, whole, |_, _| Layout::Home);
        check_counts(&sub);
        assert_eq!((sub.non_home_now, sub.written_now, sub.non_home_want), (0, 0, 4));
        assert_eq!(pending.changes.len(), 6);
        pending.changes.clear();

        // 6. Calling `leave()` again when `non_home_now == 0` skips in O(1); even direct `turn` emits 0 changes.
        assert_eq!(sub.non_home_now, 0);
        sub.turn(&mut pending.disjoint(), &mut memory, 0x100, [0; 2], shape, whole, |_, _| Layout::Home);
        assert!(pending.changes.is_empty());
        check_counts(&sub);

        // 7. Clearing `want` back to Home zeroes `non_home_want` so `enter()` skips in O(1).
        sub.set_want(whole, shape[0], shape[1], Layout::Home);
        check_counts(&sub);
        assert_eq!(sub.non_home_want, 0);
    }
}
