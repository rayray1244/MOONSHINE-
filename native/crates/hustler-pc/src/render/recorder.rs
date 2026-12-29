// VODKA Continued (MOONSHINE v0.13.0), 2026-12-29. Pure-D3D12 Native Mesh MultiDraw ExecuteIndirect batching and cross-frame pinned raw-view cache integration adapted from Larp More Better v0.9.1 (8e9044a), GPL-3.0-or-later. See ATTRIBUTION.md and LICENSE.
// VODKA Continued, 2026-12-27. Native rendering and settings integration for PR #340. See native/NOTICE.md for credits.
// VODKA Continued, 2026-12-26. Borrow the open command list for draws, dispatches and clears.
// VODKA Continued, 2026-12-26. Adapted from hungryshark (HungrySharkNet), Darner #1200, GPL-3.0-or-later.
// https://git.gtahub.st/TrustNo1/Darner/pulls/1200 at 0f4d17c9f8fa694a5bf61d8f36d48641ece94bb4
// VODKA Continued, 2026-12-26. Adapted from hungryshark (HungrySharkNet), Darner #1194, GPL-3.0-or-later.
// https://git.gtahub.st/TrustNo1/Darner/pulls/1194 at 69d463b029de552d16c9d44233fd8d6751d39980
// VODKA Continued, 2026-12-26. Adapted from hungryshark (HungrySharkNet), Darner #1190, GPL-3.0-or-later.
// https://git.gtahub.st/TrustNo1/Darner/pulls/1190 at e17079d37751cfe570923fe6501df4b6d901edae
// VODKA Continued, 2026-12-26. Adapted from hungryshark (HungrySharkNet), Darner #1206, GPL-3.0-or-later.
// https://git.gtahub.st/TrustNo1/Darner/pulls/1206 at d0f91604ddd00414ad240f88d6b1d25c5a5cac57 and 1778afb573cc374e8098aec8e16032d9e3d7ea4f
// VODKA Continued, 2026-12-26. Adapted from hungryshark (HungrySharkNet), Darner #1193, GPL-3.0-or-later.
// https://git.gtahub.st/TrustNo1/Darner/pulls/1193 at 230ff94b68fa7623a162028eb751fe79b9acaf90
// VODKA Continued, 2026-12-26. Adapted from hungryshark (HungrySharkNet), Darner #1189, GPL-3.0-or-later.
// https://git.gtahub.st/TrustNo1/Darner/pulls/1189 at 18b8039b881ef642452d74afca9466c6a7c3fb09
// VODKA Continued, 2026-12-26. Adapted Darner #1188, GPL-3.0-or-later.
// https://git.gtahub.st/TrustNo1/Darner/pulls/1188
// hungryshark (HungrySharkNet) 47b2e34edfa63db19ad2d10a516eccb32961d7ed
// TrustNo1 (trustno1-coder) 0bc3f78194ff806a39b7c185f2bb3c782e273c74
// VODKA Continued, 2026-12-26. Adapted from hungryshark (HungrySharkNet), Darner #1191, GPL-3.0-or-later.
// https://git.gtahub.st/TrustNo1/Darner/pulls/1191 at dfbda9677450976d766a3a41e59728d37e3bfb73
// VODKA Continued, 2026-12-26. Adapted from hungryshark (HungrySharkNet), Darner #1192, GPL-3.0-or-later.
// https://git.gtahub.st/TrustNo1/Darner/pulls/1192 at 483874ab00e6784d7c228a741975ae241c60a3ad
//! What a context of the engine draws and dispatches, recorded into lists of ours (`docs/PC_RENDER.md`, "The recorder").
//!
//! One recorder for each context of the engine, used by the thread that has the context. At a draw it reads the state passes stored in the
//! context ([`super::engine`]), compares it with what its list has, and sets what differs. The engine's bits say only which of its tables
//! changed; everything else is read again each time, so nothing can be forgotten because a bit was missed.
//!
//! **Lists.** A list of ours is one of the things a list of the engine's has its queue do (its *token*: the engine goes on taking, closing and
//! publishing those; [`super::submit`]). Before the engine puts a wait or a write into its list, ours is ended ([`Recorder::end`]): what is
//! drawn then comes behind it, in the next one.
//!
//! **Tables.** A program's word for a table says where the words of its entries lie ([`super::views`]). A ready table of the engine's is a
//! run of persistent records, whose words are always there. One the engine would put together for the draw becomes a run of words of ours:
//! the slot of each persistent view, the short address of constants and raw bytes in the engine's arena, and a slot of the ring for the few
//! other views made for one draw.
use std::collections::HashMap;
use std::hash::{DefaultHasher, Hash, Hasher};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::Acquire, Ordering::Relaxed, Ordering::Release};
use std::sync::{Arc, Mutex};
use std::time::Instant;

use windows::Win32::Foundation::RECT;
use windows::Win32::Graphics::Direct3D::*;
use windows::Win32::Graphics::Direct3D12::*;
use windows::Win32::Graphics::Dxgi::Common::*;
use windows::core::Interface;

use super::ends::Ends;
use super::engine::{self, Engine, Pipe, Roots, at, block};
use super::fast::Map;
use super::kept::Kept;
use super::clock;
use super::crash;
use super::layouts::{Bound, Range, Tracker};
use super::listing;
use super::multidraw::{self, ARGUMENT_ALIGNMENT, DISPATCH_BYTES, DirtyRootMask, MAX_BATCH, MAX_PACKED_DWORDS, MIN_PACKED, MeshSignatureCache, PackedArg, PackedCommandSignature, PackedKey, SLOT16, SLOT32};
use super::pipelines::{Made, Rectangles};
use super::plan::{Plan, Run, Source, StagePlan, WordsAt};
use super::programs::{Program, Programs, Recent};
use super::rays::Rays;
use super::records::{self, Says, Words};
use super::resources::{self, Name, What};
use super::slow;
use super::space::{Space, Wants};
use super::targets::Targets;
use super::textures::{RecentTextures, Shape, Tex, Textures};
use super::views::{BLOCK, Blocks, DrawBuffer, Mapped, NULL, SYSTEM, TITLE, Views, WORDS, short_word};
use crate::d3d::err;
use crate::title::get;

/// A piece of the tables' buffer a recorder writes words and constants to.
const PIECE: u64 = 64 << 10;
/// Zeros that stand for constants and raw bytes nobody bound.
const NOTHING: u64 = 1 << 20;
/// No slot, no place, no value.
const NONE: u32 = u32::MAX;
/// Bytes that are written down of what a program that is looked at reads.
const LOOKED: u64 = 4096;
/// Entries of a table whose layout does not say how many it has.
const UNSAID: u32 = 64;

/// A staged table must fit in one allocation from Recorder::room.
const TABLE_LIMIT: u32 = (PIECE / size_of::<u32>() as u64) as u32;

/// Ready tables can omit their size. Include the last special entry even
/// when a declared size is smaller, without overflowing the piece.
fn upload_count(declared: Option<u16>, cells: usize, last: Option<u32>) -> Option<u32> {
    let count = match declared {
        Some(n) => {
            let minimum = if n == 0 { UNSAID } else { u32::from(n) };
            minimum.max(last.map_or(0, |e| e.saturating_add(1)))
        }
        None => u32::try_from(cells).ok()?,
    };
    (count <= TABLE_LIMIT).then_some(count)
}

/// Keep the usual table on the stack, including a ready table with no declared count.
fn table_words<'a>(
    count: u32,
    short: &'a mut [u32; UNSAID as usize],
    long: &'a mut Vec<u32>,
) -> &'a mut [u32] {
    if count <= UNSAID {
        &mut short[..count as usize]
    } else {
        let count = count as usize;
        // Growing from just over half a piece to a full one must not
        // double the capacity past the retention limit on every cycle.
        if long.capacity() < count {
            long.reserve_exact(count.next_power_of_two() - long.len());
        }
        long.resize(count, 0);
        long
    }
}

/// The plans live with their pipelines. A nonempty group is the entire
/// sorted range for one slot in an immutable plan or stage. Its first
/// entry identifies that range. Empty groups share the ordinary words.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct WordsKey {
    numbers: usize,
    halves: usize,
    packed: bool,
}

impl WordsKey {
    fn new(packed: bool, numbers: &[(u8, u32)], halves: &[(u8, u32)]) -> Self {
        let group = |entries: &[(u8, u32)]| if entries.is_empty() { 0 } else { entries.as_ptr() as usize };
        Self { numbers: group(numbers), halves: group(halves), packed }
    }
}

/// Walk a sorted group in the same order as the table. Advance both
/// groups at an overlap, even though a half view takes precedence.
#[inline]
fn take_entry(entries: &mut &[(u8, u32)], entry: u32) -> bool {
    if let [(_, next), rest @ ..] = *entries
        && *next == entry
    {
        *entries = rest;
        return true;
    }
    false
}

/// A list of ours that is being recorded.
pub(crate) struct Open {
    pub(crate) upscaler: Option<Arc<dyn Send + Sync>>,
    pub(super) scene: Option<Box<super::framegen::Inputs>>,
    pub(crate) list: ID3D12GraphicsCommandList7,
    /// Whatever the lists' keeper wants to know it by.
    pub(crate) number: usize,
    /// Its number in a frame that is written down ([`listing`]).
    pub(crate) name: u64,
    /// Whether it is for a compute queue.
    pub(crate) beside: bool,
    /// The kinds of its work, while the card's time is taken ([`clock`]).
    pub(crate) marks: Vec<u64>,
    /// What its markers stand for, while the runtime keeps its commands ([`crash`]).
    pub(crate) crumbs: Vec<String>,
    /// Only an upscale list can have a sharpening pass.
    pub(crate) sharpen: Option<Arc<super::sharpen::Flight>>,
}

impl Open {
    /// Retains `item` until the GPU fence for this command list's submitted batch completes
    /// (or drops it immediately if the list is wasted or discarded without executing).
    pub(crate) fn keep_alive(&mut self, item: Arc<dyn Send + Sync>) {
        self.upscaler = Some(match self.upscaler.take() {
            None => item,
            Some(prev) => Arc::new((prev, item)),
        });
    }

    /// Transfers all retained keep-alive objects to [`super::submit::Submission`] upon queue submission.
    #[inline]
    pub(crate) fn take_keep_alive(&mut self) -> Option<Arc<dyn Send + Sync>> {
        self.upscaler.take()
    }
}

/// Borrow only the open list, leaving other recorder fields free to change. The recorder
/// owns the interface until the list closes, including across a failed draw or dispatch.
#[inline]
fn commands(open: &Option<Open>) -> &ID3D12GraphicsCommandList7 {
    &open.as_ref().expect("a list is open").list
}

/// What the engine says of textures' states and of memory.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) enum Said {
    /// It wants a texture in a state for the first time in its segment (`written`: shaders write it).
    First { object: usize, range: [u16; 3], written: bool },
    /// A barrier: the layouts before and after, the texture, the part.
    Texture { layouts: [u32; 2], object: usize, sub: [u32; 6] },
    /// Buffers, or all memory: what was written must be seen.
    Memory,
}

/// What the engine says outside a draw or dispatch of ours, from inside functions of its own that a recorder calls or that call one: it is
/// written down here, and the recorder reads it before the next thing it records.
#[derive(Default)]
pub(crate) struct Inbox(Mutex<Vec<Said>>, AtomicBool);

impl Inbox {
    pub(crate) fn put(&self, said: impl IntoIterator<Item = Said>) {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).extend(said);
        self.1.store(true, Release);
    }
    /// Swap empty storage back to the producers without copying records under the lock.
    fn take_into(&self, out: &mut Vec<Said>) {
        debug_assert!(out.is_empty());
        if self.1.swap(false, Acquire) {
            std::mem::swap(out, &mut *self.0.lock().unwrap_or_else(|e| e.into_inner()));
        }
    }
}

/// The barriers that wait in the engine's block at `b`; they are taken out of it.
///
/// # Safety
/// `b` is a block of a context of the engine's, on the thread that records into it.
pub(crate) unsafe fn waiting(b: usize) -> Vec<Said> {
    let mut said = Vec::new();
    // SAFETY: the caller's.
    unsafe { waiting_into(b, &mut said) };
    said
}

/// The same into a list that may already have room.
///
/// # Safety
/// As [`waiting`].
unsafe fn waiting_into(b: usize, said: &mut Vec<Said>) {
    // SAFETY: the caller's; groups and records as the engine wrote them ([`block`]).
    unsafe {
        let groups = get::<u32>(b + block::GROUP_COUNT);
        if groups == 0 {
            return;
        }
        for g in 0..groups as usize {
            let group = b + block::GROUPS + 16 * g;
            let (kind, count, records) = (get::<u32>(group), get::<u32>(group + 4), get::<usize>(group + 8));
            if kind != 1 {
                said.push(Said::Memory);
                continue;
            }
            said.extend((0..count as usize).map(|i| {
                let record = records + 64 * i;
                Said::Texture { layouts: get(record + 16), object: get(record + 24), sub: get(record + 32) }
            }));
        }
        ((b + block::GROUP_COUNT) as *mut [u64; 2]).write([0; 2]);
        ((b + block::GROUP_ROOM) as *mut u64).write(0);
    }
}

/// Who keeps our lists and runs them in the engine's order ([`super::submit`]).
pub(crate) trait Lists: Send + Sync {
    /// `compute`: for the context of a compute queue.
    fn open(&self, compute: bool) -> Result<Open, String>;
    /// The list is closed and runs in front of the engine's list `token`.
    fn send(&self, open: Open, token: usize);
    /// Nothing in it is worth running.
    fn waste(&self, open: Open);
    /// Runs `f` when there is no list that was begun and that the card is not through with; none is begun meanwhile. An error: it did not come to
    /// that soon; so many were not sent yet, and so many the card had.
    fn still(&self, f: &mut dyn FnMut()) -> Result<(), [usize; 2]>;
    /// Whether the card is through with every list that was begun before `when`, and none of those is still being recorded.
    fn through(&self, when: Instant) -> bool;
}

/// Everything recorders share.
pub(crate) struct Renderer {
    rr: super::rr::State,
    pub(crate) device: ID3D12Device,
    pub(crate) engine: Engine,
    pub(crate) space: Arc<Space>,
    pub(crate) textures: Arc<Textures>,
    pub(crate) views: Arc<Views>,
    /// Pieces of the tables' buffer behind the persistent words.
    pieces: Blocks,
    pub(crate) programs: Programs,
    pub(crate) lists: Arc<dyn Lists>,
    pub(crate) ends: Ends,
    uploads: Uploads,
    queries: Queries,
    /// Indirect arguments: draws, indexed draws, dispatches, mesh draws.
    signatures: [ID3D12CommandSignature; 4],
    /// Pure-D3D12 mesh multidraw command signatures (stride 12/16/32 + cached root-modifying signatures).
    mesh_sigs: MeshSignatureCache,
    nothing: Mapped,
    pub(crate) kept: Kept,
    pub(crate) rays: Arc<Rays>,
    pub(crate) counts: Counts,
    whys: Mutex<HashMap<String, u64>>,
}

