//! The output the engine plays through, when the one Windows names will not do.
//!
//! The engine plays through Windows' spatial sound and asks the default output for it, no other. Some outputs have none (those that programs of
//! headsets put in the place of the real ones, for example), and the game would stay silent. The engine's own function goes first here, as always;
//! only when it fails are other ways tried, each through that same function: the same output with the engine's switch for plain stereo, then every
//! other output there is, the likeliest first.
//!
//! When it begins the engine asks once. When it has lost an output later (one was unplugged, or Windows names another), a thread of its own asks
//! ten times a second until something works. An output that was just plugged in may need a moment, and must not lose the game's sound to another
//! one for that: so then it is tried alone for a second, and what is wrong is said once and not each time.
//!
//! Its thread begins to ask when Windows reports a change of outputs or when a stream breaks off, and there is neither if none was ever begun, or if
//! another program had the right output for itself and gives it back. So somebody here tells the engine then ([`watch`]).
use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicUsize, Ordering::*};
use std::sync::{Condvar, Mutex};
use std::time::{Duration, Instant};

use windows::Win32::Foundation::{CloseHandle, PROPERTYKEY};
use windows::Win32::Media::Audio::{
    AUDCLNT_SHAREMODE_SHARED, DEVICE_STATE_ACTIVE, IAudioClient, IDeviceTopology, IMMDevice,
    IMMDeviceEnumerator, ISpatialAudioClient, MMDeviceEnumerator, eCommunications, eConsole,
    eMultimedia, eRender,
};
use windows::Win32::System::Com::StructuredStorage::{PROPVARIANT, PropVariantClear};
use windows::Win32::System::Com::{
    CLSCTX_ALL, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx, CoTaskMemFree, STGM_READ,
};
use windows::Win32::System::Memory::{
    FILE_MAP_READ, MapViewOfFile, OpenFileMappingW, UnmapViewOfFile,
};
use windows::Win32::System::Variant::{VT_CLSID, VT_LPWSTR, VT_UI4};
use windows::core::{GUID, HSTRING, Interface};

use crate::{guard, lock, program};

/// The engine's function: its object, the output, whether that is worn on the head, whether it is another than before, its settings; whether it
/// worked ([`yes`]).
type Begin = unsafe extern "system" fn(*mut c_void, *mut c_void, u32, u32, *const c_void) -> u32;

/// Where it can be called once ours stands in its place.
pub static ENGINES: AtomicUsize = AtomicUsize::new(0);

/// The engine's yes or no is the lowest byte; the others are whatever was in the register.
fn yes(word: u32) -> bool {
    word & 0xFF != 0
}

/// Failures in a row. It begins as if there had been [`PATIENCE`] of them already, for at the start the engine asks only once.
static FAILED: AtomicU32 = AtomicU32::new(PATIENCE);
/// So many failures are the engine's own matter; after them others are tried, at the next one and then at every so many.
const PATIENCE: u32 = 10;
const EVERY: u32 = 20;

/// At a failure with so many `before` it: whether to try other outputs, and whether to say why.
fn others_too(before: u32) -> (bool, bool) {
    let more = before.checked_sub(PATIENCE);
    (more.is_some_and(|more| more.is_multiple_of(EVERY)), more == Some(0))
}

/// # Safety
/// The engine's arguments.
pub unsafe extern "system" fn begin(this: *mut c_void, output: *mut c_void, worn: u32, changed: u32, settings: *const c_void) -> u32 {
    match ENGINES.load(Acquire) {
        0 => 0,
        // SAFETY: the engine's function, whose place this one took, and its own arguments.
        engines => unsafe { begin_with(std::mem::transmute::<usize, Begin>(engines), this, output, worn, changed, settings) },
    }
}

/// # Safety
/// The engine's function and arguments.
unsafe fn begin_with(engines: Begin, this: *mut c_void, output: *mut c_void, worn: u32, changed: u32, settings: *const c_void) -> u32 {
    // SAFETY: by contract; only the output and how it is worn may be others.
    let begin = move |output, worn| unsafe { engines(this, output, worn, changed, settings) };
    // SAFETY: the output is the engine's as long as it is in here.
    let named = unsafe { IMMDevice::from_raw_borrowed(&output) };
    guard((), || rich_again(named));
    // Never let Windows dump 4-channel game audio into a PlayStation controller's
    // speaker/haptics endpoint unless headphones are plugged in or `LARP_DS_GAME_AUDIO=1`.
    let diverted = named.and_then(|device| {
        guard(None, || keep_off_controller(device, worn, program::stereo_switch(), &begin))
    });
    if let Some((answer, now)) = diverted {
        if yes(answer) {
            FAILED.store(0, Relaxed);
        }
        became(this, now);
        return answer;
    }
    let mut answer = begin(output, worn);
    if yes(answer) {
        guard((), || {
            if let Some(device) = named {
                remember(device, worn);
            }
        });
        tracing::info!("sound: plays on the output Windows names (worn on the head: {}, another than before: {})", yes(worn), yes(changed));
        became(this, Now::Plays);
    } else if let (true, say) = others_too(FAILED.fetch_add(1, Relaxed)) {
        answer = guard(0, || {
            let (answer, now) = elsewhere(named, worn, program::stereo_switch(), &begin, say);
            became(this, now);
            answer
        });
    }
    if yes(answer) {
        FAILED.store(0, Relaxed);
    }
    answer
}

