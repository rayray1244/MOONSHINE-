//! Xbox 54 achievements runtime interception hooks for GTA VI Native (`game_scarlett_master.exe`).
//!
//! Replaces `rlXblAchievements::Read` and `rlXblAchievements::Write` to persist
//! offline progress through `larp_overlay::achievements::AchievementHub`, and
//! detours `CAchievementMgr::QueueAchievement` via trampoline to trigger
//! immediate deduplicated Xbox-style D3D12 toasts and chimes via `crate::panels`.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::Duration;

use larp_overlay::achievements::{self, AchievementHub};

/// Verified retail GTA VI (`game_scarlett_master.exe`) BLAKE3 build hash.
pub const BUILD: &str = "b99f876b74d4a77f03af5f878223b27bd647b5c35a79d5decd9f716504239e93";

/// `rlXblAchievements::Read` RVA and verified entry bytes.
pub const READ_RVA: usize = 0x5BB_8AD0;
pub const READ_ENTRY: [u8; 16] = [
    0x56, 0x53, 0x48, 0x83, 0xEC, 0x48, 0x4C, 0x8D,
    0x54, 0x24, 0x34, 0x48, 0x89, 0xC8, 0x48, 0x8D,
];
// First 14 bytes are whole instructions (`push rsi; push rbx; sub rsp, 0x48;
// lea r10, [rsp+0x34]; mov rax, rcx`); bytes 14..16 begin the next `lea`.
const READ_PATCH_LEN: usize = 14;

/// `rlXblAchievements::Write` RVA and verified entry bytes (16 bytes, whole instructions).
pub const WRITE_RVA: usize = 0x3DB_9950;
pub const WRITE_ENTRY: [u8; 16] = [
    0x41, 0x56, 0x56, 0x57, 0x55, 0x53, 0x48, 0x83,
    0xEC, 0x50, 0x41, 0x89, 0xD6, 0x48, 0x89, 0xCF,
];

/// `CAchievementMgr::QueueAchievement` RVA and verified entry bytes
/// (16 bytes, whole push/sub prologue with zero RIP-relative operands).
pub const QUEUE_RVA: usize = 0x220_C530;
pub const QUEUE_ENTRY: [u8; 16] = [
    0x41, 0x57, 0x41, 0x56, 0x41, 0x55, 0x41, 0x54,
    0x56, 0x57, 0x55, 0x53, 0x48, 0x83, 0xEC, 0x28,
];

