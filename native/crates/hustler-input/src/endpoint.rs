//! Exact USB DualSense / PlayStation audio endpoint identification via
//! `IDeviceTopology` and `DEVPKEY_Device_ContainerId`.
//!
//! Names vary by Windows locale and an Xbox controller's headset is also named
//! "Wireless Controller", so matching the USB device behind the endpoint and
//! binding by physical [`Container`] prevents playing haptics on a stale
//! endpoint or routing game audio into the controller's speaker.
//!
//! Also publishes the wired DualSense's 3.5 mm headphone jack state into a
//! tiny process-scoped anonymous shared memory block (`Local\hustler_ds_jack_<pid>`)
//! so `hustler-sound` can check whether headphones are plugged in without
//! adding a crate dependency edge.

use std::sync::OnceLock;
use std::sync::atomic::{AtomicU64, Ordering};

/// Windows' physical device ID (`DEVPKEY_Device_ContainerId`): a wired
/// controller's HID interface and USB audio endpoint share the same container,
/// while two pads of the same model have distinct containers.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Container(u128);

impl Container {
    /// `None` for IDs that do not distinguish devices: null and the PC's own
    /// container (`{00000000-0000-0000-FFFF-FFFFFFFFFFFF}`).
    pub(crate) fn new(id: u128) -> Option<Container> {
        const THE_PC: u128 = 0xffff_ffff_ffff_ffff;
        (id != 0 && id != THE_PC).then_some(Container(id))
    }

    pub(crate) fn raw(self) -> u128 {
        self.0
    }
}

/// DualSense, DualSense Edge, DualShock 4 (both revisions), and Sony's
/// wireless adapter. Not Sony's vendor ID alone (headsets share `054C`).
#[cfg(test)]
const PADS: [&str; 5] = ["pid_0ce6", "pid_0df2", "pid_05c4", "pid_09cc", "pid_0ba0"];

/// The two Sony controllers with actuators and a built-in speaker on USB audio.
const DUALSENSES: [&str; 2] = ["pid_0ce6", "pid_0df2"];

#[cfg(test)]
fn is_pad_path(path: &str) -> bool {
    let path = path.to_ascii_lowercase();
    path.contains("vid_054c") && PADS.iter().any(|pid| path.contains(pid))
}

fn is_pad_name(name: &str) -> bool {
    name.contains("DualSense") || (name.contains("Wireless Controller") && !name.contains("Xbox"))
}

#[cfg(test)]
fn is_pad(path: Option<&str>, name: &str) -> bool {
    match path {
        Some(path) if path.to_ascii_lowercase().contains("vid_") => is_pad_path(path),
        _ => is_pad_name(name),
    }
}

/// Whether the audio output is a DualSense or DualSense Edge.
fn is_dualsense(path: Option<&str>, name: &str) -> bool {
    match path.map(str::to_ascii_lowercase) {
        Some(path) if path.contains("vid_") => {
            path.contains("vid_054c") && DUALSENSES.iter().any(|pid| path.contains(pid))
        }
        _ => is_pad_name(name),
    }
}

/// [`is_dualsense`] for a live WASAPI `IMMDevice` named `name`.
///
/// # Safety
/// COM is initialized on the calling thread.
pub(crate) unsafe fn dualsense(
    device: &windows::Win32::Media::Audio::IMMDevice,
    name: &str,
) -> bool {
    // SAFETY: forwarded from caller.
    is_dualsense(unsafe { behind(device) }.as_deref(), name)
}