// ---- Who tells the engine that it could begin again --------------------------------------------------------------------------------------

/// What came of the last try.
#[derive(Clone, Debug, PartialEq)]
enum Now {
    Plays,
    /// No output would.
    Silent,
    /// It plays on another one, for somebody has the one Windows names for himself: this one.
    Elsewhere(String),
}

struct Watch {
    /// The engine's object of the last try.
    object: usize,
    now: Now,
    /// There is somebody who watches.
    watched: bool,
}

static WATCH: Mutex<Watch> = Mutex::new(Watch { object: 0, now: Now::Plays, watched: false });
static BECAME: Condvar = Condvar::new();
/// The outputs are looked at so often while something is not as it should be.
const LOOKS: Duration = Duration::from_secs(2);

/// How often the engine was told to go back to the right output although it could not begin there: once too often, and it stays where it is. There is a
/// gap in the sound each time.
#[derive(Default)]
struct Back {
    last: Option<Instant>,
    in_vain: u32,
}

impl Back {
    fn may(&mut self, now: Instant) -> bool {
        const TRIES: u32 = 3;
        // (Somebody took the output again much later: that is another matter.)
        if self.last.take().is_some_and(|last| now.duration_since(last) < Duration::from_secs(60)) {
            self.in_vain += 1;
        } else if self.in_vain < TRIES {
            self.in_vain = 0;
        }
        self.in_vain < TRIES
    }
}

fn became(this: *mut c_void, now: Now) {
    let mut watch = lock(&WATCH);
    (watch.object, watch.now) = (this as usize, now);
    if watch.now != Now::Plays && !watch.watched {
        watch.watched = std::thread::Builder::new().name("sound: outputs".into()).spawn(|| guard((), self::watch)).is_ok();
    }
    drop(watch);
    BECAME.notify_one();
}

/// Tells the engine to begin anew: every so often while it is silent, and as soon as it can have the output Windows names when it plays on another.
fn watch() {
    // SAFETY: this thread has not used COM yet.
    let _ = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
    let mut back = Back::default();
    loop {
        let (object, now) = {
            let mut watch = lock(&WATCH);
            while watch.now == Now::Plays {
                watch = BECAME.wait(watch).unwrap_or_else(|e| e.into_inner());
            }
            (watch.object, watch.now.clone())
        };
        std::thread::sleep(LOOKS);
        let tells = match &now {
            Now::Plays => false,
            Now::Silent => true,
            Now::Elsewhere(id) => by_id(id).is_some_and(|output| lets_others(&output)) && back.may(Instant::now()),
        };
        let mut watch = lock(&WATCH);
        if !tells || watch.now != now {
            continue;
        }
        if matches!(now, Now::Elsewhere(_)) {
            back.last = Some(Instant::now());
            // (What the engine begins next says how it is then.)
            watch.now = Now::Plays;
            tracing::info!("sound: the output Windows names is free again");
        }
        drop(watch);
        program::outputs_changed(object);
    }
}

fn by_id(id: &str) -> Option<IMMDevice> {
    // SAFETY: Windows' interface for it, on a thread that has begun COM.
    unsafe {
        let all: IMMDeviceEnumerator = CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL).ok()?;
        all.GetDevice(&HSTRING::from(id)).ok()
    }
}

/// Whether an output plays what several programs give it. It does not while one of them has it for itself, nor while it is not quite there yet.
fn lets_others(output: &IMMDevice) -> bool {
    // SAFETY: Windows' interfaces; the format is Windows' own and is freed. Nothing is played: the stream goes before it began.
    unsafe {
        let Ok(client) = output.Activate::<IAudioClient>(CLSCTX_ALL, None) else { return false };
        let Ok(format) = client.GetMixFormat() else { return false };
        let begun = client.Initialize(AUDCLNT_SHAREMODE_SHARED, 0, 0, 0, format, None);
        CoTaskMemFree(Some(format.cast()));
        begun.is_ok()
    }
}

