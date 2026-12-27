//! Runtime glue between `larp-rp` (host-side multiplayer client) and the title's
//! verified retail 1.0.2.1 simulation hooks (camera/position, seat, clock,
//! weather, population density, and D3D12 HUD overlay).
//!
//! Completely dormant unless `MOONSHINE_RP_SERVER=host:port` is configured.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use larp_game::hooks::Weather;
use larp_hle::vehicle::Seat;
use moonshine_rp_proto::{PlayerTelemetry, SeatKind, WorldSync};

#[repr(C)]
#[derive(Clone, Copy)]
struct TitleDateTime {
    weekday: i32,
    day: i32,
    month: i32,
    year: i32,
    hour: i32,
    minute: i32,
    second: i32,
    ms: i32,
}

struct TitleWorldAt {
    base: usize,
    weather: Weather,
}

struct TickTracker {
    last_sample_at: Option<Instant>,
    notice_expires_at: Option<Instant>,
    showing_rp_notice: bool,
}

static WORLD_AT: OnceLock<TitleWorldAt> = OnceLock::new();
static TRACKER: OnceLock<Mutex<TickTracker>> = OnceLock::new();
static INSTALLED: AtomicBool = AtomicBool::new(false);

fn tracker() -> &'static Mutex<TickTracker> {
    TRACKER.get_or_init(|| {
        Mutex::new(TickTracker {
            last_sample_at: None,
            notice_expires_at: None,
            showing_rp_notice: false,
        })
    })
}

/// Initializes MOONSHINE RP hooks for this image when `MOONSHINE_RP_SERVER` is set.
/// Call before the title threads start.
pub fn install(blake3_hex: &str, base: usize) {
    if let Some(weather) = larp_game::hooks::hooks(blake3_hex).and_then(|h| h.weather) {
        let _ = WORLD_AT.set(TitleWorldAt { base, weather });
    }
    if larp_rp::init_from_env() {
        INSTALLED.store(true, Ordering::Release);
        tracing::info!("rp: MOONSHINE RP runtime bridge armed");
    }
}

/// Called from `hooks::ingame_ticking`. Single relaxed atomic check in single-player.
#[inline]
pub fn tick() {
    if !INSTALLED.load(Ordering::Relaxed) || !larp_rp::is_active() {
        return;
    }
    tick_active();
}

fn tick_active() {
    let now = Instant::now();
    let should_sample = {
        let Ok(mut st) = tracker().try_lock() else {
            return;
        };
        if st.showing_rp_notice
            && st.notice_expires_at.is_some_and(|exp| now >= exp)
        {
            st.showing_rp_notice = false;
            st.notice_expires_at = None;
            larp_gpu::overlay::hide_rp_notice();
        }
        if let Some(notice) = larp_rp::take_pending_notice() {
            st.showing_rp_notice = true;
            st.notice_expires_at = Some(notice.expires_at);
            larp_gpu::overlay::show_rp_notice(notice.headline, notice.detail);
        }
        let due = st
            .last_sample_at
            .is_none_or(|prev| now.saturating_duration_since(prev) >= Duration::from_millis(50));
        if due {
            st.last_sample_at = Some(now);
        }
        due
    };

    if !should_sample {
        return;
    }

    // 1. Sample local player world position, look vector, and vehicle seat.
    let (pos, forward) = crate::hooks::camera_snapshot().unwrap_or(([0.0; 3], [0.0, 1.0, 0.0]));
    let seat = map_seat(larp_hle::vehicle::seat());
    let cinematic_cam = larp_hle::vehicle::is_cinematic_camera_active();
    larp_rp::update_local_telemetry(PlayerTelemetry {
        pos,
        forward,
        seat,
        in_world: true,
        paused: false,
        cinematic_cam,
    });

    // 2. Apply authoritative server WorldSync updates (population, clock, weather).
    if let Some(world) = larp_rp::take_pending_world_sync() {
        apply_world_sync(&world);
    }
}

fn apply_world_sync(world: &WorldSync) {
    if let Some(crowd) = world.crowd_scale {
        larp_hle::population::set_crowd(Some(crowd));
    }
    if let Some(traffic) = world.traffic_scale {
        larp_hle::population::set_traffic(Some(traffic));
    }
    let Some(at) = WORLD_AT.get() else {
        return;
    };
    let g = &at.weather.globals;
    // SAFETY: `WORLD_AT` is populated only when the mapped image's BLAKE3 matched
    // `larp_game::hooks::hooks`, and `tick()` runs exclusively on the title's
    // in-game simulation thread after world globals are initialized.
    unsafe {
        if let Some(clk) = world.clock {
            let clock_ptr = (at.base + g.clock) as *mut TitleDateTime;
            let mut cur = clock_ptr.read_unaligned();
            if (1970..=2100).contains(&cur.year)
                && (0..=11).contains(&cur.month)
                && (1..=31).contains(&cur.day)
            {
                cur.hour = clk.hour.clamp(0, 23);
                cur.minute = clk.minute.clamp(0, 59);
                cur.second = clk.second.clamp(0, 59);
                cur.ms = 0;
                clock_ptr.write_unaligned(cur);
            }
            ((at.base + g.clock_paused_flag) as *mut u8).write_unaligned(u8::from(clk.paused));
            if clk.time_scale.is_finite() {
                ((at.base + g.clock_time_scale) as *mut f32)
                    .write_unaligned(clk.time_scale.clamp(0.0, 20.0));
            }
        }
        if let Some(w_idx) = world.weather_idx {
            let clamped = w_idx.clamp(0, 255);
            ((at.base + g.force_type_idx) as *mut i32).write_unaligned(clamped);
            ((at.base + g.freeze_weather) as *mut u8)
                .write_unaligned(u8::from(world.freeze_weather));
        } else if !world.freeze_weather {
            ((at.base + g.freeze_weather) as *mut u8).write_unaligned(0);
        }
    }
}

fn map_seat(seat: Seat) -> SeatKind {
    match seat {
        Seat::None => SeatKind::OnFoot,
        Seat::Driver => SeatKind::Driver,
        Seat::BoatDriver => SeatKind::BoatDriver,
        Seat::AircraftPilot => SeatKind::AircraftPilot,
        Seat::Passenger => SeatKind::Passenger,
        Seat::DronePilot => SeatKind::DronePilot,
    }
}