/// Reads `PKEY_Device_ContainerId` from a live WASAPI `IMMDevice`.
///
/// # Safety
/// COM is initialized on the calling thread.
pub(crate) unsafe fn container(
    device: &windows::Win32::Media::Audio::IMMDevice,
) -> Option<Container> {
    use windows::Win32::Foundation::PROPERTYKEY;
    use windows::Win32::System::Com::STGM_READ;
    use windows::Win32::System::Com::StructuredStorage::PropVariantClear;
    use windows::Win32::System::Variant::VT_CLSID;

    /// `PKEY_Device_ContainerId`.
    const CONTAINER_ID: PROPERTYKEY = PROPERTYKEY {
        fmtid: windows::core::GUID::from_u128(0x8c7ed206_3f8a_4827_b3ab_ae9e1faefc6c),
        pid: 2,
    };
    // SAFETY: COM calls on a valid endpoint; PROPVARIANT cleared after reading.
    let id = unsafe {
        let mut value = device
            .OpenPropertyStore(STGM_READ)
            .ok()?
            .GetValue(&CONTAINER_ID)
            .ok()?;
        let inner = &value.Anonymous.Anonymous;
        let id = (inner.vt == VT_CLSID && !inner.Anonymous.puuid.is_null())
            .then(|| (*inner.Anonymous.puuid).to_u128());
        let _ = PropVariantClear(&mut value);
        id
    };
    Container::new(id?)
}

/// Reads the USB device path behind a WASAPI render endpoint via `IDeviceTopology`.
///
/// # Safety
/// COM is initialized on the calling thread.
unsafe fn behind(device: &windows::Win32::Media::Audio::IMMDevice) -> Option<String> {
    use windows::Win32::Media::Audio::IDeviceTopology;
    use windows::Win32::System::Com::{CLSCTX_ALL, CoTaskMemFree};
    // SAFETY: COM calls on a valid endpoint; returned PWSTR freed with CoTaskMemFree.
    unsafe {
        device
            .Activate::<IDeviceTopology>(CLSCTX_ALL, None)
            .and_then(|topology| topology.GetConnector(0))
            .and_then(|connector| connector.GetDeviceIdConnectedTo())
            .ok()
            .map(|id| {
                let text = id.to_string().unwrap_or_default();
                CoTaskMemFree(Some(id.0 as *const _));
                text
            })
    }
}

// ---- Process-local shared memory for DualSense 3.5 mm jack state ----------------

/// Layout shared with `hustler-sound/src/endpoint.rs`:
/// - `seq`: seqlock counter (odd during write, even when consistent)
/// - `lo`, `hi`: `Container::raw()` (0 when no wired DualSense owns the speaker)
/// - `jack`: `0` = unknown, `1` = unplugged, `2` = plugged
#[repr(C)]
struct JackShm {
    seq: AtomicU64,
    lo: AtomicU64,
    hi: AtomicU64,
    jack: AtomicU64,
}

const _: () = assert!(size_of::<JackShm>() == 32);

struct ShmHandle(*const JackShm);
// SAFETY: `JackShm` contains only atomics and lives for the process lifetime.
unsafe impl Sync for ShmHandle {}
unsafe impl Send for ShmHandle {}

fn jack_shm() -> Option<&'static JackShm> {
    static SHM: OnceLock<Option<ShmHandle>> = OnceLock::new();
    let ptr = SHM.get_or_init(|| {
        use windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE;
        use windows_sys::Win32::System::Memory::{
            CreateFileMappingW, FILE_MAP_ALL_ACCESS, MapViewOfFile, PAGE_READWRITE,
        };
        let name: Vec<u16> = format!("Local\\hustler_ds_jack_{}\0", std::process::id())
            .encode_utf16()
            .collect();
        // SAFETY: anonymous pagefile-backed mapping sized to `JackShm`, kept
        // open for the process lifetime so `hustler-sound` can read it safely.
        unsafe {
            let map = CreateFileMappingW(
                INVALID_HANDLE_VALUE,
                std::ptr::null(),
                PAGE_READWRITE,
                0,
                size_of::<JackShm>() as u32,
                name.as_ptr(),
            );
            if map.is_null() {
                return None;
            }
            let view = MapViewOfFile(map, FILE_MAP_ALL_ACCESS, 0, 0, size_of::<JackShm>());
            if view.Value.is_null() {
                windows_sys::Win32::Foundation::CloseHandle(map);
                return None;
            }
            Some(ShmHandle(view.Value.cast::<JackShm>()))
        }
    });
    // SAFETY: mapped for the lifetime of the process and aligned to page boundary.
    ptr.as_ref().map(|h| unsafe { &*h.0 })
}

