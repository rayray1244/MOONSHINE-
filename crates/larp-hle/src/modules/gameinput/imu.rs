//! 6-axis gyroscope & accelerometer engine, live battery/connection telemetry,
//! LED brightness encoding, and dynamic battery/weather lightbar color logic
//! for PlayStation DualSense / DualSense Edge controllers.
//!
//! Hardware formats follow Sony's DualSense HID protocol (as documented in
//! Linux `drivers/hid/hid-playstation.c`):
//! - Calibration: Feature Report `0x05` (41 bytes: 18 little-endian `i16` values
//!   at bytes `1..37`, optional Bluetooth CRC-32 at `37..41`).
//! - Live IMU:
//!   - USB `0x01`: gyro `(pitch, yaw, roll)` at `16..22`, accel `(x, y, z)` at
//!     `22..28`, 32-bit 3 MHz sensor timestamp (`0.3333 µs`/tick) at `28..32`.
//!   - Bluetooth `0x31`: gyro at `17..23`, accel at `23..29`, timestamp at `29..33`.
//! - Battery status:
//!   - DualSense USB `0x01`: byte `53`; Bluetooth `0x31`: byte `54`.
//!     Low nibble (`0..=10`) gives `battery_pct = (b & 0x0F).min(10) * 10`;
//!     high nibble gives charging status (`0x00` discharging, `0x01` charging,
//!     `0x02` full).
//!
//! DualSense coordinate frame (right-handed, holding pad normally facing screen):
//! - `+X`: right (left grip -> right grip) -> pitch rotation (`+gyro_x` = nose up)
//! - `+Y`: up (out of touchpad) -> yaw rotation (`+gyro_y` = turn left / CCW)
//! - `+Z`: toward player (triggers -> grips) -> roll rotation (`+gyro_z` = tilt left / CCW)
//!
//! Player-space yaw projects calibrated angular velocity onto the complementary-
//! filtered gravity unit vector `up` (`yaw = dot(omega, up)`), so horizontal
//! aiming feels identical whether the player holds the controller flat, tilted
//! 45°, or upright.

use std::f32::consts::{PI, TAU};
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::time::Duration;

use larp_game::settings::ControllerOption;

use super::options;
use super::playstation::{LIGHTBAR_DEFAULT, Sony};

/// Nominal DualSense gyroscope scale (±2000 deg/s full scale on 16-bit signed):
/// `2000 / 32768 deg/s per LSB` = `1 / 16.384 deg/s per LSB`.
pub(super) const NOMINAL_GYRO_DEG_PER_LSB: f32 = 2000.0 / 32768.0;
pub(super) const NOMINAL_GYRO_RAD_PER_LSB: f32 = NOMINAL_GYRO_DEG_PER_LSB * (PI / 180.0);

/// Nominal DualSense accelerometer scale (±4g full scale on 16-bit signed):
/// `1 / 8192 g per LSB`.
pub(super) const NOMINAL_ACCEL_G_PER_LSB: f32 = 1.0 / 8192.0;

/// DualSense sensor timestamp tick rate (3 MHz => `0.333333 µs` per tick).
pub(super) const SENSOR_TICK_HZ: f32 = 3_000_000.0;

/// Natural Real-World Sensitivity baseline at `controller_gyro_sensitivity = 1.0x`:
/// 2.0 in-game radians per 1.0 physical radian (e.g. 45° wrist turn = 90° camera
/// turn at 1.0x; 0.5x = strict 1:1 physical-to-world; 0.25x..4.0x covers 0.5..8.0 RWS).
pub(crate) const GYRO_RWS_BASE: f32 = 2.0;

/// Minimum L2 trigger deflection (`0.0..=1.0`) to engage `WhileAiming` gyro.
pub(super) const AIM_TRIGGER_THRESHOLD: f32 = 0.20;

/// Micro-radians per radian for lock-free integer accumulation.
const URAD_PER_RAD: f32 = 1_000_000.0;

/// Speed-adaptive micro-jitter deadzone & tightening bounds (rad/s).
const JITTER_DEADZONE_RAD_S: f32 = 0.008; // ~0.46 deg/s
const JITTER_TIGHTEN_END_RAD_S: f32 = 0.060; // ~3.44 deg/s

/// Complementary filter gravity time constant (seconds).
const GRAVITY_TAU_S: f32 = 0.25;

/// Online stationary zero-bias estimator thresholds.
const STATIONARY_GYRO_MAX_RAD_S: f32 = 0.04; // ~2.3 deg/s
const STATIONARY_ACCEL_G_TOL: f32 = 0.08;
const STATIONARY_ACCEL_DELTA_MAX: f32 = 0.025;
const STATIONARY_HOLD_S: f32 = 0.5;
const ONLINE_BIAS_TAU_S: f32 = 2.0;
const ONLINE_BIAS_CLAMP_RAD_S: f32 = 0.08; // ~4.6 deg/s max auto-trim

/// Gyro vehicle steering roll deadzone and full-lock angle (degrees).
const STEER_DEADZONE_DEG: f32 = 4.0;
const STEER_MAX_TILT_DEG: f32 = 45.0;

/// Gyroscope camera aiming mode (`controller_gyro_aim`).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) enum GyroAimMode {
    #[default]
    Off = 0,
    WhileAiming = 1,
    AlwaysOn = 2,
}

/// Input that pauses gyro aiming while held so the player can recenter their
/// hands (`controller_gyro_ratchet`).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) enum GyroRatchet {
    #[default]
    Off = 0,
    TouchpadTouch = 1,
    EdgeLeftFn = 2,
    EdgeRightFn = 3,
}

/// Current `controller_gyro_aim` choice.
pub(crate) fn gyro_aim_mode() -> GyroAimMode {
    match options::chosen(ControllerOption::GyroAim).map(|v| v.round() as i32) {
        Some(1) => GyroAimMode::WhileAiming,
        Some(2) => GyroAimMode::AlwaysOn,
        _ => GyroAimMode::Off,
    }
}

/// Whether gyroscope aiming is enabled (`while aiming` or `always on`).
pub(crate) fn gyro_aim_enabled() -> bool {
    gyro_aim_mode() != GyroAimMode::Off
}

/// Current `controller_gyro_sensitivity` multiplier (`0.25..=4.0`, default `1.0`).
pub(crate) fn gyro_sensitivity() -> f32 {
    options::chosen(ControllerOption::GyroSensitivity)
        .filter(|v| v.is_finite() && *v > 0.0)
        .unwrap_or(1.0)
        .clamp(0.25, 4.0)
}

/// Total in-game radian multiplier per physical radian (`GYRO_RWS_BASE * sensitivity`).
pub(crate) fn gyro_sensitivity_rad_scale() -> f32 {
    GYRO_RWS_BASE * gyro_sensitivity()
}

/// Whether vertical gyroscope pitch is inverted (`controller_gyro_invert_y`).
pub(crate) fn gyro_invert_y() -> bool {
    options::chosen(ControllerOption::GyroInvertY) == Some(1.0)
}

/// Current `controller_gyro_ratchet` choice.
pub(crate) fn gyro_ratchet() -> GyroRatchet {
    match options::chosen(ControllerOption::GyroRatchet).map(|v| v.round() as i32) {
        Some(1) => GyroRatchet::TouchpadTouch,
        Some(2) => GyroRatchet::EdgeLeftFn,
        Some(3) => GyroRatchet::EdgeRightFn,
        _ => GyroRatchet::Off,
    }
}

/// Whether gyroscope vehicle steering is enabled (`controller_gyro_steering`).
pub(crate) fn gyro_steering_enabled() -> bool {
    options::chosen(ControllerOption::GyroSteering) == Some(1.0)
}