/// Makes the numbers since the start ([`Counts`], for all recorders) and those a recorder has counted since it gave its own in ([`Tally`]). A line
/// of the processor's cache that several threads write costs each of them more than the work that is counted there.
macro_rules! counts {
    ($($(#[$doc:meta])* $name:ident,)*) => {
        /// Since the start.
        #[derive(Default)]
        pub(crate) struct Counts {
            $($(#[$doc])* pub(crate) $name: AtomicU64,)*
        }

        #[derive(Default)]
        pub(crate) struct Tally {
            $($name: u64,)*
        }

        impl Counts {
            fn take(&self, tally: &mut Tally) {
                let t = std::mem::take(tally);
                $(if t.$name != 0 {
                    self.$name.fetch_add(t.$name, Relaxed);
                })*
            }
        }
    };
}

counts! {
    /// Calls with barriers, the layouts they change, and of those what a list began with and what copies did.
    barriers,
    changes,
    entered,
    handed,
    draws,
    dispatches,
    indirect,
    clears,
    /// Those of a depth or stencil through a view that only tests it: nothing is cleared.
    kept,
    copies,
    lists,
    wasted,
    /// Left out: no target or no program (those the engine has not made a pipeline for yet: it leaves them out too), a quad mask that
    /// leaves nothing.
    left_out,
    not_made,
    masked,
    /// Tables put together for a draw, their words, and ready ones that needed words of their own.
    tables,
    table_words,
    ready_copied,
    /// Tables the engine has made itself, bound anew.
    ready,
    runs,
    runs_kept,
    /// Those that lie in a row already, and those another draw of the frame had copied.
    runs_in_place,
    runs_again,
    /// Entries of ready tables the engine has written.
    ready_written,
    /// Draws of the lit windows of far buildings, and those the engine did not have wait for the dispatch before them.
    far_windows,
    far_windows_unsaid,
    /// Constants copied for a list, and their bytes.
    beside,
    beside_bytes,
    /// Native Mesh MultiDraw `ExecuteIndirect` batching telemetry.
    mesh_batches,
    mesh_coalesced,
    mesh_indirect_runs,
    mesh_packed_runs,
    mesh_sequential,
    /// Lock-free cross-frame pinned raw buffer view cache hits.
    pinned_raw_hits,
}

impl Renderer {
    #[expect(clippy::too_many_arguments, reason = "the parts it is made of")]
    pub(crate) fn new(
        device: &ID3D12Device,
        engine: Engine,
        space: Arc<Space>,
        textures: Arc<Textures>,
        views: Arc<Views>,
        programs: Programs,
        lists: Arc<dyn Lists>,
    ) -> Result<Renderer, String> {
        let signature = |kind, stride| {
            let argument = D3D12_INDIRECT_ARGUMENT_DESC { Type: kind, ..Default::default() };
            let desc = D3D12_COMMAND_SIGNATURE_DESC { ByteStride: stride, NumArgumentDescs: 1, pArgumentDescs: &argument, NodeMask: 0 };
            let mut s: Option<ID3D12CommandSignature> = None;
            // SAFETY: the description lives for the call.
            unsafe { device.CreateCommandSignature(&desc, None, &mut s) }.map_err(err("an indirect signature"))?;
            s.ok_or_else(|| "no indirect signature".to_owned())
        };
        let of = Arc::downgrade(&views);
        textures.on_birth(Box::new(move |object| {
            if let Some(views) = of.upgrade() {
                views.born(object);
            }
        }));
        let of = Arc::downgrade(&space);
        textures.on_leaving(Box::new(move |address, len| {
            if let Some(space) = of.upgrade() {
                space.no_longer(address, len);
            }
        }));
        let (of, all) = (Arc::downgrade(&views), lists.clone());
        textures.on_want_of_room(Box::new(move |these| {
            all.still(&mut || {
                if let Some(views) = of.upgrade() {
                    views.let_go_of(these);
                }
            })
        }));
        let rays = Arc::new(Rays::new(device, space.mapper())?);
        views.of_rays(rays.clone());
        let mesh_sigs = MeshSignatureCache::new(device)?;
        Ok(Renderer {
            rr: super::rr::State::default(),
            signatures: [
                signature(D3D12_INDIRECT_ARGUMENT_TYPE_DRAW, 16)?,
                signature(D3D12_INDIRECT_ARGUMENT_TYPE_DRAW_INDEXED, 20)?,
                signature(D3D12_INDIRECT_ARGUMENT_TYPE_DISPATCH, 12)?,
                mesh_sigs.stride12().clone(),
            ],
            mesh_sigs,
            pieces: Blocks::new((views.tables.bytes - WORDS) / PIECE),
            nothing: Mapped::new(device, NOTHING)?,
            kept: Kept::new(space.clone()),
            rays,
            uploads: Uploads::new(device),
            queries: Queries::default(),
            device: device.clone(),
            engine,
            space,
            textures,
            views,
            programs,
            lists,
            ends: Ends::default(),
            counts: Counts::default(),
            whys: Mutex::default(),
        })
    }

    /// The texture of an object, if something was done with it so far or is now (`written`: shaders are to write it).
    fn texture(&self, object: usize, written: bool) -> Option<Arc<Tex>> {
        let there = self.textures.get(object);
        if there.is_some() || !written {
            return there;
        }
        match resources::what(object) {
            Some(What::Texture { desc, .. }) if Shape::of(&desc).drawn() => self.textures.of(object, &desc),
            _ => None,
        }
    }

    /// The texture of the API object `object` is one the card writes: what is in it is in ours, and not in the title's memory.
    pub(crate) fn draws(&self, object: usize) -> bool {
        let drawn = || matches!(resources::what(object), Some(What::Texture { desc, .. }) if Shape::of(&desc).drawn());
        match self.textures.get(object) {
            Some(t) => !t.depth() && t.title.samples == 1,
            None => drawn(),
        }
    }

    /// Counts why something was not drawn, or not as the engine wants it.
    pub(crate) fn why(&self, why: &str) {
        let mut n = self.whys.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(c) = n.get_mut(why) {
            *c += 1;
        } else if n.len() < 200 {
            tracing::warn!(why, "PC renderer: something is not drawn as the engine wants it (counted from here on)");
            n.insert(why.to_owned(), 1);
        }
    }

    /// The same, and says the first few whole.
    pub(crate) fn why_of(&self, why: &str, what: impl FnOnce() -> String) {
        let first = self.whys.lock().unwrap_or_else(|e| e.into_inner()).get(why).is_none_or(|n| *n < 6);
        if first {
            tracing::info!(what = what(), why, "PC renderer: for example");
        }
        self.why(why);
    }

    /// The bytes at a title address as the card has them now, for people: 16 a line, as words and as numbers.
    fn bytes_at(&self, address: u64, len: u64) -> String {
        let len = len.min(LOOKED) & !3;
        let mut words = vec![0u32; (len / 4) as usize];
        // SAFETY: the room is that large. (Somebody may write the bytes meanwhile: they are for people to look at.)
        if !unsafe { self.space.read(address, words.as_mut_ptr().cast(), len) } {
            return "  no memory\n".into();
        }
        let mut text = String::new();
        for (i, row) in words.chunks(4).enumerate() {
            let hex: Vec<String> = row.iter().map(|w| format!("{w:08x}")).collect();
            let numbers: Vec<String> = row.iter().map(|&w| format!("{:.6e}", f32::from_bits(w))).collect();
            text.push_str(&format!("  {:4x}: {} | {}\n", 16 * i, hex.join(" "), numbers.join(" ")));
        }
        text
    }

    /// What a view's record says, for people.
    ///
    /// # Safety
    /// A record of the engine's, or 0.
    pub(crate) unsafe fn of_record(&self, record: u64) -> String {
        if record == 0 {
            return "-".into();
        }
        let of = |resource: Name| match resource.what() {
            Some(What::Buffer { address, bytes }) => format!("buffer {:#x}+{bytes:#x}", self.space.title_address(address)),
            Some(What::Texture { desc, .. }) => match self.textures.get(resource.object) {
                Some(t) => format!("tex{}", t.id),
                None => format!("file({}x{} format {})", desc[4], desc[6], desc[8]),
            },
            None => format!("nobody's {:#x}", resource.object),
        };
        // SAFETY: the caller's.
        unsafe {
            match self.views.read(record) {
                Some(Says::Constant { address, size }) => format!("{:#x}+{size:#x}", self.space.title_address(address)),
                Some(Says::Shader { resource, desc } | Says::Unordered { resource, desc }) => {
                    let words = desc.filter(|d| d[1] == 1 || self.textures.get(resource.object).is_none());
                    of(resource) + &words.map_or(String::new(), |d| format!("{d:x?}").replace(", ", ","))
                }
                Some(Says::Placed { resource, desc, .. }) => {
                    let address = u64::from(desc[10]) | u64::from(desc[11]) << 32;
                    let ours = || {
                        let object = self.textures.target_at(address).or_else(|| self.textures.copied_at(address))?;
                        self.textures.get(object).map(|t| format!("tex{}", t.id))
                    };
                    match ours().filter(|_| resource[0] != D3D12_RESOURCE_DIMENSION_BUFFER.0 as u32) {
                        Some(tex) => format!("{tex}@{address:#x}[{:x},{:x}]", desc[0], desc[1]),
                        None => format!("placed({}x{},f{},{address:#x})", resource[4], resource[6], desc[0]),
                    }
                }
                None => format!("nothing{:x?}", get::<[u32; 8]>(record as usize)).replace(", ", ","),
            }
        }
    }

    /// The engine ended a frame. What is given back by the number of frames goes on if it counts ([`super::ends`]).
    pub(crate) fn frame(&self) {
        super::card::look();
        if !self.ends.frame(Instant::now(), |when| self.lists.through(when)) {
            return;
        }
        self.rr.frame(self);
        self.programs.frame();
        self.pieces.frame();
        self.kept.frame();
        self.uploads.frame();
        self.space.frame();
        self.textures.frame();
        self.views.frame();
        self.rays.frame();
        // (What was given back has its memory for some frames more.)
        self.views.show_structures();
    }

    pub(crate) fn line(&self) -> String {
        let c = &self.counts;
        let n = |v: &AtomicU64| v.load(Relaxed);
        let mut whys: Vec<(String, u64)> = self.whys.lock().unwrap_or_else(|e| e.into_inner()).iter().map(|(k, v)| (k.clone(), *v)).collect();
        whys.sort_by_key(|(_, c)| std::cmp::Reverse(*c));
        whys.truncate(16);
        format!(
            "recorded: {} draws, {} dispatches ({} of both with arguments of the card's), {} clears ({} of a depth that is only tested: kept), {} copies in {} lists ({} with nothing in them); left out {} ({} of them because the engine has no pipeline for them yet) and {} by \
             their quad mask; {} tables of {} words, {} ready ones ({} copied); {} runs of views copied, {} kept, {} in place, {} copied before in the frame; {} entries of ready tables written; {} constants copied for a list ({} KiB); pieces: at most {} a frame, {} too \
             many; {whys:?}",
            n(&c.draws),
            n(&c.dispatches),
            n(&c.indirect),
            n(&c.clears),
            n(&c.kept),
            n(&c.copies),
            n(&c.lists),
            n(&c.wasted),
            n(&c.left_out),
            n(&c.not_made),
            n(&c.masked),
            n(&c.tables),
            n(&c.table_words),
            n(&c.ready),
            n(&c.ready_copied),
            n(&c.runs),
            n(&c.runs_kept),
            n(&c.runs_in_place),
            n(&c.runs_again),
            n(&c.ready_written),
            n(&c.beside),
            n(&c.beside_bytes) >> 10,
            n(&self.pieces.most),
            n(&self.pieces.over),
        ) + &format!(
            "; {} barriers with {} changes of layouts ({} at the beginning of a list, {} by a copy)",
            n(&c.barriers),
            n(&c.changes),
            n(&c.entered),
            n(&c.handed)
        ) + &format!("; {} draws of far windows, {} of them right behind a dispatch the engine did not have them wait for", n(&c.far_windows), n(&c.far_windows_unsaid))
            + &format!(
                "; mesh multidraw: {} batches ({} draws: {} indirect runs, {} packed runs, {} sequential); pinned raw hits: {}",
                n(&c.mesh_batches),
                n(&c.mesh_coalesced),
                n(&c.mesh_indirect_runs),
                n(&c.mesh_packed_runs),
                n(&c.mesh_sequential),
                n(&c.pinned_raw_hits),
            )
    }
}

/// `LARP_PC_RENDER_WINDOW_WAIT=0`: the lit windows of far buildings are drawn without waiting for what chose them, unless the engine says so. (They
/// flash then: the card may read the counts and places while they are written. The other renderer has this wait too: LARP_WINDOW_FENCE, by BUZZARDGTA
/// and Obuk0.)
fn far_windows_wait() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var("LARP_PC_RENDER_WINDOW_WAIT").map_or(true, |v| v.trim() != "0"))
}

/// What a draw draws.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Work {
    Vertices { count: u32, instances: u32, first: u32 },
    Indices { count: u32, instances: u32, first: u32, base: i32 },
    Groups { count: u32 },
    /// Arguments the card reads at a title address: of [`Work::Vertices`], [`Work::Indices`] or [`Work::Groups`] (0, 1, 3).
    Indirect { kind: usize, address: u64 },
}

/// Where a table's entry leads.
#[derive(Clone, Copy, Debug)]
struct Cell {
    /// The engine's record (0: nobody bound anything and the layout does not say what stands for it).
    record: u64,
    /// Its slot in our heap, or [`NONE`]: a view made for one draw that none was made for yet.
    slot: u32,
    /// The word with its short address, 0 where it has none (persistent records: ask their slot).
    short: u32,
    /// The card's address of its bytes (0: no bytes).
    va: u64,
    /// Whether `slot`, `short` and `va` are found out.
    known: bool,
}

const EMPTY: Cell = Cell { record: 0, slot: NULL, short: 0, va: 0, known: true };

/// One of the engine's tables as it is bound now.
#[derive(Default)]
struct Table {
    /// What it was made from: the layout and the ready table's address.
    layout: usize,
    ready: u64,
    dirty: bool,
    /// The slot of the first record of a ready table; [`NONE`]: the cells say what is in it.
    run: u32,
    cells: Vec<Cell>,
    /// A number no other content has (0: there is no table).
    stamp: u64,
    /// Number of entries already scanned with `bring()` for `all_slot_tables` under this table's current stamp.
    brought_all: u32,
    /// The special entries, raw shift mode and location of each set of words.
    words: Vec<(WordsKey, u64)>,
}

impl Table {
    /// A ready table names persistent slots directly. Follow the current
    /// slot each time, without fetching a record or its GPU address.
    #[inline]
    fn ready_slot(&self, entry: u32, of: impl FnOnce(u32) -> u32) -> Option<u32> {
        if self.run == NONE {
            return None;
        }
        let place = self.run.saturating_add(entry);
        if place >= TITLE {
            return Some(NULL);
        }
        let slot = of(place);
        (slot != NONE).then_some(slot)
    }
}

/// What one kind of root arguments is set to in the list.
struct Set {
    signature: usize,
    system: bool,
    values: [u64; 64],
    /// Parameters of `values` that were set for this signature.
    valid: u64,
    /// Parameters of `values` bound as `DATA_STATIC_WHILE_SET_AT_EXECUTE` root CBVs/SRVs
    /// (`Kind::Constants` and `Kind::Shader`, excluding `DATA_VOLATILE` `words_root`).
    static_ro_mask: u64,
    /// The signature builder emits the word blocks first, one per stage.
    /// Index by parameter. A length of u8::MAX means no block is bound.
    lengths: [u8; 2],
    words: [[u32; 64]; 2],
}

impl Default for Set {
    fn default() -> Self {
        Set {
            signature: 0,
            system: false,
            values: [0; 64],
            valid: 0,
            static_ro_mask: 0,
            lengths: [u8::MAX; 2],
            words: [[0; 64]; 2],
        }
    }
}

impl Set {
    /// Another root signature is set: nothing of its arguments is.
    fn anew(&mut self, signature: usize) {
        (self.signature, self.system, self.valid, self.static_ro_mask, self.lengths) = (signature, false, 0, 0, [u8::MAX; 2]);
    }

    /// Return true when the list already has this value for this signature.
    #[inline]
    fn has_value(&mut self, param: u32, value: u64) -> bool {
        let bit = 1u64 << param;
        if self.values[param as usize] == value && self.valid & bit != 0 {
            return true;
        }
        self.valid |= bit;
        self.values[param as usize] = value;
        false
    }

    /// Records `static_ro_mask` for `DATA_STATIC_WHILE_SET_AT_EXECUTE` root CBVs/SRVs and checks cached value.
    #[inline]
    fn has_kind(&mut self, param: u32, kind: Kind, value: u64) -> bool {
        if kind.is_static_ro() {
            self.static_ro_mask |= 1u64 << param;
        }
        self.has_value(param, value)
    }

    /// Invalidates only `DATA_STATIC_WHILE_SET_AT_EXECUTE` root CBVs/SRVs after a memory barrier,
    /// leaving `DATA_VOLATILE` descriptor tables (`Kind::Views`), samplers, root UAVs (`Kind::Unordered`),
    /// and `words_root` (`Kind::VolatileShader`) valid.
    #[inline]
    fn invalidate_static_ro(&mut self) {
        self.valid &= !self.static_ro_mask;
    }

    /// Read-only check: whether the list already has `value` bound at `param`.
    #[inline]
    fn matches_value(&self, param: u32, value: u64) -> bool {
        if param >= 64 {
            return false;
        }
        let bit = 1u64 << param;
        self.valid & bit != 0 && self.values[param as usize] == value
    }

    /// Read-only check: whether inline root constants at `param` already match `words`.
    #[inline]
    fn matches_words(&self, param: u32, words: &[u32]) -> bool {
        let Some(&len) = self.lengths.get(param as usize) else { return false };
        usize::from(len) == words.len() && self.words[param as usize][..words.len()] == *words
    }

    /// Invalidates all graphics root parameters dirtied by a root-modifying `ExecuteIndirect`.
    /// Per D3D12 spec, modified root parameters become undefined after `ExecuteIndirect`.
    #[inline]
    fn invalidate_mask(&mut self, mask: DirtyRootMask) {
        self.valid &= !mask.bits();
        for param in mask.slots() {
            if let Some(len) = self.lengths.get_mut(param as usize) {
                *len = u8::MAX;
            }
        }
    }

    /// The inline constants already match if both length and contents are equal.
    #[inline]
    fn has(&mut self, param: u32, words: &[u32]) -> bool {
        let n = param as usize;
        let Some(len) = self.lengths.get_mut(n) else { return false };
        let kept = &mut self.words[n][..words.len()];
        if usize::from(*len) == words.len() && *kept == *words {
            return true;
        }
        *len = words.len() as u8;
        kept.copy_from_slice(words);
        false
    }
}

#[derive(Clone, Copy)]
enum Kind {
    Constants,
    Shader,
    /// Root SRV marked `DATA_VOLATILE` (`plan.words_root`, `t245, space1`).
    VolatileShader,
    Unordered,
    Views,
}

impl Kind {
    #[inline]
    fn is_static_ro(self) -> bool {
        matches!(self, Kind::Constants | Kind::Shader)
    }
}

/// The fixed state the list has.
#[derive(Default, PartialEq, Clone, Copy)]
struct Fixed {
    viewport: Option<[u32; 6]>,
    scissor: Option<[i32; 4]>,
    blend: Option<[u32; 4]>,
    stencil: Option<u32>,
    bounds: Option<[u32; 2]>,
    topology: Option<i32>,
    index: Option<(u64, u32, bool)>,
}

/// A table's stamp identifies its contents. Its root slot can change independently.
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
struct RunKey {
    run: usize,
    stamps: [u64; 4],
    slots: u64,
}

impl RunKey {
    fn new(run: &Run, stamps: [u64; 4], roots: &Roots) -> Self {
        // Four disjoint lanes. Keep an absent table distinct from every u8 slot.
        let slots = roots.tables.iter().enumerate().fold(0, |all, (i, &(layout, slot))| {
            all | (if layout == 0 { 256 } else { u64::from(slot) }) << (16 * i)
        });
        Self { run: std::ptr::from_ref(run) as usize, stamps, slots }
    }

    /// Recorder::table gives each rebuilt table a new serial. Ready tables can return.
    fn expired(&self, next: &Self) -> bool {
        self.run == next.run && self.stamps.iter().zip(next.stamps).any(|(&a, b)| a != b && a & BUILT_TABLE != 0)
    }
}

const BUILT_TABLE: u64 = 2 << 40;

/// Index the first run at each of the first 32 parameters directly. Higher parameters,
/// other runs and returning bindings share the list map so they can reuse copies.
#[derive(Default)]
struct Runs {
    direct: [Option<(RunKey, (u32, u32))>; 32],
    other: Map<RunKey, (u32, u32)>,
}

impl Runs {
    #[inline]
    fn get(&self, param: u32, key: &RunKey) -> Option<&(u32, u32)> {
        if let Some(Some((prev, value))) = self.direct.get(param as usize)
            && prev == key
        {
            return Some(value);
        }
        self.other.get(key)
    }

    #[inline]
    fn remember(&mut self, param: u32, key: RunKey, value: (u32, u32)) {
        if let Some(entry) = self.direct.get_mut(param as usize)
            && entry.as_ref().is_none_or(|(prev, _)| prev.expired(&key))
        {
            *entry = Some((key, value));
        } else {
            self.other.insert(key, value);
        }
    }

    fn clear(&mut self) {
        self.direct.fill(None);
        self.other.clear();
    }
}

/// A frame's copied views. Keep short keys inline. Include the length because slot zero is valid.
#[derive(Default)]
struct CopiedRuns {
    short: Map<(u8, [u32; 4]), u32>,
    long: Map<Box<[u32]>, u32>,
}

impl CopiedRuns {
    #[inline]
    fn key(slots: &[u32]) -> Option<(u8, [u32; 4])> {
        match *slots {
            [a, b] => Some((2, [a, b, 0, 0])),
            [a, b, c] => Some((3, [a, b, c, 0])),
            [a, b, c, d] => Some((4, [a, b, c, d])),
            _ => None,
        }
    }

    #[inline]
    fn get(&self, slots: &[u32]) -> Option<&u32> {
        match Self::key(slots) {
            Some(key) => self.short.get(&key),
            None => self.long.get(slots),
        }
    }

    #[inline]
    fn insert(&mut self, slots: &[u32], first: u32) {
        match Self::key(slots) {
            Some(key) => self.short.insert(key, first),
            None => self.long.insert(slots.into(), first),
        };
    }

    fn clear(&mut self) {
        self.short.clear();
        self.long.clear();
    }
}

/// See the module.
pub(crate) struct Recorder {
    r: Arc<Renderer>,
    ctx: usize,
    /// The engine's block of the context's queue.
    block: usize,
    compute_queue: bool,
    open: Option<Open>,
    /// The engine's list that has ours run.
    token: usize,
    /// Our list's number and the calls written down of it ([`listing`]).
    number: u64,
    calls: u32,
    inbox: Arc<Inbox>,
    said: Vec<Said>,
    /// Something was recorded that is worth running.
    worked: bool,
    pub(crate) tracker: Tracker,
    tally: Tally,
    /// Graphics, compute.
    sets: [Set; 2],
    tables: [[Table; 4]; 2],
    stamps: u64,
    fixed: Fixed,
    vertices: Vec<D3D12_VERTEX_BUFFER_VIEW>,
    /// Raw IB inputs `(object, raw_address, count, stride)` deduped before `reach()` / `space.va()`.
    last_index: Option<(usize, u64, u32, u32)>,
    /// Raw VB inputs `(object, place, raw_address, bytes)` per compacted slot deduped before `reach()` / `space.va()`.
    last_vertex: [Option<(usize, u64, u64, u64)>; 16],
    /// Per-list 16-entry FIFO of `(address, len, va)` already verified backed in a single stable window.
    reached: [(u64, u64, u64); 16],
    reached_next: usize,
    state: usize,
    targets: Targets,
    /// The targets bound in the list are the context's (views and depth's sampled byte).
    targets_of: Option<([usize; 9], u32)>,
    bound: Vec<Bound>,
    /// Thread-local 64-entry L1 texture cache validated against `Textures::generation`. Cleared in `segment()`.
    recent_textures: RecentTextures,
    /// The engine's pipeline record of the last draw, thread-local 64-entry L1 program cache,
    /// and the active `(object, shard, slot)` entry in `recent`.
    object: usize,
    recent: Recent,
    program: Option<(usize, u8, u8)>,
    runs: Runs,
    word_scratch: Vec<u32>,
    /// The runs of views copied in a frame, by the slots they were copied from: most draws with other tables show the same ones.
    copies: CopiedRuns,
    /// Frame-scoped cache of non-persistent stable buffer views: `records::Words -> (ring_slot, va, short)`.
    transient_buffers: Map<Words, (u32, u64, u32)>,
    transient_frame: u64,
    transient_went: u64,
    /// How often textures went from under the views so far ([`Views::let_go_of`]): copies from before that may show one.
    went: u64,
    /// The frame in which the piece and the block of the ring were taken.
    frame: u64,
    /// Constants copied for this list, by the title's address and size: their places in the tables' buffer.
    beside: Map<(u64, u32), (u64, u64)>,
    /// Queries that have begun in this list.
    asking: Vec<Asking>,
    /// Deferred Native Mesh MultiDraw batch waiting to be emitted as one `ExecuteIndirect`.
    pending_mesh: PendingMesh,
    /// Deduped per-list keep-alive objects (e.g. packed `ID3D12CommandSignature`s) moved to `Open::keep_alive` in `end()`.
    list_keep_alive: Vec<Arc<dyn Send + Sync>>,
    list_keep_alive_ptrs: Vec<usize>,
    /// Our piece of the tables' buffer and our block of the ring, and what is used of them.
    piece: (u64, u64),
    ring: (u64, u32),
    /// What builds of structures work in.
    bench: Option<structures::Bench>,
}

/// Active batching mode for consecutive mesh draws sharing identical PSO, root signature,
/// render targets, fixed state, and zero intervening barriers.
enum PendingMeshKind {
    Empty,
    Indirect {
        buffer_raw: usize,
        buffer: ID3D12Resource,
        base_offset: u64,
        room: u64,
        stride: u32,
        count: u32,
    },
    Direct {
        signature: ID3D12RootSignature,
        plan: Arc<Plan>,
        packed_key: Option<PackedKey>,
    },
}

struct PendingMesh {
    state_raw: usize,
    sig_raw: usize,
    kind: PendingMeshKind,
    /// DispatchMesh `ThreadGroupCountX` per item (`Y = 1, Z = 1`). Capacity reused across batches.
    groups_x: Vec<u32>,
    /// Flat per-item packed root payload dwords for `PendingMeshKind::Direct`. Capacity reused.
    payload_words: Vec<u32>,
    /// Scratch buffer for 1 -> 2 arg interleaving upgrades. Capacity reused.
    upgrade_scratch: Vec<u32>,
    /// Cached `WordsAt::View` uploads within the current batch `(param, len, words, va)`.
    view_words: [(u32, u8, [u32; 64], u64); 2],
    view_word_count: usize,
}

impl Default for PendingMesh {
    fn default() -> Self {
        Self {
            state_raw: 0,
            sig_raw: 0,
            kind: PendingMeshKind::Empty,
            groups_x: Vec::new(),
            payload_words: Vec::new(),
            upgrade_scratch: Vec::new(),
            view_words: [(0, 0, [0; 64], 0); 2],
            view_word_count: 0,
        }
    }
}

impl PendingMesh {
    #[inline]
    fn is_active(&self) -> bool {
        !matches!(self.kind, PendingMeshKind::Empty)
    }

    fn record_view_words(&mut self, param: u32, words: &[u32], va: u64) {
        for i in 0..self.view_word_count {
            if self.view_words[i].0 == param {
                let len = words.len().min(64);
                self.view_words[i].1 = len as u8;
                self.view_words[i].2[..len].copy_from_slice(&words[..len]);
                self.view_words[i].3 = va;
                return;
            }
        }
        if self.view_word_count < self.view_words.len() {
            let i = self.view_word_count;
            let len = words.len().min(64);
            self.view_words[i].0 = param;
            self.view_words[i].1 = len as u8;
            self.view_words[i].2[..len].copy_from_slice(&words[..len]);
            self.view_words[i].3 = va;
            self.view_word_count += 1;
        }
    }

    #[inline]
    fn find_view_words(&self, param: u32, words: &[u32]) -> Option<u64> {
        for i in 0..self.view_word_count {
            let (p, len, buf, va) = &self.view_words[i];
            if *p == param && usize::from(*len) == words.len() && buf[..words.len()] == *words {
                return Some(*va);
            }
        }
        None
    }
}

/// Stack-allocated staged graphics roots evaluated for a candidate batched mesh draw
/// before mutating the command list or deciding whether to coalesce or flush.
struct StagedRoots {
    values: [(u32, Kind, u64); 64],
    value_count: usize,
    consts: [(u32, u8, [u32; 64]); 2],
    const_count: usize,
    view_words: [(u32, u8, [u32; 64], u64); 2],
    view_word_count: usize,
    overflow: bool,
}

impl Default for StagedRoots {
    fn default() -> Self {
        Self {
            values: [(0, Kind::Views, 0); 64],
            value_count: 0,
            consts: [(0, 0, [0; 64]); 2],
            const_count: 0,
            view_words: [(0, 0, [0; 64], 0); 2],
            view_word_count: 0,
            overflow: false,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum StagedDiff {
    None,
    Packed([PackedArg; 2], usize),
    Incompatible,
}

impl StagedRoots {
    #[inline]
    fn push_value(&mut self, param: u32, kind: Kind, value: u64) {
        if self.value_count < self.values.len() {
            self.values[self.value_count] = (param, kind, value);
            self.value_count += 1;
        } else {
            self.overflow = true;
        }
    }

    #[inline]
    fn push_consts(&mut self, param: u32, words: &[u32]) {
        if self.const_count < self.consts.len() {
            let len = words.len().min(64);
            let i = self.const_count;
            self.consts[i].0 = param;
            self.consts[i].1 = len as u8;
            self.consts[i].2[..len].copy_from_slice(&words[..len]);
            self.const_count += 1;
        } else {
            self.overflow = true;
        }
    }

    #[inline]
    fn push_view_words(&mut self, param: u32, words: &[u32], va: u64) {
        if self.view_word_count < self.view_words.len() {
            let len = words.len().min(64);
            let i = self.view_word_count;
            self.view_words[i].0 = param;
            self.view_words[i].1 = len as u8;
            self.view_words[i].2[..len].copy_from_slice(&words[..len]);
            self.view_words[i].3 = va;
            self.view_word_count += 1;
        }
    }

    /// Computes how `self` differs from the baseline command-list roots `baseline`.
    fn diff_against(&self, baseline: &Set) -> StagedDiff {
        if self.overflow {
            return StagedDiff::Incompatible;
        }
        let mut changed = [PackedArg::Cbv { param: 0 }; 2];
        let mut count = 0usize;
        let mut push_diff = |arg: PackedArg| -> bool {
            if count >= 2 {
                return false;
            }
            if count == 1 && changed[0].param() == arg.param() {
                return false;
            }
            changed[count] = arg;
            count += 1;
            true
        };
        for &(param, kind, value) in &self.values[..self.value_count] {
            if baseline.matches_value(param, value) {
                continue;
            }
            let arg = match kind {
                Kind::Constants if value.is_multiple_of(256) => PackedArg::Cbv { param },
                Kind::Shader if value.is_multiple_of(4) => PackedArg::Srv { param },
                _ => return StagedDiff::Incompatible,
            };
            if !push_diff(arg) {
                return StagedDiff::Incompatible;
            }
        }
        for i in 0..self.const_count {
            let (param, len, buf) = &self.consts[i];
            let (param, len) = (*param, *len);
            let words = &buf[..usize::from(len)];
            if baseline.matches_words(param, words) {
                continue;
            }
            if (param as usize) >= baseline.lengths.len()
                || words.is_empty()
                || words.len() > MAX_PACKED_DWORDS
                || usize::from(baseline.lengths[param as usize]) != words.len()
            {
                return StagedDiff::Incompatible;
            }
            if !push_diff(PackedArg::Constants { param, count: words.len() as u32 }) {
                return StagedDiff::Incompatible;
            }
        }
        if count == 0 {
            StagedDiff::None
        } else {
            StagedDiff::Packed(changed, count)
        }
    }

    fn has_arg(&self, arg: PackedArg) -> bool {
        match arg {
            PackedArg::Cbv { param } | PackedArg::Srv { param } => {
                self.values[..self.value_count].iter().any(|&(p, _, _)| p == param)
            }
            PackedArg::Constants { param, count } => {
                self.consts[..self.const_count].iter().any(|&(p, len, _)| p == param && u32::from(len) == count)
            }
        }
    }

    fn append_arg(&self, arg: PackedArg, out: &mut Vec<u32>) -> bool {
        match arg {
            PackedArg::Cbv { param } | PackedArg::Srv { param } => {
                let Some(&(_, _, va)) = self.values[..self.value_count].iter().find(|&&(p, _, _)| p == param) else {
                    return false;
                };
                out.push(va as u32);
                out.push((va >> 32) as u32);
                true
            }
            PackedArg::Constants { param, count } => {
                let Some((_, len, buf)) = self.consts[..self.const_count].iter().find(|&&(p, len, _)| p == param && u32::from(len) == count) else {
                    return false;
                };
                out.extend_from_slice(&buf[..usize::from(*len)]);
                true
            }
        }
    }
}

/// Extracts the baseline dwords for `arg` from `baseline` into `dst`, returning the filled length.
fn baseline_arg_words(baseline: &Set, arg: PackedArg, dst: &mut [u32; MAX_PACKED_DWORDS]) -> Option<usize> {
    match arg {
        PackedArg::Cbv { param } | PackedArg::Srv { param } => {
            if param >= 64 || baseline.valid & (1u64 << param) == 0 {
                return None;
            }
            let va = baseline.values[param as usize];
            dst[0] = va as u32;
            dst[1] = (va >> 32) as u32;
            Some(2)
        }
        PackedArg::Constants { param, count } => {
            let idx = param as usize;
            let n = count as usize;
            if idx >= baseline.lengths.len() || usize::from(baseline.lengths[idx]) != n || n > MAX_PACKED_DWORDS {
                return None;
            }
            dst[..n].copy_from_slice(&baseline.words[idx][..n]);
            Some(n)
        }
    }
}

/// Upgrades `payload_words` for `item_count` already-queued draws from `old_key` to `new_key`
/// using baseline values from `baseline`. Leaves `payload_words` untouched if baseline data is unavailable.
fn upgrade_direct_payload(
    baseline: &Set,
    item_count: usize,
    old_key: Option<PackedKey>,
    new_key: PackedKey,
    payload_words: &mut Vec<u32>,
    upgrade_scratch: &mut Vec<u32>,
) -> bool {
    if old_key == Some(new_key) {
        return true;
    }
    match old_key {
        None => {
            let mut b0 = [0u32; MAX_PACKED_DWORDS];
            let mut b1 = [0u32; MAX_PACKED_DWORDS];
            let Some(n0) = baseline_arg_words(baseline, new_key.first, &mut b0) else {
                return false;
            };
            let n1 = match new_key.second {
                Some(s) => match baseline_arg_words(baseline, s, &mut b1) {
                    Some(n) => n,
                    None => return false,
                },
                None => 0,
            };
            payload_words.clear();
            payload_words.reserve(item_count * (n0 + n1));
            for _ in 0..item_count {
                payload_words.extend_from_slice(&b0[..n0]);
                if n1 != 0 {
                    payload_words.extend_from_slice(&b1[..n1]);
                }
            }
            true
        }
        Some(old) => {
            // Upgrading an active key can only add a second argument to a 1-arg key.
            if old.second.is_some() || new_key.second.is_none() {
                return false;
            }
            let old_first = old.first;
            let (old_is_first, added) = if new_key.first == old_first {
                (true, new_key.second.expect("checked above"))
            } else if new_key.second == Some(old_first) {
                (false, new_key.first)
            } else {
                return false;
            };
            let mut b_added = [0u32; MAX_PACKED_DWORDS];
            let Some(n_added) = baseline_arg_words(baseline, added, &mut b_added) else {
                return false;
            };
            let old_w = old_first.dwords() as usize;
            debug_assert_eq!(payload_words.len(), item_count * old_w);
            upgrade_scratch.clear();
            upgrade_scratch.reserve(item_count * (old_w + n_added));
            for i in 0..item_count {
                let old_slice = &payload_words[i * old_w..(i + 1) * old_w];
                if old_is_first {
                    upgrade_scratch.extend_from_slice(old_slice);
                    upgrade_scratch.extend_from_slice(&b_added[..n_added]);
                } else {
                    upgrade_scratch.extend_from_slice(&b_added[..n_added]);
                    upgrade_scratch.extend_from_slice(old_slice);
                }
            }
            std::mem::swap(payload_words, upgrade_scratch);
            true
        }
    }
}

/// Whether a mesh pipeline binds explicit UAVs or RT acceleration structures.
/// Unlike `Plan::may_write_uav()` (which conservatively returns true for read-only bindless
/// `t252`/`t245` shaders to protect end-of-list barriers), standard bindless mesh pipelines
/// without explicit UAVs/structures batch safely via `ExecuteIndirect` while still marking
/// `self.tracker.drew_uav()` when `may_write_uav()` is true.
#[inline]
fn has_explicit_uav_or_structures(plan: &Plan) -> bool {
    plan.stages.iter().any(|s| {
        !s.uavs.is_empty()
            || !s.root_uavs.is_empty()
            || !s.structures.is_empty()
            || s.pool.is_some()
            || s.rt_counts.is_some()
    })
}

/// Reads a `T` of the context.
macro_rules! ctx {
    ($s:expr, $at:expr) => {
        peek($s.ctx + $at)
    };
    ($s:expr, $at:expr, $t:ty) => {
        peek::<$t>($s.ctx + $at)
    };
}

/// See [`ctx`].
#[inline(always)]
fn peek<T: Copy>(place: usize) -> T {
    // SAFETY: a place in the context, whose thread we are on (every caller's promise).
    unsafe { get(place) }
}

#[path = "transfer.rs"]
mod transfer;
use transfer::{Asking, Queries, Uploads};
#[path = "structures.rs"]
mod structures;

impl Recorder {
    /// `compute_queue`: the context records for a compute queue.
    pub(crate) fn new(r: Arc<Renderer>, ctx: usize, compute_queue: bool, inbox: Arc<Inbox>) -> Result<Recorder, String> {
        Ok(Recorder {
            targets: Targets::new(&r.device)?,
            r,
            ctx,
            block: ctx + if compute_queue { engine::COMPUTE_BLOCK } else { engine::GRAPHICS_BLOCK },
            compute_queue,
            open: None,
            token: 0,
            number: 0,
            calls: 0,
            inbox,
            said: Vec::new(),
            worked: false,
            tracker: Tracker::new(compute_queue),
            tally: Tally::default(),
            sets: Default::default(),
            tables: Default::default(),
            stamps: 0,
            fixed: Fixed::default(),
            vertices: Vec::new(),
            last_index: None,
            last_vertex: [None; 16],
            reached: [(0, 0, 0); 16],
            reached_next: 0,
            state: 0,
            targets_of: None,
            bound: Vec::new(),
            recent_textures: RecentTextures::default(),
            object: 0,
            recent: Recent::default(),
            program: None,
            runs: Runs::default(),
            word_scratch: Vec::new(),
            copies: CopiedRuns::default(),
            transient_buffers: Map::default(),
            transient_frame: 0,
            transient_went: 0,
            went: 0,
            frame: 0,
            beside: Map::default(),
            asking: Vec::new(),
            pending_mesh: PendingMesh::default(),
            list_keep_alive: Vec::new(),
            list_keep_alive_ptrs: Vec::new(),
            piece: (0, PIECE),
            ring: (0, BLOCK),
            bench: None,
        })
    }

    pub(crate) fn renderer(&self) -> Arc<Renderer> {
        self.r.clone()
    }

    /// The same for the time of a call, without another count of it: all threads that record would change that count, in one line of the
    /// processor's cache, dozens of times a draw.
    #[inline(always)]
    pub(super) fn shared<'a>(&self) -> &'a Renderer {
        // SAFETY: `self.r` is there until the recorder is gone and never becomes another; nobody keeps this longer than the call it is asked in.
        unsafe { &*Arc::as_ptr(&self.r) }
    }

    /// The work recorded from here on is of this kind ([`clock`], [`crash`]).
    #[inline]
    pub(super) fn mark(&mut self, kind: u64, name: impl Fn() -> String) {
        self.flush_mesh_batch();
        self.crumb(&name);
        if let Some(clock) = clock::running()
            && let Some(open) = &mut self.open
        {
            clock.mark(open, kind, name);
        }
    }

    /// Retains a packed command signature on the open command list (deduped by pointer per list)
    /// so `Pair::keep_alive` keeps it alive until the submitted GPU batch completes.
    fn keep_alive_sig(&mut self, sig: &Arc<PackedCommandSignature>) {
        let ptr = Arc::as_ptr(sig) as usize;
        if !self.list_keep_alive_ptrs.contains(&ptr) {
            self.list_keep_alive_ptrs.push(ptr);
            self.list_keep_alive.push(sig.clone());
        }
    }

    /// Flushes any pending batched mesh draws before recording an engine cache-flush memory barrier.
    #[inline]
    pub(crate) fn caches_flushed(&mut self) {
        self.flush_mesh_batch();
        self.tracker.memory();
    }

    /// Says of what comes next what it is, for when the card stops at it ([`crash`]).
    #[inline]
    pub(super) fn crumb(&mut self, name: impl Fn() -> String) {
        if crash::on()
            && let Some(open) = &mut self.open
        {
            crash::mark(open, name());
        }
    }

    /// Gives in what was counted here.
    pub(super) fn tell(&mut self) {
        let c = std::mem::take(&mut self.tracker.counts);
        self.tally.barriers += c.emitted;
        self.tally.changes += c.textures;
        self.tally.entered += c.entered;
        self.tally.handed += c.handed;
        self.r.counts.take(&mut self.tally);
    }

    fn put<T>(&self, at: usize, value: T) {
        // SAFETY: a place in the context, whose thread we are on (every caller's promise).
        unsafe { ((self.ctx + at) as *mut T).write(value) }
    }

    /// Where the arguments of an indirect draw or dispatch lie: `offset` bytes into a buffer of the engine's.
    ///
    /// # Safety
    /// `buffer` is a buffer object of the engine's, alive for the call.
    pub(crate) unsafe fn arguments_in(&self, buffer: usize, offset: u32) -> u64 {
        // SAFETY: the caller's.
        unsafe { (self.r.engine.address_of)(buffer) + transfer::within(buffer) + u64::from(offset) }
    }

    /// Take an owned handle only when the caller needs it across recorder mutations.
    fn list(&self) -> ID3D12GraphicsCommandList7 {
        #[cfg(test)]
        tests::LIST_CLONES.with(|n| n.set(n.get() + 1));
        commands(&self.open).clone()
    }

    /// Opens a list of ours: the next thing the engine's list has its queue do ([`super::submit::Order`]). `false`: there is none to be had.
    /// Flushes any deferred mesh multidraw batch so non-draw commands (`clear`, `copy`, `dispatch`,
    /// queries, RTAS builds) always execute strictly after preceding draws.
    ///
    /// # Safety
    /// This and every other `unsafe` function here: the recorder's context is one of the engine's, and this is the thread that records
    /// into it.
    pub(crate) unsafe fn begin(&mut self) -> bool {
        self.flush_mesh_batch();
        // SAFETY: the caller's.
        unsafe { self.begin_open() }
    }

    /// Opens or reuses the current command list without flushing an active mesh batch unless
    /// the engine rotated its underlying list token.
    ///
    /// # Safety
    /// As [`Self::begin`].
    unsafe fn begin_open(&mut self) -> bool {
        let r = self.shared();
        let list = self.block + block::LIST;
        let take = if self.compute_queue { r.engine.take_async } else { r.engine.take };
        // SAFETY: the caller's; the engine's own functions for a block of a context of its.
        unsafe {
            let token = get::<usize>(list);
            if self.open.is_some() {
                if token == self.token {
                    return true;
                }
                // (The engine closed its list without telling us: a way out we do not know.)
                r.why("a list of the engine's went before ours was ended");
                self.end();
            }
            if get::<usize>(list) == 0 {
                take(self.block);
            }
            self.token = get::<usize>(list);
        }
        if self.token == 0 {
            r.why("no list of the engine's to run ours in front of");
            return false;
        }
        match r.lists.open(self.compute_queue) {
            Ok(mut open) => {
                self.number = listing::number();
                open.name = self.number;
                // SAFETY: a fresh list of ours; heaps that live as long as we do.
                unsafe { open.list.SetDescriptorHeaps(&r.views.heaps()) };
                self.open = Some(open);
            }
            Err(why) => {
                r.why(&why);
                return false;
            }
        }
        self.worked = false;
        self.calls = 0;
        self.list_keep_alive.clear();
        self.list_keep_alive_ptrs.clear();
        for set in &mut self.sets {
            set.anew(0);
        }
        self.fixed = Fixed::default();
        self.vertices.clear();
        self.last_index = None;
        self.last_vertex = [None; 16];
        self.reached = [(0, 0, 0); 16];
        self.reached_next = 0;
        self.state = 0;
        self.targets_of = None;
        self.runs.clear();
        self.beside.clear();
        // What is left of a piece or a block goes with its frame: some frames on it is another recorder's. (Each of the engine's: a copy shows what a
        // view was then.)
        let frame = r.ends.all();
        if self.frame != frame {
            (self.frame, self.piece.1, self.ring.1) = (frame, PIECE, BLOCK);
            self.copies.clear();
            self.trim_idle_bench(frame);
        }
        let views_went = r.views.went();
        if std::mem::replace(&mut self.went, views_went) != self.went {
            self.copies.clear();
        }
        if frame != self.transient_frame || views_went != self.transient_went {
            self.transient_buffers.clear();
            self.transient_frame = frame;
            self.transient_went = views_went;
        }
        self.tables.iter_mut().flatten().for_each(|t| t.dirty = true);
        self.tracker.enter();
        true
    }

    /// Our list ends here, if one is open: it runs in front of the engine's list it was begun for.
    pub(crate) fn end(&mut self) {
        self.flush_mesh_batch();
        let Some(mut open) = self.open.take() else { return };
        if !self.list_keep_alive.is_empty() {
            let kept = std::mem::take(&mut self.list_keep_alive);
            self.list_keep_alive_ptrs.clear();
            if self.worked {
                open.keep_alive(Arc::new(kept));
            }
        }
        let r = self.shared();
        self.end_queries(&open.list);
        let read = self.tracker.leave();
        r.views.settle();
        if self.worked {
            if let Some(clock) = clock::running() {
                clock.mark(&mut open, clock::HOME, || "back to the layouts between lists".into());
            }
            self.tracker.emit_for(&open.list, self.compute_queue);
            if self.compute_queue {
                // (The frame's end is on the other queue, which this one need not have come to by then.)
                read.iter().for_each(|t| self.put_in_place(&open.list, t));
            } else {
                r.textures.wrote(read);
            }
            if listing::on() {
                // SAFETY: the list's end; everything went home.
                unsafe { listing::left(self.number, &open.list, &r.device, self.tracker.seen()) };
            }
            if let Some(clock) = clock::there() {
                clock.close(&mut open);
            }
            // SAFETY: a list of ours, recorded on this thread.
            if let Err(e) = unsafe { open.list.Close() } {
                r.why(&format!("a list that does not close: {e}"));
                r.lists.waste(open);
                return;
            }
            self.tally.lists += 1;
            crash::sent(&mut open);
            r.lists.send(open, self.token);
        } else {
            self.tracker.forget();
            self.tally.wasted += 1;
            // SAFETY: as above.
            let _ = unsafe { open.list.Close() };
            r.lists.waste(open);
        }
        self.tell();
    }

    /// Records something of our own in a list by itself, with textures of ours at home for it. `false`: there is no list to be had.
    ///
    /// # Safety
    /// See [`Self::begin`].
    pub(crate) unsafe fn aside(&mut self, textures: &[Arc<Tex>], f: impl FnOnce(&ID3D12GraphicsCommandList7)) -> bool {
        // SAFETY: the caller's.
        unsafe { self.aside_with(textures, |_, list| f(list)) }
    }

    unsafe fn aside_with(&mut self, textures: &[Arc<Tex>], f: impl FnOnce(&mut Self, &ID3D12GraphicsCommandList7)) -> bool {
        self.end();
        // SAFETY: the caller's.
        if !unsafe { self.begin() } {
            return false;
        }
        textures.iter().for_each(|t| self.tracker.visit(t, Range::whole(t)));
        self.mark(clock::ASIDE, || "lists of our own".into());
        let list = self.list();
        self.tracker.emit_for(&list, self.compute_queue);
        f(self, &list);
        textures.iter().for_each(|t| self.tracker.after_visit(t, Range::whole(t)));
        self.tracker.memory();
        self.worked = true;
        self.end();
        true
    }

    /// The engine has an upscaler called: `f` records one of ours, in a list by itself, whose number this says. `objects`: colour, depth, motion,
    /// exposure, reactive mask, transparency mask, output.
    ///
    /// # Safety
    /// See [`Self::begin`].
    pub(super) unsafe fn upscale(&mut self, objects: [usize; 7], rr: Option<super::rr::Request>, f: impl FnOnce(&ID3D12GraphicsCommandList7, &mut super::dlss::Given)) -> Result<u64, String> {
        // (What the engine said of these textures until now.)
        // SAFETY: the caller's, as below.
        unsafe { self.barriers() };
        let r = self.shared();
        let [color, depth, motion, exposure, reactive, transparency, output] = objects;
        let there = |object: usize, name: &str| r.texture(object, true).ok_or_else(|| format!("the {name} is no texture of ours ({object:#x})"));
        let (color, depth, motion, output) = (there(color, "colour")?, there(depth, "depth")?, there(motion, "motion")?, there(output, "output")?);
        // Optional inputs can refer to title objects with no resident host texture.
        let optional = |id| if id == 0 { None } else { r.texture(id, true) };
        let exposure = optional(exposure);
        let reactive = optional(reactive);
        let transparency = optional(transparency);
        if output.flags & D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS.0 as u32 == 0 {
            return Err("shaders cannot write the output".into());
        }
        self.tracker.wrote(&output);
        let mut all: Vec<_> = [&color, &depth, &motion, &output].into_iter().chain(&exposure).chain(&reactive).chain(&transparency).cloned().collect();
        let sources = rr.and_then(|request| r.rr.sources(&r.textures, request, r.ends.all(), &color, &output));
        if let Some(inputs) = &sources {
            for tex in &inputs.textures {
                if !all.iter().any(|t| t.id == tex.id) { all.push(tex.clone()); }
            }
        }
        let mut given = super::dlss::Given {
            guides: None, scene: None,
            keep: None,
            copies: None,
            reactive: reactive.as_ref().map(|t| &t.resource),
            transparency: transparency.as_ref().map(|t| &t.resource),
            device: &r.device, sharpen: None,
            color: &color.resource,
            depth: &depth.resource,
            motion: &motion.resource,
            exposure: exposure.as_ref().map(|t| &t.resource),
            output: &output.resource,
        };
        let record = |rec: &mut Self, list: &ID3D12GraphicsCommandList7| {
            if let Some(inputs) = &sources {
                let first = rec.ring_slots(super::rr::DESCRIPTORS);
                given.guides = r.rr.convert(r, list, first, inputs, &color).inspect_err(|why| r.why(why)).ok();
            }
            super::layouts::to_write(list, &output, true);
            f(list, &mut given);
            let open = rec.open.as_mut().expect("a list is open");
            // The copy may be discarded before present, even on a failed upscale.
            open.scene = given.scene;
            open.sharpen = given.sharpen;
            if let Some(flight) = &open.sharpen {
                flight.record(list);
            }
            open.keep_alive(Arc::new((given.keep, given.copies, given.guides)));
            super::layouts::to_write(list, &output, false);
        };
        // SAFETY: the caller's.
        if unsafe { self.aside_with(&all, record) } { Ok(self.number) } else { Err("there is no list for it".into()) }
    }

    /// The engine's segment ended: what it said of textures is said anew.
    pub(crate) fn segment(&mut self) {
        self.end();
        self.tracker.segment();
        // (Between two segments a recorder keeps no texture alive.)
        self.bound.clear();
        self.recent_textures.clear();
        if self.transient_buffers.capacity() > 8192 {
            self.transient_buffers = Map::default();
        } else {
            self.transient_buffers.clear();
        }
        self.program = None;
        self.object = 0;
    }

    /// The bits raised for a draw or dispatch, after the passes that want to be called were; and those before that.
    ///
    /// The graphics context keeps two sets, one for its draws and one for its dispatches: what is raised counts for both, and each takes its
    /// own away. A compute queue's context has the raised bits alone.
    unsafe fn raised(&mut self, pipe: Pipe) -> (u64, u64) {
        const SETS: [(usize, u64); 2] = [(at::DRAW_BITS, engine::DRAW_MASK), (at::DISPATCH_BITS, engine::DISPATCH_MASK)];
        let pending: u64 = ctx!(self, at::PENDING);
        let own = usize::from(pipe == Pipe::Compute);
        let before = if pipe == Pipe::Async {
            pending
        } else {
            SETS.iter().for_each(|&(place, mask)| self.put(place, ctx!(self, place, u64) | pending & mask));
            self.put(at::PENDING, 0u64);
            ctx!(self, SETS[own].0)
        };
        let callback: usize = ctx!(self, at::CALLBACK);
        if before & engine::CALL_BACK != 0 && callback != 0 {
            let status: usize = ctx!(self, at::STATUS);
            // SAFETY: the context's status word, which the engine changes with locked instructions too; its callback, as it calls it.
            unsafe {
                let status = &*(status as *const std::sync::atomic::AtomicU32);
                status.fetch_add(0x400_0000, Relaxed);
                std::mem::transmute::<usize, extern "system" fn(usize, u64, usize)>(callback)(self.ctx, before, ctx!(self, at::CALLBACK_DATA));
                status.fetch_sub(0x400_0000, Relaxed);
            }
        }
        // With what the callback raised.
        let more: u64 = ctx!(self, at::PENDING);
        self.put(at::PENDING, 0u64);
        if pipe == Pipe::Async {
            return (before | more, before);
        }
        let ((mine, _), (others, mask)) = (SETS[own], SETS[1 - own]);
        let bits = ctx!(self, mine, u64) | more;
        self.put(mine, 0u64);
        self.put(others, ctx!(self, others, u64) | more & mask);
        (bits, before)
    }

    /// Notes which tables a pipe's bits say are others now.
    fn note_tables(&mut self, pipe: usize, bits: u64) {
        for (i, t) in self.tables[pipe].iter_mut().enumerate() {
            t.dirty |= bits & engine::table_bits(i) != 0;
        }
    }

    /// The engine's barriers that wait in the context: what they say of our textures.
    ///
    /// # Safety
    /// See [`Self::begin`].
    pub(crate) unsafe fn barriers(&mut self) {
        // (What was written down came before any barrier that waits now.)
        self.inbox.take_into(&mut self.said);
        // SAFETY: the caller's.
        unsafe { waiting_into(self.block, &mut self.said) };
        if self.said.is_empty() {
            return;
        }
        self.flush_mesh_batch();
        let mut said = std::mem::take(&mut self.said);
        for &s in &said {
            match s {
                Said::First { object, range, written } => self.first_use(object, range, written),
                Said::Texture { layouts, object, sub } => self.texture_barrier(layouts, object, sub),
                Said::Memory => self.tracker.memory_shading(),
            }
        }
        super::layouts::clear_scratch(&mut said);
        self.said = said;
    }

    /// One texture barrier of the engine's: its layouts before and after, the texture, the part.
    pub(crate) fn texture_barrier(&mut self, layouts: [u32; 2], object: usize, sub: [u32; 6]) {
        self.flush_mesh_batch();
        const WRITTEN: u32 = 3;
        let [before, after] = layouts;
        // What a copy or shaders wrote, without a change of our layout to wait for it.
        if before == WRITTEN {
            self.tracker.memory_shading();
        } else if matches!(before, 8 | 10) {
            self.tracker.memory_copy();
        }
        let open = self.open.is_some();
        let written = after == WRITTEN;
        if let Some(tex) = self.recent_textures.resolve(&self.r.textures, object, written, |textures| {
            match resources::what(object) {
                Some(What::Texture { desc, .. }) if Shape::of(&desc).drawn() => textures.of(object, &desc),
                _ => None,
            }
        }) {
            // (Targets become ones when they are bound.)
            let target = matches!(after, 2 | 4);
            self.tracker.state(tex, Range::of_barrier(sub, tex), written, open && !target);
        }
    }

    /// The engine wants a texture in a state for the first time in its segment (`written`: shaders write it).
    pub(crate) fn first_use(&mut self, object: usize, range: [u16; 3], written: bool) {
        self.flush_mesh_batch();
        let open = self.open.is_some();
        if let Some(tex) = self.recent_textures.resolve(&self.r.textures, object, written, |textures| {
            match resources::what(object) {
                Some(What::Texture { desc, .. }) if Shape::of(&desc).drawn() => textures.of(object, &desc),
                _ => None,
            }
        }) {
            self.tracker.state(tex, Range::of_engine(range, tex), written, open);
        }
    }

    /// Records a draw with the state in the context.
    ///
    /// # Safety
    /// See [`Self::begin`].
    pub(crate) unsafe fn draw(&mut self, work: Work) {
        // SAFETY: the caller's, all the way down.
        unsafe {
            let is_mesh = matches!(work, Work::Groups { .. } | Work::Indirect { kind: 3, .. });
            if !is_mesh {
                self.flush_mesh_batch();
            }
            if !self.begin_open() {
                return;
            }
            let (bits, before) = self.raised(Pipe::Graphics);
            if before & engine::SHARED != 0 {
                self.put(at::DISPATCH_BITS, ctx!(self, at::DISPATCH_BITS, u64) | engine::SHARED);
            }
            self.note_tables(0, bits);
            if bits & engine::TARGETS != 0 {
                self.targets_of = None;
            }
            self.put(at::WORKED, 1u8);
            self.barriers();
            let r = self.shared();
            let Some(made) = self.graphics_program(bits) else {
                self.flush_mesh_batch();
                r.counts.left_out.fetch_add(1, Relaxed);
                self.write_down(Pipe::Graphics, "LEFT OUT (no pipeline)", None, None, None);
                return;
            };
            let (made, quad) = made;
            let can_batch = is_mesh
                && multidraw::enabled()
                && self.asking.is_empty()
                && !has_explicit_uav_or_structures(&made.plan)
                && !listing::on()
                && !listing::watches()
                && !crash::on();
            if !can_batch {
                self.flush_mesh_batch();
            } else if self.pending_mesh.is_active() {
                let state_raw = made.state().map_or(0, |s| s.as_raw() as usize);
                let sig_raw = made.signature.as_ref().map_or(0, |s| s.as_raw() as usize);
                if state_raw == 0
                    || sig_raw == 0
                    || state_raw != self.pending_mesh.state_raw
                    || sig_raw != self.pending_mesh.sig_raw
                {
                    self.flush_mesh_batch();
                }
            }
            if let Err(why) = self.bind_targets() {
                self.flush_mesh_batch();
                r.why(&why);
                r.counts.left_out.fetch_add(1, Relaxed);
                self.write_down(Pipe::Graphics, "LEFT OUT (targets)", None, None, None);
                return;
            }
            self.mark_draw();
            let Some(work) = self.fixed_state(made, work) else {
                self.flush_mesh_batch();
                r.counts.left_out.fetch_add(1, Relaxed);
                self.write_down(Pipe::Graphics, "LEFT OUT (state)", None, None, None);
                return;
            };
            if matches!(work, Work::Indirect { .. }) && self.current_program().is_some_and(Program::draws_far_windows) {
                r.counts.far_windows.fetch_add(1, Relaxed);
                if self.tracker.unsaid() {
                    r.counts.far_windows_unsaid.fetch_add(1, Relaxed);
                    if far_windows_wait() {
                        self.flush_mesh_batch();
                        self.tracker.memory_shading();
                    }
                }
            }
            if can_batch {
                // When no mesh batch is open, emit any pending barriers before binding/recording.
                // When a mesh batch is already open, every barrier source (barriers(), bind_targets(),
                // far_windows_wait(), caches_flushed(), non-draw begin()) flushed it first.
                if !self.pending_mesh.is_active() && self.tracker.emit_for(commands(&self.open), self.compute_queue) {
                    self.invalidate_views();
                }
                self.draw_mesh_batched(made, quad, work);
                return;
            }
            if self.tracker.emit_for(commands(&self.open), self.compute_queue) {
                self.invalidate_views();
            }
            if !self.arguments(Pipe::Graphics, made, quad) {
                r.counts.left_out.fetch_add(1, Relaxed);
                self.write_down(Pipe::Graphics, "LEFT OUT (arguments)", None, None, None);
                return;
            }
            let list = commands(&self.open);
            let counted = if listing::on() { listing::count(list) } else { None };
            let mut drawn = true;
            let began = slow::begins();
            match work {
                Work::Vertices { count, instances, first } => list.DrawInstanced(count, instances, first, 0),
                Work::Indices { count, instances, first, base } => list.DrawIndexedInstanced(count, instances, first, base, 0),
                Work::Groups { count } => list.DispatchMesh(count, 1, 1),
                Work::Indirect { kind, address } => drawn = self.indirect(kind, address),
            }
            slow::is_over(began, || format!("to draw with {} ({work:?})", made.past()));
            if let Some(n) = counted {
                listing::counted(commands(&self.open), n);
            }
            if !drawn {
                return;
            }
            if listing::on() {
                let (what, from) = match work {
                    Work::Vertices { count, instances, first } => (format!("draw {count} x {instances} from {first}"), None),
                    Work::Indices { count, instances, first, base } => (format!("indexed {count} x {instances} from {first} base {base}"), None),
                    Work::Groups { count } => (format!("mesh {count}"), None),
                    Work::Indirect { kind, address } => (format!("{} at {address:#x}", ["draw", "indexed", "", "mesh"][kind]), Some((kind, address))),
                };
                self.write_down(Pipe::Graphics, &what, from, Some((made, quad)), counted);
            }
            if listing::watches() {
                self.tell_of_writes(Pipe::Graphics, made, &format!("{work:?}"));
            }
            if made.plan.may_write_uav() {
                self.tracker.drew_uav();
            }
            self.worked = true;
            self.tally.draws += 1;
        }
    }

    /// Emits any buffered mesh draws (`PendingMeshKind::Indirect` or `PendingMeshKind::Direct`)
    /// via `ExecuteIndirect` (or sequential `DispatchMesh` below `MIN_PACKED`) and clears the batch.
    #[inline]
    pub(crate) fn flush_mesh_batch(&mut self) {
        if !self.pending_mesh.is_active() {
            return;
        }
        self.flush_mesh_batch_slow();
    }

    #[cold]
    #[inline(never)]
    fn flush_mesh_batch_slow(&mut self) {
        let kind = std::mem::replace(&mut self.pending_mesh.kind, PendingMeshKind::Empty);
        self.pending_mesh.state_raw = 0;
        self.pending_mesh.sig_raw = 0;
        self.pending_mesh.view_word_count = 0;
        if self.open.is_none() {
            self.pending_mesh.groups_x.clear();
            self.pending_mesh.payload_words.clear();
            return;
        }
        let r = self.shared();
        match kind {
            PendingMeshKind::Empty => {}
            PendingMeshKind::Indirect { buffer, base_offset, stride, count, .. } => {
                if count <= 1 {
                    // SAFETY: live buffer validated when queued; stride12 owned by `Renderer`.
                    unsafe { commands(&self.open).ExecuteIndirect(r.mesh_sigs.stride12(), 1, &buffer, base_offset, None, 0) };
                    self.tally.mesh_sequential += 1;
                } else {
                    let sig = r.mesh_sigs.dispatch_only(stride);
                    // SAFETY: live buffer with validated contiguous span; dispatch-only signature owned by `Renderer`.
                    unsafe { commands(&self.open).ExecuteIndirect(sig, count, &buffer, base_offset, None, 0) };
                    self.tally.mesh_batches += 1;
                    self.tally.mesh_indirect_runs += 1;
                    self.tally.mesh_coalesced += u64::from(count);
                }
            }
            PendingMeshKind::Direct { signature, plan, packed_key } => {
                let n = self.pending_mesh.groups_x.len();
                if n == 0 {
                    self.pending_mesh.payload_words.clear();
                    return;
                }
                match packed_key {
                    None => {
                        if n < MIN_PACKED {
                            let list = commands(&self.open);
                            for &x in &self.pending_mesh.groups_x {
                                // SAFETY: PSO, root signature, targets, and roots are bound on the open list.
                                unsafe { list.DispatchMesh(x, 1, 1) };
                            }
                            self.tally.mesh_sequential += n as u64;
                        } else {
                            let bytes = (n as u64) * u64::from(DISPATCH_BYTES);
                            let (at, to) = self.room(bytes, 64);
                            // SAFETY: `to` has `n * 3` writable 64-byte-aligned u32s in `views.tables`.
                            unsafe { multidraw::pack_dispatch_only(to, &self.pending_mesh.groups_x) };
                            // SAFETY: `views.tables` lives for the renderer lifetime; `stride12` modifies no roots.
                            unsafe {
                                commands(&self.open).ExecuteIndirect(
                                    r.mesh_sigs.stride12(),
                                    n as u32,
                                    &r.views.tables.resource,
                                    at,
                                    None,
                                    0,
                                );
                            }
                            self.tally.mesh_batches += 1;
                            self.tally.mesh_packed_runs += 1;
                            self.tally.mesh_coalesced += n as u64;
                        }
                    }
                    Some(key) => {
                        let packed_sig = if n >= MIN_PACKED {
                            r.mesh_sigs.get_or_create_packed(&r.device, &signature, &plan, key)
                        } else {
                            None
                        };
                        if let Some(packed_sig) = packed_sig {
                            let bytes = (n as u64) * u64::from(packed_sig.stride);
                            debug_assert!(bytes <= PIECE);
                            let (at, to) = self.room(bytes, 64);
                            // SAFETY: `to` has `n * key.stride_dwords()` writable 64-byte-aligned u32s.
                            unsafe { multidraw::pack_with_roots(to, key, &self.pending_mesh.payload_words, &self.pending_mesh.groups_x) };
                            self.keep_alive_sig(&packed_sig);
                            // SAFETY: `packed_sig` is retained via `Pair::keep_alive`; `views.tables` outlives execution.
                            unsafe {
                                commands(&self.open).ExecuteIndirect(
                                    &packed_sig.signature,
                                    n as u32,
                                    &r.views.tables.resource,
                                    at,
                                    None,
                                    0,
                                );
                            }
                            self.sets[0].invalidate_mask(packed_sig.dirty);
                            self.tally.mesh_batches += 1;
                            self.tally.mesh_packed_runs += 1;
                            self.tally.mesh_coalesced += n as u64;
                        } else {
                            // Sequential fallback (below `MIN_PACKED` or signature cache refused/full).
                            let payload_w = key.payload_dwords();
                            let w0 = key.first.dwords() as usize;
                            for i in 0..n {
                                let base = i * payload_w;
                                // SAFETY: open list has matching graphics root signature bound.
                                unsafe {
                                    self.emit_packed_arg(key.first, base);
                                    if let Some(second) = key.second {
                                        self.emit_packed_arg(second, base + w0);
                                    }
                                    commands(&self.open).DispatchMesh(self.pending_mesh.groups_x[i], 1, 1);
                                }
                            }
                            self.tally.mesh_sequential += n as u64;
                        }
                    }
                }
                self.pending_mesh.groups_x.clear();
                self.pending_mesh.payload_words.clear();
            }
        }
    }

    /// Emits one packed root argument from `self.pending_mesh.payload_words[offset..]` onto the
    /// graphics root while keeping `self.sets[0]` in sync (used on the sequential fallback path).
    unsafe fn emit_packed_arg(&mut self, arg: PackedArg, offset: usize) {
        match arg {
            PackedArg::Cbv { param } => {
                let lo = self.pending_mesh.payload_words[offset];
                let hi = self.pending_mesh.payload_words[offset + 1];
                self.set(0, param, Kind::Constants, u64::from(lo) | (u64::from(hi) << 32));
            }
            PackedArg::Srv { param } => {
                let lo = self.pending_mesh.payload_words[offset];
                let hi = self.pending_mesh.payload_words[offset + 1];
                self.set(0, param, Kind::Shader, u64::from(lo) | (u64::from(hi) << 32));
            }
            PackedArg::Constants { param, count } => {
                let n = count as usize;
                let mut tmp = [0u32; MAX_PACKED_DWORDS];
                tmp[..n].copy_from_slice(&self.pending_mesh.payload_words[offset..offset + n]);
                if !self.sets[0].has(param, &tmp[..n]) {
                    // SAFETY: valid graphics root constant parameter on open list.
                    unsafe {
                        commands(&self.open).SetGraphicsRoot32BitConstants(param, count, tmp.as_ptr().cast(), 0);
                    }
                }
            }
        }
    }

    /// Queues a batchable mesh draw (`Work::Groups` or `Work::Indirect { kind: 3 }`) into
    /// `self.pending_mesh`, coalescing with an active compatible batch or flushing and starting anew.
    unsafe fn draw_mesh_batched(&mut self, made: &Made, quad: u32, work: Work) {
        let r = self.shared();
        let (Some(state), Some(signature)) = (made.state(), made.signature.as_ref()) else {
            self.flush_mesh_batch();
            r.counts.left_out.fetch_add(1, Relaxed);
            return;
        };
        // SAFETY: caller guarantees valid graphics context on this thread.
        let Some(roots) = (unsafe { Pipe::Graphics.roots(self.ctx) }) else {
            self.flush_mesh_batch();
            r.why("a draw or dispatch without the engine's layout");
            r.counts.left_out.fetch_add(1, Relaxed);
            return;
        };
        for i in 0..4 {
            // SAFETY: as above.
            unsafe { self.table(Pipe::Graphics, 0, i, &roots) };
        }
        let state_raw = state.as_raw() as usize;
        let sig_raw = signature.as_raw() as usize;

        if !self.pending_mesh.is_active() {
            // First draw of a new potential batch: bind directly with zero staging overhead.
            // SAFETY: objects live as long as pipelines; list is open.
            if !unsafe { self.bind_mesh_first(made, state, signature, &roots, quad) } {
                r.counts.left_out.fetch_add(1, Relaxed);
                return;
            }
            // SAFETY: caller guarantees valid indirect address / work item.
            unsafe { self.start_mesh_batch(made, state_raw, sig_raw, signature, work) };
            return;
        }

        // Active batch with matching PSO, root signature, targets, fixed state, and zero barriers.
        // Stage all graphics roots without emitting D3D12 calls so we can diff against `self.sets[0]`.
        let mut staged = StagedRoots::default();
        // SAFETY: caller guarantees valid context and tables.
        if !unsafe { self.stage_graphics_roots(made, &roots, quad, &mut staged) } {
            self.flush_mesh_batch();
            r.counts.left_out.fetch_add(1, Relaxed);
            return;
        }
        let diff = staged.diff_against(&self.sets[0]);
        match work {
            Work::Indirect { kind: 3, address } => {
                if diff == StagedDiff::None && matches!(self.pending_mesh.kind, PendingMeshKind::Indirect { .. }) {
                    let address = r.space.title_address(address);
                    self.reach("arguments of the card's", address, 20);
                    let Some((buffer, at)) = r.space.place(address) else {
                        self.flush_mesh_batch();
                        r.why("arguments of the card's outside the space");
                        return;
                    };
                    let room = r.space.room(address);
                    let extended = if let PendingMeshKind::Indirect { buffer_raw, base_offset, room: batch_room, stride, count, .. } = &mut self.pending_mesh.kind {
                        if buffer.as_raw() as usize == *buffer_raw && (*count as usize) < MAX_BATCH {
                            if *count == 1 {
                                let delta = at.checked_sub(*base_offset).and_then(|d| u32::try_from(d).ok());
                                if let Some(d @ (DISPATCH_BYTES | SLOT16 | SLOT32)) = delta
                                    && multidraw::argument_fits(*batch_room, 0, 2, d)
                                {
                                    *stride = d;
                                    *count = 2;
                                    true
                                } else {
                                    false
                                }
                            } else {
                                let expected = base_offset.saturating_add(u64::from(*count) * u64::from(*stride));
                                if at == expected && multidraw::argument_fits(*batch_room, 0, *count as usize + 1, *stride) {
                                    *count += 1;
                                    true
                                } else {
                                    false
                                }
                            }
                        } else {
                            false
                        }
                    } else {
                        false
                    };
                    if extended {
                        if made.plan.may_write_uav() {
                            self.tracker.drew_uav();
                        }
                        self.worked = true;
                        self.tally.draws += 1;
                        self.tally.indirect += 1;
                        return;
                    }
                    // Same roots, non-contiguous or different buffer: flush batch and open fresh indirect batch without rebinding roots.
                    self.flush_mesh_batch();
                    self.copy_staged_view_words(&staged);
                    self.begin_indirect_mesh_batch(made, state_raw, sig_raw, buffer, at, room);
                    return;
                }
                // Root changed or switching from Direct -> Indirect: flush, apply changed roots, open fresh indirect batch.
                self.flush_mesh_batch();
                // SAFETY: list is open with matching signature.
                unsafe { self.apply_staged_roots(&staged) };
                self.copy_staged_view_words(&staged);
                // SAFETY: caller guarantees valid indirect address.
                unsafe { self.start_mesh_batch(made, state_raw, sig_raw, signature, work) };
            }
            Work::Groups { count } => {
                if let PendingMeshKind::Direct { packed_key, .. } = &self.pending_mesh.kind
                    && self.pending_mesh.groups_x.len() < MAX_BATCH
                {
                    let packed_key = *packed_key;
                    let target_key: Option<Option<PackedKey>> = match diff {
                        StagedDiff::None => Some(packed_key),
                        StagedDiff::Packed(args, len) => PackedKey::merge(packed_key, &args[..len]).map(Some),
                        StagedDiff::Incompatible => None,
                    };
                    if let Some(target_key) = target_key {
                        let can_append = match target_key {
                            None => true,
                            Some(k) => {
                                staged.has_arg(k.first)
                                    && k.second.is_none_or(|s| staged.has_arg(s))
                                    && upgrade_direct_payload(
                                        &self.sets[0],
                                        self.pending_mesh.groups_x.len(),
                                        packed_key,
                                        k,
                                        &mut self.pending_mesh.payload_words,
                                        &mut self.pending_mesh.upgrade_scratch,
                                    )
                            }
                        };
                        if can_append {
                            if let Some(k) = target_key {
                                let ok0 = staged.append_arg(k.first, &mut self.pending_mesh.payload_words);
                                let ok1 = k.second.is_none_or(|s| staged.append_arg(s, &mut self.pending_mesh.payload_words));
                                debug_assert!(ok0 && ok1);
                                if let PendingMeshKind::Direct { packed_key: slot, .. } = &mut self.pending_mesh.kind {
                                    *slot = Some(k);
                                }
                            }
                            self.pending_mesh.groups_x.push(count);
                            if made.plan.may_write_uav() {
                                self.tracker.drew_uav();
                            }
                            self.worked = true;
                            self.tally.draws += 1;
                            return;
                        }
                    }
                }
                // Incompatible root change, batch full, or switching Indirect -> Direct.
                self.flush_mesh_batch();
                // SAFETY: list is open with matching signature.
                unsafe { self.apply_staged_roots(&staged) };
                self.copy_staged_view_words(&staged);
                // SAFETY: direct work item.
                unsafe { self.start_mesh_batch(made, state_raw, sig_raw, signature, work) };
            }
            _ => unreachable!("draw_mesh_batched only accepts mesh Work"),
        }
    }

    fn copy_staged_view_words(&mut self, staged: &StagedRoots) {
        self.pending_mesh.view_word_count = staged.view_word_count;
        for i in 0..staged.view_word_count {
            self.pending_mesh.view_words[i] = staged.view_words[i];
        }
    }

    unsafe fn start_mesh_batch(
        &mut self,
        made: &Made,
        state_raw: usize,
        sig_raw: usize,
        signature: &ID3D12RootSignature,
        work: Work,
    ) {
        let r = self.shared();
        match work {
            Work::Groups { count } => {
                self.pending_mesh.groups_x.clear();
                self.pending_mesh.payload_words.clear();
                self.pending_mesh.groups_x.push(count);
                self.pending_mesh.state_raw = state_raw;
                self.pending_mesh.sig_raw = sig_raw;
                self.pending_mesh.kind = PendingMeshKind::Direct {
                    signature: signature.clone(),
                    plan: made.plan.clone(),
                    packed_key: None,
                };
                if made.plan.may_write_uav() {
                    self.tracker.drew_uav();
                }
                self.worked = true;
                self.tally.draws += 1;
            }
            Work::Indirect { kind: 3, address } => {
                let address = r.space.title_address(address);
                self.reach("arguments of the card's", address, 20);
                let Some((buffer, at)) = r.space.place(address) else {
                    r.why("arguments of the card's outside the space");
                    return;
                };
                let room = r.space.room(address);
                self.begin_indirect_mesh_batch(made, state_raw, sig_raw, buffer, at, room);
            }
            _ => unreachable!(),
        }
    }

    fn begin_indirect_mesh_batch(
        &mut self,
        made: &Made,
        state_raw: usize,
        sig_raw: usize,
        buffer: &ID3D12Resource,
        at: u64,
        room: u64,
    ) {
        let r = self.shared();
        if !at.is_multiple_of(u64::from(ARGUMENT_ALIGNMENT)) || room < u64::from(DISPATCH_BYTES) {
            // Unaligned or edge-of-buffer indirect call: emit single command immediately.
            // SAFETY: live buffer, stride12 owned by `Renderer`.
            unsafe { commands(&self.open).ExecuteIndirect(r.mesh_sigs.stride12(), 1, buffer, at, None, 0) };
            self.tally.mesh_sequential += 1;
        } else {
            self.pending_mesh.state_raw = state_raw;
            self.pending_mesh.sig_raw = sig_raw;
            self.pending_mesh.kind = PendingMeshKind::Indirect {
                buffer_raw: buffer.as_raw() as usize,
                buffer: buffer.clone(),
                base_offset: at,
                room,
                stride: 0,
                count: 1,
            };
        }
        if made.plan.may_write_uav() {
            self.tracker.drew_uav();
        }
        self.worked = true;
        self.tally.draws += 1;
        self.tally.indirect += 1;
    }

    unsafe fn bind_mesh_first(
        &mut self,
        made: &Made,
        state: &ID3D12PipelineState,
        signature: &ID3D12RootSignature,
        roots: &Roots,
        quad: u32,
    ) -> bool {
        // SAFETY: objects live as long as pipelines; list is open.
        unsafe {
            let list = commands(&self.open);
            if self.state != state.as_raw() as usize {
                self.state = state.as_raw() as usize;
                made.set(list);
            }
            if self.sets[0].signature != signature.as_raw() as usize {
                self.sets[0].anew(signature.as_raw() as usize);
                list.SetGraphicsRootSignature(signature);
            }
        }
        self.pending_mesh.view_word_count = 0;
        let plan = &made.plan;
        if let Some(param) = plan.words_root {
            self.set(0, param, Kind::VolatileShader, self.r.views.tables.va);
        }
        if let Some(param) = plan.system
            && !self.sets[0].system
        {
            self.sets[0].system = true;
            let value = self.r.views.card(SYSTEM).ptr;
            self.set(0, param, Kind::Views, value);
        }
        for stage in &plan.stages {
            // SAFETY: caller guarantees valid context and tables.
            if unsafe { self.stage_into(Pipe::Graphics, 0, roots, plan, stage, quad, None, true) }.is_none() {
                return false;
            }
        }
        true
    }

    unsafe fn stage_graphics_roots(&mut self, made: &Made, roots: &Roots, quad: u32, staged: &mut StagedRoots) -> bool {
        let plan = &made.plan;
        if let Some(param) = plan.words_root {
            staged.push_value(param, Kind::VolatileShader, self.r.views.tables.va);
        }
        if let Some(param) = plan.system {
            staged.push_value(param, Kind::Views, self.r.views.card(SYSTEM).ptr);
        }
        for stage in &plan.stages {
            // SAFETY: caller guarantees valid context and tables.
            if unsafe { self.stage_into(Pipe::Graphics, 0, roots, plan, stage, quad, Some(staged), false) }.is_none() {
                return false;
            }
        }
        true
    }

    unsafe fn apply_staged_roots(&mut self, staged: &StagedRoots) {
        for &(param, kind, value) in &staged.values[..staged.value_count] {
            self.set(0, param, kind, value);
        }
        for i in 0..staged.const_count {
            let (param, len, buf) = &staged.consts[i];
            let words = &buf[..usize::from(*len)];
            if !self.sets[0].has(*param, words) {
                // SAFETY: valid graphics root constant parameter on open list.
                unsafe {
                    commands(&self.open).SetGraphicsRoot32BitConstants(*param, words.len() as u32, words.as_ptr().cast(), 0);
                }
            }
        }
    }

    /// Records a dispatch with the state in the context; `indirect`: the card reads the numbers of groups at a title address.
    ///
    /// # Safety
    /// See [`Self::begin`].
    pub(crate) unsafe fn dispatch(&mut self, groups: [u32; 3], indirect: Option<u64>) {
        // SAFETY: the caller's, all the way down.
        unsafe {
            if !self.begin() {
                return;
            }
            let pipe = if self.compute_queue { Pipe::Async } else { Pipe::Compute };
            let (bits, before) = self.raised(pipe);
            if pipe == Pipe::Compute && before & engine::SHARED != 0 {
                self.put(at::DRAW_BITS, ctx!(self, at::DRAW_BITS, u64) | engine::SHARED);
            }
            self.note_tables(1, bits);
            self.put(at::WORKED, 1u8);
            self.barriers();
            let r = self.shared();
            let program: usize = ctx!(self, at::PROGRAM);
            // (A program whose pipeline the engine has not made yet has another number there.)
            let object = if program == 0 || get::<u64>(program + 0x50) & 0x300_0000_0000_0000 == 0x200_0000_0000_0000 { 0 } else { get::<usize>(program + 0x120) };
            let made = self.program_of(object).and_then(|p| r.programs.ready(p, false));
            let Some(made) = made else {
                r.counts.left_out.fetch_add(1, Relaxed);
                self.write_down(pipe, "LEFT OUT (no pipeline)", None, None, None);
                return;
            };
            if clock::running().is_some() || crash::on() {
                let names = self.current_program().map(Program::names).unwrap_or_default();
                self.mark(object as u64, || names.clone());
            }
            if self.tracker.emit_for(commands(&self.open), self.compute_queue) {
                self.invalidate_views();
            }
            if !self.arguments(pipe, made, 0) {
                r.counts.left_out.fetch_add(1, Relaxed);
                self.write_down(pipe, "LEFT OUT (arguments)", None, None, None);
                return;
            }
            let list = commands(&self.open);
            let began = slow::begins();
            match indirect {
                None => list.Dispatch(groups[0], groups[1], groups[2]),
                Some(address) => {
                    if !self.indirect(2, address) {
                        return;
                    }
                }
            }
            self.tracker.dispatched();
            slow::is_over(began, || format!("to dispatch {} ({pipe:?}, {indirect:x?})", made.past()));
            if listing::on() {
                let what = indirect.map_or_else(|| format!("dispatch {} {} {}", groups[0], groups[1], groups[2]), |a| format!("dispatch at {a:#x}"));
                self.write_down(pipe, &what, indirect.map(|a| (2, a)), Some((made, 0)), None);
            }
            if listing::watches() {
                self.tell_of_writes(pipe, made, &format!("{groups:?} {indirect:x?}"));
            }
            self.worked = true;
            self.tally.dispatches += 1;
        }
    }

    /// The work of a draw begins: into these targets, and by these programs if that is asked for.
    fn mark_draw(&mut self) {
        if crash::on() {
            self.flush_mesh_batch();
            let names = self.current_program().map(Program::names).unwrap_or_default();
            self.crumb(|| format!("draw {names}"));
        }
        if let Some(clock) = clock::running() {
            let mut kind = DefaultHasher::new();
            let by_program = clock::wanted() == 2;
            (self.targets_of, by_program.then_some(self.object)).hash(&mut kind);
            let mark = kind.finish() | 1 << 63;
            if self.pending_mesh.is_active() && self.open.as_ref().is_some_and(|o| o.marks.last().copied() != Some(mark)) {
                self.flush_mesh_batch();
            }
            if let Some(open) = &mut self.open {
                let (bound, recent, program_slot) = (&self.bound, &self.recent, self.program);
                clock.mark(open, mark, || {
                    let to: Vec<String> = bound.iter().map(|b| b.says()).collect();
                    let names = program_slot.filter(|_| by_program).and_then(|(_, b, i)| recent.at(b, i)).map(Program::names).unwrap_or_default();
                    format!("draws {names} to [{}]", to.join(" "))
                });
            }
        }
    }

    unsafe fn indirect(&mut self, kind: usize, address: u64) -> bool {
        let r = self.shared();
        let address = r.space.title_address(address);
        self.reach("arguments of the card's", address, 20);
        let Some((buffer, at)) = r.space.place(address) else {
            r.why("arguments of the card's outside the space");
            return false;
        };
        // SAFETY: a live buffer, a signature of ours; the caller's list.
        unsafe { commands(&self.open).ExecuteIndirect(&r.signatures[kind], 1, buffer, at, None, 0) };
        self.tally.indirect += 1;
        true
    }

    /// Sees to it that memory stands behind bytes named by an address alone.
    fn reach(&self, who: &'static str, address: u64, len: u64) {
        if address != 0 && !self.r.space.backed(address, len) {
            self.show_missing(who, address, len);
        }
    }

    /// Ensures `[address, address + len)` is backed and returns its GPU VA, reusing the per-list
    /// 16-entry `reached` cache so draws sharing a multi-MiB VB/IB at different offsets skip the
    /// 64 KiB granule `Acquire` loop.
    fn reach_va(&mut self, who: &'static str, address: u64, len: u64) -> u64 {
        if address == 0 {
            return 0;
        }
        let span = len.max(1);
        let end = address.saturating_add(span);
        for &(c_addr, c_len, c_va) in &self.reached {
            if c_va != 0 && address >= c_addr && end <= c_addr.saturating_add(c_len) {
                return c_va + (address - c_addr);
            }
        }
        let backed = self.r.space.backed(address, len);
        if !backed {
            self.show_missing(who, address, len);
        }
        let va = self.r.space.va(address);
        // Only cache ranges backed within a single 1 GiB window (strictly linear VA) and not in
        // ephemeral `may_go` memory.
        const STEP: u64 = 1 << 30;
        if backed
            && va != 0
            && end > address
            && (address / STEP) == ((end - 1) / STEP)
            && !self.r.space.may_go(address)
        {
            self.reached[self.reached_next] = (address, span, va);
            self.reached_next = (self.reached_next + 1) & 15;
        }
        va
    }

    fn show_missing(&self, who: &'static str, address: u64, len: u64) {
        if let Err(why) = self.r.space.show(address, len, Wants::Always(who)) {
            self.r.why_of(&format!("an address without memory: {}", why.split(" at ").next().unwrap_or(&why)), || why.clone());
        }
    }

    /// The program of an API object.
    /// Writes a call down, if the frame is ([`listing`]): just behind the call.
    ///
    /// # Safety
    /// As [`Self::draw`].
    unsafe fn write_down(&mut self, pipe: Pipe, call: &str, from: Option<(usize, u64)>, made: Option<(&Made, u32)>, counted: Option<u32>) {
        if !listing::on() {
            return;
        }
        let r = self.shared();
        let mut what = format!(
            "{} {:x} {} {call}",
            match pipe {
                Pipe::Graphics => "G",
                Pipe::Compute => "C",
                Pipe::Async => "A",
            },
            self.ctx,
            self.current_program().map_or_else(|| "?".to_owned(), Program::names),
        );
        if pipe == Pipe::Graphics {
            let to: Vec<String> = self.bound.iter().map(|b| b.says()).collect();
            what.push_str(&format!(" TO [{}]", to.join(" ")));
        }
        // SAFETY: the caller's.
        unsafe {
            if let (Some((made, quad)), Some(roots)) = (made, pipe.roots(self.ctx)) {
                if pipe == Pipe::Graphics && quad != 0xf {
                    what.push_str(&format!(" QUAD {quad:x}"));
                }
                let n = usize::from(pipe != Pipe::Graphics);
                let (_, _, shader, unordered) = pipe.values();
                let plan = made.plan.clone();
                let looked = self.current_program().is_some_and(|p| listing::wanted(&p.names()));
                let mut bytes = String::new();
                if looked {
                    for stage in &plan.stages {
                        let views = [("t", &stage.srvs), ("u", &stage.uavs)];
                        let views = views.iter().flat_map(|(l, runs)| runs.iter().flat_map(|run| &run.views).map(move |(_, v)| (*l, v.slot, v.entry)));
                        let plain = stage.cbvs.iter().map(|v| ("b", v.slot, v.entry)).chain(stage.raw_srvs.iter().map(|v| ("r", v.slot, v.entry)));
                        for (letter, slot, entry) in plain.chain(views) {
                            let Some(i) = roots.table_at(slot) else { continue };
                            let record = self.cell(n, i, entry).record;
                            if let Some((address, len)) = r.views.bytes_shown(record) {
                                bytes.push_str(&format!("{letter}{slot}.{entry} at {address:#x}, {len:#x} bytes\n"));
                                bytes.push_str(&r.bytes_at(address, len));
                            }
                        }
                        for (letter, all, (first, count), values) in [("T", &stage.root_srvs, roots.shader, shader), ("U", &stage.root_uavs, roots.unordered, unordered)] {
                            for v in all {
                                let i = v.slot.wrapping_sub(first);
                                let address = if i < count { r.space.title_address(ctx!(self, values + 8 * usize::from(i))) } else { 0 };
                                bytes.push_str(&format!("{letter}{} at {address:#x}\n", v.slot));
                                bytes.push_str(&r.bytes_at(address, LOOKED));
                            }
                        }
                    }
                }
                for stage in &plan.stages {
                    for v in &stage.cbvs {
                        what.push_str(&format!(" b{}.{}={}", v.slot, v.entry, self.of_entry(n, &roots, v.slot, v.entry)));
                    }
                    for v in &stage.raw_srvs {
                        what.push_str(&format!(" r{}.{}={}", v.slot, v.entry, self.of_entry(n, &roots, v.slot, v.entry)));
                    }
                    for (letter, runs) in [("t", &stage.srvs), ("u", &stage.uavs)] {
                        for (_, v) in runs.iter().flat_map(|run| &run.views) {
                            what.push_str(&format!(" {letter}{}.{}={}", v.slot, v.entry, self.of_entry(n, &roots, v.slot, v.entry)));
                        }
                    }
                    for (letter, all, (first, count), values) in [("T", &stage.root_srvs, roots.shader, shader), ("U", &stage.root_uavs, roots.unordered, unordered)] {
                        for v in all {
                            let i = v.slot.wrapping_sub(first);
                            let address = if i < count { r.space.title_address(ctx!(self, values + 8 * usize::from(i))) } else { 0 };
                            what.push_str(&format!(" {letter}{}={address:#x}", v.slot));
                        }
                    }
                    for s in &stage.structures {
                        let at = roots.table_at(s.slot).and_then(|i| self.structure_named(n, i, s.entry)).unwrap_or(0);
                        what.push_str(&format!(" S{}.{}={at:#x}", s.slot, s.entry));
                    }
                }
                // (What a program takes by its number alone, which hand-written ones do: whether it reads or writes there only it knows.)
                for &(slot, entry) in &plan.slot_entries {
                    what.push_str(&format!(" n{slot}.{entry}={}", self.of_entry(n, &roots, slot, entry)));
                }
                if looked {
                    let from: Vec<String> = super::hooks::base().map(engine::callers).unwrap_or_default().iter().map(|at| format!("+{at:x}")).collect();
                    listing::look(&format!("{}.{} {what}\ncalled from {}", self.number, self.calls, from.join(" < ")), &bytes);
                    // Its buffers whole, as they are behind it.
                    let names: String = self.current_program().map(Program::names).unwrap_or_default().split_whitespace().collect::<Vec<_>>().join("+");
                    for stage in &plan.stages {
                        for (letter, runs) in [("t", &stage.srvs), ("u", &stage.uavs)] {
                            for (_, v) in runs.iter().flat_map(|run| &run.views) {
                                let Some(i) = roots.table_at(v.slot) else { continue };
                                let record = self.cell(n, i, v.entry).record;
                                if let Some((address, len)) = r.views.bytes_shown(record)
                                    && let Some((buffer, at)) = r.space.place(address)
                                {
                                    listing::keep(commands(&self.open), &r.device, format!("-{names}-{letter}{}.{}.buf", v.slot, v.entry), buffer, at, len);
                                }
                            }
                        }
                    }
                }
            }
            let place = from.and_then(|(kind, address)| r.space.place(r.space.title_address(address)).map(|(b, at)| (kind, b, at)));
            listing::say(self.number, self.calls, what, commands(&self.open), place, counted);
        }
        self.calls += 1;
    }

    /// Writes down what is neither a draw nor a dispatch.
    fn note(&mut self, what: impl FnOnce() -> String) {
        if listing::on() {
            // SAFETY: the list that is open.
            unsafe { listing::say(self.number, self.calls, format!("- {:x} {}", self.ctx, what()), commands(&self.open), None, None) };
            self.calls += 1;
        }
    }

    /// Has it logged when the call just recorded writes a texture somebody watches ([`listing::watches`]), or names one by its number alone.
    ///
    /// # Safety
    /// As [`Self::draw`].
    unsafe fn tell_of_writes(&mut self, pipe: Pipe, made: &Made, call: &str) {
        let mut all: Vec<(u32, String)> = Vec::new();
        if pipe == Pipe::Graphics {
            all.extend(self.bound.iter().map(|b| (b.tex.id, "drawn into".to_owned())));
        }
        // SAFETY: the caller's.
        unsafe {
            let Some(roots) = pipe.roots(self.ctx) else { return };
            let n = usize::from(pipe != Pipe::Graphics);
            let plan = made.plan.clone();
            let views = plan.stages.iter().flat_map(|s| &s.uavs).flat_map(|run| &run.views).map(|(_, v)| (v.slot, v.entry, "u"));
            for (slot, entry, how) in views.chain(plan.slot_entries.iter().map(|&(slot, entry)| (slot, entry, "n"))) {
                let says = self.of_entry(n, &roots, slot, entry);
                let number = says.strip_prefix("tex").and_then(|t| t.split(|c: char| !c.is_ascii_digit()).next()?.parse().ok());
                all.extend(number.map(|id| (id, format!("{how}{slot}.{entry}"))));
            }
        }
        let names = || self.current_program().map_or_else(|| "?".to_owned(), Program::names);
        for (id, how) in all.iter().filter(|(id, _)| listing::watched(*id)) {
            tracing::info!("PC renderer: watched: tex{id} {how} in frame {} by {} {call} (list {})", self.r.space.frames(), names(), self.number);
        }
    }

    /// What an entry of a table shows, for people.
    unsafe fn of_entry(&mut self, n: usize, roots: &Roots, slot: u8, entry: u32) -> String {
        let Some(i) = roots.table_at(slot) else { return "no table".into() };
        // SAFETY: the caller's: the record is the engine's, bound now.
        unsafe {
            let c = self.cell(n, i, entry);
            let mut says = self.r.of_record(c.record);
            // (What our slot really shows, where that is not what the record says.)
            if let Some(shown) = self.r.views.shown(c.slot)
                && !says.starts_with(&shown)
            {
                says.push_str(&format!("~{shown}"));
            }
            says
        }
    }

    #[inline]
    fn current_program(&self) -> Option<&Program> {
        let (_, b, i) = self.program?;
        self.recent.at(b, i)
    }

    /// The program of an object of the engine's API. Served from the recorder's thread-local 64-entry
    /// L1 [`Recent`] cache with zero shared locks or `Arc` refcount churn on hits; nobody keeps the
    /// returned reference past the next `program_of` call or segment end.
    fn program_of<'a>(&mut self, object: usize) -> Option<&'a Program> {
        if object == 0 {
            self.r.counts.not_made.fetch_add(1, Relaxed);
            return None;
        }
        if let Some((o, b, i)) = self.program
            && o == object
            && let Some(p) = self.recent.at(b, i)
        {
            // SAFETY: `self.recent` holds the `Arc<Program>` alive until the next `program_of` call.
            return Some(unsafe { &*(p as *const Program) });
        }
        match self.recent.lookup(&self.r.programs, object) {
            Some((b, i)) => {
                self.program = Some((object, b, i));
                let p = self.recent.at(b, i)?;
                // SAFETY: `self.recent` holds the `Arc<Program>` alive until the next `program_of` call.
                Some(unsafe { &*(p as *const Program) })
            }
            None => {
                self.r.why("a pipeline object nobody described");
                None
            }
        }
    }

    /// The pipeline of the next draw, and its quad mask. (For how long: see [`Self::program_of`].)
    unsafe fn graphics_program<'a>(&mut self, bits: u64) -> Option<(&'a Made, u32)> {
        // SAFETY: the caller's.
        unsafe {
            let r = self.shared();
            let object = r.engine.graphics_pipeline(self.ctx, bits, self.object);
            self.object = object;
            if object == 0 {
                self.program_of(0)?;
            }
            if ctx!(self, at::PIPELINE_WAIT, u8) == 1 {
                // The engine waits here for its own thread that makes the object.
                while get::<i8>(object + 0x1d) >= 0 && ctx!(self, at::PIPELINE_WAIT, u8) != 0 {
                    std::thread::yield_now();
                }
            }
            let p = self.program_of(get::<usize>(object + 0x38))?;
            let quad = engine::quad_pixels(ctx!(self, at::QUAD_MASK), p.samples, p.sample_mask);
            if quad == Some(0) {
                r.counts.masked.fetch_add(1, Relaxed);
                return None;
            }
            let made = r.programs.ready(p, quad.is_some())?;
            Some((made, quad.unwrap_or(0xf)))
        }
    }

    /// Binds the context's targets, in their layouts.
    pub(crate) unsafe fn bind_targets(&mut self) -> Result<(), String> {
        let r = self.shared();
        let count = ctx!(self, at::TARGET_COUNT, u32).min(8);
        let mut views = [0usize; 9];
        let mut colours = 0;
        for (i, v) in views.iter_mut().enumerate().take(count as usize) {
            *v = ctx!(self, at::TARGETS + 8 * i);
            if *v == 0 {
                break;
            }
            colours += 1;
        }
        views[8] = ctx!(self, at::DEPTH);
        if self.targets_of != Some((views, colours)) {
            self.flush_mesh_batch();
            self.targets_of = None;
            self.targets.room();
            self.bound.clear();
            let mut handles = [D3D12_CPU_DESCRIPTOR_HANDLE::default(); 8];
            let mut targets = [(0, 0); 8];
            for (i, h) in handles.iter_mut().enumerate().take(colours as usize) {
                // SAFETY: a target view the engine has bound.
                let (tex, t) = unsafe { self.targets.get(&r.textures, views[i], false) }?;
                *h = t.at;
                targets[i] = (t.shows.object, t.format);
                self.bound.extend(t.with(&tex));
            }
            let depth = match views[8] {
                0 => None,
                v => {
                    // SAFETY: as above.
                    let (tex, t) = unsafe { self.targets.get(&r.textures, v, true) }?;
                    self.bound.extend(t.with(&tex));
                    Some(t.at)
                }
            };
            // SAFETY: descriptors of our own heaps, read during the call.
            unsafe {
                commands(&self.open).OMSetRenderTargets(colours, (colours != 0).then_some(handles.as_ptr()), false, depth.as_ref().map(std::ptr::from_ref));
            }
            if depth.is_some() && count == colours && super::dlss::rr_requested() {
                r.rr.capture(r.ends.all(), &targets[..colours as usize], &self.bound);
            }
            self.targets_of = Some((views, colours));
        }
        self.tracker.bind(&self.bound);
        Ok(())
    }

    /// The viewport, scissor, factors, vertex and index buffers and the topology of a draw; the draw as the card has to make it.
    unsafe fn fixed_state(&mut self, made: &Made, work: Work) -> Option<Work> {
        let r = self.shared();
        // SAFETY: the caller's; plain settings on a list of ours, with values on our stack.
        unsafe {
            let viewport: [u32; 6] = ctx!(self, at::VIEWPORT);
            let [x, y, w, h, ..] = viewport.map(f32::from_bits);
            let scissor = engine::scissor(ctx!(self, at::SCISSOR), [x, y, w, h]);
            let blend: [u32; 4] = ctx!(self, at::BLEND_FACTOR);
            let stencil: u32 = ctx!(self, at::STENCIL);
            let bounds = r.engine.depth_bounds(self.ctx).map(f32::to_bits);
            if self.pending_mesh.is_active()
                && (self.fixed.viewport != Some(viewport)
                    || self.fixed.scissor != Some(scissor)
                    || self.fixed.blend != Some(blend)
                    || self.fixed.stencil != Some(stencil)
                    || self.fixed.bounds != Some(bounds))
            {
                self.flush_mesh_batch();
            }
            let list = commands(&self.open);
            if self.fixed.viewport != Some(viewport) {
                self.fixed.viewport = Some(viewport);
                let [x, y, w, h, from, to] = viewport.map(f32::from_bits);
                list.RSSetViewports(&[D3D12_VIEWPORT { TopLeftX: x, TopLeftY: y, Width: w, Height: h, MinDepth: from, MaxDepth: to }]);
            }
            if self.fixed.scissor != Some(scissor) {
                self.fixed.scissor = Some(scissor);
                let [left, top, right, bottom] = scissor;
                list.RSSetScissorRects(&[RECT { left, top, right, bottom }]);
            }
            if self.fixed.blend != Some(blend) {
                self.fixed.blend = Some(blend);
                list.OMSetBlendFactor(Some(&blend.map(f32::from_bits)));
            }
            if self.fixed.stencil != Some(stencil) {
                self.fixed.stencil = Some(stencil);
                list.OMSetStencilRef(stencil & 0xff);
            }
            if self.fixed.bounds != Some(bounds) {
                self.fixed.bounds = Some(bounds);
                list.OMSetDepthBounds(f32::from_bits(bounds[0]), f32::from_bits(bounds[1]));
            }
            if let Work::Groups { .. } | Work::Indirect { kind: 3, .. } = work {
                return Some(work);
            }
            self.vertex_buffers();
            let topology: u8 = ctx!(self, at::TOPOLOGY);
            let (card, work) = match (topology, work) {
                (engine::RECTANGLES, w) => (4, rectangles(made.rectangles, w).or_else(|| why(&r, "rectangles drawn in a way we cannot"))?),
                (engine::FAN | engine::QUADS, Work::Vertices { count, instances, first }) => {
                    let (object, count) =
                        if topology == engine::FAN { (r.engine.fan_indices, (count * 3).saturating_sub(6)) } else { (r.engine.quad_indices, count * 6 / 4) };
                    self.index_buffer(get::<usize>(object));
                    (4, Work::Indices { count, instances, first: 0, base: first as i32 })
                }
                (engine::FAN | engine::QUADS, _) => why(&r, "fans or quads with indices of their own")?,
                (1..=5, w) => (i32::from(topology), w),
                _ => why(&r, &format!("topology {topology}"))?,
            };
            if self.fixed.topology != Some(card) {
                self.fixed.topology = Some(card);
                commands(&self.open).IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY(card));
            }
            if matches!(work, Work::Indices { .. } | Work::Indirect { kind: 1, .. }) && !matches!(topology, engine::FAN | engine::QUADS) {
                self.index_buffer(ctx!(self, at::INDEX));
            }
            Some(work)
        }
    }

    unsafe fn index_buffer(&mut self, object: usize) {
        // SAFETY: the caller's: an index buffer object of the engine's, or none.
        unsafe {
            let (key, set) = if object == 0 {
                let key = (0usize, 0u64, 0u32, 0u32);
                if self.last_index == Some(key) {
                    return;
                }
                (key, (0u64, 0u32, false))
            } else {
                let (raw_addr, count, stride) = (get::<u64>(object + 0x38), get::<u32>(object + 8), u32::from(get::<u16>(object + 0xc)) & 0xfff);
                let key = (object, raw_addr, count, stride);
                if self.last_index == Some(key) {
                    return;
                }
                let address = self.r.space.title_address(raw_addr);
                let va = self.reach_va("indices", address, u64::from(count) * u64::from(stride));
                (key, (va, count * stride, stride == 4))
            };
            self.last_index = Some(key);
            if self.fixed.index != Some(set) {
                self.fixed.index = Some(set);
                let view = D3D12_INDEX_BUFFER_VIEW {
                    BufferLocation: set.0,
                    SizeInBytes: set.1,
                    Format: if set.2 { DXGI_FORMAT_R32_UINT } else { DXGI_FORMAT_R16_UINT },
                };
                commands(&self.open).IASetIndexBuffer((set.0 != 0).then_some(&raw const view));
            }
        }
    }

    unsafe fn vertex_buffers(&mut self) {
        let count = ctx!(self, at::VERTEX_COUNT, u32).min(16) as usize;
        let mut views = [D3D12_VERTEX_BUFFER_VIEW::default(); 16];
        let mut keys = [None; 16];
        let mut n = 0;
        let mut all_same = true;
        for i in 0..count {
            let object: usize = ctx!(self, at::VERTEX + 8 * i);
            // (Places with nothing in them are left out and the rest moves up, as the engine does it.)
            if object == 0 {
                continue;
            }
            let place: u64 = ctx!(self, at::VERTEX_PLACE + 8 * i);
            // SAFETY: the caller's: a vertex buffer object of the engine's.
            let (raw_addr, elements, stride) =
                unsafe { (get::<u64>(object + 0x38), get::<u32>(object + 8), u32::from(get::<u16>(object + 0xc)) & 0xfff) };
            let bytes = u64::from(stride) * u64::from(elements);
            let key = (object, place, raw_addr, bytes);
            keys[n] = Some(key);
            if self.last_vertex[n] == Some(key) && n < self.vertices.len() {
                views[n] = self.vertices[n];
            } else {
                all_same = false;
                let (offset, step) = (place >> 32, place as u32);
                let address = self.r.space.title_address(raw_addr) + offset;
                let size = bytes.saturating_sub(offset);
                let va = self.reach_va("vertices", address, size.max(1));
                views[n] = D3D12_VERTEX_BUFFER_VIEW {
                    BufferLocation: va,
                    SizeInBytes: size as u32,
                    StrideInBytes: step,
                };
            }
            n += 1;
        }
        if all_same && n == self.vertices.len() {
            return;
        }
        self.last_vertex[..n].copy_from_slice(&keys[..n]);
        self.last_vertex[n..].fill(None);
        if self.vertices != views[..n] {
            self.vertices.clear();
            self.vertices.extend_from_slice(&views[..n]);
            // (What lies in places behind them is not read.)
            if n != 0 {
                // SAFETY: views on our stack.
                unsafe { commands(&self.open).IASetVertexBuffers(0, Some(&views[..n])) };
            }
        }
    }

    /// Sets a pipeline, its root signature and everything its plan names. `false`: it cannot run.
    unsafe fn arguments(&mut self, pipe: Pipe, made: &Made, quad: u32) -> bool {
        let (Some(state), Some(signature)) = (made.state(), made.signature.as_ref()) else { return false };
        let n = usize::from(pipe != Pipe::Graphics);
        // SAFETY: the caller's.
        let Some(roots) = (unsafe { pipe.roots(self.ctx) }) else {
            self.r.why("a draw or dispatch without the engine's layout");
            return false;
        };
        for i in 0..4 {
            // SAFETY: the caller's.
            unsafe { self.table(pipe, n, i, &roots) };
        }
        // SAFETY: objects that live as long as the pipelines do; a list of ours.
        unsafe {
            let list = commands(&self.open);
            if self.state != state.as_raw() as usize {
                self.state = state.as_raw() as usize;
                made.set(list);
            }
            if self.sets[n].signature != signature.as_raw() as usize {
                self.sets[n].anew(signature.as_raw() as usize);
                if n == 0 { list.SetGraphicsRootSignature(signature) } else { list.SetComputeRootSignature(signature) }
            }
        }
        let plan = &made.plan;
        if let Some(param) = plan.words_root {
            self.set(n, param, Kind::VolatileShader, self.r.views.tables.va);
        }
        if let Some(param) = plan.system
            && !self.sets[n].system
        {
            self.sets[n].system = true;
            let value = self.r.views.card(SYSTEM).ptr;
            self.set(n, param, Kind::Views, value);
        }
        for stage in &plan.stages {
            // SAFETY: the caller's.
            if unsafe { self.stage(pipe, n, &roots, plan, stage, quad) }.is_none() {
                return false;
            }
        }
        true
    }

    /// Forces subsequent draws/dispatches to re-bind `DATA_STATIC_WHILE_SET_AT_EXECUTE` root CBVs/SRVs
    /// after a memory barrier so they start a fresh valid scope strictly after the barrier, while
    /// keeping `DATA_VOLATILE` descriptor tables, samplers, root UAVs, and `words_root` valid.
    #[inline]
    pub(super) fn invalidate_views(&mut self) {
        self.sets[0].invalidate_static_ro();
        self.sets[1].invalidate_static_ro();
    }

    #[inline]
    fn set(&mut self, n: usize, param: u32, kind: Kind, value: u64) {
        if self.sets[n].has_kind(param, kind, value) {
            return;
        }
        let list = commands(&self.open);
        let handle = D3D12_GPU_DESCRIPTOR_HANDLE { ptr: value };
        // SAFETY: a parameter of the root signature in place, of this kind (the plan is made with it), and a value for it.
        unsafe {
            match (n, kind) {
                (0, Kind::Constants) => list.SetGraphicsRootConstantBufferView(param, value),
                (0, Kind::Shader | Kind::VolatileShader) => list.SetGraphicsRootShaderResourceView(param, value),
                (0, Kind::Unordered) => list.SetGraphicsRootUnorderedAccessView(param, value),
                (0, Kind::Views) => list.SetGraphicsRootDescriptorTable(param, handle),
                (_, Kind::Constants) => list.SetComputeRootConstantBufferView(param, value),
                (_, Kind::Shader | Kind::VolatileShader) => list.SetComputeRootShaderResourceView(param, value),
                (_, Kind::Unordered) => list.SetComputeRootUnorderedAccessView(param, value),
                (_, Kind::Views) => list.SetComputeRootDescriptorTable(param, handle),
            }
        }
    }

    /// Brings table `i` of a pipe up to date: a ready one of the engine's, or the entries of what is bound to the engine's slots now.
    unsafe fn table(&mut self, pipe: Pipe, n: usize, i: usize, roots: &Roots) {
        let Some(layout) = roots.layout(i) else {
            self.tables[n][i] = Table { dirty: true, run: NONE, ..Default::default() };
            return;
        };
        let ready: u64 = ctx!(self, pipe.values().0 + 8 * i);
        let r = self.shared();
        let t = &mut self.tables[n][i];
        if !t.dirty && t.stamp != 0 && t.layout == layout.address() && t.ready == ready {
            return;
        }
        (t.dirty, t.layout, t.ready, t.brought_all) = (false, layout.address(), ready, 0);
        t.words.clear();
        t.cells.clear();
        if ready != 0 {
            // SAFETY: variables of the engine's.
            let (first, delta) = unsafe { (get::<u64>(r.engine.views), get::<u64>(r.engine.views_delta)) };
            let slot = ready.wrapping_sub(delta).wrapping_sub(first) / 32;
            if slot < u64::from(TITLE) {
                (t.run, t.stamp) = (slot as u32, 1 << 40 | slot);
                self.tally.ready += 1;
                return;
            }
            r.why("a ready table outside the engine's heap");
        }
        self.stamps += 1;
        (t.run, t.stamp) = (NONE, BUILT_TABLE | self.stamps);
        // SAFETY: the caller's; a layout of the engine's.
        unsafe {
            let size = layout.size();
            t.cells.resize(size as usize, EMPTY);
            if ready != 0 {
                return;
            }
            let (counts, mut lines) = layout.lines();
            for (kind, count) in counts.into_iter().enumerate() {
                for line in lines.by_ref().take(count) {
                    let record = r.engine.record(self.ctx, pipe, kind, line);
                    if let Some(c) = t.cells.get_mut(line.entry as usize) {
                        *c = Cell { record, known: false, ..EMPTY };
                    }
                }
            }
        }
        self.tally.tables += 1;
    }

    /// The persistent place of a record of the engine's, if it has one.
    fn persistent(&self, record: u64) -> Option<u32> {
        // SAFETY: a variable of the engine's.
        let first = unsafe { get::<u64>(self.r.engine.views) };
        let place = record.wrapping_sub(first) / 32;
        (place < u64::from(TITLE)).then_some(place as u32)
    }

    /// The entry of a table, looked up.
    #[inline]
    unsafe fn cell(&mut self, n: usize, i: usize, entry: u32) -> Cell {
        // SAFETY: the caller's.
        unsafe { self.cell_for_slot(n, i, entry, |_| {}) }
    }

    /// Hand the decoded buffer directly to this lookup's caller. A known
    /// cell has no such buffer, even if the same record address is reused.
    #[inline]
    unsafe fn cell_for_slot(&mut self, n: usize, i: usize, entry: u32, decoded: impl FnOnce(DrawBuffer)) -> Cell {
        let t = &self.tables[n][i];
        if t.run != NONE {
            let place = t.run.saturating_add(entry);
            if place >= TITLE {
                return EMPTY;
            }
            // SAFETY: a variable of the engine's.
            let record = unsafe { get::<u64>(self.r.engine.views) } + 32 * u64::from(place);
            let slot = self.r.views.of(place);
            return Cell { record, slot, short: 0, va: self.r.views.va(slot), known: true };
        }
        let Some(&c) = t.cells.get(entry as usize) else { return EMPTY };
        if c.known {
            return c;
        }
        // SAFETY: the caller's: a record the engine wrote.
        let c = unsafe { self.look_up(c.record, decoded) };
        self.tables[n][i].cells[entry as usize] = c;
        c
    }

    unsafe fn look_up(&mut self, record: u64, decoded: impl FnOnce(DrawBuffer)) -> Cell {
        if record == 0 {
            return EMPTY;
        }
        let r = self.shared();
        if let Some(place) = self.persistent(record) {
            let slot = r.views.of(place);
            return Cell { record, slot, short: 0, va: r.views.va(slot), known: true };
        }
        // Made for this draw. Constants stand whole in their record.
        // SAFETY: the caller's: 32 bytes the engine wrote.
        let words = unsafe { get::<Words>(record as usize) };
        let constants = records::constants_of(&words);
        let bytes = match constants {
            Some((address, size)) => Some((address, u64::from(size))),
            // SAFETY: the snapshot came from the engine, including its object slots.
            None => unsafe { r.views.raw_bytes(&words, decoded) },
        };
        match bytes {
            Some((address, len)) => {
                let address = r.space.title_address(address);
                let (short, known) = match r.space.known_bytes(address, len) {
                    Some((va, short)) => (if short == 0 { 0 } else { short_word(short) }, Some(va)),
                    None => {
                        if address != 0 {
                            self.show_missing("a view of bytes", address, len);
                        }
                        let short = if address % 16 == 0 { r.space.short(address, len).map_or(0, short_word) } else { 0 };
                        (short, None)
                    }
                };
                if short == 0 && constants.is_some() {
                    // SAFETY: bytes the card would read.
                    if let Some((va, short)) = unsafe { self.copy_constants(address, len as u32) } {
                        return Cell { record, slot: NONE, short: short_word(short), va, known: true };
                    }
                    r.why_of("constants of a draw the programs cannot name", || format!("{len} bytes at {address:#x}"));
                }
                Cell { record, slot: NONE, short, va: known.unwrap_or_else(|| r.space.va(address)), known: true }
            }
            None => Cell { record, slot: NONE, short: 0, va: 0, known: true },
        }
    }

    /// The view in the slot is about to be read, by work that may be done only once: a texture that is on its way is waited for ([`Views::bring`]).
    /// (Entries a program names itself, nearly all of them the engine's own. What it looks up by numbers of its material comes when it comes.)
    #[inline]
    fn bring(&self, slot: u32) {
        if self.r.views.is_coming(slot) {
            self.r.views.bring(slot);
        }
    }

    /// The slot with the view of an entry, made now if it is a draw's own.
    unsafe fn slot_of(&mut self, n: usize, i: usize, entry: u32) -> u32 {
        if let Some(slot) = self.tables[n][i].ready_slot(entry, |place| self.r.views.of(place)) {
            return slot;
        }
        let mut decoded = None;
        // SAFETY: the caller's.
        let c = unsafe { self.cell_for_slot(n, i, entry, |v| decoded = Some(v)) };
        // SAFETY: both came from this lookup.
        unsafe { self.slot_of_cell(n, i, entry, c, decoded) }
    }

    /// A ready entry may borrow a different slot by the time its word is
    /// written. Only a table assembled for this draw can reuse the lookup.
    #[inline]
    unsafe fn slot_after_cell(&mut self, n: usize, i: usize, entry: u32, c: Cell, decoded: Option<DrawBuffer>) -> u32 {
        // SAFETY: the caller just looked up this entry and its optional view.
        unsafe {
            if self.tables[n][i].run != NONE {
                self.slot_of(n, i, entry)
            } else {
                self.slot_of_cell(n, i, entry, c, decoded)
            }
        }
    }

    /// Populates a freshly allocated ring slot for a non-cached transient cell (constants or general view).
    unsafe fn fill_transient_slot(&mut self, n: usize, i: usize, entry: u32, c: Cell, slot: u32) {
        // SAFETY: the engine's record of this draw.
        unsafe {
            match if c.record != 0 && c.va != 0 { Views::constants_at(c.record) } else { None } {
                Some((_, size)) => {
                    let va = if c.va % 256 == 0 { c.va } else { self.beside(n, i, entry).map_or(0, |(va, _)| va) };
                    self.r.views.copied(slot, va, size);
                }
                None => {
                    self.r.views.transient(slot, c.record);
                }
            }
        }
    }

    /// Use only the cell and optional view from this entry's current lookup.
    unsafe fn slot_of_cell(&mut self, n: usize, i: usize, entry: u32, c: Cell, decoded: Option<DrawBuffer>) -> u32 {
        if c.slot != NONE {
            return c.slot;
        }
        let r = self.shared();
        if let Some(buffer) = decoded {
            let record = buffer.record;
            let address = buffer.view.address;
            // Cross-frame lock-free pinned raw-view cache for stable, non-arena raw buffers
            // (eliminates per-frame / per-segment ring descriptor recreation across all recording threads).
            if let Some((slot, va, hit)) = r.views.pinned_raw_buffer(&buffer) {
                if hit {
                    self.tally.pinned_raw_hits += 1;
                }
                if let Some(cell) = self.tables[n][i].cells.get_mut(entry as usize) {
                    cell.slot = slot;
                    if cell.va == 0 {
                        cell.va = va;
                    }
                }
                return slot;
            }
            // Frame-scoped cache for non-persistent buffer views backed by a stable window
            // (`!space.may_go()`): never caches textures and never caches ephemeral `may_go` buffers.
            if !r.space.may_go(address)
                && let Some(&(slot, va, short)) = self.transient_buffers.get(&record)
                && buffer.live()
            {
                if let Some(cell) = self.tables[n][i].cells.get_mut(entry as usize) {
                    cell.slot = slot;
                    if cell.va == 0 {
                        cell.va = va;
                    }
                    if cell.short == 0 {
                        cell.short = short;
                    }
                }
                return slot;
            }
            let slot = self.ring_slots(1);
            // SAFETY: the engine's record of this draw.
            let used = unsafe { r.views.draw_buffer(slot, buffer) };
            let va = if used {
                let va = r.views.va(slot);
                if va != 0 && !r.space.may_go(address) {
                    self.transient_buffers.insert(record, (slot, va, c.short));
                }
                va
            } else {
                // SAFETY: the engine's record of this draw.
                unsafe { self.fill_transient_slot(n, i, entry, c, slot) };
                r.views.va(slot)
            };
            if let Some(cell) = self.tables[n][i].cells.get_mut(entry as usize) {
                cell.slot = slot;
                if cell.va == 0 {
                    cell.va = va;
                }
            }
            return slot;
        }
        let slot = self.ring_slots(1);
        // SAFETY: the engine's record of this draw.
        unsafe { self.fill_transient_slot(n, i, entry, c, slot) };
        if let Some(cell) = self.tables[n][i].cells.get_mut(entry as usize) {
            cell.slot = slot;
            if cell.va == 0 {
                cell.va = r.views.va(slot);
            }
        }
        slot
    }

    /// The card's address of an entry's bytes (0: it has none).
    #[inline]
    unsafe fn bytes_of(&mut self, n: usize, i: usize, entry: u32) -> u64 {
        if let Some(slot) = self.tables[n][i].ready_slot(entry, |place| self.r.views.of(place)) {
            return if slot == NULL { 0 } else { self.r.views.va(slot) };
        }
        // SAFETY: the caller's.
        unsafe {
            let c = self.cell(n, i, entry);
            if c.va == 0 && c.slot == NONE {
                let slot = self.slot_of(n, i, entry);
                return self.r.views.va(slot);
            }
            c.va
        }
    }

    /// The card's address of a copy of an entry's constants that begins on 256 bytes, made once a list, and their size. (Blocks of constants in
    /// the game's files begin on 16 bytes, which a card of a PC does not take as constants.) `None`: they are no constants, or have no memory.
    unsafe fn beside(&mut self, n: usize, i: usize, entry: u32) -> Option<(u64, u32)> {
        // SAFETY: the caller's: a record the engine wrote, and bytes the card would read.
        unsafe {
            let record = self.cell(n, i, entry).record;
            if record == 0 {
                return None;
            }
            let (address, size) = Views::constants_at(record)?;
            let (va, _) = self.copy_constants(self.r.space.title_address(address), size)?;
            Some((va, size.min(65536)))
        }
    }

    /// A copy of constants of the title's on a multiple of 256 bytes: its address on the card, and the short one. It serves until their memory
    /// is written again ([`Kept`]); where nobody sees that it is one of this list's, in the tables' buffer. `None`: they have no memory.
    unsafe fn copy_constants(&mut self, address: u64, size: u32) -> Option<(u64, u64)> {
        let size = size.min(65536);
        if let Some(&found) = self.beside.get(&(address, size)) {
            return Some(found);
        }
        // SAFETY: the caller's: bytes the card would read.
        if let Some(found) = unsafe { self.r.kept.get(address, size) } {
            self.beside.insert((address, size), found);
            return Some(found);
        }
        let (at, to) = self.room(u64::from(size), 256);
        // SAFETY: the caller's: bytes the card would read; the room is this long.
        if !unsafe { self.r.space.read(address, to.cast(), u64::from(size)) } {
            return None;
        }
        self.tally.beside += 1;
        self.tally.beside_bytes += u64::from(size);
        let t = &self.r.views.tables;
        let found = (t.va + at, t.short + at);
        self.beside.insert((address, size), found);
        Some(found)
    }

    /// `count` slots of the ring in a row.
    fn ring_slots(&mut self, count: u32) -> u32 {
        debug_assert!(count <= BLOCK);
        if self.ring.1 + count > BLOCK {
            self.ring = (self.r.views.blocks.take(), 0);
        }
        let slot = Views::ring_slot(self.ring.0, self.ring.1);
        self.ring.1 += count;
        slot
    }

    /// Room in the tables' buffer: its place there and where to write.
    fn room(&mut self, bytes: u64, align: u64) -> (u64, *mut u32) {
        debug_assert!(bytes <= PIECE);
        let mut at = self.piece.1.next_multiple_of(align);
        if at + bytes > PIECE {
            self.piece.0 = WORDS + self.r.pieces.take() * PIECE;
            at = 0;
        }
        self.piece.1 = at + bytes;
        let place = self.piece.0 + at;
        (place, (self.r.views.tables.cpu + place as usize) as *mut u32)
    }

    /// Where the words of table `i` lie in the tables' buffer, for a program that wants them so.
    ///
    /// Most programs take a word with a short address as well as a slot's number. `plan` names the entries it takes as a number only, and
    /// `halves` those it wants shown another way: a table with such an entry gets words of its own.
    unsafe fn words(&mut self, n: usize, i: usize, title_slot: u8, packed: bool, plan: &Plan, halves: &[(u8, u32)]) -> Option<u64> {
        let run = self.tables[n][i].run;
        if run != NONE && plan.slot_entries.is_empty() && plan.all_slot_tables.is_empty() && halves.is_empty() {
            return Some(Views::table(run, packed));
        }
        let r = self.shared();
        let all_numbers = plan.all_slot_tables.binary_search(&title_slot).is_ok();
        let of_table = |all: &[(u8, u32)]| -> (usize, usize) {
            let from = all.partition_point(|&(s, _)| s < title_slot);
            (from, all[from..].partition_point(|&(s, _)| s == title_slot) + from)
        };
        let ((s0, s1), (h0, h1)) = (of_table(&plan.slot_entries), of_table(halves));
        let (numbers, halves) = (&plan.slot_entries[s0..s1], &halves[h0..h1]);
        if run != NONE && numbers.last().is_some_and(|&(_, e)| e >= TITLE - run) {
            return why(r, "a ready table entry exceeds the view heap");
        }
        if n == 1 {
            if all_numbers {
                let table = &self.tables[n][i];
                // SAFETY: `table.layout` is the engine's descriptor table header while `run != NONE`.
                let declared = (run != NONE).then(|| unsafe { get::<u16>(table.layout + 8) });
                if let Some(count) = upload_count(declared, table.cells.len(), halves.last().map(|e| e.1))
                    && count > table.brought_all
                {
                    let from = table.brought_all;
                    // `Views::is_coming(slot)` only tracks persistent slots `0..TITLE` (ring slots can never be coming).
                    if run != NONE {
                        for e in from..count {
                            if let Some(slot) = table.ready_slot(e, |place| r.views.of(place)) {
                                self.bring(slot);
                            }
                        }
                    } else {
                        let end = (count as usize).min(table.cells.len());
                        for c in &table.cells[from as usize..end] {
                            if c.record != 0
                                && let Some(place) = self.persistent(c.record)
                            {
                                self.bring(r.views.of(place));
                            }
                        }
                    }
                    self.tables[n][i].brought_all = count;
                }
            } else {
                for &(_, e) in numbers {
                    // SAFETY: the caller's.
                    let slot = unsafe { self.slot_of(n, i, e) };
                    self.bring(slot);
                }
            }
        }
        // `all_slot_tables` (`EVERY_ENTRY` from `shader_replace::apply`) marks `t252` tables whose
        // streaming file textures must be brought in on compute, NOT CBVs read via `ConstantBuffer<>`.
        // Hand-written `t252` HLSL replacements read CBVs as `ByteAddressBuffer` through the bit-31
        // arena short-word (`HEAP_VIEW_SLOT = 606_783`); forcing `all_numbers` into the CBV-slot
        // branch strips `c.short` and hands a `D3D12_CONSTANT_BUFFER_VIEW_DESC` slot to raw SRV
        // loads, returning 0 on every CBV read (zero sun shadows, zero probe atlas, zero GI).
        let special = if run != NONE {
            !halves.is_empty() || numbers.iter().any(|&(_, e)| run + e < TITLE && r.views.is_short(r.views.of(run + e)))
        } else {
            !halves.is_empty() || !numbers.is_empty()
        };
        if run != NONE && !special {
            return Some(Views::table(run, packed));
        }
        let key = WordsKey::new(packed, numbers, halves);
        if let Some(&(_, at)) = self.tables[n][i].words.iter().find(|w| w.0 == key) {
            return Some(at);
        }
        // SAFETY: the caller's.
        unsafe {
            let table = &self.tables[n][i];
            let declared = (run != NONE).then(|| get::<u16>(table.layout + 8));
            let last = numbers.last().into_iter().chain(halves.last()).map(|e| e.1).max();
            let Some(count) = upload_count(declared, table.cells.len(), last) else {
                return why(r, "a table of views exceeds one upload piece");
            };
            self.tally.ready_copied += u64::from(run != NONE);
            // Resolve entries before reserving the table. A lookup can itself upload constants.
            let mut short = [0; UNSAID as usize];
            let mut long = if count > UNSAID { std::mem::take(&mut self.word_scratch) } else { Vec::new() };
            let words = table_words(count, &mut short, &mut long);
            if !special {
                for (entry, to) in words.iter_mut().enumerate() {
                    let e = entry as u32;
                    let mut decoded = None;
                    let c = self.cell_for_slot(n, i, e, |v| decoded = Some(v));
                    *to = if c.short != 0 { c.short } else { r.views.word(self.slot_after_cell(n, i, e, c, decoded), packed) };
                }
            } else {
                let (mut numbers, mut halves) = (numbers, halves);
                for (entry, to) in words.iter_mut().enumerate() {
                    let e = entry as u32;
                    let mut decoded = None;
                    let c = self.cell_for_slot(n, i, e, |v| decoded = Some(v));
                    let half = take_entry(&mut halves, e);
                    let number = take_entry(&mut numbers, e);
                    *to = if half {
                        let twin = self.ring_slots(1);
                        if c.record != 0 && r.views.twin(twin, c.record) {
                            r.views.slot_word(twin, packed)
                        } else {
                            r.views.slot_word(self.slot_after_cell(n, i, e, c, decoded), packed)
                        }
                    } else if number {
                        let copy = if c.va % 256 != 0 { self.beside(n, i, e) } else { None };
                        if let Some((va, size)) = copy {
                            let slot = self.ring_slots(1);
                            r.views.copied(slot, va, size);
                            slot
                        } else {
                            r.views.slot_word(self.slot_after_cell(n, i, e, c, decoded), packed)
                        }
                    } else if c.short != 0 {
                        c.short
                    } else {
                        let slot = self.slot_after_cell(n, i, e, c, decoded);
                        r.views.word(slot, packed)
                    };
                }
            }
            let (at, to) = self.room(u64::from(count.max(1)) * 4, 16);
            std::ptr::copy_nonoverlapping(words.as_ptr(), to, words.len());
            self.tally.table_words += u64::from(count);
            if count > UNSAID && long.capacity() <= TABLE_LIMIT as usize {
                self.word_scratch = long;
            }
            self.tables[n][i].words.push((key, at));
            Some(at)
        }
    }

    /// Sets what one program of a pipeline wants.
    unsafe fn stage(&mut self, pipe: Pipe, n: usize, roots: &Roots, plan: &Plan, stage: &StagePlan, quad: u32) -> Option<()> {
        // SAFETY: the caller's.
        unsafe { self.stage_into(pipe, n, roots, plan, stage, quad, None, false) }
    }

    /// Evaluates one program stage's root parameters, either emitting directly onto the command list
    /// (`staged == None`) or capturing them into `staged` without mutating D3D12 state.
    #[expect(clippy::too_many_arguments, reason = "shared stage evaluator for immediate and batched mesh root staging")]
    unsafe fn stage_into(
        &mut self,
        pipe: Pipe,
        n: usize,
        roots: &Roots,
        plan: &Plan,
        stage: &StagePlan,
        quad: u32,
        mut staged: Option<&mut StagedRoots>,
        record_view_words: bool,
    ) -> Option<()> {
        let r = self.shared();
        let nothing = r.nothing.va;
        let (_, constants, shader, unordered) = pipe.values();
        macro_rules! put_root {
            ($param:expr, $kind:expr, $val:expr) => {
                match staged.as_deref_mut() {
                    Some(s) => s.push_value($param, $kind, $val),
                    None => self.set(n, $param, $kind, $val),
                }
            };
        }
        // SAFETY: the caller's, all the way down.
        unsafe {
            let mut shifts = 0u32;
            for v in &stage.raw_srvs {
                let va = match roots.table_at(v.slot) {
                    Some(i) => self.bytes_of(n, i, v.entry),
                    None => 0,
                };
                shifts |= ((va % 16 / 4) as u32) << (2 * v.shift_index);
                put_root!(v.param, Kind::Shader, if va == 0 { nothing } else { va & !15 });
            }
            for v in &stage.structures {
                let at = match roots.table_at(v.slot) {
                    Some(i) => self.structure_of(n, i, v.entry)?,
                    None => 0,
                };
                put_root!(v.param, Kind::Shader, at);
                if let Some(param) = v.places {
                    let places = r.rays.beside(at).map_or(nothing, |place| r.rays.pool() + place);
                    put_root!(param, Kind::Unordered, places);
                }
            }
            if let Some(param) = stage.pool {
                put_root!(param, Kind::Unordered, r.rays.pool());
            }
            if let Some(param) = stage.rt_counts {
                put_root!(param, Kind::Unordered, r.rays.rt_counts());
            }
            for v in &stage.cbvs {
                let va = match roots.table_at(v.slot) {
                    Some(i) => match self.bytes_of(n, i, v.entry) {
                        va if va % 256 == 0 => va,
                        _ => self.beside(n, i, v.entry).map_or(0, |(va, _)| va),
                    },
                    None => 0,
                };
                if va == 0 {
                    let c = roots.table_at(v.slot).map(|i| self.cell(n, i, v.entry)).filter(|c| c.record != 0);
                    let says = c.and_then(|c| Views::constants_at(c.record));
                    // (The engine has records that say there are none.)
                    if !matches!(says, Some((0, _) | (_, 0))) && !c.is_some_and(|c| r.engine.no_constants(c.record as usize)) {
                        r.why_of("a program's constants that are nowhere", || format!("entry {} of table {}: {:?} says {}", v.entry, v.slot, c.map(|c| (c.slot, c.short)), r.of_record(c.map_or(0, |c| c.record))));
                    }
                }
                put_root!(v.param, Kind::Constants, if va == 0 { nothing } else { va });
            }
            for (all, (first, count), values, kind) in
                [(&stage.root_srvs, roots.shader, shader, Kind::Shader), (&stage.root_uavs, roots.unordered, unordered, Kind::Unordered)]
            {
                for v in all {
                    let i = v.slot.wrapping_sub(first);
                    let mut va = 0;
                    if i < count {
                        let address = r.space.title_address(ctx!(self, values + 8 * usize::from(i)));
                        self.reach("a root address", address, 4);
                        va = r.space.va(address);
                    }
                    put_root!(v.param, kind, if va == 0 { nothing } else { va });
                }
            }
            if !stage.root_cbvs.is_empty() {
                r.why("a root constant view of the title's");
                for v in &stage.root_cbvs {
                    put_root!(v.param, Kind::Constants, nothing);
                }
            }
            for run in stage.srvs.iter().chain(&stage.uavs) {
                let (slot, of_run) = self.run(n, roots, run, &stage.halves);
                shifts |= of_run;
                put_root!(run.param, Kind::Views, r.views.card(slot).ptr);
            }
            for s in &stage.samplers {
                // (All of them name the engine's sampler heap itself, by number.)
                if s.slot != 0xff {
                    r.why("samplers out of a table");
                }
                put_root!(s.param, Kind::Views, r.views.sampler_card(s.first).ptr);
            }
            let Some(w) = &stage.words else { return Some(()) };
            let mut words = [0u32; 64];
            for &(i, from) in &w.from {
                let word = match from {
                    Source::Constant { dword, .. } => ctx!(self, constants + 4 * dword as usize),
                    Source::Table { slot, packed } => match roots.table_at(slot) {
                        Some(i) => (self.words(n, i, slot, packed, plan, &stage.halves)? * 8) as u32,
                        None => {
                            r.why("a program wants a table the engine's layout does not have");
                            0
                        }
                    },
                    Source::Zero | Source::FirstGroupX => 0,
                    Source::Address { slot, entry, high } => {
                        let at = roots.table_at(slot).and_then(|i| self.structure_named(n, i, entry)).unwrap_or(0);
                        if high { (at >> 32) as u32 } else { at as u32 }
                    }
                    Source::QuadMask => quad,
                    Source::RawShifts => shifts,
                    Source::Other(what) => {
                        r.why(&format!("a program wants a word of kind {what:#x}"));
                        0
                    }
                };
                if let Some(to) = words.get_mut(i as usize) {
                    *to = word;
                }
            }
            let words = &words[..(w.count as usize).min(64)];
            match w.at {
                WordsAt::Constants { param } => {
                    if let Some(s) = staged.as_deref_mut() {
                        s.push_consts(param, words);
                        return Some(());
                    }
                    if self.sets[n].has(param, words) {
                        return Some(());
                    }
                    let list = commands(&self.open);
                    if n == 0 {
                        list.SetGraphicsRoot32BitConstants(param, words.len() as u32, words.as_ptr().cast(), 0);
                    } else {
                        list.SetComputeRoot32BitConstants(param, words.len() as u32, words.as_ptr().cast(), 0);
                    }
                }
                WordsAt::View { param } => {
                    if let Some(s) = staged.as_deref_mut() {
                        let va = if let Some(prev_va) = self.pending_mesh.find_view_words(param, words)
                            && self.sets[0].matches_value(param, prev_va)
                        {
                            prev_va
                        } else {
                            let (at, to) = self.room(256, 256);
                            std::ptr::copy_nonoverlapping(words.as_ptr(), to, words.len());
                            r.views.tables.va + at
                        };
                        s.push_view_words(param, words, va);
                        s.push_value(param, Kind::Constants, va);
                        return Some(());
                    }
                    let (at, to) = self.room(256, 256);
                    std::ptr::copy_nonoverlapping(words.as_ptr(), to, words.len());
                    let va = r.views.tables.va + at;
                    if record_view_words {
                        self.pending_mesh.record_view_words(param, words, va);
                    }
                    self.set(n, param, Kind::Constants, va);
                }
            }
        }
        Some(())
    }

    /// The first of the slots with a run of views: the view's own where it is one, else copies in the ring. And the bits of
    /// [`Source::RawShifts`] that belong to the raw views among them: their descriptors begin on 16 bytes, the program adds the rest.
    unsafe fn run(&mut self, n: usize, roots: &Roots, run: &Run, halves: &[(u8, u32)]) -> (u32, u32) {
        let r = self.shared();
        let shift = |v: &super::plan::TableView, slot: u32| if v.shift_index < 16 { r.views.shift(slot) << (2 * v.shift_index) } else { 0 };
        // SAFETY: the caller's.
        unsafe {
            if let (1, [(0, v)]) = (run.count, &run.views[..])
                && halves.binary_search(&(v.slot, v.entry)).is_err()
            {
                return match roots.table_at(v.slot) {
                    Some(i) => {
                        let slot = self.slot_of(n, i, v.entry);
                        self.bring(slot);
                        (slot, shift(v, slot))
                    }
                    None => (NULL, 0),
                };
            }
            const SHORT: usize = 64;
            let key = RunKey::new(run, self.tables[n].each_ref().map(|t| t.stamp), roots);
            if let Some(&known) = self.runs.get(run.param, &key) {
                self.tally.runs_kept += 1;
                return known;
            }
            let (mut few, mut many);
            let from: &mut [u32] = if run.count as usize <= SHORT {
                few = [NULL; SHORT];
                &mut few[..run.count as usize]
            } else {
                many = vec![NULL; run.count as usize];
                &mut many
            };
            let mut shifts = 0;
            for (place, v) in &run.views {
                let Some(i) = roots.table_at(v.slot) else { continue };
                let mut slot = self.slot_of(n, i, v.entry);
                self.bring(slot);
                if halves.binary_search(&(v.slot, v.entry)).is_ok() {
                    let (twin, record) = (self.ring_slots(1), self.cell(n, i, v.entry).record);
                    if record != 0 && r.views.twin(twin, record) {
                        slot = twin;
                    }
                }
                if let Some(f) = from.get_mut(*place as usize) {
                    *f = slot;
                }
                shifts |= shift(v, slot);
            }
            let first = if from.windows(2).all(|w| w[1] == w[0] + 1) {
                self.tally.runs_in_place += 1;
                from[0]
            } else if let Some(&first) = self.copies.get(&*from) {
                self.tally.runs_again += 1;
                first
            } else {
                let first = self.ring_slots(run.count);
                r.views.copy_run(first, from);
                self.tally.runs += 1;
                self.copies.insert(from, first);
                first
            };
            self.runs.remember(run.param, key, (first, shifts));
            (first, shifts)
        }
    }
}

/// Counts why and gives nothing.
fn why<T>(r: &Renderer, why: &str) -> Option<T> {
    r.why(why);
    None
}

/// A list of rectangles as the pipeline draws them.
fn rectangles(how: Rectangles, work: Work) -> Option<Work> {
    match (how, work) {
        (Rectangles::GeometryStage, w) => Some(w),
        (Rectangles::Itself, Work::Vertices { count, instances, first }) => Some(Work::Vertices { count: 2 * count, instances, first: 2 * first }),
        _ => None,
    }
}

#[cfg(test)]
mod multidraw_unit_tests {
    use super::*;
    use super::super::multidraw::{RootArgument, RootParameter, SignaturePlan};

    #[test]
    fn dirty_root_mask_invalidates_modified_views_and_constants_only() {
        let mut set = Set::default();
        set.anew(0x42);
        assert!(!set.has(0, &[1, 2, 3, 4]));
        assert!(!set.has(1, &[10, 20]));
        assert!(!set.has_kind(2, Kind::Constants, 0x1000));
        assert!(!set.has_kind(3, Kind::Views, 0x2000));
        assert!(!set.has_kind(4, Kind::Shader, 0x3000));

        let params = [
            RootParameter::Constants(4),
            RootParameter::Constants(2),
            RootParameter::Cbv,
            RootParameter::DescriptorTable,
            RootParameter::Srv,
        ];
        let plan = SignaturePlan::dispatch_mesh(
            &params,
            &[RootArgument::Constants { index: 0, offset: 0, count: 4 }, RootArgument::Cbv(2)],
            40,
        )
        .unwrap();
        set.invalidate_mask(plan.dirty_roots());
        assert!(!set.matches_words(0, &[1, 2, 3, 4]));
        assert!(set.matches_words(1, &[10, 20]));
        assert!(!set.matches_value(2, 0x1000));
        assert!(set.matches_value(3, 0x2000));
        assert!(set.matches_value(4, 0x3000));
    }

    #[test]
    fn staged_roots_diff_and_payload_upgrade_handle_0_1_and_2_varying_args() {
        let mut baseline = Set::default();
        baseline.anew(0x99);
        assert!(!baseline.has(0, &[100, 101, 102, 103]));
        assert!(!baseline.has_kind(2, Kind::Constants, 0x4000));
        assert!(!baseline.has_kind(3, Kind::Views, 0x5000));

        // Identical draw -> None diff.
        let mut s0 = StagedRoots::default();
        s0.push_consts(0, &[100, 101, 102, 103]);
        s0.push_value(2, Kind::Constants, 0x4000);
        s0.push_value(3, Kind::Views, 0x5000);
        assert_eq!(s0.diff_against(&baseline), StagedDiff::None);

        // Changing param 0 constants -> 1 packed arg.
        let mut s1 = StagedRoots::default();
        s1.push_consts(0, &[200, 201, 202, 203]);
        s1.push_value(2, Kind::Constants, 0x4000);
        s1.push_value(3, Kind::Views, 0x5000);
        let c0 = PackedArg::Constants { param: 0, count: 4 };
        let cbv2 = PackedArg::Cbv { param: 2 };
        let StagedDiff::Packed(a1, 1) = s1.diff_against(&baseline) else { panic!("expected 1 arg") };
        assert_eq!(a1[0], c0);

        let k1 = PackedKey::merge(None, &a1[..1]).unwrap();
        let mut payload = Vec::new();
        let mut scratch = Vec::new();
        // Two baseline draws existed before s1: upgrade None -> k1 backfills 2 copies of baseline.
        assert!(upgrade_direct_payload(&baseline, 2, None, k1, &mut payload, &mut scratch));
        assert!(s1.append_arg(k1.first, &mut payload));
        assert_eq!(payload, vec![100, 101, 102, 103, 100, 101, 102, 103, 200, 201, 202, 203]);

        // Now draw 3 changes BOTH param 0 and param 2 CBV -> upgrade k1 -> k2 interleaves baseline CBV 0x4000.
        let mut s2 = StagedRoots::default();
        s2.push_consts(0, &[300, 301, 302, 303]);
        s2.push_value(2, Kind::Constants, 0x8000);
        s2.push_value(3, Kind::Views, 0x5000);
        let StagedDiff::Packed(a2, 2) = s2.diff_against(&baseline) else { panic!("expected 2 args") };
        let k2 = PackedKey::merge(Some(k1), &a2[..2]).unwrap();
        assert_eq!((k2.first, k2.second), (c0, Some(cbv2)));
        assert!(upgrade_direct_payload(&baseline, 3, Some(k1), k2, &mut payload, &mut scratch));
        assert!(s2.append_arg(k2.first, &mut payload));
        assert!(s2.append_arg(k2.second.unwrap(), &mut payload));
        assert_eq!(
            payload,
            vec![
                100, 101, 102, 103, 0x4000, 0,
                100, 101, 102, 103, 0x4000, 0,
                200, 201, 202, 203, 0x4000, 0,
                300, 301, 302, 303, 0x8000, 0,
            ]
        );

        // Changing descriptor table param 3 -> Incompatible.
        let mut s_bad = StagedRoots::default();
        s_bad.push_consts(0, &[100, 101, 102, 103]);
        s_bad.push_value(2, Kind::Constants, 0x4000);
        s_bad.push_value(3, Kind::Views, 0x9999);
        assert_eq!(s_bad.diff_against(&baseline), StagedDiff::Incompatible);
    }
}

#[cfg(test)]
#[path = "recorder_tests.rs"]
mod tests;
