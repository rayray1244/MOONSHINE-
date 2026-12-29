//! The game's threads and the process they run in (docs/PC_SYSTEM.md, "Threads").
//!
//! The engine lays its threads out for the console: each on one of fourteen processors, some of them far above the rest. Windows knows better
//! where they run on a PC, so its wishes for places are not passed on. What its arithmetic counts on is kept: numbers next to nothing are nothing.
use std::cell::Cell;
use std::collections::{BTreeMap, HashSet};
use std::ffi::c_void;
use std::sync::OnceLock;

use windows_sys::Win32::Foundation::HANDLE;
use windows_sys::Win32::Media::timeBeginPeriod;
use windows_sys::Win32::Security::SECURITY_ATTRIBUTES;
use windows_sys::Win32::System::LibraryLoader::{GetModuleHandleA, GetProcAddress};
use windows_sys::Win32::System::Power::{ES_CONTINUOUS, ES_DISPLAY_REQUIRED, ES_SYSTEM_REQUIRED, SetThreadExecutionState};
use windows_sys::Win32::System::SystemInformation::{
    CpuSetInformation, GROUP_AFFINITY, GetLogicalProcessorInformationEx, RelationCache,
    SYSTEM_CPU_SET_INFORMATION, SYSTEM_CPU_SET_INFORMATION_ALLOCATED,
    SYSTEM_CPU_SET_INFORMATION_ALLOCATED_TO_TARGET_PROCESS,
};
use windows_sys::Win32::System::Threading::*;
use windows_sys::Win32::UI::HiDpi::{DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetProcessDpiAwarenessContext};

use super::imports::Ours;

const CONSOLE_PROCESSORS: usize = 14;
const MIN_OFFLOAD_CORES: usize = 4;
const DEDICATED_DSTORAGE_ECORES: usize = 8;

fn env_is_off(value: Option<&str>) -> bool {
    value.is_some_and(|v| {
        let s = v.trim();
        s.eq_ignore_ascii_case("0")
            || s.eq_ignore_ascii_case("off")
            || s.eq_ignore_ascii_case("false")
            || s.eq_ignore_ascii_case("no")
    })
}

fn env_is_on(value: Option<&str>) -> bool {
    value.is_some_and(|v| {
        let s = v.trim();
        s.eq_ignore_ascii_case("1")
            || s.eq_ignore_ascii_case("on")
            || s.eq_ignore_ascii_case("true")
            || s.eq_ignore_ascii_case("yes")
    })
}

fn ecoqos_disable_enabled() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| !env_is_off(std::env::var("LARP_DISABLE_ECOQOS").ok().as_deref()))
}

type GetCpuSetsFn = unsafe extern "system" fn(*mut u8, u32, *mut u32, HANDLE, u32) -> i32;
type SetCpuSetsFn = unsafe extern "system" fn(HANDLE, *const u32, u32) -> i32;

struct CpuSetApi {
    get: GetCpuSetsFn,
    set: SetCpuSetsFn,
}

