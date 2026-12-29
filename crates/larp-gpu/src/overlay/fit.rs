//! Positions are in output pixels. Scale and the notice's wrapping width
//! go to the same layout that measured the picture.

use super::PanelPosition;
use larp_overlay::achievements::{TOAST_SIZE, ToastCorner, toast_origin};
use larp_overlay::{Notice, Point, Size, settings::SIZE};

// F9 and notices share a type scale. Keep the smallest HUD body text
// at 11 pixels when possible, including at reduced user zoom.
const HUD_SCALE: f32 = 0.64;
const MIN_TEXT_SCALE: f32 = 11.0 / 13.5;

#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct Fit {
    pub x: u32,
    pub y: u32,
    pub scale: f32,
    pub most: f32,
}

impl Fit {
    pub fn point(self, (width, height): (u32, u32), [x, y]: [f32; 2]) -> Point {
        Point::new(
            (x * width as f32 - self.x as f32) / self.scale,
            (y * height as f32 - self.y as f32) / self.scale,
        )
    }
}

pub(super) fn settings((width, height): (u32, u32), percent: u32) -> Option<Fit> {
    if width == 0 || height == 0 {
        return None;
    }
    // Fit the whole design to a 1600 x 900 reference frame. The same
    // transform drives glyph rasterization and inverse pointer mapping.
    let base = (width as f32 / 1600.0).min(height as f32 / 900.0);
    let margin = (12.0 * base).round() as u32;
    let scale = (base * (percent.clamp(75, 115) as f32 / 100.0))
        .min((width - 2 * margin) as f32 / SIZE.width)
        .min((height - 2 * margin) as f32 / SIZE.height);
    let x = (width - (SIZE.width * scale).round().max(1.0) as u32) / 2;
    let y = (height - (SIZE.height * scale).round().max(1.0) as u32) / 2;
    Some(Fit { x, y, scale, most: SIZE.width })
}

pub(super) fn corner((width, height): (u32, u32), size: Size, percent: u32, position: PanelPosition) -> Option<Fit> {
    if width == 0 || height == 0 || size.width <= 0.0 || size.height <= 0.0 {
        return None;
    }
    let unit = height as f32 / 720.0;
    let inset = (11.0 * unit).round() as u32;
    let requested = (HUD_SCALE * unit * percent as f32 / 100.0).max(MIN_TEXT_SCALE);
    let scale = requested
        .min(width.checked_sub(2 * inset)? as f32 / size.width)
        .min(height.checked_sub(2 * inset)? as f32 / size.height);
    if scale < 0.5 {
        return None;
    }
    let w = (size.width * scale).round() as u32;
    let h = (size.height * scale).round() as u32;
    let x = match position {
        PanelPosition::TopLeft | PanelPosition::BottomLeft => inset,
        PanelPosition::TopCenter | PanelPosition::BottomCenter => width.saturating_sub(w) / 2,
        PanelPosition::TopRight | PanelPosition::BottomRight => width - inset - w,
    };
    let y = match position {
        PanelPosition::TopLeft | PanelPosition::TopRight | PanelPosition::TopCenter => inset,
        PanelPosition::BottomLeft | PanelPosition::BottomRight | PanelPosition::BottomCenter => {
            height - inset - h
        }
    };
    Some(Fit { x, y, scale, most: size.width })
}

/// Edges of the panels already recorded in this present.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) struct Room {
    pub corner_right: u32,
    pub corner_left: Option<u32>,
    pub corner_bottom: u32,
    pub top_bottom: u32,
}

impl Room {
    pub fn reserve(&mut self, position: PanelPosition, fit: Fit, width: u32, height: u32) {
        match position {
            PanelPosition::TopLeft => self.corner_right = fit.x + width,
            PanelPosition::TopRight => self.corner_left = Some(fit.x),
            PanelPosition::TopCenter => {
                self.top_bottom = self.top_bottom.max(fit.y + height);
                return;
            }
            PanelPosition::BottomLeft | PanelPosition::BottomRight | PanelPosition::BottomCenter => {
                return;
            }
        }
        self.corner_bottom = fit.y + height;
    }
}