/// Decides whether gyro aiming should accumulate deltas for the current HID report.
#[inline]
pub(super) fn should_aim_now(mode: GyroAimMode, left_trigger: f32, ratcheting: bool) -> bool {
    if ratcheting {
        return false;
    }
    match mode {
        GyroAimMode::Off => false,
        GyroAimMode::WhileAiming => left_trigger >= AIM_TRIGGER_THRESHOLD,
        GyroAimMode::AlwaysOn => true,
    }
}

/// Reads `(left_fn_held, right_fn_held)` from a DualSense Edge full HID report.
pub(super) fn edge_fn_held(report: &[u8], bluetooth: bool, is_edge: bool) -> (bool, bool) {
    if !is_edge {
        return (false, false);
    }
    let at = match (report.first(), bluetooth) {
        (Some(0x01), false) => 10,
        (Some(0x31), true) => 11,
        _ => return (false, false),
    };
    report
        .get(at)
        .map_or((false, false), |&b| (b & 0x10 != 0, b & 0x20 != 0))
}

// ---------------------------------------------------------------------------
// Factory Calibration (Feature Report 0x05)
// ---------------------------------------------------------------------------

/// Per-axis linear calibration: `value = (raw - bias) * scale`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct AxisCalib {
    pub bias: f32,
    pub scale: f32,
}

impl AxisCalib {
    #[inline]
    pub(super) fn apply(self, raw: i16) -> f32 {
        (f32::from(raw) - self.bias) * self.scale
    }
}

/// Calibrated 6-axis IMU parameters parsed from DualSense Feature Report `0x05`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct ImuCalibration {
    /// Gyroscope `(pitch/X, yaw/Y, roll/Z)` scales in **radians/second per LSB**.
    pub gyro: [AxisCalib; 3],
    /// Accelerometer `(X, Y, Z)` scales in **g per LSB**.
    pub accel: [AxisCalib; 3],
    /// `true` if parsed from a valid factory Feature Report `0x05`.
    pub factory: bool,
}

impl Default for ImuCalibration {
    fn default() -> Self {
        Self::fallback()
    }
}

impl ImuCalibration {
    /// Safe nominal DualSense defaults when Feature Report `0x05` is unavailable
    /// or contains zeroed/corrupt calibration values.
    pub(super) const fn fallback() -> Self {
        Self {
            gyro: [AxisCalib { bias: 0.0, scale: NOMINAL_GYRO_RAD_PER_LSB }; 3],
            accel: [AxisCalib { bias: 0.0, scale: NOMINAL_ACCEL_G_PER_LSB }; 3],
            factory: false,
        }
    }

    /// Parses Sony DualSense / DualSense Edge Feature Report `0x05` (41 bytes;
    /// requires at least 35 bytes covering report ID + 17 `i16` calibration words).
    /// Any invalid or zeroed axis falls back safely to nominal DualSense scaling.
    pub(super) fn from_report_05(buf: &[u8]) -> Self {
        if buf.len() < 35 || buf[0] != 0x05 {
            return Self::fallback();
        }
        let word = |off: usize| i16::from_le_bytes([buf[off], buf[off + 1]]);

        let gyro_pitch_bias = word(1);
        let gyro_yaw_bias = word(3);
        let gyro_roll_bias = word(5);
        let gyro_pitch_plus = word(7);
        let gyro_pitch_minus = word(9);
        let gyro_yaw_plus = word(11);
        let gyro_yaw_minus = word(13);
        let gyro_roll_plus = word(15);
        let gyro_roll_minus = word(17);
        let gyro_speed_plus = word(19);
        let gyro_speed_minus = word(21);

        let accel_x_plus = word(23);
        let accel_x_minus = word(25);
        let accel_y_plus = word(27);
        let accel_y_minus = word(29);
        let accel_z_plus = word(31);
        let accel_z_minus = word(33);

        // Total angular speed span in deg/s (nominal 540 + 540 = 1080 deg/s).
        let speed_2x = i32::from(gyro_speed_plus).abs() + i32::from(gyro_speed_minus).abs();

        let gyro_axis = |bias: i16, plus: i16, minus: i16| -> (AxisCalib, bool) {
            let denom = (i32::from(plus) - i32::from(bias)).abs()
                + (i32::from(minus) - i32::from(bias)).abs();
            if speed_2x <= 0 || denom <= 0 {
                return (AxisCalib { bias: 0.0, scale: NOMINAL_GYRO_RAD_PER_LSB }, false);
            }
            let deg_per_lsb = (speed_2x as f32) / (denom as f32);
            // Guard against corrupt/all-0xFF calibration blocks (nominal ~0.061 deg/s/LSB).
            if !deg_per_lsb.is_finite() || !(0.005..=0.5).contains(&deg_per_lsb) {
                return (AxisCalib { bias: 0.0, scale: NOMINAL_GYRO_RAD_PER_LSB }, false);
            }
            (
                AxisCalib {
                    bias: f32::from(bias),
                    scale: deg_per_lsb * (PI / 180.0),
                },
                true,
            )
        };

        let accel_axis = |plus: i16, minus: i16| -> (AxisCalib, bool) {
            let range_2g = i32::from(plus) - i32::from(minus);
            if range_2g <= 0 {
                return (AxisCalib { bias: 0.0, scale: NOMINAL_ACCEL_G_PER_LSB }, false);
            }
            let g_per_lsb = 2.0 / (range_2g as f32);
            // Nominal ~1/8192 = 0.000122 g/LSB; guard against bogus ranges.
            if !g_per_lsb.is_finite() || !(1.0 / 32768.0..=1.0 / 1024.0).contains(&g_per_lsb) {
                return (AxisCalib { bias: 0.0, scale: NOMINAL_ACCEL_G_PER_LSB }, false);
            }
            let bias = (f32::from(plus) + f32::from(minus)) * 0.5;
            (AxisCalib { bias, scale: g_per_lsb }, true)
        };

        let (gx, gx_ok) = gyro_axis(gyro_pitch_bias, gyro_pitch_plus, gyro_pitch_minus);
        let (gy, gy_ok) = gyro_axis(gyro_yaw_bias, gyro_yaw_plus, gyro_yaw_minus);
        let (gz, gz_ok) = gyro_axis(gyro_roll_bias, gyro_roll_plus, gyro_roll_minus);

        let (ax, ax_ok) = accel_axis(accel_x_plus, accel_x_minus);
        let (ay, ay_ok) = accel_axis(accel_y_plus, accel_y_minus);
        let (az, az_ok) = accel_axis(accel_z_plus, accel_z_minus);

        Self {
            gyro: [gx, gy, gz],
            accel: [ax, ay, az],
            factory: gx_ok && gy_ok && gz_ok && ax_ok && ay_ok && az_ok,
        }
    }

    /// Converts raw signed 16-bit gyro `(pitch, yaw, roll)` to radians/second.
    #[inline]
    pub(super) fn calibrate_gyro(&self, raw: [i16; 3]) -> [f32; 3] {
        [
            self.gyro[0].apply(raw[0]),
            self.gyro[1].apply(raw[1]),
            self.gyro[2].apply(raw[2]),
        ]
    }

    /// Converts raw signed 16-bit accel `(x, y, z)` to `g`.
    #[inline]
    pub(super) fn calibrate_accel(&self, raw: [i16; 3]) -> [f32; 3] {
        [
            self.accel[0].apply(raw[0]),
            self.accel[1].apply(raw[1]),
            self.accel[2].apply(raw[2]),
        ]
    }
}

// ---------------------------------------------------------------------------
// Live HID IMU Packet Decoding
// ---------------------------------------------------------------------------

/// Raw 6-axis IMU sample and 32-bit sensor timestamp from one DualSense report.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct RawImuSample {
    /// Raw gyro `[pitch_x, yaw_y, roll_z]`.
    pub gyro: [i16; 3],
    /// Raw accelerometer `[x, y, z]`.
    pub accel: [i16; 3],
    /// 32-bit 3 MHz sensor timestamp (`0.3333 µs` per tick, wraps cleanly).
    pub timestamp: u32,
}

