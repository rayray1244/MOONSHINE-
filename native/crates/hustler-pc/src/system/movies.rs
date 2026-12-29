// MOONSHINE v0.13.0, 2026-12-29. Optional startup Bink movie skip + broadcast-black plane fill
// adapted from Larp More Better v0.9.1 (8e9044a), GPL-3.0-or-later.
// Originally written by C-GDev (fork PR 613, 75fe122c; idea from XCL PR #1053, GPL-3.0-or-later).
// See ATTRIBUTION.md and native/NOTICE.md.
//! The game's films (docs/PC_SYSTEM.md, "Films"): a library that came with the game plays them.
//!
//! It is the processor's code alone, and it asks Windows for nearly all it needs. It is mapped beside the program, from a copy that begins nothing
//! by itself; its memory comes from the engine's heap, as the program's own does, and its threads run where Windows puts them.
use std::path::Path;
use std::sync::OnceLock;

use larp_loader::{ImportResolver, LoadedImage, Provenance, Resolution, UnimplementedPolicy};
use larp_pe::{ImageInfo, ImportSymbol};

use super::imports::{self, Ours};
use super::program::of_windows;

const LIBRARY: &str = "Bink2Scarlett.dll";

/// It, with its name: whoever begins the program begins it first.
static MAPPED: OnceLock<Vec<(String, LoadedImage)>> = OnceLock::new();
pub fn libraries() -> &'static [(String, LoadedImage)] {
    MAPPED.get().map_or(&[], Vec::as_slice)
}

/// Whoever has a function it asks for: we, else Windows.
struct Asked<'a>(&'a [Ours]);

impl ImportResolver for Asked<'_> {
    fn resolve(&self, library: &str, symbol: &ImportSymbol) -> Resolution {
        let name = symbol.to_string();
        let ours = self.0.iter().find(|ours| ours.0.eq_ignore_ascii_case(library) && ours.1 == name);
        let found = ours.map(|ours| (ours.2, Provenance::Hle)).or_else(|| Some((of_windows(library, symbol)?, Provenance::Host)));
        found.map_or(Resolution::Missing, |(address, provenance)| Resolution::Found { address, provenance })
    }
}

/// Maps it from the game's folder (`copies`: where the copy goes), with `ours` for what it does not get from Windows, and tells where the program's
/// slots for its functions are and what belongs there.
pub(super) fn places(info: &ImageInfo, folder: &Path, copies: &Path, ours: &[Ours]) -> Result<Vec<(u32, usize)>, String> {
    let said = |e: &dyn std::fmt::Display| format!("the library for films, {LIBRARY}: {e}");
    let mapped = larp_loader::load_title_dll(LIBRARY, folder, copies, &|name| name.eq_ignore_ascii_case(LIBRARY)).map_err(|e| said(&format_args!("{e:#}")))?;
    let Some((_, library)) = mapped.last() else { return Err(said(&"the game's folder has none")) };
    let bound = library.bind_imports(&Asked(ours), UnimplementedPolicy::ReturnZero).map_err(|e| said(&format_args!("{e:#}")))?;
    if !bound.missing.is_empty() {
        return Err(said(&format_args!("{} functions it asks for are nowhere", bound.missing.len())));
    }
    let place = |(slot, symbol): (u32, &ImportSymbol)| match library.export_symbol(symbol) {
        Some(at) => Ok((slot, skip::wrap(LIBRARY, &symbol.to_string(), at))),
        None => Err(said(&format_args!("it has no {symbol}"))),
    };
    let places = imports::of_library(info, LIBRARY).map(place).collect();
    let _ = MAPPED.set(mapped);
    places
}