fn cpu_set_api() -> Option<&'static CpuSetApi> {
    static API: OnceLock<Option<CpuSetApi>> = OnceLock::new();
    API.get_or_init(|| {
        // SAFETY: `kernel32.dll` is always loaded in Win32 processes; static NUL-terminated names.
        unsafe {
            let kernel32 = GetModuleHandleA(c"kernel32.dll".as_ptr().cast());
            if kernel32.is_null() {
                return None;
            }
            let get = GetProcAddress(kernel32, c"GetSystemCpuSetInformation".as_ptr().cast())?;
            let set = GetProcAddress(kernel32, c"SetThreadSelectedCpuSets".as_ptr().cast())?;
            Some(CpuSetApi {
                get: std::mem::transmute::<unsafe extern "system" fn() -> isize, GetCpuSetsFn>(get),
                set: std::mem::transmute::<unsafe extern "system" fn() -> isize, SetCpuSetsFn>(set),
            })
        }
    })
    .as_ref()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct CpuSetEntry {
    id: u32,
    group: u16,
    logical: u8,
    llc: u32,
    efficiency: u8,
    l3_size: u64,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
enum TopologyKind {
    #[default]
    Uniform,
    Hybrid,
    AsymmetricX3d,
    SymmetricMultiCcd,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct Topology {
    kind: TopologyKind,
    total_logical: usize,
    frame_sets: Vec<u32>,
    bg_sets: Vec<u32>,
    bg_enabled: bool,
    dstorage_ecores: bool,
}

impl Topology {
    fn bg_offload_active(&self) -> bool {
        self.bg_enabled
            && self.bg_sets.len() >= MIN_OFFLOAD_CORES
            && self.frame_sets.len() >= MIN_OFFLOAD_CORES
    }
}

struct L3Domain {
    size: u64,
    groups: Vec<(u16, u64)>,
}

fn word_le(bytes: &[u8], at: usize, n: usize) -> u64 {
    bytes[at..at + n].iter().rev().fold(0u64, |v, &b| (v << 8) | u64::from(b))
}

fn host_l3_domains() -> Vec<L3Domain> {
    const ENTRY: usize = 56;
    let mut len = 0u32;
    // SAFETY: queries required byte length for `RelationCache`.
    unsafe { GetLogicalProcessorInformationEx(RelationCache, std::ptr::null_mut(), &mut len) };
    if len == 0 {
        return Vec::new();
    }
    let mut words = vec![0u64; (len as usize).div_ceil(8)];
    // SAFETY: `words` is 8-byte aligned and holds at least `len` writable bytes.
    let ok = unsafe { GetLogicalProcessorInformationEx(RelationCache, words.as_mut_ptr().cast(), &mut len) };
    if ok == 0 || len == 0 || (len as usize) > words.len() * 8 {
        return Vec::new();
    }
    // SAFETY: `words` holds `len` bytes initialized by Windows.
    let bytes = unsafe { std::slice::from_raw_parts(words.as_ptr().cast::<u8>(), len as usize) };
    let mut domains = Vec::new();
    let mut at = 0usize;
    while at + 8 <= bytes.len() {
        let rel = word_le(bytes, at, 4) as i32;
        let size_bytes = word_le(bytes, at + 4, 4) as usize;
        if size_bytes < 8 || at + size_bytes > bytes.len() {
            break;
        }
        let entry = &bytes[at..at + size_bytes];
        at += size_bytes;
        if rel != RelationCache || entry.len() < ENTRY || entry[8] != 3 {
            continue;
        }
        let cache_size = word_le(entry, 12, 4);
        let group_count = (word_le(entry, 38, 2) as usize).max(1);
        let mut groups = Vec::with_capacity(group_count);
        for g in 0..group_count {
            let base = 40 + g * 16;
            if base + 16 > entry.len() {
                break;
            }
            let mask = word_le(entry, base, 8);
            let group = word_le(entry, base + 8, 2) as u16;
            if mask != 0 {
                groups.push((group, mask));
            }
        }
        if groups.is_empty() {
            continue;
        }
        groups.sort_unstable();
        groups.dedup();
        if !domains.iter().any(|d: &L3Domain| d.size == cache_size && d.groups == groups) {
            domains.push(L3Domain { size: cache_size, groups });
        }
    }
    domains.sort_unstable_by_key(|d| {
        d.groups
            .iter()
            .map(|&(g, m)| (g, m.trailing_zeros()))
            .min()
            .unwrap_or((u16::MAX, u32::MAX))
    });
    domains
}

fn query_host_cpu_sets() -> Vec<CpuSetEntry> {
    let Some(api) = cpu_set_api() else {
        return Vec::new();
    };
    // SAFETY: pseudo-handle for the current process.
    let process = unsafe { GetCurrentProcess() };
    let mut len = 0u32;
    // SAFETY: queries required byte length for system CPU sets.
    unsafe { (api.get)(std::ptr::null_mut(), 0, &mut len, process, 0) };
    if len == 0 {
        return Vec::new();
    }
    let mut words = vec![0u64; (len as usize).div_ceil(8)];
    let Ok(cap) = u32::try_from(words.len() * 8) else {
        return Vec::new();
    };
    // SAFETY: `words` is 8-byte aligned and holds `cap` writable bytes.
    let ok = unsafe { (api.get)(words.as_mut_ptr().cast(), cap, &mut len, process, 0) };
    if ok == 0 || len == 0 || (len as usize) > words.len() * 8 {
        return Vec::new();
    }
    // SAFETY: `words` holds `len` bytes initialized by `GetSystemCpuSetInformation`.
    let bytes = unsafe { std::slice::from_raw_parts(words.as_ptr().cast::<u8>(), len as usize) };
    let domains = host_l3_domains();
    let mut cpus = Vec::new();
    let mut offset = 0usize;
    while offset + 8 <= bytes.len() {
        let size = u32::from_le_bytes([
            bytes[offset],
            bytes[offset + 1],
            bytes[offset + 2],
            bytes[offset + 3],
        ]) as usize;
        if size < size_of::<SYSTEM_CPU_SET_INFORMATION>() || offset + size > bytes.len() {
            break;
        }
        // SAFETY: `offset + size <= bytes.len()` and `size >= size_of::<SYSTEM_CPU_SET_INFORMATION>()`.
        let info = unsafe {
            bytes
                .as_ptr()
                .add(offset)
                .cast::<SYSTEM_CPU_SET_INFORMATION>()
                .read_unaligned()
        };
        if info.Type == CpuSetInformation {
            // SAFETY: `info.Type == CpuSetInformation` selects `Anonymous.CpuSet`.
            let cs = unsafe { info.Anonymous.CpuSet };
            // SAFETY: `AllFlags` is the byte view of the bitfield union.
            let flags = unsafe { cs.Anonymous1.AllFlags };
            let foreign = (flags & SYSTEM_CPU_SET_INFORMATION_ALLOCATED as u8) != 0
                && (flags & SYSTEM_CPU_SET_INFORMATION_ALLOCATED_TO_TARGET_PROCESS as u8) == 0;
            if !foreign && cs.LogicalProcessorIndex < 64 {
                let bit = 1u64 << cs.LogicalProcessorIndex;
                let (llc, l3_size) = domains
                    .iter()
                    .enumerate()
                    .find(|(_, d)| d.groups.iter().any(|&(g, m)| g == cs.Group && (m & bit) != 0))
                    .map_or_else(
                        || (((u32::from(cs.Group)) << 8) | u32::from(cs.LastLevelCacheIndex), 0),
                        |(idx, d)| (idx as u32, d.size),
                    );
                cpus.push(CpuSetEntry {
                    id: cs.Id,
                    group: cs.Group,
                    logical: cs.LogicalProcessorIndex,
                    llc,
                    efficiency: cs.EfficiencyClass,
                    l3_size,
                });
            }
        }
        offset += size;
    }
    // On single-group hosts, respect explicit process affinity restrictions.
    if !cpus.is_empty() && cpus.iter().all(|c| c.group == 0) {
        let (mut allowed, mut system) = (0usize, 0usize);
        // SAFETY: current process pseudo-handle and writable affinity masks.
        if unsafe { GetProcessAffinityMask(process, &mut allowed, &mut system) } != 0 && allowed != 0 {
            let allowed = allowed as u64;
            cpus.retain(|c| ((allowed >> c.logical) & 1) != 0);
        }
    }
    cpus
}

/// Partitions logical CPUs into frame/title vs background CPU sets.
/// On uniform single-CCD CPUs (e.g. Ryzen 7 9800X3D, Ryzen 7 7700), both
/// `frame_sets` and `bg_sets` are empty (100% zero-op).
fn partition_topology(
    cpus: &[CpuSetEntry],
    bg_env: Option<&str>,
    dstorage_env: Option<&str>,
) -> Topology {
    let total_logical = cpus.len();
    if total_logical == 0 {
        return Topology::default();
    }
    let max_eff = cpus.iter().map(|c| c.efficiency).max().unwrap_or(0);
    let min_eff = cpus.iter().map(|c| c.efficiency).min().unwrap_or(0);
    let hybrid_eff = max_eff > min_eff;
    let fast: Vec<&CpuSetEntry> = cpus.iter().filter(|c| c.efficiency == max_eff).collect();

    let mut domains: BTreeMap<u32, (u64, usize, (u16, u8))> = BTreeMap::new();
    for &c in &fast {
        domains
            .entry(c.llc)
            .and_modify(|(sz, count, pos)| {
                *sz = (*sz).max(c.l3_size);
                *count += 1;
                *pos = (*pos).min((c.group, c.logical));
            })
            .or_insert((c.l3_size, 1, (c.group, c.logical)));
    }

    let (kind, preferred): (TopologyKind, Vec<&CpuSetEntry>) = if domains.len() <= 1 {
        (if hybrid_eff { TopologyKind::Hybrid } else { TopologyKind::Uniform }, fast)
    } else {
        let max_l3 = domains.values().map(|&(sz, _, _)| sz).max().unwrap_or(0);
        let min_l3 = domains.values().map(|&(sz, _, _)| sz).min().unwrap_or(0);
        let asymmetric_l3 = max_l3 > min_l3 && max_l3 > 0;
        let mut candidates: Vec<(u32, usize, (u16, u8))> = domains
            .iter()
            .filter(|&(_, &(sz, _, _))| !asymmetric_l3 || sz == max_l3)
            .map(|(&llc, &(_, count, pos))| (llc, count, pos))
            .collect();
        candidates.sort_unstable_by_key(|&(_, _, pos)| pos);
        let (chosen_llcs, split_kind) = if candidates.len() == 1 {
            (vec![candidates[0].0], TopologyKind::AsymmetricX3d)
        } else if let Some(&(llc, _, _)) = candidates.iter().find(|&&(_, count, _)| count >= CONSOLE_PROCESSORS) {
            (
                vec![llc],
                if asymmetric_l3 { TopologyKind::AsymmetricX3d } else { TopologyKind::SymmetricMultiCcd },
            )
        } else {
            (
                candidates.into_iter().map(|(llc, _, _)| llc).collect(),
                if hybrid_eff { TopologyKind::Hybrid } else { TopologyKind::Uniform },
            )
        };
        let kind = if hybrid_eff { TopologyKind::Hybrid } else { split_kind };
        let chosen: Vec<&CpuSetEntry> = fast.into_iter().filter(|c| chosen_llcs.contains(&c.llc)).collect();
        (kind, chosen)
    };

    if preferred.len() == total_logical {
        return Topology {
            kind: TopologyKind::Uniform,
            total_logical,
            frame_sets: Vec::new(),
            bg_sets: Vec::new(),
            bg_enabled: false,
            dstorage_ecores: false,
        };
    }

    let frame_sets: Vec<u32> = preferred.iter().map(|c| c.id).collect();
    let frame_lookup: HashSet<u32> = frame_sets.iter().copied().collect();
    let bg_sets: Vec<u32> = cpus
        .iter()
        .filter(|c| !frame_lookup.contains(&c.id))
        .map(|c| c.id)
        .collect();
    let bg_enabled = !env_is_off(bg_env);
    let bg_usable = bg_enabled
        && bg_sets.len() >= MIN_OFFLOAD_CORES
        && frame_sets.len() >= MIN_OFFLOAD_CORES;
    let dstorage_ecores = if !bg_usable {
        false
    } else if env_is_on(dstorage_env) {
        true
    } else if env_is_off(dstorage_env) {
        false
    } else {
        bg_sets.len() >= DEDICATED_DSTORAGE_ECORES
    };

    Topology {
        kind,
        total_logical,
        frame_sets,
        bg_sets,
        bg_enabled,
        dstorage_ecores,
    }
}

fn topology() -> &'static Topology {
    static TOPO: OnceLock<Topology> = OnceLock::new();
    TOPO.get_or_init(|| {
        let cpus = query_host_cpu_sets();
        partition_topology(
            &cpus,
            std::env::var("LARP_BG_ECORES").ok().as_deref(),
            std::env::var("LARP_DSTORAGE_ECORES").ok().as_deref(),
        )
    })
}

fn set_thread_ecoqos_disabled(thread: HANDLE) {
    if !ecoqos_disable_enabled() {
        return;
    }
    let state = THREAD_POWER_THROTTLING_STATE {
        Version: THREAD_POWER_THROTTLING_CURRENT_VERSION,
        ControlMask: THREAD_POWER_THROTTLING_EXECUTION_SPEED,
        StateMask: 0,
    };
    // SAFETY: valid thread handle and properly sized power-throttling state struct.
    unsafe {
        SetThreadInformation(
            thread,
            ThreadPowerThrottling,
            (&raw const state).cast(),
            size_of_val(&state) as u32,
        );
    }
}

/// Disables EcoQoS execution-speed throttling on the calling thread unless
/// `LARP_DISABLE_ECOQOS=0` is set.
pub(crate) fn disable_thread_ecoqos() {
    // SAFETY: pseudo-handle for the calling thread.
    set_thread_ecoqos_disabled(unsafe { GetCurrentThread() });
}

/// Soft-binds the calling title or frame thread to P-cores / 3D V-Cache CCD on
/// hybrid or multi-CCD CPUs (zero-op on uniform single-CCD CPUs) and disables
/// thread EcoQoS throttling.
pub(crate) fn bind_frame_thread() {
    disable_thread_ecoqos();
    let topo = topology();
    if topo.frame_sets.is_empty() {
        return;
    }
    let Some(api) = cpu_set_api() else { return };
    let Ok(count) = u32::try_from(topo.frame_sets.len()) else { return };
    // SAFETY: calling thread pseudo-handle and contiguous slice of CPU Set IDs.
    unsafe {
        (api.set)(GetCurrentThread(), topo.frame_sets.as_ptr(), count);
    }
}

// Per-thread cache of background CPU-set state: 0 = untouched, 1 = on bg_sets, 2 = all cores + EcoQoS off.
thread_local! {
    static BG_STATE: Cell<u8> = const { Cell::new(0) };
}

/// Soft-binds (`on = true`) the calling worker thread to E-cores / non-V-Cache CCD
/// when available and enabled (`LARP_BG_ECORES`, >=4 bg and >=4 frame threads), or
/// releases it to all cores (`on = false`) and disables EcoQoS for urgent work.
/// Zero CPU-set syscalls on uniform single-CCD CPUs.
pub(crate) fn bind_background_thread(on: bool) {
    let topo = topology();
    if on && topo.bg_offload_active() {
        if BG_STATE.get() == 1 {
            return;
        }
        if let Some(api) = cpu_set_api()
            && let Ok(count) = u32::try_from(topo.bg_sets.len())
        {
            // SAFETY: calling thread pseudo-handle and contiguous slice of bg CPU Set IDs.
            unsafe {
                (api.set)(GetCurrentThread(), topo.bg_sets.as_ptr(), count);
            }
        }
        BG_STATE.set(1);
    } else if !on {
        if BG_STATE.get() == 2 {
            return;
        }
        if BG_STATE.get() == 1
            && let Some(api) = cpu_set_api()
        {
            // SAFETY: count 0 with null pointer resets thread CPU sets to all allowed cores.
            unsafe {
                (api.set)(GetCurrentThread(), std::ptr::null(), 0);
            }
        }
        disable_thread_ecoqos();
        BG_STATE.set(2);
    }
}

/// Releases another worker thread from background CPU sets and disables its
/// EcoQoS when a draw thread urgently waits on it (`Made::hurry`).
///
/// # Safety
/// `thread` must be a valid thread handle with `THREAD_SET_INFORMATION` rights.
pub(crate) unsafe fn promote_background_thread(thread: HANDLE) {
    let topo = topology();
    if topo.bg_offload_active()
        && let Some(api) = cpu_set_api()
    {
        // SAFETY: caller guarantees valid thread handle with set-information rights.
        unsafe {
            (api.set)(thread, std::ptr::null(), 0);
        }
    }
    set_thread_ecoqos_disabled(thread);
}

/// Updates this worker thread's cached background placement state after another
/// thread externally promoted it via [`promote_background_thread`].
pub(crate) fn on_background_promoted() {
    BG_STATE.set(2);
}

/// Soft-binds a file decompression worker (`pc-reads-*`) to background E-cores
/// or non-V-Cache CCD when `dstorage_ecores` is active (`>= 8` bg threads by
/// default per `#1896`, overridable via `LARP_DSTORAGE_ECORES=1|0`); no-op otherwise.
pub(crate) fn bind_dstorage_thread() {
    if topology().dstorage_ecores {
        bind_background_thread(true);
    }
}

pub(super) fn imports() -> Vec<Ours> {
    const THREADS: &str = "api-ms-win-core-processthreads-l1-1-0.dll";
    vec![
        (THREADS, "CreateThread", create as *const () as usize),
        (THREADS, "SetThreadPriority", priority as *const () as usize),
        ("api-ms-win-core-processthreads-l1-1-2.dll", "SetProcessPriorityBoost", boost as *const () as usize),
        ("api-ms-win-core-processtopology-l1-1-0.dll", "SetThreadGroupAffinity", place as *const () as usize),
    ]
}

/// What the process asks of Windows for as long as the game runs. On its first thread, before there is a window.
pub(super) fn process() {
    let disable_ecoqos = ecoqos_disable_enabled();
    // SAFETY: plain settings of this process and this thread.
    unsafe {
        // It counts in the screen's own pixels.
        SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        // The engine paces itself with waits of a few milliseconds, which take up to sixteen unless one asks. And it is not slowed down when its
        // window is behind another. (Each by itself: older versions of Windows know only the first.)
        if disable_ecoqos {
            let never = PROCESS_POWER_THROTTLING_STATE {
                Version: PROCESS_POWER_THROTTLING_CURRENT_VERSION,
                ControlMask: PROCESS_POWER_THROTTLING_EXECUTION_SPEED,
                StateMask: 0,
            };
            let bytes = size_of_val(&never) as u32;
            SetProcessInformation(GetCurrentProcess(), ProcessPowerThrottling, (&raw const never).cast(), bytes);
        }
        let timer = PROCESS_POWER_THROTTLING_STATE {
            Version: PROCESS_POWER_THROTTLING_CURRENT_VERSION,
            ControlMask: PROCESS_POWER_THROTTLING_IGNORE_TIMER_RESOLUTION,
            StateMask: 0,
        };
        let bytes = size_of_val(&timer) as u32;
        SetProcessInformation(GetCurrentProcess(), ProcessPowerThrottling, (&raw const timer).cast(), bytes);
        timeBeginPeriod(1);
        // The screen stays on. (Somebody with a gamepad touches neither keys nor mouse.)
        SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED | ES_DISPLAY_REQUIRED);
    }
    let topo = topology();
    if topo.frame_sets.is_empty() {
        tracing::info!(
            logical = topo.total_logical,
            ecoqos_disabled = disable_ecoqos,
            "thread placement: uniform single-CCD CPU; CPU-set binding is a zero-op"
        );
    } else {
        tracing::info!(
            kind = ?topo.kind,
            logical = topo.total_logical,
            frame = topo.frame_sets.len(),
            background = topo.bg_sets.len(),
            bg_offload = topo.bg_offload_active(),
            dstorage_ecores = topo.dstorage_ecores,
            ecoqos_disabled = disable_ecoqos,
            "thread placement: hybrid/multi-CCD CPU-set scheduling active"
        );
    }
    bind_frame_thread();
    near_nothing_is_nothing();
}

