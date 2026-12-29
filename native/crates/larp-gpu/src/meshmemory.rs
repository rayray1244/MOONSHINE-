//! What mesh programs hand to their pixel programs through the card's memory instead of through the
//! card's own room for mesh outputs (`LARP_MESH_MEMORY`, default ON on NVIDIA Wave32 GPUs, instant
//! `LARP_MESH_MEMORY=0` opt-out, or `LARP_MESH_MEMORY=1|on` on any card).
//!
//! An NVIDIA card keeps all a mesh group hands on, at the size its program declares, in a small memory
//! of the shader unit for as long as the group runs. The title's programs declare 128 vertices with 25
//! to 62 values each: 12 to 32 KB, one or two groups a unit at a time, each waiting for its reads of
//! memory while the unit stands. On an RTX 5070 a frame's 26,000 groups (3.3 million triangles) took
//! 5 to 6 ms so, at half the card's power.
//!
//! So a pipeline of a mesh and a pixel program can have a second form (`crate::pipeline::memory_pipeline`,
//! `larp_shader::emit::translate_through_memory`): the mesh program writes a record of each vertex into
//! the one buffer made here, and hands on the position and the record's address; the pixel program reads
//! its triangle's three records and weighs them. The rest of the pipeline, and what it draws, is the same.
//! The plain form is drawn with until the second one is made, and wherever there is none: a program
//! that is replaced, writes memory or hands on few values ([`worth`]).

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, Once, OnceLock};

use windows::Win32::Graphics::Direct3D12::ID3D12Resource;

/// The buffer the records go into, and its address.
struct Buffer {
    _buffer: ID3D12Resource,
    gpu: u64,
}

// SAFETY: a D3D12 resource is free-threaded, and nothing changes the pair once made.
unsafe impl Send for Buffer {}
// SAFETY: as above.
unsafe impl Sync for Buffer {}

const UNINIT: u64 = 0;
const UNAVAILABLE: u64 = u64::MAX;

static GPU_VA: AtomicU64 = AtomicU64::new(UNINIT);
static BUFFER: Mutex<Option<Buffer>> = Mutex::new(None);

/// The buffer's address, made at the first ask and kept for the process (until [`clear`]).
/// `None` where it could not be: nothing is then drawn with the second form. (A new buffer
/// holds zeros: the count in its first dword begins there.)
#[inline]
pub(crate) fn address() -> Option<u64> {
    let va = GPU_VA.load(Ordering::Acquire);
    if va != UNINIT {
        return (va != UNAVAILABLE).then_some(va);
    }
    address_slow()
}

#[cold]
#[inline(never)]
fn address_slow() -> Option<u64> {
    let mut guard = BUFFER.lock().unwrap_or_else(|e| e.into_inner());
    let va = GPU_VA.load(Ordering::Acquire);
    if va != UNINIT {
        return (va != UNAVAILABLE).then_some(va);
    }
    let size = larp_shader::emit::RING_SIZE;
    let made = crate::host::host()
        .and_then(|host| host.uav_buffer(crate::hostmem::Pool::Bind, size))
        .map(|buffer| {
            crate::host::name(&buffer, || "mesh values through memory".to_owned());
            // SAFETY: a live buffer.
            let gpu = unsafe { buffer.GetGPUVirtualAddress() };
            tracing::info!(
                mb = size >> 20,
                "mesh values through memory (LARP_MESH_MEMORY): the buffer is made"
            );
            Buffer { _buffer: buffer, gpu }
        });
    match made {
        Some(buf) if buf.gpu != UNINIT && buf.gpu != UNAVAILABLE => {
            let gpu = buf.gpu;
            *guard = Some(buf);
            GPU_VA.store(gpu, Ordering::Release);
            Some(gpu)
        }
        _ => {
            GPU_VA.store(UNAVAILABLE, Ordering::Release);
            None
        }
    }
}

/// Drops the shared ring buffer during host shutdown so the D3D12 resource is released
/// cleanly before device teardown.
#[allow(dead_code)]
pub(crate) fn clear() {
    let mut guard = BUFFER.lock().unwrap_or_else(|e| e.into_inner());
    GPU_VA.store(UNAVAILABLE, Ordering::Release);
    *guard = None;
}

/// Parses `LARP_MESH_MEMORY`: explicit `0`/`off`/`false`/`no` disables on any GPU,
/// explicit `1`/`on`/`true`/`yes` enables on any GPU, and unset/unknown follows the
/// platform default (`nvidia`).
fn parse_override(value: Option<&str>) -> Option<bool> {
    match value.map(str::trim) {
        Some(v)
            if v == "0"
                || v.eq_ignore_ascii_case("off")
                || v.eq_ignore_ascii_case("false")
                || v.eq_ignore_ascii_case("no") =>
        {
            Some(false)
        }
        Some(v)
            if v == "1"
                || v.eq_ignore_ascii_case("on")
                || v.eq_ignore_ascii_case("true")
                || v.eq_ignore_ascii_case("yes") =>
        {
            Some(true)
        }
        _ => None,
    }
}