/// `netStatus::STATUS_SUCCEEDED` (`3`) unblocks `g_AchievementMgr.m_State = 3` offline.
const NET_STATUS_SUCCEEDED: i32 = 3;
const MAX_READ_SLOTS: usize = 1024;

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct RlAchievementInfo {
    pub _hdr: u64,
    pub hash: u32,
    pub internal_id: i32,
    pub platform_id: i32,
    pub percent: u32,
    pub current: u32,
    pub target: u32,
    pub achieved: u8,
    pub _pad: [u8; 7],
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct NetStatus {
    pub status: i32,
    pub result_code: i32,
}

const _: () = {
    assert!(std::mem::size_of::<RlAchievementInfo>() == 40);
    assert!(std::mem::offset_of!(RlAchievementInfo, hash) == 0x08);
    assert!(std::mem::offset_of!(RlAchievementInfo, internal_id) == 0x0C);
    assert!(std::mem::offset_of!(RlAchievementInfo, platform_id) == 0x10);
    assert!(std::mem::offset_of!(RlAchievementInfo, percent) == 0x14);
    assert!(std::mem::offset_of!(RlAchievementInfo, current) == 0x18);
    assert!(std::mem::offset_of!(RlAchievementInfo, target) == 0x1C);
    assert!(std::mem::offset_of!(RlAchievementInfo, achieved) == 0x20);
    assert!(std::mem::size_of::<NetStatus>() == 8);
};

static QUEUE_ORIG: AtomicUsize = AtomicUsize::new(0);
static TEST_ARMED: AtomicBool = AtomicBool::new(false);

type QueueAchievementFn = unsafe extern "system" fn(i32, *const RlAchievementInfo, u32) -> u8;

/// Initialize the persistent `AchievementHub` and install the three GTA VI
/// achievement interception hooks right after `services::install`.
///
/// # Safety
/// `base` is where the mapped game image for `hash` resides, before any game thread runs.
pub(super) unsafe fn install(hash: &str, base: usize) {
    if let Some(data_dir) = data_dir_from_saves(&super::game().saves) {
        achievements::init(&data_dir);
    }
    maybe_spawn_test_trigger();

    if !BUILD.eq_ignore_ascii_case(hash) {
        tracing::info!(
            build = hash,
            "achievements: skipping hooks (not the verified GTA VI build)"
        );
        return;
    }

    let mut installed = 0usize;

    // 1. rlXblAchievements::Read (verify all 16 bytes, replace 14 whole-instruction bytes).
    let read_addr = base + READ_RVA;
    // SAFETY: mapped verified game image before any game thread starts.
    let read_matches = unsafe {
        std::slice::from_raw_parts(read_addr as *const u8, READ_ENTRY.len()) == READ_ENTRY
    };
    if read_matches {
        // SAFETY: verified entry bytes and matching ABI before game execution.
        match unsafe {
            larp_loader::replace(
                read_addr,
                &READ_ENTRY[..READ_PATCH_LEN],
                rl_xbl_achievements_read as *const () as usize,
            )
        } {
            Ok(()) => installed += 1,
            Err(err) => tracing::warn!(
                %err,
                rva = format_args!("{READ_RVA:#x}"),
                "achievements: rlXblAchievements::Read hook skipped"
            ),
        }
    } else {
        tracing::info!(
            rva = format_args!("{READ_RVA:#x}"),
            "achievements: rlXblAchievements::Read entry bytes mismatch, skipping"
        );
    }

    // 2. rlXblAchievements::Write
    // SAFETY: mapped verified game image before any game thread starts.
    match unsafe {
        larp_loader::replace(
            base + WRITE_RVA,
            &WRITE_ENTRY,
            rl_xbl_achievements_write as *const () as usize,
        )
    } {
        Ok(()) => installed += 1,
        Err(err) => tracing::info!(
            %err,
            rva = format_args!("{WRITE_RVA:#x}"),
            "achievements: rlXblAchievements::Write hook skipped"
        ),
    }

    // 3. CAchievementMgr::QueueAchievement (trampoline detour calling original).
    // SAFETY: mapped verified game image; 16-byte push/sub prologue has zero RIP-relative operands.
    match unsafe {
        larp_loader::detour(
            base + QUEUE_RVA,
            &QUEUE_ENTRY,
            &[],
            queue_achievement_detour as *const () as usize,
            &QUEUE_ORIG,
        )
    } {
        Ok(()) => installed += 1,
        Err(err) => tracing::info!(
            %err,
            rva = format_args!("{QUEUE_RVA:#x}"),
            "achievements: CAchievementMgr::QueueAchievement detour skipped"
        ),
    }

    let unlocked = AchievementHub::global().unlocked_count();
    let gamerscore = AchievementHub::global().earned_gamerscore();
    tracing::info!(
        installed,
        unlocked,
        gamerscore,
        "achievements: native hooks ready ({installed}/3 installed, {unlocked}/54 unlocked, {gamerscore}G)"
    );
}

/// Resolve `<data_dir>` from `<data_dir>/7952987A/saves` so Normal, Native, and
/// the launcher share the exact same `<data_dir>/7952987A/achievements.json`.
fn data_dir_from_saves(saves: &Path) -> Option<PathBuf> {
    let title_dir = saves.parent()?;
    if title_dir
        .file_name()
        .is_some_and(|name| name.eq_ignore_ascii_case(achievements::TITLE_ID))
    {
        title_dir.parent().map(Path::to_path_buf)
    } else {
        larp_core::Config::load().ok().map(|cfg| cfg.data_dir)
    }
}

fn notify_unlock(id: u8) {
    let hub = AchievementHub::global();
    let settings = hub.settings();
    if settings.enabled {
        // Panel thread pops the queued ToastItem and plays the chime synchronously on show.
        crate::panels::wake_toast();
    } else if settings.sound {
        let rare = achievements::by_id(id).is_some_and(|def| def.rare);
        achievements::play_chime(rare, settings.volume);
    }
    if let Some(def) = achievements::by_id(id) {
        tracing::info!(
            id,
            gamerscore = def.gamerscore,
            rare = def.rare,
            "achievements: unlocked #{id} ({}G)",
            def.gamerscore
        );
    }
}

fn handle_read(
    hub: &AchievementHub,
    status: *mut NetStatus,
    out: *mut RlAchievementInfo,
    max_count: u32,
) -> bool {
    let snap = hub.snapshot();
    if !out.is_null() {
        let count = (max_count as usize).min(MAX_READ_SLOTS);
        for i in 0..count {
            // SAFETY: caller provides `out` with room for `max_count` `RlAchievementInfo` slots.
            let slot = unsafe { &mut *out.add(i) };
            if (1..=54).contains(&slot.platform_id) {
                let id = slot.platform_id as u8;
                if let Some(saved) = snap.achievements.get(&id) {
                    slot.percent = u32::from(saved.progress.min(100));
                    slot.current = saved.current;
                    if slot.target == 0 && saved.target > 0 {
                        slot.target = saved.target;
                    }
                    slot.achieved = u8::from(saved.is_unlocked());
                }
            }
        }
    }
    if !status.is_null() {
        // SAFETY: caller provides a writable `NetStatus`.
        unsafe {
            status.write_unaligned(NetStatus {
                status: NET_STATUS_SUCCEEDED,
                result_code: 0,
            });
        }
    }
    true
}

fn handle_write(
    hub: &AchievementHub,
    status: *mut NetStatus,
    achievement_id: i32,
    percent: u32,
    on_unlock: impl FnOnce(u8),
) -> bool {
    if (1..=54).contains(&achievement_id) {
        let id = achievement_id as u8;
        if hub.record_progress(id, percent.min(100) as u8, 0, 0) {
            on_unlock(id);
        }
    }
    if !status.is_null() {
        // SAFETY: caller provides a writable `NetStatus`.
        unsafe {
            status.write_unaligned(NetStatus {
                status: NET_STATUS_SUCCEEDED,
                result_code: 0,
            });
        }
    }
    true
}

fn handle_queue(
    hub: &AchievementHub,
    info: *const RlAchievementInfo,
    on_unlock: impl FnOnce(u8),
) {
    if info.is_null() {
        return;
    }
    // SAFETY: `info` is a valid `RlAchievementInfo` passed by the game.
    let ach = unsafe { info.read_unaligned() };
    let pct = if ach.achieved != 0 {
        100
    } else {
        ach.percent.min(100) as u8
    };
    if (1..=54).contains(&ach.platform_id) {
        let id = ach.platform_id as u8;
        if hub.record_progress(id, pct, ach.current, ach.target) {
            on_unlock(id);
        }
    } else if ach.hash != 0
        && let Some(def) = achievements::by_hash(ach.hash)
        && hub.record_progress(def.id, pct, ach.current, ach.target)
    {
        on_unlock(def.id);
    }
}

extern "system" fn rl_xbl_achievements_read(
    status: *mut NetStatus,
    _local_gamer_index: i32,
    out: *mut RlAchievementInfo,
    max_count: u32,
) -> bool {
    handle_read(AchievementHub::global(), status, out, max_count)
}

extern "system" fn rl_xbl_achievements_write(
    status: *mut NetStatus,
    _local_gamer_index: i32,
    achievement_id: i32,
    percent: u32,
) -> bool {
    handle_write(AchievementHub::global(), status, achievement_id, percent, notify_unlock)
}

unsafe extern "system" fn queue_achievement_detour(
    internal_id: i32,
    info: *const RlAchievementInfo,
    delay_ms: u32,
) -> u8 {
    handle_queue(AchievementHub::global(), info, notify_unlock);
    let orig = QUEUE_ORIG.load(Ordering::Acquire);
    if orig != 0 {
        // SAFETY: `QUEUE_ORIG` is the trampoline created by `larp_loader::detour`
        // for `CAchievementMgr::QueueAchievement` with identical ABI.
        let func: QueueAchievementFn = unsafe { std::mem::transmute(orig) };
        unsafe { func(internal_id, info, delay_ms) }
    } else {
        1
    }
}

fn test_trigger_delay_secs() -> Option<u64> {
    let raw = std::env::var("LARP_ACHIEVEMENT_TEST").ok()?;
    let trimmed = raw.trim().to_ascii_lowercase();
    match trimmed.as_str() {
        "1" | "true" | "on" | "yes" => Some(5),
        _ => trimmed.parse::<u64>().ok().filter(|&s| s >= 2).map(|s| s.min(300)),
    }
}

fn maybe_spawn_test_trigger() {
    let Some(delay) = test_trigger_delay_secs() else {
        return;
    };
    if TEST_ARMED.swap(true, Ordering::AcqRel) {
        return;
    }
    tracing::info!(delay_secs = delay, "achievements: LARP_ACHIEVEMENT_TEST armed (triggering rare test toast)");
    let _ = std::thread::Builder::new()
        .name("moonshine-ach-test".to_owned())
        .spawn(move || {
            std::thread::sleep(Duration::from_secs(delay));
            let item = AchievementHub::global().trigger_test_toast(true);
            crate::panels::wake_toast();
            tracing::info!(
                id = item.id,
                title = %item.title_en,
                gamerscore = item.gamerscore,
                rare = item.rare,
                "achievements: triggered opt-in test toast"
            );
        });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn data_dir_resolves_from_title_saves_path() {
        let saves = Path::new(r"C:\MoonshineData\7952987A\saves");
        assert_eq!(data_dir_from_saves(saves), Some(PathBuf::from(r"C:\MoonshineData")));
        assert_eq!(BUILD, crate::title::BUILD);
    }

    #[test]
    fn read_populates_saved_progress_and_succeeds_net_status() {
        let hub = AchievementHub::new();
        assert!(!hub.record_progress(14, 50, 125, 250));
        assert!(hub.record_progress(1, 100, 1, 1));

        let mut slots = [
            RlAchievementInfo { platform_id: 1, target: 1, ..Default::default() },
            RlAchievementInfo { platform_id: 14, target: 250, ..Default::default() },
            RlAchievementInfo { platform_id: 2, target: 1, ..Default::default() },
        ];
        let mut status = NetStatus::default();
        assert!(handle_read(&hub, &mut status, slots.as_mut_ptr(), slots.len() as u32));
        assert_eq!(status, NetStatus { status: NET_STATUS_SUCCEEDED, result_code: 0 });
        assert_eq!((slots[0].percent, slots[0].current, slots[0].achieved), (100, 1, 1));
        assert_eq!((slots[1].percent, slots[1].current, slots[1].achieved), (50, 125, 0));
        assert_eq!((slots[2].percent, slots[2].current, slots[2].achieved), (0, 0, 0));
    }

    #[test]
    fn write_and_queue_deduplicate_unlocks_and_toasts() {
        let hub = AchievementHub::new();
        let mut unlocks = Vec::new();
        let mut status = NetStatus::default();

        assert!(handle_write(&hub, &mut status, 13, 30, |id| unlocks.push(id)));
        assert_eq!(status, NetStatus { status: NET_STATUS_SUCCEEDED, result_code: 0 });
        assert!(unlocks.is_empty());

        let info = RlAchievementInfo {
            platform_id: 13,
            percent: 100,
            current: 100,
            target: 100,
            achieved: 1,
            ..Default::default()
        };
        handle_queue(&hub, &info, |id| unlocks.push(id));
        assert_eq!(unlocks, vec![13]);
        assert_eq!(hub.pending_toast_count(), 1);

        assert!(handle_write(&hub, &mut status, 13, 100, |id| unlocks.push(id)));
        assert_eq!(unlocks, vec![13]);
        assert_eq!(hub.pending_toast_count(), 1);
    }

    #[test]
    fn install_skips_unrecognized_build_without_dereferencing_base() {
        // SAFETY: unrecognized hash returns before touching `base`.
        unsafe {
            install("0000000000000000000000000000000000000000000000000000000000000000", 0);
        }
    }
}