/// Optional startup Bink movie skip (`LARP_SKIP_BINK` / `LARP_SKIP_INTRO`) with
/// fail-closed neutral YCbCr (`Y=16, Cr=128, Cb=128`) plane fill so skipped
/// frames never flash bright green. Leaves `Bink2Scarlett.dll` loaded and
/// protects in-world TV broadcasts once the 4K intro or 3D world starts.
mod skip {
    use std::collections::HashMap;
    use std::ffi::OsStr;
    use std::sync::atomic::{AtomicBool, AtomicU8, AtomicUsize, Ordering};
    use std::sync::{OnceLock, RwLock};

    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    #[repr(u8)]
    enum Mode {
        Off,
        NotLooping,
        All,
        Intro,
    }

    const INTRO: (u32, u32, u32) = (3840, 2160, 450);
    static FIRST_SEEN: AtomicBool = AtomicBool::new(false);
    static INTRO_SEEN: AtomicBool = AtomicBool::new(false);

    /// Limited-range YCbCr neutral broadcast black (`Y=16, Cb=128, Cr=128`).
    const YUV_BLACK_Y: u8 = 16;
    const YUV_BLACK_CHROMA: u8 = 128;
    const MAX_FRAME_SETS: usize = 3;
    const MAX_PLANE_BYTES: usize = 64 << 20;

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct BinkPlane {
        buffer: *mut u8,
        allocate: u32,
        buffer_pitch: u32,
    }
    const _: () = assert!(std::mem::size_of::<BinkPlane>() == 16);
    const _: () = assert!(std::mem::offset_of!(BinkPlane, allocate) == 8);
    const _: () = assert!(std::mem::offset_of!(BinkPlane, buffer_pitch) == 12);

    #[repr(C)]
    #[derive(Clone, Copy)]
    #[allow(dead_code)]
    struct BinkFramePlaneSet {
        y_plane: BinkPlane,
        cr_plane: BinkPlane,
        cb_plane: BinkPlane,
        a_plane: BinkPlane,
        h_plane: BinkPlane,
    }
    const _: () = assert!(std::mem::size_of::<BinkFramePlaneSet>() == 80);

    #[repr(C)]
    #[derive(Clone, Copy)]
    #[allow(dead_code)]
    struct BinkFrameBuffersHeader {
        total_frames: i32,
        ya_buffer_width: u32,
        ya_buffer_height: u32,
        crcb_buffer_width: u32,
        crcb_buffer_height: u32,
        frame_num: u32,
    }
    const _: () = assert!(std::mem::size_of::<BinkFrameBuffersHeader>() == 24);
    const _: () = assert!(std::mem::offset_of!(BinkFrameBuffersHeader, frame_num) == 20);

    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    struct PlaneFill {
        ptr: usize,
        len: usize,
        value: u8,
    }

    #[repr(C)]
    #[allow(dead_code)]
    struct Movie {
        width: u32,
        height: u32,
        frames: u32,
        frame_num: u32,
        last_frame_num: u32,
        frame_rate: u32,
        frame_rate_div: u32,
        read_error: u32,
        open_flags: u32,
    }
    const _: () = assert!(std::mem::offset_of!(Movie, open_flags) == 0x20);

    const WILL_LOOP: u32 = 0x80;

    const NAMES: [&str; 10] = [
        "BinkClose",
        "BinkWait",
        "BinkShouldSkip",
        "BinkDoFrame",
        "BinkDoFrameAsync",
        "BinkDoFrameAsyncMulti",
        "BinkDoFrameAsyncWait",
        "BinkNextFrame",
        "BinkGoto",
        "BinkRegisterFrameBuffers",
    ];
    const CLOSE: usize = 0;
    const REGISTER_FRAME_BUFFERS: usize = 9;

    type Export = extern "system" fn(*mut Movie, usize, usize, usize) -> usize;

    const WRAPPERS: [Export; 10] = [
        close,
        wait,
        should_skip,
        do_frame,
        do_frame_async,
        do_frame_async_multi,
        do_frame_async_wait,
        next_frame,
        goto,
        register_frame_buffers,
    ];

    static ORIGINALS: [AtomicUsize; 10] = [const { AtomicUsize::new(0) }; 10];
    static MODE: AtomicU8 = AtomicU8::new(Mode::Off as u8);