fn env_override() -> Option<bool> {
    static OVERRIDE: OnceLock<Option<bool>> = OnceLock::new();
    *OVERRIDE.get_or_init(|| parse_override(std::env::var("LARP_MESH_MEMORY").ok().as_deref()))
}

fn enabled_for(override_val: Option<bool>, nvidia: bool) -> bool {
    override_val.unwrap_or(nvidia)
}

/// Whether `LARP_MESH_MEMORY` asks for the second forms to be made. Defaults ON on NVIDIA
/// GPUs unless explicitly disabled (`LARP_MESH_MEMORY=0|off|false|no`), and can be forced ON
/// on any GPU via `LARP_MESH_MEMORY=1|on|true|yes`. (With `LARP_UNIFIED_ROOTS` they take the
/// root signature every mesh pipeline shares; without it one of their own, as the plain forms
/// do, with the promoted bindings kept.) Safe to call before device initialization.
pub(crate) fn on() -> bool {
    let override_val = env_override();
    let nvidia = larp_shader::emit::host_nvidia();
    let on = enabled_for(override_val, nvidia);
    if override_val.is_some() || nvidia || crate::host::initialized() {
        static LOGGED: Once = Once::new();
        LOGGED.call_once(|| {
            tracing::info!(
                on,
                least = least(),
                override_env = ?override_val,
                shared_roots = larp_shader::emit::unified_roots_enabled(),
                "mesh values through memory (LARP_MESH_MEMORY): pipelines get a second form"
            );
        });
    }
    on
}

/// Whether draws take the second form where it is made: while [`on`]. (Our line can flip it in one run,
/// `LARP_AB=<seconds>,LARP_MESH_MEMORY`; this build has no such flips, so it is always so.)
pub(crate) fn drawn() -> bool {
    true
}

fn parse_least(value: Option<&str>) -> u32 {
    value.and_then(|v| v.trim().parse().ok()).unwrap_or(24)
}

/// The least values a vertex a mesh program has to hand on for the second form to be worth it
/// (`LARP_MESH_MEMORY_LEAST`, default `24`). Below 24 attributes per vertex, 4K pixel shaders pay
/// more for three global-memory `t247` loads per pixel than mesh-output shared memory saves; at
/// >= 24 attributes (heavy skinned/vehicle meshes), spilling through memory wins on NVIDIA Wave32.
fn least() -> u32 {
    static LEAST: OnceLock<u32> = OnceLock::new();
    *LEAST.get_or_init(|| parse_least(std::env::var("LARP_MESH_MEMORY_LEAST").ok().as_deref()))
}

/// Whether a mesh program that hands on `values` a vertex is worth a second form.
pub(crate) fn worth(values: u32) -> bool {
    on() && values >= least()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mesh_memory_defaults_on_for_nvidia_and_honors_overrides() {
        for unset in [None, Some(""), Some("auto"), Some("invalid")] {
            let ov = parse_override(unset);
            assert_eq!(ov, None);
            assert!(enabled_for(ov, true));
            assert!(!enabled_for(ov, false));
        }
        for off in ["0", "off", "OFF", "false", "FALSE", "no", " No "] {
            let ov = parse_override(Some(off));
            assert_eq!(ov, Some(false));
            assert!(!enabled_for(ov, true));
            assert!(!enabled_for(ov, false));
        }
        for on_word in ["1", "on", "ON", "true", "TRUE", "yes", " Yes "] {
            let ov = parse_override(Some(on_word));
            assert_eq!(ov, Some(true));
            assert!(enabled_for(ov, true));
            assert!(enabled_for(ov, false));
        }
    }

    #[test]
    fn mesh_memory_least_threshold_parses_with_default_24() {
        assert_eq!(parse_least(None), 24);
        assert_eq!(parse_least(Some("")), 24);
        assert_eq!(parse_least(Some("not-a-number")), 24);
        assert_eq!(parse_least(Some("12")), 12);
        assert_eq!(parse_least(Some("16")), 16);
        assert_eq!(parse_least(Some(" 8 ")), 8);
        assert_eq!(parse_least(Some("0")), 0);
        assert_eq!(parse_least(Some("32")), 32);
    }

    #[test]
    fn ring_size_matches_shader_contract_and_queries_are_safe_pre_init() {
        assert_eq!(larp_shader::emit::RING_SIZE, 134_480_896);
        assert!(drawn());
        // Must never panic or lazily initialize D3D12 when queried before host init.
        let _ = on();
        let _ = worth(0);
        let _ = worth(12);
        let _ = worth(32);
    }
}