/// The output for which the switch for plain stereo is on, if that was done here: another one may have the rich formats.
static STEREO: Mutex<Option<Option<String>>> = Mutex::new(None);
/// Whether stereo was forced specifically because the game is playing on a PlayStation controller.
static CONTROLLER_STEREO: AtomicBool = AtomicBool::new(false);
/// The last non-controller audio endpoint `(id, worn)` the game successfully played on.
static LAST: Mutex<Option<(String, u32)>> = Mutex::new(None);

fn rich_again(named: Option<&IMMDevice>) {
    let switch = program::stereo_switch();
    if CONTROLLER_STEREO.swap(false, AcqRel) && !switch.is_null() {
        // SAFETY: the engine's switch, which we turned on for a controller.
        unsafe { switch.write_volatile(0) };
    }
    let mut stereo = lock(&STEREO);
    if stereo.as_ref().is_some_and(|only| named.is_none_or(|named| id_of(named) != *only)) {
        *stereo = None;
        if !switch.is_null() {
            // SAFETY: the engine's switch, which was off before it was set here.
            unsafe { switch.write_volatile(0) };
        }
    }
}

fn stereo_for(output: &Output) {
    *lock(&STEREO) = Some(output.id.clone());
}

// ---- PlayStation controller audio protection (`keep_off_controller`) ---------------------------------------

/// DualSense, DualSense Edge, DualShock 4 (both revisions), and Sony's wireless adapter.
const CONTROLLER_PIDS: [&str; 5] = ["pid_0ce6", "pid_0df2", "pid_05c4", "pid_09cc", "pid_0ba0"];
const DUALSENSE_PIDS: [&str; 2] = ["pid_0ce6", "pid_0df2"];

fn is_controller_path(path: &str) -> bool {
    let path = path.to_ascii_lowercase();
    path.contains("vid_054c") && CONTROLLER_PIDS.iter().any(|pid| path.contains(pid))
}

fn is_controller_name(name: &str) -> bool {
    name.contains("DualSense") || (name.contains("Wireless Controller") && !name.contains("Xbox"))
}

fn is_controller_endpoint(path: Option<&str>, name: &str) -> bool {
    match path {
        Some(path) if path.to_ascii_lowercase().contains("vid_") => is_controller_path(path),
        _ => is_controller_name(name),
    }
}

fn is_dualsense_endpoint(path: Option<&str>, name: &str) -> bool {
    match path.map(str::to_ascii_lowercase) {
        Some(path) if path.contains("vid_") => {
            path.contains("vid_054c") && DUALSENSE_PIDS.iter().any(|pid| path.contains(pid))
        }
        _ => is_controller_name(name),
    }
}

fn behind(device: &IMMDevice) -> Option<String> {
    // SAFETY: COM topology query on an active render endpoint; returned PWSTR freed.
    unsafe {
        device
            .Activate::<IDeviceTopology>(CLSCTX_ALL, None)
            .and_then(|topology| topology.GetConnector(0))
            .and_then(|connector| connector.GetDeviceIdConnectedTo())
            .ok()
            .map(|id| {
                let text = id.to_string().unwrap_or_default();
                CoTaskMemFree(Some(id.0.cast()));
                text
            })
    }
}

fn is_controller(device: &IMMDevice, name: &str) -> bool {
    is_controller_endpoint(behind(device).as_deref(), name)
}

fn is_dualsense(device: &IMMDevice, name: &str) -> bool {
    is_dualsense_endpoint(behind(device).as_deref(), name)
}

const CONTAINER_ID: PROPERTYKEY = PROPERTYKEY {
    fmtid: GUID::from_u128(0x8c7ed206_3f8a_4827_b3ab_ae9e1faefc6c),
    pid: 2,
};

fn container_of(device: &IMMDevice) -> Option<u128> {
    const THE_PC: u128 = 0xffff_ffff_ffff_ffff;
    // SAFETY: COM property store query; PROPVARIANT cleared after reading.
    let id = unsafe {
        let mut value = device.OpenPropertyStore(STGM_READ).ok()?.GetValue(&CONTAINER_ID).ok()?;
        let inner = &value.Anonymous.Anonymous;
        let id = (inner.vt == VT_CLSID && !inner.Anonymous.puuid.is_null())
            .then(|| (*inner.Anonymous.puuid).to_u128());
        let _ = PropVariantClear(&mut value);
        id
    }?;
    (id != 0 && id != THE_PC).then_some(id)
}