/// Decodes raw IMU data from a DualSense / DualSense Edge full HID report.
/// - USB `0x01`: gyro `16..22`, accel `22..28`, timestamp `28..32`.
/// - Bluetooth `0x31`: gyro `17..23`, accel `23..29`, timestamp `29..33`.
pub(super) fn parse_dualsense_imu(report: &[u8], bluetooth: bool) -> Option<RawImuSample> {
    let base = match (*report.first()?, bluetooth) {
        (0x01, false) => 16,
        (0x31, true) => 17,
        _ => return None,
    };
    if report.len() < base + 16 {
        return None;
    }
    let i16_at = |off: usize| i16::from_le_bytes([report[off], report[off + 1]]);
    let timestamp = u32::from_le_bytes([
        report[base + 12],
        report[base + 13],
        report[base + 14],
        report[base + 15],
    ]);
    Some(RawImuSample {
        gyro: [i16_at(base), i16_at(base + 2), i16_at(base + 4)],
        accel: [i16_at(base + 6), i16_at(base + 8), i16_at(base + 10)],
        timestamp,
    })
}

// ---------------------------------------------------------------------------
// Gravity-Projected Player-Space Yaw Filter + Online Bias Drift Estimator
// ---------------------------------------------------------------------------

#[inline]
fn dot3(a: [f32; 3], b: [f32; 3]) -> f32 {
    a[0] * b[0] + a[1] * b[1] + a[2] * b[2]
}

#[inline]
fn cross3(a: [f32; 3], b: [f32; 3]) -> [f32; 3] {
    [
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    ]
}

#[inline]
fn norm3(v: [f32; 3]) -> f32 {
    dot3(v, v).sqrt()
}

#[inline]
fn normalize3(v: [f32; 3]) -> Option<[f32; 3]> {
    let len = norm3(v);
    (len.is_finite() && len > 1e-6).then(|| [v[0] / len, v[1] / len, v[2] / len])
}

/// Rotates vector `v` by axis-angle vector `rot` (`angle = |rot|`, Rodrigues' formula).
fn rotate_vec(v: [f32; 3], rot: [f32; 3]) -> [f32; 3] {
    let angle = norm3(rot);
    if !angle.is_finite() || angle < 1e-7 {
        return v;
    }
    let k = [rot[0] / angle, rot[1] / angle, rot[2] / angle];
    let (sin_a, cos_a) = angle.sin_cos();
    let k_cross_v = cross3(k, v);
    let k_dot_v = dot3(k, v);
    let one_minus_cos = 1.0 - cos_a;
    [
        v[0] * cos_a + k_cross_v[0] * sin_a + k[0] * k_dot_v * one_minus_cos,
        v[1] * cos_a + k_cross_v[1] * sin_a + k[1] * k_dot_v * one_minus_cos,
        v[2] * cos_a + k_cross_v[2] * sin_a + k[2] * k_dot_v * one_minus_cos,
    ]
}

/// Speed-adaptive micro-jitter deadzone + cubic tightening multiplier (`0.0..=1.0`).
#[inline]
pub(super) fn jitter_gain(speed_rad_s: f32) -> f32 {
    if !speed_rad_s.is_finite() || speed_rad_s <= JITTER_DEADZONE_RAD_S {
        return 0.0;
    }
    if speed_rad_s >= JITTER_TIGHTEN_END_RAD_S {
        return 1.0;
    }
    let t = (speed_rad_s - JITTER_DEADZONE_RAD_S) / (JITTER_TIGHTEN_END_RAD_S - JITTER_DEADZONE_RAD_S);
    t * t * (3.0 - 2.0 * t)
}

/// Maps calibrated unit gravity vector `up` (pointing upward in controller frame)
/// to steering output in `-1.0..=1.0` (negative = steer left, positive = steer right),
/// with smooth deadzone (`STEER_DEADZONE_DEG`) and full lock at `STEER_MAX_TILT_DEG`.
pub(super) fn steering_from_up(up: [f32; 3]) -> f32 {
    // Steering right dips the right grip (+X) down, so world UP leans toward -X (`up[0] < 0`).
    // Using `up[1].hypot(up[2])` keeps steering consistent flat or held upright like a wheel.
    let roll_rad = (-up[0]).atan2(up[1].hypot(up[2]));
    let abs_deg = roll_rad.to_degrees().abs();
    if !abs_deg.is_finite() || abs_deg <= STEER_DEADZONE_DEG {
        return 0.0;
    }
    let norm = ((abs_deg - STEER_DEADZONE_DEG) / (STEER_MAX_TILT_DEG - STEER_DEADZONE_DEG)).clamp(0.0, 1.0);
    // Gentle ease-in near center for straight highway tracking, reaching full lock at 45°.
    let shaped = 0.7 * norm + 0.3 * norm * norm;
    shaped.copysign(roll_rad)
}

/// Filtered output produced for one DualSense IMU sample.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub(super) struct ImuOutput {
    /// Player-space horizontal yaw delta in physical radians (`+` = turn left / CCW).
    pub dyaw_rad: f32,
    /// Pitch delta in physical radians (`+` = nose up / look up).
    pub dpitch_rad: f32,
    /// Calibrated vehicle steering input in `-1.0..=1.0` (`+` = steer right).
    pub steer_x: f32,
}

/// Per-controller 6-axis complementary filter + online drift estimator.
#[derive(Clone, Debug)]
pub(super) struct ImuFilter {
    calib: ImuCalibration,
    /// Estimated world-UP unit vector in controller coordinates (`[0, 1, 0]` flat).
    up: [f32; 3],
    gravity_initialized: bool,
    last_timestamp: Option<u32>,
    /// Online zero-bias trim (rad/s) learned while controller rests stationary.
    online_bias: [f32; 3],
    stationary_secs: f32,
    prev_accel: [f32; 3],
    /// Sub-microradian remainders for lossless integer accumulation.
    rem_yaw_urad: f32,
    rem_pitch_urad: f32,
}

impl ImuFilter {
    pub(super) fn new(calib: ImuCalibration) -> Self {
        Self {
            calib,
            up: [0.0, 1.0, 0.0],
            gravity_initialized: false,
            last_timestamp: None,
            online_bias: [0.0; 3],
            stationary_secs: 0.0,
            prev_accel: [0.0, 1.0, 0.0],
            rem_yaw_urad: 0.0,
            rem_pitch_urad: 0.0,
        }
    }

    /// Resets transient timing/carry state after HID silence without discarding
    /// factory calibration or learned stationary bias.
    pub(super) fn reset_timing(&mut self) {
        self.last_timestamp = None;
        self.stationary_secs = 0.0;
        self.rem_yaw_urad = 0.0;
        self.rem_pitch_urad = 0.0;
    }

    /// Current estimated unit upward vector in controller coordinates.
    #[cfg(test)]
    pub(super) fn up_vector(&self) -> [f32; 3] {
        self.up
    }

    /// Current learned online gyro zero-bias (rad/s).
    #[cfg(test)]
    pub(super) fn online_bias(&self) -> [f32; 3] {
        self.online_bias
    }