/// Publishes the wired DualSense's container and 3.5 mm headphone jack state
/// for `hustler-sound`'s `keep_off_controller` check.
pub(crate) fn publish_jack(wired: Option<Container>, plugged: Option<bool>) {
    let Some(shm) = jack_shm() else { return };
    let raw = wired.map_or(0u128, Container::raw);
    let state = match (wired, plugged) {
        (Some(_), Some(false)) => 1u64,
        (Some(_), Some(true)) => 2u64,
        _ => 0u64,
    };
    let seq = shm.seq.load(Ordering::Relaxed);
    shm.seq.store(seq.wrapping_add(1), Ordering::Release);
    shm.lo.store(raw as u64, Ordering::Relaxed);
    shm.hi.store((raw >> 64) as u64, Ordering::Relaxed);
    shm.jack.store(state, Ordering::Relaxed);
    shm.seq.store(seq.wrapping_add(2), Ordering::Release);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_controllers_output_is_told_by_its_usb_id() {
        let path = |ids: &str| {
            format!(
                r"{{2}}.\\?\usb#{ids}&mi_00#7&1&0&0000#{{6994ad04-93ef-11d0-a3cc-00a0c9223196}}\global/00010001"
            )
        };
        for (ids, name, wanted) in [
            ("VID_054C&PID_0CE6", "Speakers (DualSense Wireless Controller)", true),
            ("vid_054c&pid_0df2", "Lautsprecher (DualSense Edge Wireless Controller)", true),
            ("vid_054c&pid_0ce6", "a custom speaker name", true),
            ("vid_054c&pid_05c4", "Speakers (Wireless Controller)", true),
            ("vid_054c&pid_09cc", "Speakers (Wireless Controller)", true),
            ("vid_054c&pid_0ba0", "Speakers (Wireless Controller)", true),
            ("vid_054c&pid_0d58", "Speakers (WH-1000XM4)", false),
            ("vid_045e&pid_0b12", "Headset (Xbox Wireless Controller)", false),
            ("vid_1532&pid_0ce6", "Speakers (Wireless Controller)", false),
        ] {
            assert_eq!(is_pad(Some(&path(ids)), name), wanted, "{ids} {name}");
        }
    }

    #[test]
    fn only_a_dualsense_or_an_edge_is_played_on() {
        let of = |ids: &str| {
            is_dualsense(
                Some(&format!(r"{{2}}.\\?\usb#{ids}&mi_00#7&1&0&0000")),
                "Speakers (Wireless Controller)",
            )
        };
        assert!(of("VID_054C&PID_0CE6"));
        assert!(of("vid_054c&pid_0df2"));
        for other in [
            "vid_054c&pid_05c4",
            "vid_054c&pid_09cc",
            "vid_054c&pid_0ba0",
            "vid_054c&pid_0d58",
            "vid_1532&pid_0ce6",
        ] {
            assert!(!of(other), "{other}");
        }
        assert!(is_dualsense(None, "Speakers (DualSense Wireless Controller)"));
        assert!(!is_dualsense(None, "Speakers (Realtek(R) Audio)"));
    }

    #[test]
    fn an_id_that_tells_no_device_from_another_is_none() {
        assert_eq!(Container::new(0), None);
        assert_eq!(Container::new(0x00000000_0000_0000_ffff_ffffffffffff), None);
        let pad = 0xec923e11_a71a_11f1_8593_00155d520868;
        assert_eq!(Container::new(pad), Some(Container(pad)));
        assert_ne!(Container::new(pad), Container::new(pad + 1));
    }

    #[test]
    fn jack_shm_round_trips_container_and_plugged_state() {
        let c = Container::new(0x11223344_55667788_99aabbcc_ddeeff00).unwrap();
        publish_jack(Some(c), Some(true));
        let shm = jack_shm().unwrap();
        assert_eq!(shm.seq.load(Ordering::Acquire) & 1, 0);
        let raw = u128::from(shm.lo.load(Ordering::Relaxed))
            | (u128::from(shm.hi.load(Ordering::Relaxed)) << 64);
        assert_eq!(raw, c.raw());
        assert_eq!(shm.jack.load(Ordering::Relaxed), 2);
        publish_jack(None, None);
        assert_eq!(shm.jack.load(Ordering::Relaxed), 0);
    }
}