/// Process-local shared memory published by `hustler-input/src/endpoint.rs`:
/// `seq` (even when consistent), `lo`/`hi` (`Container` u128), `jack` (`0=unknown, 1=unplugged, 2=plugged`).
#[repr(C)]
struct JackShm {
    seq: AtomicU64,
    lo: AtomicU64,
    hi: AtomicU64,
    jack: AtomicU64,
}

const _: () = assert!(size_of::<JackShm>() == 32);

fn read_jack_from_shm(shm: &JackShm, container: u128) -> Option<bool> {
    for _ in 0..8 {
        let s1 = shm.seq.load(Acquire);
        if s1 & 1 != 0 {
            std::hint::spin_loop();
            continue;
        }
        let raw = u128::from(shm.lo.load(Relaxed)) | (u128::from(shm.hi.load(Relaxed)) << 64);
        let state = shm.jack.load(Relaxed);
        std::sync::atomic::fence(Acquire);
        if shm.seq.load(Acquire) == s1 {
            if raw != container {
                return None;
            }
            return match state {
                1 => Some(false),
                2 => Some(true),
                _ => None,
            };
        }
    }
    None
}

fn read_jack(container: u128) -> Option<bool> {
    let name = HSTRING::from(format!("Local\\hustler_ds_jack_{}", std::process::id()));
    // SAFETY: read-only open of process-local pagefile mapping created by `hustler-input`.
    unsafe {
        let Ok(map) = OpenFileMappingW(FILE_MAP_READ.0, false, &name) else {
            return None;
        };
        let view = MapViewOfFile(map, FILE_MAP_READ, 0, 0, size_of::<JackShm>());
        let result = if view.Value.is_null() {
            None
        } else {
            let res = read_jack_from_shm(&*view.Value.cast::<JackShm>(), container);
            let _ = UnmapViewOfFile(view);
            res
        };
        let _ = CloseHandle(map);
        result
    }
}