    /// Advances the filter by one raw IMU sample.
    pub(super) fn update(&mut self, sample: RawImuSample) -> ImuOutput {
        let omega_cal = self.calib.calibrate_gyro(sample.gyro);
        let accel_g = self.calib.calibrate_accel(sample.accel);
        let accel_len = norm3(accel_g);

        // Compute dt from wrapping 32-bit 3 MHz hardware sensor timestamp.
        let dt = match self.last_timestamp.replace(sample.timestamp) {
            None => 0.0,
            Some(prev) => {
                let ticks = sample.timestamp.wrapping_sub(prev);
                let sec = (ticks as f32) / SENSOR_TICK_HZ;
                // Guard against backward ticks, zero ticks, or long Bluetooth stalls.
                if !sec.is_finite() || sec <= 0.0 || sec > 0.25 {
                    0.0
                } else {
                    sec.min(0.05)
                }
            }
        };

        // Initialize gravity immediately from the first plausible accel reading.
        if !self.gravity_initialized {
            if (0.5..=2.0).contains(&accel_len)
                && let Some(dir) = normalize3(accel_g)
            {
                self.up = dir;
                self.gravity_initialized = true;
            }
            self.prev_accel = accel_g;
            return ImuOutput {
                dyaw_rad: 0.0,
                dpitch_rad: 0.0,
                steer_x: steering_from_up(self.up),
            };
        }

        if dt <= 0.0 {
            self.prev_accel = accel_g;
            return ImuOutput {
                dyaw_rad: 0.0,
                dpitch_rad: 0.0,
                steer_x: steering_from_up(self.up),
            };
        }

        // Subtract learned online stationary bias.
        let omega = [
            omega_cal[0] - self.online_bias[0],
            omega_cal[1] - self.online_bias[1],
            omega_cal[2] - self.online_bias[2],
        ];

        // Online stationary zero-bias drift estimator: adapt slowly only after
        // sustained physical stillness so slow tracking never biases the gyro.
        let accel_delta = norm3([
            accel_g[0] - self.prev_accel[0],
            accel_g[1] - self.prev_accel[1],
            accel_g[2] - self.prev_accel[2],
        ]);
        self.prev_accel = accel_g;
        let still = norm3(omega) < STATIONARY_GYRO_MAX_RAD_S
            && (accel_len - 1.0).abs() < STATIONARY_ACCEL_G_TOL
            && accel_delta < STATIONARY_ACCEL_DELTA_MAX;
        if still {
            self.stationary_secs = (self.stationary_secs + dt).min(10.0);
            if self.stationary_secs >= STATIONARY_HOLD_S {
                let alpha = dt / (ONLINE_BIAS_TAU_S + dt);
                for i in 0..3 {
                    let next = self.online_bias[i] + alpha * (omega_cal[i] - self.online_bias[i]);
                    self.online_bias[i] = next.clamp(-ONLINE_BIAS_CLAMP_RAD_S, ONLINE_BIAS_CLAMP_RAD_S);
                }
            }
        } else {
            self.stationary_secs = 0.0;
        }

        // Complementary filter:
        // 1. Predict gravity vector in body frame by rotating by `-omega * dt`
        //    (a fixed world vector evolves as du/dt = -omega x u in body coords).
        let predicted_up = rotate_vec(self.up, [-omega[0] * dt, -omega[1] * dt, -omega[2] * dt]);

        // 2. Fuse accelerometer measurement when |a| is near 1g (downweight jerks/shakes).
        let accel_trust = (1.0 - ((accel_len - 1.0).abs() / 0.25).min(1.0)).clamp(0.0, 1.0);
        let w_accel = accel_trust * (dt / (GRAVITY_TAU_S + dt));
        let blended = if w_accel > 0.0
            && let Some(accel_up) = normalize3(accel_g)
        {
            [
                predicted_up[0] * (1.0 - w_accel) + accel_up[0] * w_accel,
                predicted_up[1] * (1.0 - w_accel) + accel_up[1] * w_accel,
                predicted_up[2] * (1.0 - w_accel) + accel_up[2] * w_accel,
            ]
        } else {
            predicted_up
        };
        if let Some(unit) = normalize3(blended) {
            self.up = unit;
        }

        // Gravity-projected Player-Space Yaw + local Pitch.
        let raw_yaw_rate = dot3(omega, self.up);
        let raw_pitch_rate = omega[0];
        let gain = jitter_gain(raw_yaw_rate.hypot(raw_pitch_rate));

        ImuOutput {
            dyaw_rad: raw_yaw_rate * gain * dt,
            dpitch_rad: raw_pitch_rate * gain * dt,
            steer_x: steering_from_up(self.up),
        }
    }

    /// Quantizes `(dyaw_rad, dpitch_rad)` into integer micro-radians while
    /// retaining sub-microradian fractional remainders across packets.
    pub(super) fn quantize_urad(&mut self, dyaw_rad: f32, dpitch_rad: f32) -> (i32, i32) {
        let y_total = self.rem_yaw_urad + dyaw_rad * URAD_PER_RAD;
        let p_total = self.rem_pitch_urad + dpitch_rad * URAD_PER_RAD;
        let yi = y_total.trunc();
        let pi = p_total.trunc();
        self.rem_yaw_urad = if yi.is_finite() { y_total - yi } else { 0.0 };
        self.rem_pitch_urad = if pi.is_finite() { p_total - pi } else { 0.0 };
        (
            yi.clamp(i32::MIN as f32 * 0.5, i32::MAX as f32 * 0.5) as i32,
            pi.clamp(i32::MIN as f32 * 0.5, i32::MAX as f32 * 0.5) as i32,
        )
    }

    /// Clears fractional carry when gyro aiming disengages (ratchet / L2 release).
    pub(super) fn clear_carry(&mut self) {
        self.rem_yaw_urad = 0.0;
        self.rem_pitch_urad = 0.0;
    }
}

// ---------------------------------------------------------------------------
// Global Lock-Free Gyro Aim & Steering State
// ---------------------------------------------------------------------------

/// Packed `(dyaw_urad: i32, dpitch_urad: i32)` accumulator (indivisible CAS).
static GYRO_AIM_URAD: AtomicU64 = AtomicU64::new(0);
/// Latest calibrated steering angle in `-1.0..=1.0` stored as `f32::to_bits`.
static GYRO_STEER_X_BITS: AtomicU32 = AtomicU32::new(0);

#[inline]
fn pack_i32_pair(a: i32, b: i32) -> u64 {
    u64::from(a as u32) | (u64::from(b as u32) << 32)
}

#[inline]
fn unpack_i32_pair(bits: u64) -> (i32, i32) {
    (bits as u32 as i32, (bits >> 32) as u32 as i32)
}

/// Adds physical player-space gyro micro-radians to the global look accumulator.
pub(crate) fn add_gyro_aim_urad(dyaw_urad: i32, dpitch_urad: i32) {
    if dyaw_urad == 0 && dpitch_urad == 0 {
        return;
    }
    let mut cur = GYRO_AIM_URAD.load(Ordering::Relaxed);
    loop {
        let (cy, cp) = unpack_i32_pair(cur);
        let next = pack_i32_pair(cy.saturating_add(dyaw_urad), cp.saturating_add(dpitch_urad));
        match GYRO_AIM_URAD.compare_exchange_weak(cur, next, Ordering::Release, Ordering::Relaxed) {
            Ok(_) => break,
            Err(actual) => cur = actual,
        }
    }
    // When controller-only (mouse not captured), feed virtual gyro counts into
    // Frame Warp using the exact same sign convention as mouse counts
    // (`+dx` = turn right => `-dyaw_urad`, `-dy` = look up => `-dpitch_urad`).
    if larp_gpu::framewarp::active() && !crate::mouselook::captured() {
        larp_gpu::framewarp::record_mouse_counts(
            dyaw_urad.saturating_neg(),
            dpitch_urad.saturating_neg(),
        );
    }
}

/// Drains accumulated physical gyro deltas in radians `(dyaw_rad, dpitch_rad)`.
pub(crate) fn take_gyro_aim() -> (f32, f32) {
    let (dy, dp) = unpack_i32_pair(GYRO_AIM_URAD.swap(0, Ordering::AcqRel));
    ((dy as f32) / URAD_PER_RAD, (dp as f32) / URAD_PER_RAD)
}