/// On this thread numbers too small to be written in the usual way count as zero, as in every thread of the game's on the console.
fn near_nothing_is_nothing() {
    const RESULTS: u32 = 0x8000;
    const OPERANDS: u32 = 0x0040;
    let mut control = 0u32;
    // SAFETY: the thread's own control word for such arithmetic.
    unsafe {
        std::arch::asm!("stmxcsr [{}]", in(reg) &raw mut control, options(nostack));
        control |= RESULTS | OPERANDS;
        std::arch::asm!("ldmxcsr [{}]", in(reg) &raw const control, options(nostack));
    }
}

struct Begins {
    routine: LPTHREAD_START_ROUTINE,
    own: *mut c_void,
}

unsafe extern "system" fn begins(at: *mut c_void) -> u32 {
    // SAFETY: made by `create` for this thread alone.
    let Begins { routine, own } = *unsafe { Box::from_raw(at.cast::<Begins>()) };
    bind_frame_thread();
    near_nothing_is_nothing();
    // SAFETY: the engine's routine, with what it wants to have there.
    routine.map_or(0, |routine| unsafe { routine(own) })
}

unsafe extern "system" fn create(
    security: *const SECURITY_ATTRIBUTES,
    stack: usize,
    routine: LPTHREAD_START_ROUTINE,
    own: *mut c_void,
    flags: u32,
    number: *mut u32,
) -> HANDLE {
    let at = Box::into_raw(Box::new(Begins { routine, own }));
    // SAFETY: as the engine asked, with ours in front.
    unsafe {
        let thread = CreateThread(security, stack, Some(begins), at.cast(), flags, number);
        if thread.is_null() {
            drop(Box::from_raw(at));
        }
        thread
    }
}