fn headphones_within(container: u128, timeout: Duration) -> Option<bool> {
    let start = Instant::now();
    loop {
        if let Some(plugged) = read_jack(container) {
            return Some(plugged);
        }
        if start.elapsed() >= timeout {
            return None;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

fn env_game_audio_allowed(raw: Option<&str>) -> bool {
    raw.is_some_and(|v| v.trim() == "1")
}

fn game_audio_allowed(device: &IMMDevice, name: &str) -> bool {
    env_game_audio_allowed(std::env::var("LARP_DS_GAME_AUDIO").ok().as_deref())
        || (is_dualsense(device, name)
            && container_of(device).is_some_and(|container| {
                headphones_within(container, Duration::from_millis(300)) == Some(true)
            }))
}

fn remember(device: &IMMDevice, worn: u32) {
    let (output, _) = look_at(device);
    if !output.controller
        && let Some(id) = output.id
    {
        *lock(&LAST) = Some((id, worn));
    }
}

/// Opens a PlayStation controller endpoint in stereo ONLY so channels 3 and 4
/// (the DualSense haptic actuators) are never written with surround game audio.
///
/// # Safety
/// `switch` is null or the engine's stereo switch.
unsafe fn open_controller(switch: *mut u8, call: impl FnOnce() -> u32) -> u32 {
    if switch.is_null() {
        return 0;
    }
    // SAFETY: caller's contract.
    if unsafe { switch.read_volatile() } != 0 {
        return call();
    }
    // SAFETY: caller's contract.
    let answer = unsafe { in_stereo(switch, call) };
    if yes(answer) {
        CONTROLLER_STEREO.store(true, Release);
    }
    answer
}

/// If Windows named a PlayStation controller as the default render output,
/// diverts the game's audio onto a non-controller output (last used, another
/// Windows default role, or best active physical output). When `LARP_DS_GAME_AUDIO=1`,
/// headphones are plugged into the DualSense 3.5 mm jack, or no other output works,
/// opens the controller in stereo only so haptic actuator channels 3/4 stay clean.
fn keep_off_controller(
    named: &IMMDevice,
    worn: u32,
    switch: *mut u8,
    begin: &dyn Fn(*mut c_void, u32) -> u32,
) -> Option<(u32, Now)> {
    let (ctrl, _) = look_at(named);
    if !ctrl.controller {
        return None;
    }
    let from = ctrl.name().to_owned();
    let allowed = game_audio_allowed(named, &from);
    if !allowed {
        let mut tries: Vec<(IMMDevice, Option<u32>)> = Vec::new();
        if let Some((id, last_worn)) = lock(&LAST).clone()
            && let Some(dev) = by_id(&id)
        {
            tries.push((dev, Some(last_worn)));
        }
        // SAFETY: COM is initialized on the engine's audio thread.
        unsafe {
            if let Ok(enumr) = CoCreateInstance::<_, IMMDeviceEnumerator>(&MMDeviceEnumerator, None, CLSCTX_ALL) {
                for role in [eConsole, eMultimedia, eCommunications] {
                    if let Ok(dev) = enumr.GetDefaultAudioEndpoint(eRender, role) {
                        tries.push((dev, None));
                    }
                }
            }
        }
        if let Ok(devices) = outputs() {
            let infos: Vec<Output> = devices.iter().map(|d| look_at(d).0).collect();
            for at in in_order(&infos, ctrl.id.as_deref()) {
                if !infos[at].controller {
                    tries.push((devices[at].clone(), None));
                }
            }
        }
        let mut seen: Vec<String> = Vec::new();
        for (dev, saved_worn) in tries {
            // SAFETY: COM state query on active endpoint.
            if !unsafe { dev.GetState() }.is_ok_and(|s| s == DEVICE_STATE_ACTIVE) {
                continue;
            }
            let (out, _) = look_at(&dev);
            if out.controller
                || out
                    .id
                    .as_ref()
                    .is_some_and(|id| seen.iter().any(|s| s.eq_ignore_ascii_case(id)))
            {
                continue;
            }
            if let Some(id) = out.id.clone() {
                seen.push(id);
            }
            let dev_worn = saved_worn.unwrap_or_else(|| out.worn(worn));
            let mut answer = begin(dev.as_raw(), dev_worn);
            if !yes(answer) {
                // SAFETY: the engine's stereo switch.
                answer = unsafe { in_stereo(switch, || begin(dev.as_raw(), dev_worn)) };
                if yes(answer) {
                    stereo_for(&out);
                }
            }
            if yes(answer) {
                if let Some(id) = out.id.clone() {
                    *lock(&LAST) = Some((id, dev_worn));
                }
                tracing::info!(
                    from,
                    to = out.name(),
                    "sound: diverted game audio off PlayStation controller (plug headphones into the controller or set LARP_DS_GAME_AUDIO=1 to play on it)"
                );
                return Some((answer, Now::Plays));
            }
        }
        tracing::warn!(
            endpoint = from,
            "sound: no other audio output worked; opening PlayStation controller in stereo only"
        );
    } else {
        tracing::info!(
            endpoint = from,
            "sound: playing game audio on PlayStation controller in stereo (headphones plugged in or LARP_DS_GAME_AUDIO=1)"
        );
    }
    // SAFETY: engine's stereo switch; controller endpoints are strictly stereo-only.
    let answer = unsafe { open_controller(switch, || begin(named.as_raw(), worn)) };
    Some((answer, if yes(answer) { Now::Plays } else { Now::Silent }))
}

/// What an output says of itself.
#[derive(Clone, Debug, Default, PartialEq)]
struct Output {
    id: Option<String>,
    name: Option<String>,
    /// Windows' `EndpointFormFactor`.
    form: Option<u32>,
    /// How many formats of spatial sound it has.
    formats: u32,
    /// Whether this endpoint belongs to a PlayStation controller (DualSense/DS4).
    controller: bool,
}

impl Output {
    fn name(&self) -> &str {
        self.name.as_deref().unwrap_or("an output without a name")
    }

    /// Which are tried first: headphones and headsets, then loudspeakers, then the other real ones, then all of which one cannot tell.
    fn rank(&self) -> u8 {
        match self.form {
            Some(3 | 5) => 0,
            Some(1) => 1,
            Some(2 | 6..=9) => 2,
            _ => 3,
        }
    }

    /// Whether it is worn on the head; `otherwise` where one cannot tell.
    fn worn(&self, otherwise: u32) -> u32 {
        match self.form {
            Some(3 | 5) => 1,
            Some(1 | 2 | 7..=9) => 0,
            _ => otherwise,
        }
    }
}

/// The outputs that may do instead of `failed`, the likeliest first (controllers last).
fn in_order(outputs: &[Output], failed: Option<&str>) -> Vec<usize> {
    let same = |id: &Option<String>| id.as_deref().zip(failed).is_some_and(|(id, failed)| id.eq_ignore_ascii_case(failed));
    let mut order: Vec<usize> = (0..outputs.len()).filter(|&at| outputs[at].formats > 0 && !same(&outputs[at].id)).collect();
    order.sort_by_key(|&at| (outputs[at].controller, outputs[at].rank(), std::cmp::Reverse(outputs[at].formats)));
    order
}

/// Tries `begin` with the engine's switch for plain stereo on. It stays on if that worked; if it was on already there is nothing new to try.
///
/// # Safety
/// `switch` is null or the engine's.
unsafe fn in_stereo(switch: *mut u8, begin: impl FnOnce() -> u32) -> u32 {
    // SAFETY: by contract.
    unsafe {
        if switch.is_null() || switch.read_volatile() != 0 {
            return 0;
        }
        switch.write_volatile(1);
        let answer = begin();
        if !yes(answer) {
            switch.write_volatile(0);
        }
        answer
    }
}

fn elsewhere(named: Option<&IMMDevice>, worn: u32, switch: *mut u8, begin: &dyn Fn(*mut c_void, u32) -> u32, say: bool) -> (u32, Now) {
    let mut failed = None;
    if let Some(named) = named {
        let (output, why) = look_at(named);
        if say {
            let why = why.map_or("although it has formats for it".into(), |e| format!("({e})"));
            tracing::warn!("sound: no spatial sound on the output Windows names, {} (form {:?}) {why}", output.name(), output.form);
        }
        if output.formats > 0 {
            // SAFETY: the engine's switch.
            let answer = unsafe { in_stereo(switch, || begin(named.as_raw(), worn)) };
            if yes(answer) {
                tracing::info!("sound: plays on {} in stereo", output.name());
                stereo_for(&output);
                return (answer, Now::Plays);
            }
        }
        failed = output.id;
    }
    let devices = match outputs() {
        Ok(devices) => devices,
        Err(e) => {
            if say {
                tracing::warn!("sound: Windows does not tell which other outputs there are: {e}");
            }
            return (0, Now::Silent);
        }
    };
    let outputs: Vec<Output> = devices.iter().map(|device| look_at(device).0).collect();
    for at in in_order(&outputs, failed.as_deref()) {
        let (output, raw) = (&outputs[at], devices[at].as_raw());
        let worn = output.worn(worn);
        let answer = if output.controller {
            // SAFETY: controller endpoints are strictly stereo-only so channels 3/4 stay clean.
            unsafe { open_controller(switch, || begin(raw, worn)) }
        } else {
            let mut answer = begin(raw, worn);
            if !yes(answer) {
                // SAFETY: the engine's switch.
                answer = unsafe { in_stereo(switch, || begin(raw, worn)) };
                if yes(answer) {
                    stereo_for(output);
                }
            }
            answer
        };
        if yes(answer) {
            if !output.controller
                && let Some(id) = output.id.clone()
            {
                *lock(&LAST) = Some((id, worn));
            }
            tracing::info!("sound: plays on {} instead (form {:?}, worn on the head: {})", output.name(), output.form, yes(worn));
            // (Only what is in the way of the right one can go.)
            let right = failed.filter(|_| named.is_some_and(|named| !lets_others(named)));
            return (answer, right.map_or(Now::Plays, Now::Elsewhere));
        }
    }
    if say {
        tracing::error!("sound: none of {} outputs has spatial sound: the game is silent until one has", outputs.len());
    }
    (0, Now::Silent)
}

/// The outputs that are there.
fn outputs() -> windows::core::Result<Vec<IMMDevice>> {
    // SAFETY: Windows' interface for it; the engine has begun COM on this thread, since it came with an output.
    unsafe {
        let all: IMMDeviceEnumerator = CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL)?;
        let there = all.EnumAudioEndpoints(eRender, DEVICE_STATE_ACTIVE)?;
        Ok((0..there.GetCount()?).filter_map(|at| there.Item(at).ok()).collect())
    }
}

fn id_of(output: &IMMDevice) -> Option<String> {
    // SAFETY: Windows' interface; what it allocated is freed.
    unsafe {
        let id = output.GetId().ok()?;
        let text = id.to_string().ok();
        CoTaskMemFree(Some(id.0.cast()));
        text
    }
}

const NAME: PROPERTYKEY = PROPERTYKEY { fmtid: GUID::from_u128(0xa45c254e_df1c_4efd_8020_67d146a850e0), pid: 14 };
const FORM: PROPERTYKEY = PROPERTYKEY { fmtid: GUID::from_u128(0x1da5d803_d492_4edd_8c23_e0c0ffee7f0e), pid: 0 };

/// What the output says, and why it has no format of spatial sound if it has none.
fn look_at(device: &IMMDevice) -> (Output, Option<windows::core::Error>) {
    let mut output = Output { id: id_of(device), ..Output::default() };
    // SAFETY: Windows' interfaces; what it allocated is freed, and a value is read as what it says it is.
    unsafe {
        if let Ok(store) = device.OpenPropertyStore(STGM_READ) {
            let read = |key: &PROPERTYKEY, take: &mut dyn FnMut(&PROPVARIANT)| {
                if let Ok(mut value) = store.GetValue(key) {
                    take(&value);
                    let _ = PropVariantClear(&mut value);
                }
            };
            read(&NAME, &mut |value| {
                let value = &value.Anonymous.Anonymous;
                if value.vt == VT_LPWSTR && !value.Anonymous.pwszVal.is_null() {
                    output.name = value.Anonymous.pwszVal.to_string().ok();
                }
            });
            read(&FORM, &mut |value| {
                let value = &value.Anonymous.Anonymous;
                if value.vt == VT_UI4 {
                    output.form = Some(value.Anonymous.ulVal);
                }
            });
        }
        output.controller = is_controller(device, output.name.as_deref().unwrap_or_default());
        let formats = device
            .Activate::<ISpatialAudioClient>(CLSCTX_ALL, None)
            .and_then(|client| client.GetSupportedAudioObjectFormatEnumerator())
            .and_then(|formats| formats.GetCount());
        match formats {
            Ok(formats) => output.formats = formats,
            Err(e) => return (output, Some(e)),
        }
    }
    (output, None)
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;

    use super::*;

    fn output(id: &str, form: Option<u32>, formats: u32) -> Output {
        Output { id: Some(id.into()), name: None, form, formats, controller: false }
    }

    #[test]
    fn controller_endpoints_sort_last_and_are_detected_by_usb_id() {
        let outputs = [
            Output { id: Some("ds".into()), name: Some("Speakers (DualSense Wireless Controller)".into()), form: Some(3), formats: 9, controller: true },
            output("speakers", Some(1), 2),
            output("virtual", None, 1),
        ];
        assert_eq!(in_order(&outputs, None), [1, 2, 0]);

        let usb = |ids: &str| format!(r"{{2}}.\\?\usb#{ids}&mi_00#7&1&0&0000#\global");
        assert!(is_controller_endpoint(Some(&usb("VID_054C&PID_0CE6")), "Speakers"));
        assert!(is_controller_endpoint(Some(&usb("vid_054c&pid_0df2")), "Lautsprecher"));
        assert!(is_dualsense_endpoint(Some(&usb("vid_054c&pid_0ce6")), "Speakers"));
        assert!(!is_dualsense_endpoint(Some(&usb("vid_054c&pid_09cc")), "Wireless Controller"));
        assert!(!is_controller_endpoint(Some(&usb("vid_054c&pid_0d58")), "WH-1000XM4"));
        assert!(!is_controller_endpoint(Some(&usb("vid_045e&pid_0b12")), "Headset (Xbox Wireless Controller)"));
        assert!(env_game_audio_allowed(Some("1")));
        assert!(!env_game_audio_allowed(Some("0")));
        assert!(!env_game_audio_allowed(None));
    }

    #[test]
    fn jack_shm_reader_decodes_seqlock_and_matches_container() {
        let id = 0x1234_5678_9abc_def0_0fed_cba9_8765_4321u128;
        let shm = JackShm {
            seq: AtomicU64::new(2),
            lo: AtomicU64::new(id as u64),
            hi: AtomicU64::new((id >> 64) as u64),
            jack: AtomicU64::new(2),
        };
        assert_eq!(read_jack_from_shm(&shm, id), Some(true));
        assert_eq!(read_jack_from_shm(&shm, id ^ 1), None);
        shm.jack.store(1, Relaxed);
        assert_eq!(read_jack_from_shm(&shm, id), Some(false));
        shm.jack.store(0, Relaxed);
        assert_eq!(read_jack_from_shm(&shm, id), None);
        // Odd sequence number indicates writer in progress -> safely returns None.
        shm.seq.store(3, Relaxed);
        shm.jack.store(2, Relaxed);
        assert_eq!(read_jack_from_shm(&shm, id), None);
    }

    #[test]
    fn open_controller_forces_stereo_only_and_clears_on_failure() {
        let mut switch = 0u8;
        let ptr = &raw mut switch;
        CONTROLLER_STEREO.store(false, Release);
        // SAFETY: test-owned switch byte.
        unsafe {
            assert_eq!(open_controller(ptr, || 0), 0);
            assert_eq!(switch, 0);
            assert!(!CONTROLLER_STEREO.load(Acquire));
            assert_eq!(open_controller(ptr, || u32::from(ptr.read()) | 0x100), 0x101);
            assert_eq!(switch, 1);
            assert!(CONTROLLER_STEREO.load(Acquire));
            CONTROLLER_STEREO.store(false, Release);
        }
    }

    #[test]
    fn the_likeliest_output_comes_first_and_the_failed_one_not_again() {
        let outputs = [
            output("virtual", None, 9),
            output("screen", Some(9), 4),
            output("{FAILED}", Some(3), 9),
            output("loud", Some(1), 1),
            output("mute", Some(3), 0),
            output("loud too", Some(1), 5),
            output("ears", Some(5), 1),
            output("ears too", Some(3), 1),
        ];
        assert_eq!(in_order(&outputs, Some("{failed}")), [6, 7, 5, 3, 1, 0]);
        // Without a name to go by, none can be left out.
        assert_eq!(in_order(&outputs, None)[0], 2);
        assert!(in_order(&[], None).is_empty());
    }

    #[test]
    fn an_output_that_only_seems_to_be_free_is_not_gone_back_to_for_ever() {
        let (mut back, began) = (Back::default(), Instant::now());
        let mut may = |after: u64| {
            let may = back.may(began + Duration::from_secs(after));
            if may {
                back.last = Some(began + Duration::from_secs(after));
            }
            may
        };
        // Somebody has it now and then: each time it is given back, the sound goes back too.
        assert!((0..20).all(|n| may(n * 600)));
        // It is free, and yet the engine cannot begin there.
        assert_eq!([20_000, 20_005, 20_010, 20_015, 20_020, 30_000].map(may), [true, true, true, false, false, false]);
    }

    /// (Nothing is heard of it.)
    #[test]
    #[ignore = "asks this PC's outputs"]
    fn an_output_nobody_has_for_himself_lets_others() {
        // SAFETY: this thread has not used COM yet.
        unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) }.unwrap();
        for device in outputs().unwrap() {
            let (output, why) = look_at(&device);
            println!("{}: form {:?}, {} formats {why:?}; lets others: {}", output.name(), output.form, output.formats, lets_others(&device));
            assert_eq!(by_id(output.id.as_deref().unwrap()).and_then(|same| id_of(&same)), output.id);
        }
        assert!(by_id("{no such output}").is_none());
    }

    #[test]
    fn what_is_worn_on_the_head_is_told_from_what_is_not() {
        let worn = |form, otherwise| output("", form, 1).worn(otherwise);
        assert_eq!([worn(Some(3), 0), worn(Some(5), 0), worn(Some(1), 1), worn(Some(9), 1)], [1, 1, 0, 0]);
        assert_eq!([worn(None, 1), worn(None, 0), worn(Some(10), 1), worn(Some(6), 1)], [1, 0, 1, 1]);
    }

    #[test]
    fn the_stereo_switch_stays_on_only_where_it_helped() {
        let mut switch = 0;
        let place = &raw mut switch;
        // SAFETY: the test's own switch, or none.
        unsafe {
            assert_eq!(in_stereo(place, || u32::from(place.read()) * 0x100), 0x100);
            assert_eq!(place.read(), 0, "an answer whose lowest byte is 0 is a failure");
            assert_eq!(in_stereo(place, || 0x101), 0x101);
            assert_eq!(place.read(), 1);
            assert_eq!(in_stereo(place, || panic!("it was on already")), 0);
            assert_eq!(in_stereo(std::ptr::null_mut(), || panic!("there is none")), 0);
        }
    }

    #[test]
    fn others_are_tried_at_the_start_or_when_the_right_one_had_its_time_and_why_is_said_once() {
        let of = |from: u32, what: fn((bool, bool)) -> bool| (from..60).filter(|&before| what(others_too(before))).collect::<Vec<_>>();
        assert_eq!((of(PATIENCE, |it| it.0), of(PATIENCE, |it| it.1)), (vec![10, 30, 50], vec![10]));
        assert_eq!((of(0, |it| it.0), of(0, |it| it.1)), (vec![10, 30, 50], vec![10]));
    }

    #[test]
    fn an_output_that_works_is_begun_once_and_left_alone_and_one_that_was_lost_is_given_time() {
        thread_local!(static CALLS: Cell<usize> = const { Cell::new(0) });
        unsafe extern "system" fn engines(this: *mut c_void, output: *mut c_void, worn: u32, changed: u32, settings: *const c_void) -> u32 {
            CALLS.set(CALLS.get() + 1);
            if (this as usize, output as usize, worn, changed, settings as usize) == (1, 0, 1, 2, 3) { 0x101 } else { 0 }
        }
        // SAFETY: the test's function looks at nothing.
        let begin = |worn| unsafe { begin_with(engines, std::ptr::dangling_mut(), std::ptr::null_mut(), worn, 2, 3 as *const c_void) };
        assert_eq!(FAILED.load(Relaxed), PATIENCE);
        assert_eq!((begin(1), CALLS.get()), (0x101, 1));
        for _ in 0..PATIENCE {
            assert_eq!(begin(0), 0);
        }
        assert_eq!((CALLS.get(), FAILED.load(Relaxed)), (1 + PATIENCE as usize, PATIENCE));
        assert_eq!((begin(1), FAILED.load(Relaxed)), (0x101, 0));
    }
}