/// Discards any pending gyro aim deltas (e.g. menu open, camera lock, ratchet).
pub(crate) fn clear_gyro_aim() {
    GYRO_AIM_URAD.store(0, Ordering::Relaxed);
}

/// Publishes the live calibrated vehicle steering value (`-1.0..=1.0`).
pub(crate) fn set_steering_x(steer_x: f32) {
    let clamped = if steer_x.is_finite() { steer_x.clamp(-1.0, 1.0) } else { 0.0 };
    GYRO_STEER_X_BITS.store(clamped.to_bits(), Ordering::Relaxed);
}

/// Returns the latest calibrated vehicle steering input (`-1.0..=1.0`).
pub(crate) fn steering_x() -> f32 {
    let v = f32::from_bits(GYRO_STEER_X_BITS.load(Ordering::Relaxed));
    if v.is_finite() { v.clamp(-1.0, 1.0) } else { 0.0 }
}

// ---------------------------------------------------------------------------
// Live Battery & Connection Telemetry (`PadTelemetry`)
// ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) enum PadModel {
    #[default]
    None = 0,
    DualSense = 1,
    DualSenseEdge = 2,
    DualShock4 = 3,
}

impl PadModel {
    pub(crate) const fn label(self) -> &'static str {
        match self {
            Self::None => "Not connected",
            Self::DualSense => "DualSense",
            Self::DualSenseEdge => "DualSense Edge",
            Self::DualShock4 => "DualShock 4",
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) enum PadTransport {
    #[default]
    Usb = 0,
    Bluetooth = 1,
}

impl PadTransport {
    pub(crate) const fn label(self) -> &'static str {
        match self {
            Self::Usb => "USB",
            Self::Bluetooth => "Bluetooth",
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) enum ChargeState {
    #[default]
    Discharging = 0,
    Charging = 1,
    Full = 2,
    Unknown = 3,
}

/// Snapshot of the active PlayStation controller's model, link, and battery.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct PadTelemetry {
    pub connected: bool,
    pub model: PadModel,
    pub transport: PadTransport,
    /// Battery charge percentage `0..=100` (10% hardware steps), or `None` before
    /// the first full HID status report arrives.
    pub battery_pct: Option<u8>,
    pub charging: ChargeState,
}

impl PadTelemetry {
    const fn pack(self) -> u32 {
        let connected = self.connected as u32;
        let model = (self.model as u32) & 0x3;
        let transport = (self.transport as u32) & 0x1;
        let charging = (self.charging as u32) & 0x3;
        let (has_bat, pct) = match self.battery_pct {
            Some(p) => (1u32, if p > 100 { 100 } else { p as u32 }),
            None => (0u32, 0u32),
        };
        connected
            | (model << 1)
            | (transport << 3)
            | (charging << 4)
            | (has_bat << 6)
            | (pct << 7)
    }

    const fn unpack(bits: u32) -> Self {
        let connected = (bits & 1) != 0;
        let model = match (bits >> 1) & 0x3 {
            1 => PadModel::DualSense,
            2 => PadModel::DualSenseEdge,
            3 => PadModel::DualShock4,
            _ => PadModel::None,
        };
        let transport = if (bits >> 3) & 1 != 0 {
            PadTransport::Bluetooth
        } else {
            PadTransport::Usb
        };
        let charging = match (bits >> 4) & 0x3 {
            0 => ChargeState::Discharging,
            1 => ChargeState::Charging,
            2 => ChargeState::Full,
            _ => ChargeState::Unknown,
        };
        let battery_pct = if (bits >> 6) & 1 != 0 {
            let p = ((bits >> 7) & 0x7F) as u8;
            Some(if p > 100 { 100 } else { p })
        } else {
            None
        };
        Self {
            connected,
            model,
            transport,
            battery_pct,
            charging,
        }
    }

    /// Concise status line shown in the F10 DualSense tab, e.g.:
    /// - `"DualSense · USB · 80% Charging"`
    /// - `"DualSense Edge · Bluetooth · 60%"`
    /// - `"Not connected"`
    pub(crate) fn status_line(self) -> String {
        if !self.connected || self.model == PadModel::None {
            return "Not connected".to_owned();
        }
        let model = self.model.label();
        let link = self.transport.label();
        match self.battery_pct {
            Some(pct) => match self.charging {
                ChargeState::Charging => format!("{model} · {link} · {pct}% Charging"),
                ChargeState::Full => format!("{model} · {link} · {pct}% Full"),
                ChargeState::Discharging | ChargeState::Unknown => format!("{model} · {link} · {pct}%"),
            },
            None => format!("{model} · {link}"),
        }
    }
}

static TELEMETRY: AtomicU32 = AtomicU32::new(0);

/// Publishes the active controller's live telemetry snapshot atomically.
pub(crate) fn publish_telemetry(snapshot: PadTelemetry) {
    TELEMETRY.store(snapshot.pack(), Ordering::Release);
}

/// Clears live telemetry when no PlayStation controller remains connected.
pub(crate) fn clear_telemetry() {
    TELEMETRY.store(0, Ordering::Release);
}

/// Reads the latest PlayStation controller telemetry snapshot.
pub(crate) fn telemetry() -> PadTelemetry {
    PadTelemetry::unpack(TELEMETRY.load(Ordering::Acquire))
}

/// Decodes DualSense HID battery status byte (`53` USB `0x01`, `54` BT `0x31`):
/// - `battery_pct = (b & 0x0F).min(10) * 10`
/// - `charging = (b >> 4) & 0x0F` (`0x00` discharging, `0x01` charging, `0x02` full).
pub(super) fn decode_dualsense_battery(status0: u8) -> (u8, ChargeState) {
    let pct = (status0 & 0x0F).min(10) * 10;
    let charging = match (status0 >> 4) & 0x0F {
        0x00 => ChargeState::Discharging,
        0x01 => ChargeState::Charging,
        0x02 => ChargeState::Full,
        _ => ChargeState::Unknown,
    };
    (pct, charging)
}

/// Parses `(battery_pct, ChargeState)` from a Sony HID input report.
/// DualSense: USB `0x01` byte `53`, BT `0x31` byte `54`.
/// DualShock 4: USB `0x01` byte `30`, BT `0x11` byte `32`.
pub(super) fn parse_battery(pad: Sony, report: &[u8], bluetooth: bool) -> Option<(u8, ChargeState)> {
    match (pad, *report.first()?, bluetooth) {
        (Sony::DualSense, 0x01, false) => report.get(53).map(|&b| decode_dualsense_battery(b)),
        (Sony::DualSense, 0x31, true) => report.get(54).map(|&b| decode_dualsense_battery(b)),
        (Sony::DualShock4, 0x01, false) => report.get(30).map(|&b| decode_ds4_battery(b)),
        (Sony::DualShock4, 0x11, true) => report.get(32).map(|&b| decode_ds4_battery(b)),
        _ => None,
    }
}

fn decode_ds4_battery(status: u8) -> (u8, ChargeState) {
    let cable = (status & 0x10) != 0;
    let raw = status & 0x0F;
    if cable {
        if raw > 10 {
            (100, ChargeState::Full)
        } else {
            (raw.min(10) * 10, ChargeState::Charging)
        }
    } else {
        (raw.min(10) * 10, ChargeState::Discharging)
    }
}

// ---------------------------------------------------------------------------
// LED Brightness (`controller_led_brightness`)
// ---------------------------------------------------------------------------

/// Lightbar & player indicator LED brightness (`controller_led_brightness`).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) enum LedBrightness {
    Low = 0,
    Medium = 1,
    #[default]
    High = 2,
}

impl LedBrightness {
    pub(super) fn current() -> Self {
        Self::from_option(options::chosen(ControllerOption::LedBrightness))
    }