    #[derive(Default)]
    struct MovieState {
        skipped: Option<bool>,
        planes: Vec<PlaneFill>,
        filled: bool,
    }

    static MOVIES: OnceLock<RwLock<HashMap<usize, MovieState>>> = OnceLock::new();

    fn movies() -> &'static RwLock<HashMap<usize, MovieState>> {
        MOVIES.get_or_init(|| RwLock::new(HashMap::new()))
    }

    #[derive(Clone, Copy)]
    struct MovieInfo {
        width: u32,
        height: u32,
        frames: u32,
        looping: bool,
    }

    fn parse_mode(value: Option<&OsStr>) -> Mode {
        let Some(value) = value.and_then(OsStr::to_str) else {
            return Mode::Off;
        };
        match value.trim() {
            "" | "0" => Mode::Off,
            "1" => Mode::NotLooping,
            v if v.eq_ignore_ascii_case("all") => Mode::All,
            v => {
                tracing::warn!(value = v, "LARP_SKIP_BINK: expected 1 or all; not skipping");
                Mode::Off
            }
        }
    }

    fn mode_from_env(skip_bink: Option<&OsStr>, skip_intro: Option<&str>) -> Mode {
        let mut mode = parse_mode(skip_bink);
        if mode == Mode::Off && skip_intro.is_some_and(|v| v.trim() == "1") {
            mode = Mode::Intro;
        }
        mode
    }

    fn mode_from_u8(raw: u8) -> Mode {
        match raw {
            x if x == Mode::NotLooping as u8 => Mode::NotLooping,
            x if x == Mode::All as u8 => Mode::All,
            x if x == Mode::Intro as u8 => Mode::Intro,
            _ => Mode::Off,
        }
    }

    fn should_skip_movie(
        mode: Mode,
        info: MovieInfo,
        first_seen: &AtomicBool,
        intro_seen: &AtomicBool,
        world_entered: bool,
    ) -> bool {
        if info.frames == 0 {
            return false;
        }
        match mode {
            Mode::Off => false,
            Mode::Intro => {
                let first = !first_seen.swap(true, Ordering::Relaxed);
                first && (info.width, info.height, info.frames) == INTRO
            }
            Mode::NotLooping => {
                if info.looping || world_entered || intro_seen.load(Ordering::Relaxed) {
                    return false;
                }
                if (info.width, info.height, info.frames) == INTRO {
                    intro_seen.store(true, Ordering::Relaxed);
                }
                true
            }
            Mode::All => true,
        }
    }

    unsafe fn extract_plane_fills(movie: *const Movie, set_ptr: *const u8) -> Option<Vec<PlaneFill>> {
        if movie.is_null() || set_ptr.is_null() {
            return None;
        }
        // SAFETY: caller passes valid Bink handle and BINKFRAMEBUFFERS pointer.
        let (mw, mh) = unsafe { ((*movie).width, (*movie).height) };
        if mw == 0 || mh == 0 || mw > 8192 || mh > 4320 {
            return None;
        }
        // SAFETY: header sits at the first 24 bytes of BINKFRAMEBUFFERS.
        let hdr = unsafe { set_ptr.cast::<BinkFrameBuffersHeader>().read_unaligned() };
        if hdr.total_frames <= 0 || (hdr.total_frames as usize) > MAX_FRAME_SETS {
            return None;
        }
        if hdr.ya_buffer_width < mw
            || hdr.ya_buffer_width > mw.saturating_add(256)
            || hdr.ya_buffer_height < mh
            || hdr.ya_buffer_height > mh.saturating_add(256)
        {
            return None;
        }
        let min_cw = (mw / 2).max(1);
        let min_ch = (mh / 2).max(1);
        if hdr.crcb_buffer_width < min_cw
            || hdr.crcb_buffer_width > hdr.ya_buffer_width
            || hdr.crcb_buffer_height < min_ch
            || hdr.crcb_buffer_height > hdr.ya_buffer_height
        {
            return None;
        }
        // SAFETY: Frames[] immediately follows the 24-byte BinkFrameBuffersHeader.
        let sets_base = unsafe { set_ptr.add(std::mem::size_of::<BinkFrameBuffersHeader>()) };
        let mut fills = Vec::new();
        for idx in 0..(hdr.total_frames as usize) {
            // SAFETY: `idx < total_frames <= MAX_FRAME_SETS`.
            let set = unsafe {
                sets_base
                    .add(idx * std::mem::size_of::<BinkFramePlaneSet>())
                    .cast::<BinkFramePlaneSet>()
                    .read_unaligned()
            };
            for (plane, min_w, h, value) in [
                (set.y_plane, hdr.ya_buffer_width, hdr.ya_buffer_height, YUV_BLACK_Y),
                (set.cr_plane, hdr.crcb_buffer_width, hdr.crcb_buffer_height, YUV_BLACK_CHROMA),
                (set.cb_plane, hdr.crcb_buffer_width, hdr.crcb_buffer_height, YUV_BLACK_CHROMA),
            ] {
                if plane.allocate == 0 || plane.buffer.is_null() {
                    continue;
                }
                if (plane.buffer as usize) < 0x10000 {
                    return None;
                }
                if plane.buffer_pitch < min_w || plane.buffer_pitch > min_w.saturating_mul(4) {
                    return None;
                }
                let len = (plane.buffer_pitch as usize).checked_mul(h as usize)?;
                if len == 0 || len > MAX_PLANE_BYTES {
                    return None;
                }
                fills.push(PlaneFill { ptr: plane.buffer as usize, len, value });
            }
        }
        (!fills.is_empty()).then_some(fills)
    }

    fn fill_planes(fills: &[PlaneFill]) {
        for p in fills {
            // SAFETY: validated Bink CPU plane buffer registered for an open movie,
            // written under the `MOVIES` lock before `BinkClose` can complete.
            unsafe {
                std::ptr::write_bytes(p.ptr as *mut u8, p.value, p.len);
            }
        }
    }

    pub(super) fn wrap(dll: &str, name: &str, address: usize) -> usize {
        static FROM_ENV: OnceLock<Mode> = OnceLock::new();
        let mode = *FROM_ENV.get_or_init(|| {
            let mode = mode_from_env(
                std::env::var_os("LARP_SKIP_BINK").as_deref(),
                std::env::var("LARP_SKIP_INTRO").ok().as_deref(),
            );
            if mode != Mode::Off {
                tracing::info!(?mode, "Bink movies are skipped");
            }
            mode
        });
        wrap_with(mode, dll, name, address)
    }

    fn wrap_with(mode: Mode, dll: &str, name: &str, address: usize) -> usize {
        let is_bink = dll
            .get(..4)
            .is_some_and(|start| start.eq_ignore_ascii_case("bink"));
        if mode == Mode::Off || !is_bink || address == 0 {
            return address;
        }
        let Some(i) = NAMES.iter().position(|&n| n == name) else {
            return address;
        };
        let first = ORIGINALS[i].compare_exchange(0, address, Ordering::AcqRel, Ordering::Acquire);
        if first.is_err_and(|bound| bound != address) {
            tracing::warn!(dll, name, "a second Bink DLL: its movies are not skipped");
            return address;
        }
        MODE.store(mode as u8, Ordering::Relaxed);
        WRAPPERS[i] as usize
    }

    fn forward(i: usize, movie: *mut Movie, a: usize, b: usize, c: usize) -> usize {
        let address = ORIGINALS[i].load(Ordering::Acquire);
        // SAFETY: only a bound wrapper calls this; original has the same ABI.
        let original: Export = unsafe { std::mem::transmute::<usize, Export>(address) };
        original(movie, a, b, c)
    }

    fn classify(movie: *mut Movie) -> bool {
        if movie.is_null() {
            return false;
        }
        let key = movie as usize;
        let cached = movies()
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .get(&key)
            .and_then(|st| st.skipped);
        let (skip, first_sighting, log_info) = match cached {
            Some(skip) => (skip, false, None),
            None => {
                let mut map = movies().write().unwrap_or_else(|e| e.into_inner());
                if let Some(skip) = map.get(&key).and_then(|st| st.skipped) {
                    (skip, false, None)
                } else {
                    // SAFETY: valid Bink handle opened by `Bink2Scarlett.dll`.
                    let m = unsafe { &*movie };
                    let (width, height, frames) = (m.width, m.height, m.frames);
                    let looping = m.open_flags & WILL_LOOP != 0;
                    let mode = mode_from_u8(MODE.load(Ordering::Relaxed));
                    let skip = should_skip_movie(
                        mode,
                        MovieInfo { width, height, frames, looping },
                        &FIRST_SEEN,
                        &INTRO_SEEN,
                        crate::render::frames::world_drawn(),
                    );
                    if skip {
                        // SAFETY: as above; published under write lock.
                        unsafe {
                            (*movie).frame_num = frames;
                            (*movie).last_frame_num = frames;
                        }
                    }
                    let entry = map.entry(key).or_default();
                    entry.skipped = Some(skip);
                    if skip && !entry.filled && !entry.planes.is_empty() {
                        fill_planes(&entry.planes);
                        entry.filled = true;
                    }
                    drop(map);
                    (skip, true, Some((width, height, frames, looping)))
                }
            }
        };
        if let Some((width, height, frames, looping)) = log_info {
            tracing::info!(width, height, frames, looping, skip, "Bink movie");
        }
        if skip && !first_sighting {
            // SAFETY: as above.
            unsafe {
                let frames = (*movie).frames;
                (*movie).frame_num = frames;
                (*movie).last_frame_num = frames;
            }
        }
        skip
    }

    extern "system" fn register_frame_buffers(
        movie: *mut Movie,
        set: usize,
        b: usize,
        c: usize,
    ) -> usize {
        let result = forward(REGISTER_FRAME_BUFFERS, movie, set, b, c);
        if mode_from_u8(MODE.load(Ordering::Relaxed)) == Mode::Off {
            return result;
        }
        if !movie.is_null() && set != 0 {
            // SAFETY: valid movie handle and `BINKFRAMEBUFFERS` struct.
            if let Some(fills) = unsafe { extract_plane_fills(movie, set as *const u8) } {
                let key = movie as usize;
                let mut map = movies().write().unwrap_or_else(|e| e.into_inner());
                let entry = map.entry(key).or_default();
                entry.planes = fills;
                if entry.skipped == Some(true) {
                    fill_planes(&entry.planes);
                    entry.filled = true;
                }
            }
        }
        result
    }

    extern "system" fn close(movie: *mut Movie, a: usize, b: usize, c: usize) -> usize {
        if !movie.is_null() {
            movies().write().unwrap_or_else(|e| e.into_inner()).remove(&(movie as usize));
        }
        forward(CLOSE, movie, a, b, c)
    }

    macro_rules! wrapper {
        ($name:ident, $i:literal, $skipped:expr) => {
            extern "system" fn $name(movie: *mut Movie, a: usize, b: usize, c: usize) -> usize {
                if classify(movie) {
                    return $skipped;
                }
                forward($i, movie, a, b, c)
            }
        };
    }

    wrapper!(wait, 1, 0);
    wrapper!(should_skip, 2, 0);
    wrapper!(do_frame, 3, 0);
    wrapper!(do_frame_async, 4, 1);
    wrapper!(do_frame_async_multi, 5, 1);
    wrapper!(do_frame_async_wait, 6, 1);
    wrapper!(next_frame, 7, 0);
    wrapper!(goto, 8, 0);

    #[cfg(test)]
    mod tests {
        use super::*;

        static CALLS: AtomicUsize = AtomicUsize::new(0);
        static CLOSED: AtomicUsize = AtomicUsize::new(0);

        extern "system" fn dll_wait(_: *mut Movie, _: usize, _: usize, _: usize) -> usize {
            CALLS.fetch_add(1, Ordering::Relaxed);
            7
        }
        extern "system" fn dll_close(_: *mut Movie, _: usize, _: usize, _: usize) -> usize {
            CLOSED.fetch_add(1, Ordering::Relaxed);
            0
        }
        extern "system" fn dll_register(_: *mut Movie, _: usize, _: usize, _: usize) -> usize {
            0
        }

        fn movie(w: u32, h: u32, frames: u32, open_flags: u32) -> Box<Movie> {
            Box::new(Movie {
                width: w,
                height: h,
                frames,
                frame_num: 1,
                last_frame_num: 0,
                frame_rate: 30,
                frame_rate_div: 1,
                read_error: 0,
                open_flags,
            })
        }

        #[test]
        fn mode_parsing_and_in_world_tv_protection() {
            assert_eq!(mode_from_env(None, None), Mode::Off);
            assert_eq!(mode_from_env(Some(OsStr::new("0")), None), Mode::Off);
            assert_eq!(mode_from_env(Some(OsStr::new("1")), None), Mode::NotLooping);
            assert_eq!(mode_from_env(Some(OsStr::new(" ALL ")), None), Mode::All);
            assert_eq!(mode_from_env(None, Some("1")), Mode::Intro);

            let first = AtomicBool::new(false);
            let intro_seen = AtomicBool::new(false);
            let info = |width, height, frames, looping| MovieInfo { width, height, frames, looping };
            assert!(should_skip_movie(Mode::NotLooping, info(1920, 1080, 180, false), &first, &intro_seen, false));
            assert!(should_skip_movie(Mode::NotLooping, info(3840, 2160, 450, false), &first, &intro_seen, false));
            assert!(!should_skip_movie(Mode::NotLooping, info(1920, 1080, 4108, false), &first, &intro_seen, false));
            let fresh_intro = AtomicBool::new(false);
            assert!(!should_skip_movie(Mode::NotLooping, info(1920, 1080, 1350, false), &first, &fresh_intro, true));
        }

        #[test]
        fn skipped_startup_intro_fills_neutral_broadcast_black_and_protects_tv() {
            let bind = |mode, name: &str, f: Export| -> Export {
                let addr = wrap_with(mode, "Bink2Scarlett.dll", name, f as usize);
                // SAFETY: `f` or wrapper with matching ABI.
                unsafe { std::mem::transmute::<usize, Export>(addr) }
            };
            assert_eq!(wrap_with(Mode::Off, "Bink2Scarlett.dll", "BinkWait", 0x1000), 0x1000);
            assert_eq!(wrap_with(Mode::All, "other.dll", "BinkWait", 0x1000), 0x1000);

            FIRST_SEEN.store(false, Ordering::Relaxed);
            INTRO_SEEN.store(false, Ordering::Relaxed);
            let register = bind(Mode::NotLooping, "BinkRegisterFrameBuffers", dll_register);
            let wait = bind(Mode::NotLooping, "BinkWait", dll_wait);
            let close = bind(Mode::NotLooping, "BinkClose", dll_close);

            #[repr(C)]
            struct TestFrameBuffers {
                hdr: BinkFrameBuffersHeader,
                frames: [BinkFramePlaneSet; 1],
            }
            let make = |w: u32, h: u32, y: &mut [u8], cr: &mut [u8], cb: &mut [u8]| TestFrameBuffers {
                hdr: BinkFrameBuffersHeader {
                    total_frames: 1,
                    ya_buffer_width: w,
                    ya_buffer_height: h,
                    crcb_buffer_width: w / 2,
                    crcb_buffer_height: h / 2,
                    frame_num: 0,
                },
                frames: [BinkFramePlaneSet {
                    y_plane: BinkPlane { buffer: y.as_mut_ptr(), allocate: 1, buffer_pitch: w },
                    cr_plane: BinkPlane { buffer: cr.as_mut_ptr(), allocate: 1, buffer_pitch: w / 2 },
                    cb_plane: BinkPlane { buffer: cb.as_mut_ptr(), allocate: 1, buffer_pitch: w / 2 },
                    a_plane: BinkPlane { buffer: std::ptr::null_mut(), allocate: 0, buffer_pitch: 0 },
                    h_plane: BinkPlane { buffer: std::ptr::null_mut(), allocate: 0, buffer_pitch: 0 },
                }],
            };

            let mut intro = movie(3840, 2160, 450, 0);
            let intro_ptr: *mut Movie = &mut *intro;
            let mut y = vec![0u8; 3840 * 2160];
            let mut cr = vec![0u8; 1920 * 1080];
            let mut cb = vec![0u8; 1920 * 1080];
            let mut fb = make(3840, 2160, &mut y, &mut cr, &mut cb);
            register(intro_ptr, (&raw mut fb) as usize, 0, 0);
            assert_eq!(wait(intro_ptr, 0, 0, 0), 0);
            assert_eq!(intro.frame_num, 450);
            assert!(y.iter().all(|&b| b == YUV_BLACK_Y));
            assert!(cr.iter().all(|&b| b == YUV_BLACK_CHROMA));
            assert!(cb.iter().all(|&b| b == YUV_BLACK_CHROMA));
            close(intro_ptr, 0, 0, 0);

            // Subsequent in-world 1080p TV plays normally without touching planes.
            let mut tv = movie(1920, 1080, 4108, 0);
            let tv_ptr: *mut Movie = &mut *tv;
            let mut ty = vec![42u8; 1920 * 1080];
            let mut tcr = vec![99u8; 960 * 540];
            let mut tcb = vec![77u8; 960 * 540];
            let mut tfb = make(1920, 1080, &mut ty, &mut tcr, &mut tcb);
            register(tv_ptr, (&raw mut tfb) as usize, 0, 0);
            assert_eq!(wait(tv_ptr, 0, 0, 0), 7);
            assert_eq!(tv.frame_num, 1);
            assert!(ty.iter().all(|&b| b == 42));
            assert!(tcr.iter().all(|&b| b == 99));
            assert!(tcb.iter().all(|&b| b == 77));
            close(tv_ptr, 0, 0, 0);
            assert!(movies().read().unwrap().is_empty());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// (Mapped only: none of its code runs.)
    #[test]
    #[ignore = "needs the game's program and its folder (HUSTLER_TEST_PROGRAM, HUSTLER_TEST_GAME)"]
    fn the_library_has_all_the_program_asks_it_for() {
        let of = |name: &str| std::path::PathBuf::from(std::env::var_os(name).unwrap());
        let info = ImageInfo::parse(&std::fs::read(of("HUSTLER_TEST_PROGRAM")).unwrap()).unwrap();
        let copies = std::env::temp_dir().join(format!("hustler-movies-{}", std::process::id()));
        let own = [super::super::memory::imports(0x1000), super::super::threads::imports()].concat();
        let places = places(&info, &of("HUSTLER_TEST_GAME"), &copies, &own).unwrap();
        assert_eq!(places.len(), 23);
        let library = &libraries()[0].1;
        assert!(places.iter().all(|&(_, at)| (library.base()..library.base() + library.info().size_of_image as usize).contains(&at)));
        // What it asks for is there, and ours where we have it.
        let slot = |dll: &str, name: &str| imports::of_library(library.info(), dll).find(|(_, symbol)| symbol.to_string() == name).unwrap().0;
        // SAFETY: slots of the image just mapped.
        let holds = |dll: &str, name: &str| unsafe { crate::title::get::<usize>(library.base() + slot(dll, name) as usize) };
        let ours = |name: &str| own.iter().find(|ours| ours.1 == name).unwrap().2;
        assert_eq!(holds("api-ms-win-core-processthreads-l1-1-0.dll", "CreateThread"), ours("CreateThread"));
        assert_eq!(holds("xmem.dll", "XMemAlloc"), ours("XMemAlloc"));
        assert!(holds("api-ms-win-core-synch-l1-2-0.dll", "Sleep") > 0x1_0000);
    }
}