/// How high a thread may stand where there are few processors: the engine's many threads far above the rest would leave the driver's none.
fn at_most(wish: i32, processors: usize) -> i32 {
    const FEW: usize = 12;
    if processors <= FEW && (THREAD_PRIORITY_ABOVE_NORMAL + 1..THREAD_PRIORITY_TIME_CRITICAL).contains(&wish) {
        THREAD_PRIORITY_ABOVE_NORMAL
    } else {
        wish
    }
}

extern "system" fn priority(thread: HANDLE, wish: i32) -> i32 {
    static PROCESSORS: OnceLock<usize> = OnceLock::new();
    let processors = *PROCESSORS.get_or_init(|| std::thread::available_parallelism().map_or(1, |n| n.get()));
    // SAFETY: the engine's thread.
    unsafe { SetThreadPriority(thread, at_most(wish, processors)) }
}

/// (Windows lifts a thread that was just woken a little. The console's games do without.)
extern "system" fn boost(_process: HANDLE, _off: i32) -> i32 {
    1
}

/// The thread stays where Windows puts it.
extern "system" fn place(thread: HANDLE, _wish: *const GROUP_AFFINITY, before: *mut GROUP_AFFINITY) -> i32 {
    // SAFETY: the engine's thread, and its room for the answer.
    if before.is_null() { 1 } else { unsafe { GetThreadGroupAffinity(thread, before) } }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn control() -> u32 {
        let mut control = 0u32;
        // SAFETY: as above.
        unsafe { std::arch::asm!("stmxcsr [{}]", in(reg) &raw mut control, options(nostack)) };
        control & 0x8040
    }

    #[test]
    fn a_thread_of_the_games_begins_with_its_arithmetic() {
        unsafe extern "system" fn routine(own: *mut c_void) -> u32 {
            // SAFETY: the test's own number.
            unsafe { own.cast::<u32>().write(control()) };
            41
        }
        let mut seen = 0u32;
        // SAFETY: a thread that is waited for.
        unsafe {
            let thread = create(std::ptr::null(), 0, Some(routine), (&raw mut seen).cast(), 0, std::ptr::null_mut());
            assert!(!thread.is_null());
            WaitForSingleObject(thread, INFINITE);
            let mut code = 0;
            assert!(GetExitCodeThread(thread, &mut code) != 0 && code == 41);
        }
        assert_eq!((seen, control()), (0x8040, 0));
    }

    #[test]
    fn few_processors_hold_priorities_down() {
        let all = [-15, -1, 0, 1, 2, 15];
        assert_eq!(all.map(|wish| at_most(wish, 8)), [-15, -1, 0, 1, 1, 15]);
        assert_eq!(all.map(|wish| at_most(wish, 16)), all);
    }

    #[test]
    fn places_are_asked_for_and_not_taken() {
        // SAFETY: this thread, and room for the answer.
        unsafe {
            let (mut now, mut before): (GROUP_AFFINITY, GROUP_AFFINITY) = (std::mem::zeroed(), std::mem::zeroed());
            let wish = GROUP_AFFINITY { Mask: 1, Group: 0, Reserved: [0; 3] };
            assert_eq!(place(GetCurrentThread(), &wish, &mut before), 1);
            assert!(GetThreadGroupAffinity(GetCurrentThread(), &mut now) != 0);
            assert!(before.Mask == now.Mask && now.Mask.count_ones() > 1);
        }
    }

    fn cpu(id: u32, group: u16, logical: u8, llc: u32, efficiency: u8, l3_mb: u64) -> CpuSetEntry {
        CpuSetEntry { id, group, logical, llc, efficiency, l3_size: l3_mb << 20 }
    }

    #[test]
    fn hybrid_intel_8p_16e_partitions_p_and_e_cores_with_dstorage_offload() {
        let mut cpus = Vec::new();
        for i in 0..16u8 {
            cpus.push(cpu(256 + u32::from(i), 0, i, 0, 1, 36));
        }
        for i in 0..16u8 {
            cpus.push(cpu(272 + u32::from(i), 0, 16 + i, 0, 0, 36));
        }
        let topo = partition_topology(&cpus, None, None);
        assert_eq!(topo.kind, TopologyKind::Hybrid);
        assert_eq!(topo.frame_sets.len(), 16);
        assert_eq!(topo.bg_sets.len(), 16);
        assert!(topo.bg_offload_active());
        assert!(topo.dstorage_ecores);
        assert!(topo.frame_sets.iter().all(|&id| (256..272).contains(&id)));
        assert!(topo.bg_sets.iter().all(|&id| (272..288).contains(&id)));

        // LARP_BG_ECORES=0 disables background & dstorage offload while keeping frame P-core preference.
        let bg_off = partition_topology(&cpus, Some("0"), None);
        assert_eq!(bg_off.frame_sets.len(), 16);
        assert!(!bg_off.bg_offload_active());
        assert!(!bg_off.dstorage_ecores);
    }

    #[test]
    fn hybrid_intel_6p_4e_honors_dstorage_8_ecore_guard_and_overrides() {
        let mut cpus = Vec::new();
        for i in 0..12u8 {
            cpus.push(cpu(256 + u32::from(i), 0, i, 0, 1, 20));
        }
        for i in 0..4u8 {
            cpus.push(cpu(268 + u32::from(i), 0, 12 + i, 0, 0, 20));
        }
        let topo = partition_topology(&cpus, None, None);
        assert_eq!(topo.kind, TopologyKind::Hybrid);
        assert_eq!(topo.frame_sets.len(), 12);
        assert_eq!(topo.bg_sets.len(), 4);
        assert!(topo.bg_offload_active());
        // #1896 guard: fewer than 8 E-cores keeps DStorage unbound by default.
        assert!(!topo.dstorage_ecores);

        let forced_on = partition_topology(&cpus, None, Some("1"));
        assert!(forced_on.dstorage_ecores);

        let forced_off = partition_topology(&cpus, None, Some("0"));
        assert!(!forced_off.dstorage_ecores);
    }

    #[test]
    fn asymmetric_amd_9950x3d_binds_vcache_ccd_for_frames_and_second_ccd_for_background() {
        let mut cpus = Vec::new();
        for i in 0..16u8 {
            cpus.push(cpu(256 + u32::from(i), 0, i, 0, 0, 96));
        }
        for i in 16..32u8 {
            cpus.push(cpu(256 + u32::from(i), 0, i, 1, 0, 32));
        }
        let topo = partition_topology(&cpus, None, None);
        assert_eq!(topo.kind, TopologyKind::AsymmetricX3d);
        assert_eq!(topo.frame_sets.len(), 16);
        assert_eq!(topo.bg_sets.len(), 16);
        assert!(topo.bg_offload_active());
        assert!(topo.dstorage_ecores);
        assert!(topo.frame_sets.iter().all(|&id| (256..272).contains(&id)));
        assert!(topo.bg_sets.iter().all(|&id| (272..288).contains(&id)));
    }

    #[test]
    fn uniform_single_ccd_amd_9800x3d_is_zero_op() {
        let cpus: Vec<_> = (0..16u8).map(|i| cpu(256 + u32::from(i), 0, i, 0, 0, 96)).collect();
        let topo = partition_topology(&cpus, None, Some("1"));
        assert_eq!(topo.kind, TopologyKind::Uniform);
        assert!(topo.frame_sets.is_empty());
        assert!(topo.bg_sets.is_empty());
        assert!(!topo.bg_offload_active());
        assert!(!topo.dstorage_ecores);
    }

    #[test]
    fn symmetric_multi_ccd_splits_only_when_lowest_ccd_has_at_least_14_threads() {
        // 16T + 16T (e.g. Ryzen 9 9950X): CCD0 >= 14 -> split.
        let mut r9950x = Vec::new();
        for i in 0..32u8 {
            r9950x.push(cpu(256 + u32::from(i), 0, i, u32::from(i / 16), 0, 32));
        }
        let split = partition_topology(&r9950x, None, None);
        assert_eq!(split.kind, TopologyKind::SymmetricMultiCcd);
        assert_eq!(split.frame_sets.len(), 16);
        assert_eq!(split.bg_sets.len(), 16);
        assert!(split.dstorage_ecores);

        // 12T + 12T (e.g. Ryzen 9 7900X): each CCD < 14 -> zero-op uniform.
        let mut r7900x = Vec::new();
        for i in 0..24u8 {
            r7900x.push(cpu(256 + u32::from(i), 0, i, u32::from(i / 12), 0, 32));
        }
        let uniform = partition_topology(&r7900x, None, None);
        assert_eq!(uniform.kind, TopologyKind::Uniform);
        assert!(uniform.frame_sets.is_empty());
        assert!(uniform.bg_sets.is_empty());
        assert!(!uniform.dstorage_ecores);
    }
}