    pub(super) fn from_option(value: Option<f32>) -> Self {
        match value.map(|v| v.round() as i32) {
            Some(0) => Self::Low,
            Some(1) => Self::Medium,
            _ => Self::High,
        }
    }

    /// DualSense output report `common + 42` hardware brightness byte:
    /// `0x00` = High (Bright), `0x01` = Medium, `0x02` = Low (Dim).
    pub(super) const fn hardware_byte(self) -> u8 {
        match self {
            Self::High => 0x00,
            Self::Medium => 0x01,
            Self::Low => 0x02,
        }
    }

    /// RGB dimming factor applied to lightbar color channels.
    pub(super) const fn rgb_scale(self) -> f32 {
        match self {
            Self::High => 1.0,
            Self::Medium => 0.55,
            Self::Low => 0.25,
        }
    }

    /// Scales an `[R, G, B]` lightbar color by this brightness level while
    /// keeping non-zero channels visibly lit (`>= 1`).
    pub(super) fn scale_rgb(self, rgb: [u8; 3]) -> [u8; 3] {
        let s = self.rgb_scale();
        if s >= 1.0 {
            return rgb;
        }
        rgb.map(|c| {
            if c == 0 {
                0
            } else {
                ((f32::from(c) * s).round() as u8).max(1)
            }
        })
    }
}

// ---------------------------------------------------------------------------
// Dynamic Battery & Weather Lightbar Modes
// ---------------------------------------------------------------------------

/// High-level weather / time-of-day mood for `controller_light_bar_color = weather`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) enum WeatherMood {
    #[default]
    SunnyDay = 0,
    Sunset = 1,
    Night = 2,
    Rain = 3,
    Storm = 4,
}

impl WeatherMood {
    pub(crate) const fn code(self) -> u8 {
        self as u8
    }

    pub(crate) const fn from_code(code: u8) -> Option<Self> {
        match code {
            0 => Some(Self::SunnyDay),
            1 => Some(Self::Sunset),
            2 => Some(Self::Night),
            3 => Some(Self::Rain),
            4 => Some(Self::Storm),
            _ => None,
        }
    }

    /// Subtle neon-inspired Vice City tint for each weather / time state.
    pub(super) const fn lightbar_rgb(self) -> [u8; 3] {
        match self {
            Self::SunnyDay => [0x30, 0xD8, 0xB0], // tropical sunny turquoise-mint
            Self::Sunset => [0xFF, 0x58, 0x48],   // neon coral sunset
            Self::Night => [0xC8, 0x20, 0xE0],    // midnight neon magenta-violet
            Self::Rain => [0x18, 0x90, 0xE8],     // cool rain cyan-blue
            Self::Storm => [0x48, 0x60, 0xFF],    // electric storm indigo
        }
    }
}