pub(super) fn notice((width, height): (u32, u32), room: Room, view: &Notice) -> Option<Fit> {
    let unit = height as f32 / 720.0;
    let pad = (13.0 * unit).round().max(1.0) as u32;
    let top = pad.max(room.top_bottom.saturating_add(pad / 2));
    let right = width.checked_sub(pad)?;
    let bottom = height.checked_sub(pad / 2)?;
    let (left, end) = if top < room.corner_bottom {
        (room.corner_right.saturating_add(pad), room.corner_left.unwrap_or(width).saturating_sub(pad))
    } else {
        (pad, right)
    };
    let under = top.max(room.corner_bottom.saturating_add(pad / 2));

    // Try wrapping beside F9 before going under it. A very narrow sliver
    // cannot hold the warning icon, text and key hints together.
    for (left, right, y) in [(left, end, top), (pad, right, under)] {
        if left >= right || y >= bottom {
            continue;
        }
        let available = (right - left) as f32;
        let mut scale = (HUD_SCALE * unit).max(MIN_TEXT_SCALE).min(available / 320.0);
        while scale >= 0.5 {
            let most = available / scale;
            let size = view.size(most);
            let w = (size.width * scale).round() as u32;
            let h = (size.height * scale).round() as u32;
            if w <= right - left && h <= bottom - y {
                let x = ((width - w) / 2).clamp(left, right - w);
                return Some(Fit { x, y, scale, most });
            }
            if scale == 0.5 {
                break;
            }
            let limit = (available / size.width).min((bottom - y) as f32 / size.height);
            scale = limit.min(scale - 0.001).max(0.5);
        }
    }
    None
}

/// On-screen placement of an achievement toast texture, clamped inside the
/// viewport so partially offscreen slide-in/out frames reuse a fixed texture
/// size via `(shift_x, shift_y)` pixel offset inside the buffer.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct ToastPlacement {
    pub fit: Fit,
    pub shift_x: i32,
    pub shift_y: i32,
}

/// Display scale passed to [`larp_overlay::achievements::toast_picture_scaled`]
/// so the toast matches 720p reference proportions on 1080p/1440p/4K outputs
/// while shrinking cleanly on narrow or small viewports.
pub(super) fn toast_display_scale((width, height): (u32, u32), user_scale_pct: u16) -> Option<f32> {
    if width == 0 || height == 0 {
        return None;
    }
    let user_scale = f32::from(user_scale_pct.clamp(75, 150)) / 100.0;
    let base = height as f32 / 720.0;
    let max_w = (width as f32 * 0.90) / (TOAST_SIZE.width * user_scale);
    let max_h = (height as f32 * 0.40) / (TOAST_SIZE.height * user_scale);
    let display_scale = base.min(max_w).min(max_h);
    if !display_scale.is_finite() || display_scale <= 0.0 {
        return None;
    }
    let final_scale = (user_scale * display_scale).clamp(0.5, 4.0);
    let pw = (TOAST_SIZE.width * final_scale).round() as u32;
    let ph = (TOAST_SIZE.height * final_scale).round() as u32;
    if pw == 0 || ph == 0 || pw > width || ph > height {
        return None;
    }
    Some(display_scale)
}

/// Place a pre-rendered toast picture on `viewport` using
/// [`larp_overlay::achievements::toast_origin`]. Returns `None` when the toast
/// is completely offscreen or larger than `viewport`.
pub(super) fn toast(
    viewport: (u32, u32),
    picture: (u32, u32),
    corner: ToastCorner,
    slide_offset_frac: f32,
) -> Option<ToastPlacement> {
    let (vw, vh) = viewport;
    let (pw, ph) = picture;
    if pw == 0 || ph == 0 || pw > vw || ph > vh {
        return None;
    }
    let (ox, oy) = toast_origin(corner, viewport, picture, slide_offset_frac);
    if ox + pw as i32 <= 0 || ox >= vw as i32 || oy + ph as i32 <= 0 || oy >= vh as i32 {
        return None;
    }
    let fit_x = ox.clamp(0, (vw - pw) as i32) as u32;
    let fit_y = oy.clamp(0, (vh - ph) as i32) as u32;
    Some(ToastPlacement {
        fit: Fit { x: fit_x, y: fit_y, scale: 1.0, most: pw as f32 },
        shift_x: ox - fit_x as i32,
        shift_y: oy - fit_y as i32,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_sizes_at_common_outputs() {
        let progress = Notice::Progress {
            headline: "Preparing shaders".into(), detail: None, done: Some((1, 2)), warning: None,
        };
        let mut view = larp_overlay::PerfView {
            fps: Some(60.0), render: Some(([1280, 720], [1920, 1080])), ..Default::default()
        };
        let compact = view.size();
        view.frames_ms = vec![16.7; 120];
        view.frame_generation = Some(larp_overlay::perf::FrameGeneration {
            backend: "DLSS".into(), ratio: 2.0, fps: 120.0,
        });
        let graph = view.size();
        for (output, menu, hud, with_graph, banner) in [
            ((1920, 1080), (1272, 756), (269, 120), (269, 184), (384, 86)),
            ((2560, 1440), (1696, 1008), (358, 160), (358, 246), (512, 115)),
            ((3840, 2160), (2544, 1512), (538, 240), (538, 369), (768, 173)),
        ] {
            let pixels = |size: Size, fit: Fit| {
                ((size.width * fit.scale).round() as u32, (size.height * fit.scale).round() as u32)
            };
            assert_eq!(pixels(SIZE, settings(output, 100).unwrap()), menu);
            assert_eq!(pixels(compact, corner(output, compact, 100, PanelPosition::TopLeft).unwrap()), hud);
            assert_eq!(pixels(graph, corner(output, graph, 100, PanelPosition::TopLeft).unwrap()), with_graph);
            let fit = notice(output, Room::default(), &progress).unwrap();
            assert_eq!(pixels(progress.size(fit.most), fit), banner);
        }
    }

    #[test]
    fn empty_and_extreme_outputs_stay_bounded() {
        let size = Size::new(316.0, 660.0);
        let view = Notice::Progress {
            headline: "Checking shaders".into(), detail: None, done: None, warning: None,
        };
        for output in [(0, 0), (0, 720), (1280, 0), (1, 16384), (16384, 1)] {
            assert!(corner(output, size, 100, PanelPosition::TopLeft).is_none());
            assert!(notice(output, Room::default(), &view).is_none());
            for percent in [0, 75, 100, 115, u32::MAX] {
                if let Some(fit) = settings(output, percent) {
                    assert!(fit.scale.is_finite() && fit.scale > 0.0);
                    assert!(fit.x + (SIZE.width * fit.scale).round().max(1.0) as u32 <= output.0);
                    assert!(fit.y + (SIZE.height * fit.scale).round().max(1.0) as u32 <= output.1);
                } else {
                    assert!(output.0 == 0 || output.1 == 0);
                }
            }
        }
        assert!(corner((1920, 1080), Size::default(), 100, PanelPosition::TopLeft).is_none());
        let full = Room { corner_left: None, corner_right: u32::MAX, corner_bottom: u32::MAX, top_bottom: 0 };
        assert!(notice((1920, 1080), full, &view).is_none());
    }

    #[test]
    fn settings_point_inverts_the_rounded_origin_after_client_stretch() {
        for (output, client) in [
            ((1280, 720), (853, 480)), ((1901, 1067), (1920, 1200)),
            ((3440, 1440), (1700, 700)), ((900, 1500), (900, 1500)),
        ] {
            for percent in [75, 100, 115] {
                let panel = settings(output, percent).unwrap();
                let base = (output.0 as f32 / 1600.0).min(output.1 as f32 / 900.0);
                assert_eq!(panel.scale, base * (percent as f32 / 100.0));
                let w = (SIZE.width * panel.scale).round() as u32;
                let h = (SIZE.height * panel.scale).round() as u32;
                assert!(w + 2 * panel.x <= output.0 && w + 2 * panel.x + 1 >= output.0);
                assert!(h + 2 * panel.y <= output.1 && h + 2 * panel.y + 1 >= output.1);
                for (x, y) in [(0.0, 0.0), (593.75, 333.5), (SIZE.width - 1.0, SIZE.height - 1.0), (-12.5, SIZE.height + 10.0)] {
                    let cx = (panel.x as f32 + x * panel.scale) * client.0 as f32 / output.0 as f32;
                    let cy = (panel.y as f32 + y * panel.scale) * client.1 as f32 / output.1 as f32;
                    let at = panel.point(output, [cx / client.0 as f32, cy / client.1 as f32]);
                    assert!((at.x - x).abs() < 0.001 && (at.y - y).abs() < 0.001, "{at:?}");
                }
            }
        }
        assert_eq!(settings((3440, 1440), 100).unwrap().scale, 1.6);
    }

    #[test]
    fn f9_respects_fractional_scale_and_shrinks_on_both_axes() {
        let compact = Size::new(280.0, 119.0);
        let output = (1920, 1080);
        for percent in [75, 100, 125, 150, 200] {
            let fit = corner(output, compact, percent, PanelPosition::TopLeft).unwrap();
            assert_eq!((fit.x, fit.y), (17, 17));
            let expected = (0.96 * percent as f32 / 100.0).max(11.0 / 13.5);
            assert!((fit.scale - expected).abs() < 0.001);
        }
        assert!(corner((1280, 720), compact, 75, PanelPosition::TopLeft).unwrap().scale * 13.5 >= 11.0);
        let full = Size::new(316.0, 660.0);
        for output in [(1280, 720), (320, 720), (1920, 1080), (3840, 2160)] {
            let fit = corner(output, full, 200, PanelPosition::TopLeft).unwrap();
            assert!((full.width * fit.scale).round() as u32 + 2 * fit.x <= output.0);
            assert!((full.height * fit.scale).round() as u32 + 2 * fit.y <= output.1);
        }
        assert!(corner((320, 200), full, 100, PanelPosition::TopLeft).is_none());
    }

    #[test]
    fn notices_avoid_f9_and_each_other_beside_then_under() {
        let alert = Notice::Warning {
            headline: "VRAM nearly full".into(),
            detail: "Lower texture quality to leave more room for the game.".into(),
            keys: vec![],
        };
        let progress = Notice::Progress {
            headline: "Preparing shaders".into(), detail: None, done: Some((1, 2)), warning: None,
        };
        for output in [(1280, 720), (1920, 1080), (2560, 1440), (3840, 2160)] {
            for percent in [75, 100, 125, 150, 200] {
                let size = Size::new(316.0, 630.0);
                let f9 = corner(output, size, percent, PanelPosition::TopLeft).unwrap();
                let mut room = Room {
                    corner_left: None,
                    corner_right: f9.x + (size.width * f9.scale).round() as u32,
                    corner_bottom: f9.y + (size.height * f9.scale).round() as u32,
                    top_bottom: 0,
                };
                for view in [&progress, &alert] {
                    let fit = notice(output, room, view).unwrap();
                    let size = view.size(fit.most);
                    let right = fit.x + (size.width * fit.scale).round() as u32;
                    let bottom = fit.y + (size.height * fit.scale).round() as u32;
                    assert!(right <= output.0 && bottom <= output.1);
                    assert!(fit.x >= room.corner_right && fit.y >= room.top_bottom);
                    room.top_bottom = bottom;
                }
            }
        }
        let room = Room { corner_left: None, corner_right: 1170, corner_bottom: 320, top_bottom: 130 };
        assert!(notice((1280, 720), room, &alert).unwrap().y > room.corner_bottom);
        assert!(notice((1280, 720), Room { corner_bottom: 710, ..room }, &alert).is_none());
    }

    #[test]
    fn all_corners_inset_and_only_top_corners_reserve_notice_space() {
        use PanelPosition::*;
        let view = Notice::Warning {
            headline: "Low memory".into(), detail: "Lower texture quality.".repeat(8), keys: vec![],
        };
        for output in [(1280, 720), (1920, 1080), (2560, 1440), (3840, 2160), (3440, 1440), (740, 900)] {
            let (width, height) = output;
            let inset = (11.0 * (height as f32 / 720.0)).round() as u32;
            for position in [TopLeft, TopRight, BottomLeft, BottomRight] {
                for percent in [75, 100, 200] {
                    let size = Size::new(316.0, 300.0);
                    let f = corner(output, size, percent, position).unwrap();
                    let w = (size.width * f.scale).round() as u32;
                    let h = (size.height * f.scale).round() as u32;
                    let right = matches!(position, TopRight | BottomRight);
                    assert_eq!(if right { width - f.x - w } else { f.x }, inset);
                    let bottom = matches!(position, BottomLeft | BottomRight);
                    assert_eq!(if bottom { height - f.y - h } else { f.y }, inset);
                    let mut room = Room::default();
                    room.reserve(position, f, w, h);
                    let n = notice(output, room, &view).unwrap();
                    if bottom {
                        assert_eq!(n, notice(output, Room::default(), &view).unwrap());
                    } else if n.y < f.y + h {
                        let nw = (view.size(n.most).width * n.scale).round() as u32;
                        assert!(if right { n.x + nw < f.x } else { n.x > f.x + w });
                    }
                }
            }
        }
    }

    #[test]
    fn center_positions_center_horizontally_and_push_top_notices_below() {
        use PanelPosition::*;
        let view = Notice::Warning {
            headline: "Low memory".into(),
            detail: "Lower texture quality.".repeat(8),
            keys: vec![],
        };
        for output in [(1280, 720), (1920, 1080), (2560, 1440), (3840, 2160), (3440, 1440), (740, 900)] {
            let (width, height) = output;
            let inset = (11.0 * (height as f32 / 720.0)).round() as u32;
            for percent in [75, 100, 200] {
                let size = Size::new(280.0, 119.0);
                let top = corner(output, size, percent, TopCenter).unwrap();
                let w = (size.width * top.scale).round() as u32;
                let h = (size.height * top.scale).round() as u32;
                assert_eq!(top.x, width.saturating_sub(w) / 2);
                assert_eq!(top.y, inset);
                let mut room = Room::default();
                room.reserve(TopCenter, top, w, h);
                assert_eq!(room.top_bottom, top.y + h);
                assert_eq!(room.corner_bottom, 0);
                if let Some(n) = notice(output, room, &view) {
                    assert!(n.y >= top.y + h, "{output:?} {percent}: {n:?} overlaps {top:?} h={h}");
                }

                let bottom = corner(output, size, percent, BottomCenter).unwrap();
                assert_eq!(bottom.x, width.saturating_sub(w) / 2);
                assert_eq!(height - bottom.y - h, inset);
                let mut room = Room::default();
                room.reserve(BottomCenter, bottom, w, h);
                assert_eq!(notice(output, room, &view), notice(output, Room::default(), &view));
            }
        }
    }

    #[test]
    fn toast_fit_places_resting_and_sliding_frames_within_viewport() {
        for output in [(1280, 720), (1920, 1080), (2560, 1440), (3840, 2160)] {
            let ds = toast_display_scale(output, 100).unwrap();
            let pic = (
                (TOAST_SIZE.width * ds).round() as u32,
                (TOAST_SIZE.height * ds).round() as u32,
            );
            for corner in [
                ToastCorner::BottomCenter,
                ToastCorner::BottomRight,
                ToastCorner::BottomLeft,
                ToastCorner::TopRight,
                ToastCorner::TopLeft,
                ToastCorner::TopCenter,
            ] {
                let resting = toast(output, pic, corner, 0.0).unwrap();
                assert_eq!((resting.shift_x, resting.shift_y), (0, 0));
                assert!(resting.fit.x + pic.0 <= output.0);
                assert!(resting.fit.y + pic.1 <= output.1);

                // Mid-slide partially offscreen still fits inside viewport via shift.
                let mid = toast(output, pic, corner, 0.5).unwrap();
                assert!(mid.fit.x + pic.0 <= output.0);
                assert!(mid.fit.y + pic.1 <= output.1);
                let (ox, oy) = toast_origin(corner, output, pic, 0.5);
                assert_eq!(mid.fit.x as i32 + mid.shift_x, ox);
                assert_eq!(mid.fit.y as i32 + mid.shift_y, oy);

                // Fully slid offscreen yields None.
                assert!(toast(output, pic, corner, 1.0).is_none());
            }
        }
        assert!(toast_display_scale((0, 720), 100).is_none());
        assert!(toast_display_scale((100, 40), 100).is_none());
    }
}