/// Computes the `controller_light_bar_color = battery` RGB color:
/// - Smooth Green (`100%`) -> Amber (`50%`) -> Red (`<= 15%`) gradient.
/// - When unplugged (`Discharging`) at `<= 15%`, gently pulses at 1.6 s period
///   (quantized to 100 ms buckets to avoid spamming HID output writes).
pub(super) fn battery_lightbar_rgb(snapshot: PadTelemetry, elapsed: Duration) -> [u8; 3] {
    let Some(pct) = snapshot.battery_pct else {
        return LIGHTBAR_DEFAULT;
    };
    let lerp = |a: f32, b: f32, t: f32| (a + (b - a) * t).round().clamp(0.0, 255.0) as u8;
    let base = if pct >= 50 {
        let t = (f32::from(pct.min(100) - 50)) / 50.0;
        [lerp(255.0, 0.0, t), lerp(160.0, 255.0, t), lerp(0.0, 32.0, t)]
    } else {
        let t = (f32::from(pct.saturating_sub(15)) / 35.0).clamp(0.0, 1.0);
        [255, lerp(16.0, 160.0, t), 0]
    };

    if pct <= 15 && snapshot.charging == ChargeState::Discharging {
        // Quantize to 100 ms buckets (~10 Hz smooth breathing, minimal HID traffic).
        let bucket_s = ((elapsed.as_millis() / 100) as f32) * 0.1;
        let wave = (bucket_s * TAU / 1.6).sin() * 0.5 + 0.5; // 0.0..=1.0
        let pulse = 0.25 + 0.75 * wave;
        [
            ((f32::from(base[0]) * pulse).round() as u8).max(16),
            (f32::from(base[1]) * pulse).round() as u8,
            (f32::from(base[2]) * pulse).round() as u8,
        ]
    } else {
        base
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Builds a valid 41-byte DualSense Feature Report `0x05` calibration block.
    fn make_report_05(
        gyro_bias: [i16; 3],
        gyro_plus: [i16; 3],
        gyro_minus: [i16; 3],
        speed_plus: i16,
        speed_minus: i16,
        accel_plus: [i16; 3],
        accel_minus: [i16; 3],
    ) -> [u8; 41] {
        let mut buf = [0u8; 41];
        buf[0] = 0x05;
        let mut put = |off: usize, v: i16| buf[off..off + 2].copy_from_slice(&v.to_le_bytes());
        put(1, gyro_bias[0]);
        put(3, gyro_bias[1]);
        put(5, gyro_bias[2]);
        put(7, gyro_plus[0]);
        put(9, gyro_minus[0]);
        put(11, gyro_plus[1]);
        put(13, gyro_minus[1]);
        put(15, gyro_plus[2]);
        put(17, gyro_minus[2]);
        put(19, speed_plus);
        put(21, speed_minus);
        put(23, accel_plus[0]);
        put(25, accel_minus[0]);
        put(27, accel_plus[1]);
        put(29, accel_minus[1]);
        put(31, accel_plus[2]);
        put(33, accel_minus[2]);
        buf
    }

    #[test]
    fn feature_report_05_parses_factory_calibration_and_handles_invalid_fallbacks() {
        // Typical Sony DualSense factory block: bias (+12, -8, +5), +/- 540 deg/s
        // around +/- 8847 LSB (~16.384 LSB/(deg/s)), accel +/- 8192 LSB (+/- 1g).
        let buf = make_report_05(
            [12, -8, 5],
            [8859, 8839, 8852],
            [-8835, -8855, -8842],
            540,
            540,
            [8202, 8182, 8210],
            [-8182, -8202, -8174],
        );
        let cal = ImuCalibration::from_report_05(&buf);
        assert!(cal.factory);
        // Zero-motion at exact bias yields 0 rad/s.
        let zero = cal.calibrate_gyro([12, -8, 5]);
        assert!(zero.iter().all(|&v| v.abs() < 1e-6), "{zero:?}");
        // +540 deg/s on pitch yields 540 deg/s in radians.
        let p = cal.calibrate_gyro([8859, -8, 5])[0];
        let expected_rad = 540.0_f32.to_radians();
        assert!((p - expected_rad).abs() < 1e-3, "got {p}, expected {expected_rad}");
        // +1g on Y accel (8182) yields ~+1.0g; midpoint (-10) yields 0g.
        let a_up = cal.calibrate_accel([10, 8182, 18]);
        assert!(a_up[0].abs() < 1e-4 && (a_up[1] - 1.0).abs() < 1e-4 && a_up[2].abs() < 1e-4, "{a_up:?}");

        // Short, wrong report ID, or zeroed buffers safely fall back.
        assert!(!ImuCalibration::from_report_05(&[]).factory);
        assert!(!ImuCalibration::from_report_05(&[0x05; 20]).factory);
        assert!(!ImuCalibration::from_report_05(&[0x09; 41]).factory);
        let mut zeroed = [0u8; 41];
        zeroed[0] = 0x05;
        let fb = ImuCalibration::from_report_05(&zeroed);
        assert!(!fb.factory);
        assert_eq!(fb, ImuCalibration::fallback());
    }

    #[test]
    fn usb_and_bluetooth_imu_bytes_and_timestamps_decode_at_exact_offsets() {
        let mut usb = [0u8; 64];
        usb[0] = 0x01;
        usb[16..18].copy_from_slice(&(-1234i16).to_le_bytes());
        usb[18..20].copy_from_slice(&2345i16.to_le_bytes());
        usb[20..22].copy_from_slice(&(-345i16).to_le_bytes());
        usb[22..24].copy_from_slice(&100i16.to_le_bytes());
        usb[24..26].copy_from_slice(&8192i16.to_le_bytes());
        usb[26..28].copy_from_slice(&(-50i16).to_le_bytes());
        usb[28..32].copy_from_slice(&0xDEAD_BEEFu32.to_le_bytes());

        let s_usb = parse_dualsense_imu(&usb, false).unwrap();
        assert_eq!(s_usb.gyro, [-1234, 2345, -345]);
        assert_eq!(s_usb.accel, [100, 8192, -50]);
        assert_eq!(s_usb.timestamp, 0xDEAD_BEEF);

        // Bluetooth 0x31 shifts payload by +1 byte.
        let mut bt = [0u8; 78];
        bt[0] = 0x31;
        bt[17..33].copy_from_slice(&usb[16..32]);
        let s_bt = parse_dualsense_imu(&bt, true).unwrap();
        assert_eq!(s_bt, s_usb);

        // Short BT 0x01 and truncated reports return None.
        assert_eq!(parse_dualsense_imu(&usb, true), None);
        assert_eq!(parse_dualsense_imu(&usb[..31], false), None);
        assert_eq!(parse_dualsense_imu(&bt[..32], true), None);
    }

    #[test]
    fn gravity_projected_yaw_matches_flat_vs_45_degree_and_90_degree_tilt() {
        // Test at flat (0°), 45° nose-up, and 90° upright holding orientations.
        // Turning horizontally left at W = 1.0 rad/s around world UP must yield
        // identical player-space dyaw_rad regardless of controller pitch angle!
        let w = 1.0_f32; // rad/s (well above tightening threshold)
        let dt_ticks = 12_000u32; // 4 ms @ 3 MHz (250 Hz)
        let dt_s = (dt_ticks as f32) / SENSOR_TICK_HZ;
        let to_gyro_lsb = |rad_s: f32| (rad_s / NOMINAL_GYRO_RAD_PER_LSB).round() as i16;
        let to_accel_lsb = |g: f32| (g / NOMINAL_ACCEL_G_PER_LSB).round() as i16;

        let mut results = Vec::new();
        for tilt_deg in [0.0_f32, 45.0, 90.0] {
            let tilt = tilt_deg.to_radians();
            // Triggers (-Z) pitched up by `tilt`: world UP in body frame is (0, cos(tilt), -sin(tilt)).
            let up = [0.0, tilt.cos(), -tilt.sin()];
            // Pure horizontal left turn around world UP => omega = w * up.
            let gyro_raw = [0, to_gyro_lsb(w * up[1]), to_gyro_lsb(w * up[2])];
            let accel_raw = [0, to_accel_lsb(up[1]), to_accel_lsb(up[2])];

            let mut filter = ImuFilter::new(ImuCalibration::fallback());
            // First packet initializes gravity from accel.
            let ts0 = u32::MAX - dt_ticks; // also verify u32 wrap-around!
            let _ = filter.update(RawImuSample { gyro: [0; 3], accel: accel_raw, timestamp: ts0 });
            let out = filter.update(RawImuSample {
                gyro: gyro_raw,
                accel: accel_raw,
                timestamp: ts0.wrapping_add(dt_ticks),
            });
            assert!(out.dpitch_rad.abs() < 1e-4, "tilt {tilt_deg}: unexpected pitch {}", out.dpitch_rad);
            assert!(
                (out.dyaw_rad - w * dt_s).abs() < 1e-4,
                "tilt {tilt_deg}: expected {}, got {}",
                w * dt_s,
                out.dyaw_rad
            );
            results.push(out.dyaw_rad);
        }
        assert!((results[0] - results[1]).abs() < 1e-4, "flat vs 45°: {results:?}");
        assert!((results[0] - results[2]).abs() < 1e-4, "flat vs 90°: {results:?}");
    }

    #[test]
    fn online_bias_estimator_cancels_stationary_gyro_drift() {
        let mut filter = ImuFilter::new(ImuCalibration::fallback());
        let dt_ticks = 30_000u32; // 10 ms @ 3 MHz
        let drift_lsb = 20i16; // ~1.22 deg/s constant bias (~0.021 rad/s)
        let accel_flat = [0i16, 8192, 0];
        let mut ts = 0u32;
        // Rest stationary for 6 seconds: online bias converges toward drift.
        for _ in 0..600 {
            let _ = filter.update(RawImuSample {
                gyro: [0, drift_lsb, 0],
                accel: accel_flat,
                timestamp: ts,
            });
            ts = ts.wrapping_add(dt_ticks);
        }
        let expected_bias = f32::from(drift_lsb) * NOMINAL_GYRO_RAD_PER_LSB;
        let learned = filter.online_bias()[1];
        assert!(
            (learned - expected_bias).abs() < 0.003,
            "learned {learned} vs expected {expected_bias}"
        );
        // After convergence, resting drift falls inside deadzone -> 0 output!
        let out = filter.update(RawImuSample {
            gyro: [0, drift_lsb, 0],
            accel: accel_flat,
            timestamp: ts,
        });
        assert_eq!(out.dyaw_rad, 0.0);
    }

    #[test]
    fn complementary_filter_tracks_tilt_and_rejects_high_g_shake_spikes() {
        let mut filter = ImuFilter::new(ImuCalibration::fallback());
        let dt_ticks = 12_000u32; // 4 ms
        let mut ts = 0u32;
        // Initialize flat: up = (0, 1, 0).
        let _ = filter.update(RawImuSample { gyro: [0; 3], accel: [0, 8192, 0], timestamp: ts });
        assert!((filter.up_vector()[1] - 1.0).abs() < 1e-4);

        // Violent 3g horizontal shake (|a| >> 1g) should be ignored by accel trust gate.
        ts = ts.wrapping_add(dt_ticks);
        let _ = filter.update(RawImuSample { gyro: [0; 3], accel: [24_576, 8192, 0], timestamp: ts });
        assert!(filter.up_vector()[0].abs() < 1e-5, "3g shake corrupted gravity: {:?}", filter.up_vector());

        // Steady 45° nose-up tilt converges smoothly toward (0, cos45, -sin45).
        let a45 = (8192.0 * std::f32::consts::FRAC_1_SQRT_2).round() as i16;
        for _ in 0..400 {
            ts = ts.wrapping_add(dt_ticks);
            let _ = filter.update(RawImuSample { gyro: [0; 3], accel: [0, a45, -a45], timestamp: ts });
        }
        let u = filter.up_vector();
        assert!(
            (u[1] - std::f32::consts::FRAC_1_SQRT_2).abs() < 0.01
                && (u[2] + std::f32::consts::FRAC_1_SQRT_2).abs() < 0.01,
            "gravity did not converge to 45° tilt: {u:?}"
        );
    }

    #[test]
    fn jitter_deadzone_ratchet_and_aim_trigger_gating_behave_cleanly() {
        assert_eq!(jitter_gain(0.0), 0.0);
        assert_eq!(jitter_gain(JITTER_DEADZONE_RAD_S), 0.0);
        let mid = jitter_gain((JITTER_DEADZONE_RAD_S + JITTER_TIGHTEN_END_RAD_S) * 0.5);
        assert!(mid > 0.4 && mid < 0.6, "smooth mid gain: {mid}");
        assert_eq!(jitter_gain(JITTER_TIGHTEN_END_RAD_S), 1.0);
        assert_eq!(jitter_gain(2.0), 1.0);

        // Aim gating + ratchet pause.
        assert!(!should_aim_now(GyroAimMode::Off, 1.0, false));
        assert!(!should_aim_now(GyroAimMode::WhileAiming, 0.19, false));
        assert!(should_aim_now(GyroAimMode::WhileAiming, 0.20, false));
        assert!(!should_aim_now(GyroAimMode::WhileAiming, 1.0, true));
        assert!(should_aim_now(GyroAimMode::AlwaysOn, 0.0, false));
        assert!(!should_aim_now(GyroAimMode::AlwaysOn, 0.0, true));

        // DualSense Edge Fn bits at USB byte 10 / BT byte 11.
        let mut usb = [0u8; 64];
        usb[0] = 0x01;
        usb[10] = 0x10;
        assert_eq!(edge_fn_held(&usb, false, true), (true, false));
        assert_eq!(edge_fn_held(&usb, false, false), (false, false));
        let mut bt = [0u8; 78];
        bt[0] = 0x31;
        bt[11] = 0x20;
        assert_eq!(edge_fn_held(&bt, true, true), (false, true));
    }

    #[test]
    fn steering_roll_respects_deadzone_sign_and_45_degree_full_lock() {
        // Level: 0.0
        assert_eq!(steering_from_up([0.0, 1.0, 0.0]), 0.0);
        // Tiny 2° tilt inside deadzone: 0.0
        let a2 = 2.0_f32.to_radians();
        assert_eq!(steering_from_up([-a2.sin(), a2.cos(), 0.0]), 0.0);
        // Tilt RIGHT 45° (right grip down -> up.x < 0): +1.0
        let a45 = 45.0_f32.to_radians();
        assert!((steering_from_up([-a45.sin(), a45.cos(), 0.0]) - 1.0).abs() < 1e-4);
        // Tilt LEFT 45° (left grip down -> up.x > 0): -1.0
        assert!((steering_from_up([a45.sin(), a45.cos(), 0.0]) + 1.0).abs() < 1e-4);
        // Same 45° right roll while holding controller pitched upright 45° like a wheel!
        let yz = a45.cos() * std::f32::consts::FRAC_1_SQRT_2;
        assert!((steering_from_up([-a45.sin(), yz, -yz]) - 1.0).abs() < 1e-4);
    }

    #[test]
    fn battery_byte_decoding_telemetry_formatting_and_lightbar_gradient() {
        assert_eq!(decode_dualsense_battery(0x06), (60, ChargeState::Discharging));
        assert_eq!(decode_dualsense_battery(0x18), (80, ChargeState::Charging));
        assert_eq!(decode_dualsense_battery(0x2A), (100, ChargeState::Full));
        assert_eq!(decode_dualsense_battery(0x0F), (100, ChargeState::Discharging));
        assert_eq!(decode_dualsense_battery(0xA5), (50, ChargeState::Unknown));

        let mut usb = [0u8; 64];
        usb[0] = 0x01;
        usb[53] = 0x18;
        assert_eq!(parse_battery(Sony::DualSense, &usb, false), Some((80, ChargeState::Charging)));
        let mut bt = [0u8; 78];
        bt[0] = 0x31;
        bt[54] = 0x06;
        assert_eq!(parse_battery(Sony::DualSense, &bt, true), Some((60, ChargeState::Discharging)));

        let t_usb = PadTelemetry {
            connected: true,
            model: PadModel::DualSense,
            transport: PadTransport::Usb,
            battery_pct: Some(80),
            charging: ChargeState::Charging,
        };
        assert_eq!(PadTelemetry::unpack(t_usb.pack()), t_usb);
        assert_eq!(t_usb.status_line(), "DualSense · USB · 80% Charging");

        let t_edge = PadTelemetry {
            connected: true,
            model: PadModel::DualSenseEdge,
            transport: PadTransport::Bluetooth,
            battery_pct: Some(60),
            charging: ChargeState::Discharging,
        };
        assert_eq!(PadTelemetry::unpack(t_edge.pack()), t_edge);
        assert_eq!(t_edge.status_line(), "DualSense Edge · Bluetooth · 60%");
        assert_eq!(PadTelemetry::default().status_line(), "Not connected");

        // Battery lightbar gradient: 100% green, 50% amber, 10% red + unplugged pulse.
        let full = PadTelemetry { battery_pct: Some(100), ..t_edge };
        let mid = PadTelemetry { battery_pct: Some(50), ..t_edge };
        let low_unplugged = PadTelemetry { battery_pct: Some(10), charging: ChargeState::Discharging, ..t_edge };
        let low_charging = PadTelemetry { battery_pct: Some(10), charging: ChargeState::Charging, ..t_edge };
        assert_eq!(battery_lightbar_rgb(full, Duration::ZERO), [0, 255, 32]);
        assert_eq!(battery_lightbar_rgb(mid, Duration::ZERO), [255, 160, 0]);
        let p0 = battery_lightbar_rgb(low_unplugged, Duration::from_millis(400));
        let p1 = battery_lightbar_rgb(low_unplugged, Duration::from_millis(1200));
        assert!(p0[0] > p1[0], "low unplugged battery should pulse: peak {p0:?} vs trough {p1:?}");
        assert_eq!(
            battery_lightbar_rgb(low_charging, Duration::from_millis(400)),
            battery_lightbar_rgb(low_charging, Duration::from_millis(1200)),
            "plugged-in low battery stays steady"
        );
    }

    #[test]
    fn led_brightness_maps_to_dualsense_hardware_bytes_and_rgb_scaling() {
        assert_eq!(LedBrightness::High.hardware_byte(), 0x00);
        assert_eq!(LedBrightness::Medium.hardware_byte(), 0x01);
        assert_eq!(LedBrightness::Low.hardware_byte(), 0x02);
        assert_eq!(LedBrightness::from_option(None), LedBrightness::High);
        assert_eq!(LedBrightness::from_option(Some(2.0)), LedBrightness::High);
        assert_eq!(LedBrightness::from_option(Some(1.0)), LedBrightness::Medium);
        assert_eq!(LedBrightness::from_option(Some(0.0)), LedBrightness::Low);

        let rgb = [200, 100, 0];
        assert_eq!(LedBrightness::High.scale_rgb(rgb), [200, 100, 0]);
        assert_eq!(LedBrightness::Medium.scale_rgb(rgb), [110, 55, 0]);
        assert_eq!(LedBrightness::Low.scale_rgb(rgb), [50, 25, 0]);
        // Non-zero faint channel stays >= 1 so dim colors never disappear completely.
        assert_eq!(LedBrightness::Low.scale_rgb([1, 0, 2]), [1, 0, 1]);
    }

    #[test]
    fn atomic_gyro_accumulator_preserves_signed_micro_radians_without_tearing() {
        let mut filter = ImuFilter::new(ImuCalibration::fallback());
        let (y1, p1) = filter.quantize_urad(0.123_456_7, -0.050_000_6);
        let (y2, p2) = filter.quantize_urad(0.000_000_6, -0.000_000_7);
        assert_eq!(y1 + y2, 123_457);
        assert_eq!(p1 + p2, -50_001);

        clear_gyro_aim();
        add_gyro_aim_urad(-250_000, 125_000);
        add_gyro_aim_urad(50_000, -25_000);
        let (dy, dp) = take_gyro_aim();
        assert!((dy - (-0.20)).abs() < 1e-6, "{dy}");
        assert!((dp - 0.10).abs() < 1e-6, "{dp}");
        assert_eq!(take_gyro_aim(), (0.0, 0.0));
    }
}
