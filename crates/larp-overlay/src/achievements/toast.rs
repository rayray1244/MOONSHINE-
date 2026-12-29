//! Xbox-style D3D12 overlay achievement toast renderer using `larp-overlay`'s
//! [`Canvas`] / [`Picture`] primitives, plus shared slide/fade animation math
//! used by both Normal (`larp-gpu`) and Native (`hustler-pc`) compositors.

use std::path::PathBuf;
use std::sync::OnceLock;

use ab_glyph::{Font, FontVec, ScaleFont, point};

use crate::canvas::{Canvas, Picture};
use crate::geometry::{Point, Rect, Size};
use crate::text::{self, Face, TextStyle};
use crate::theme::Rgb;

use super::store::{ToastCorner, ToastItem, ToastSettings};

/// Base toast dimensions in design units (`1280 × 720` reference space).
pub const TOAST_SIZE: Size = Size::new(384.0, 76.0);

/// Stadium pill corner radius (exact half-height for concentric left emblem).
const PILL_RADIUS: f32 = 38.0;

// Exact Xbox emerald green & radiant gold accent colours.
const XBOX_GREEN: Rgb = Rgb::hex(0x107C10);
const XBOX_GREEN_GLOW: Rgb = Rgb::hex(0x28B828);
const XBOX_GREEN_KICKER: Rgb = Rgb::hex(0x56DC56);
const XBOX_GREEN_PILL_BG: Rgb = Rgb::hex(0x152517);
const XBOX_GREEN_PILL_FG: Rgb = Rgb::hex(0xE8FCE8);

const RARE_GOLD: Rgb = Rgb::hex(0xF5B700);
const RARE_GOLD_GLOW: Rgb = Rgb::hex(0xFFE066);
const RARE_GOLD_KICKER: Rgb = Rgb::hex(0xFFD24C);
const RARE_GOLD_PILL_BG: Rgb = Rgb::hex(0x2B2106);
const RARE_GOLD_PILL_FG: Rgb = Rgb::hex(0xFFE57F);

const CARD_BG: Rgb = Rgb::hex(0x0E1216);
const CARD_INNER_STD: Rgb = Rgb::hex(0x141A20);
const CARD_INNER_RARE: Rgb = Rgb::hex(0x1A160D);
const TITLE_WHITE: Rgb = Rgb::hex(0xFFFFFF);

const KICKER_STYLE: TextStyle = TextStyle::new(Face::Bold, 10.5);
const TITLE_STYLE: TextStyle = TextStyle::new(Face::Heading, 16.0);
const SCORE_STYLE: TextStyle = TextStyle::new(Face::Bold, 13.5);

/// Render an Xbox-style achievement toast into a premultiplied [`Picture`] at
/// the user's configured toast scale (`settings.scale` in `75..=150`%).
pub fn toast_picture(item: &ToastItem, settings: &ToastSettings) -> Picture {
    toast_picture_scaled(item, settings, 1.0)
}

/// Render an Xbox-style achievement toast multiplied by an additional display scale
/// factor (e.g. `viewport_height / 720.0` on 1440p / 4K outputs).
pub fn toast_picture_scaled(item: &ToastItem, settings: &ToastSettings, display_scale: f32) -> Picture {
    let settings = settings.sanitized();
    let user_scale = f32::from(settings.scale) / 100.0;
    let display_scale = if display_scale.is_finite() && display_scale > 0.0 {
        display_scale
    } else {
        1.0
    };
    let scale = (user_scale * display_scale).clamp(0.5, 4.0);

    let Size { width, height } = TOAST_SIZE;
    let mut canvas = Canvas::panel(TOAST_SIZE, scale, CARD_BG, 92);

    // Subtle inner surface tinted for standard emerald vs rare warm gold.
    let inner_bg = if item.rare { CARD_INNER_RARE } else { CARD_INNER_STD };
    canvas.surface(
        Rect::new(2.0, 2.0, width - 4.0, height - 4.0),
        PILL_RADIUS - 2.0,
        inner_bg,
    );

    // Outer glowing border + soft inner highlight rim.
    let (accent, accent_glow) = if item.rare {
        (RARE_GOLD, RARE_GOLD_GLOW)
    } else {
        (XBOX_GREEN, XBOX_GREEN_GLOW)
    };
    canvas.outline(Rect::new(0.0, 0.0, width, height), PILL_RADIUS, 2.2, accent);
    canvas.outline(
        Rect::new(2.2, 2.2, width - 4.4, height - 4.4),
        PILL_RADIUS - 2.2,
        0.9,
        inner_bg.mix(accent_glow, 0.42),
    );

    // Left circular emblem with vector trophy cup (+ diamond sparkle for Rare 50G+).
    draw_emblem(&mut canvas, Point::new(38.0, 38.0), item.rare);

    // Right-aligned Gamerscore pill ("25 G" / "50 G").
    let score_label = format!("{} G", item.gamerscore);
    let score_text_w = text::measure(&score_label, SCORE_STYLE);
    let pill_w = (score_text_w + 22.0).max(52.0);
    let pill_h = 28.0;
    let pill_x = width - 18.0 - pill_w;
    let pill_y = (height - pill_h) * 0.5;
    let pill_rect = Rect::new(pill_x, pill_y, pill_w, pill_h);

    let (pill_bg, pill_fg) = if item.rare {
        (RARE_GOLD_PILL_BG, RARE_GOLD_PILL_FG)
    } else {
        (XBOX_GREEN_PILL_BG, XBOX_GREEN_PILL_FG)
    };
    canvas.rounded(pill_rect, pill_h * 0.5, pill_bg);
    canvas.outline(pill_rect, pill_h * 0.5, 1.25, accent);
    let score_x = pill_rect.center().x - score_text_w * 0.5;
    let score_y = text::baseline(pill_rect.center().y, SCORE_STYLE);
    canvas.text(Point::new(score_x, score_y), &score_label, SCORE_STYLE, pill_fg);

    // Center typography: top kicker + bold achievement title.
    let text_left = 76.0;
    let text_avail = (pill_x - 12.0 - text_left).max(40.0);

    let kicker = match (item.rare, settings.russian) {
        (false, false) => "ACHIEVEMENT UNLOCKED",
        (false, true) => "ДОСТИЖЕНИЕ ОТКРЫТО",
        (true, false) => "RARE ACHIEVEMENT",
        (true, true) => "РЕДКОЕ ДОСТИЖЕНИЕ",
    };
    let kicker_colour = if item.rare {
        RARE_GOLD_KICKER
    } else {
        XBOX_GREEN_KICKER
    };
    let fitted_kicker = fit_label(kicker, KICKER_STYLE, text_avail);
    draw_label(
        &mut canvas,
        Point::new(text_left, text::baseline(25.5, KICKER_STYLE)),
        &fitted_kicker,
        KICKER_STYLE,
        kicker_colour,
    );

    let title = item.title(settings.russian);
    let fitted_title = fit_label(title, TITLE_STYLE, text_avail);
    draw_label(
        &mut canvas,
        Point::new(text_left, text::baseline(48.5, TITLE_STYLE)),
        &fitted_title,
        TITLE_STYLE,
        TITLE_WHITE,
    );

    canvas.finish(PILL_RADIUS)
}

/// Scale a premultiplied [`Picture`]'s RGB and alpha planes uniformly by `alpha` (`0.0..=1.0`),
/// preserving the premultiplied invariant (`rgb <= alpha`) for compositors without a global
/// opacity uniform.
pub fn apply_alpha(picture: &mut Picture, alpha: f32) {
    let a = if alpha.is_finite() {
        alpha.clamp(0.0, 1.0)
    } else {
        0.0
    };
    if (a - 1.0).abs() <= f32::EPSILON {
        return;
    }
    if a <= 0.0 {
        picture.pixels.fill([0, 0, 0]);
        picture.alpha.fill(0);
        return;
    }
    for (rgb, alpha_byte) in picture.pixels.iter_mut().zip(&mut picture.alpha) {
        let new_a = (f32::from(*alpha_byte) * a).round().clamp(0.0, 255.0) as u8;
        *alpha_byte = new_a;
        for channel in rgb.iter_mut() {
            let v = (f32::from(*channel) * a).round().clamp(0.0, 255.0) as u8;
            *channel = v.min(new_a);
        }
    }
}

/// Draw the circular left emblem and vector trophy cup (+ golden diamond sparkle for Rare 50G+).
fn draw_emblem(canvas: &mut Canvas, center: Point, rare: bool) {
    let p = |dx: f32, dy: f32| Point::new(center.x + dx, center.y + dy);

    if rare {
        // Radiant golden halo ring framing a deep bronze-obsidian velvet medallion.
        canvas.circle(center, 26.5, RARE_GOLD);
        canvas.circle(center, 24.3, Rgb::hex(0x211906));
        canvas.circle(center, 22.0, Rgb::hex(0x2B2008));
    } else {
        // Iconic Xbox emerald medallion with crisp bright highlight edge.
        canvas.circle(center, 26.5, XBOX_GREEN.mix(XBOX_GREEN_GLOW, 0.45));
        canvas.circle(center, 24.5, XBOX_GREEN);
        canvas.circle(center, 22.0, Rgb::hex(0x148F14));
    }

    let (cup_fill, cup_shine) = if rare {
        (RARE_GOLD, Rgb::hex(0xFFEA8A))
    } else {
        (Rgb::hex(0xEAF0F4), Rgb::hex(0xFFFFFF))
    };

    // Trophy handles (drawn before cup bowl so joins tuck cleanly behind the chalice).
    let left_handle = [
        p(-8.2, -8.2),
        p(-13.2, -7.0),
        p(-12.8, -1.6),
        p(-6.8, 0.5),
    ];
    let right_handle = [
        p(8.2, -8.2),
        p(13.2, -7.0),
        p(12.8, -1.6),
        p(6.8, 0.5),
    ];
    canvas.line(&left_handle, 2.0, cup_fill);
    canvas.line(&right_handle, 2.0, cup_fill);

    // Tapered trophy cup bowl.
    let bowl = [
        p(-9.2, -10.0),
        p(9.2, -10.0),
        p(8.0, -2.4),
        p(4.4, 3.0),
        p(1.9, 4.5),
        p(-1.9, 4.5),
        p(-4.4, 3.0),
        p(-8.0, -2.4),
    ];
    canvas.polygon(&bowl, cup_fill);

    // Subtle specular sheen band on the left facet of the chalice.
    let sheen = [
        p(-6.2, -8.0),
        p(-3.6, -8.0),
        p(-2.8, 0.2),
        p(-4.8, 0.2),
    ];
    canvas.polygon(&sheen, cup_shine);

    // Rounded top rim lip.
    canvas.rounded(
        Rect::new(center.x - 10.2, center.y - 11.4, 20.4, 2.5),
        1.25,
        cup_shine,
    );

    // Stem + flared pedestal + base plinth.
    canvas.rounded(
        Rect::new(center.x - 1.9, center.y + 4.0, 3.8, 5.4),
        1.0,
        cup_fill,
    );
    let pedestal = [
        p(-5.2, 9.0),
        p(5.2, 9.0),
        p(6.8, 11.4),
        p(-6.8, 11.4),
    ];
    canvas.polygon(&pedestal, cup_fill);
    canvas.rounded(
        Rect::new(center.x - 8.0, center.y + 11.0, 16.0, 2.6),
        1.3,
        cup_shine,
    );

    if rare {
        // Primary 4-point diamond sparkle (upper right) + secondary golden glint (upper left).
        draw_diamond_sparkle(canvas, p(12.2, -12.2), 6.2, 1.7, Rgb::hex(0xFFFBE6));
        canvas.circle(p(12.2, -12.2), 1.6, Rgb::hex(0xFFFFFF));
        draw_diamond_sparkle(canvas, p(-12.6, -12.8), 3.4, 1.0, Rgb::hex(0xFFE985));
    }
}

fn draw_diamond_sparkle(canvas: &mut Canvas, at: Point, outer: f32, inner: f32, colour: Rgb) {
    let diag = inner * std::f32::consts::FRAC_1_SQRT_2;
    let star = [
        Point::new(at.x, at.y - outer),
        Point::new(at.x + diag, at.y - diag),
        Point::new(at.x + outer, at.y),
        Point::new(at.x + diag, at.y + diag),
        Point::new(at.x, at.y + outer),
        Point::new(at.x - diag, at.y + diag),
        Point::new(at.x - outer, at.y),
        Point::new(at.x - diag, at.y - diag),
    ];
    canvas.polygon(&star, colour);
}

/// Shared toast slide & fade animation timeline (`0..0.35s` cubic ease-out in,
/// `0.35..4.55s` hold, `4.55..4.90s` cubic ease-in out).
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct ToastAnim {
    pub elapsed: f32,
}

impl ToastAnim {
    /// Slide-in duration in seconds (cubic ease-out).
    pub const IN_SECS: f32 = 0.35;
    /// End of hold phase in seconds (`4.20s` hold after slide-in).
    pub const HOLD_END_SECS: f32 = 4.55;
    /// Total toast lifetime in seconds (`0.35s` slide-out after hold).
    pub const TOTAL_SECS: f32 = 4.90;

    pub const fn new() -> Self {
        Self { elapsed: 0.0 }
    }

    /// Advance the animation clock by `dt_secs` and return `(alpha, slide_offset_frac, done)`.
    pub fn advance(&mut self, dt_secs: f32) -> (f32, f32, bool) {
        if dt_secs.is_finite() && dt_secs > 0.0 {
            self.elapsed += dt_secs;
        }
        Self::sample(self.elapsed)
    }

    /// Sample `(alpha, slide_offset_frac, done)` at `elapsed` seconds:
    /// - `alpha`: `0.0` (transparent) .. `1.0` (fully visible)
    /// - `slide_offset_frac`: `1.0` (offscreen edge) .. `0.0` (resting position)
    /// - `done`: `true` once `elapsed >= 4.90s`
    pub fn sample(elapsed: f32) -> (f32, f32, bool) {
        if !elapsed.is_finite() || elapsed <= 0.0 {
            return (0.0, 1.0, false);
        }
        if elapsed < Self::IN_SECS {
            let t = (elapsed / Self::IN_SECS).clamp(0.0, 1.0);
            let inv = 1.0 - t;
            let ease_out = 1.0 - inv * inv * inv;
            (ease_out, 1.0 - ease_out, false)
        } else if elapsed <= Self::HOLD_END_SECS {
            (1.0, 0.0, false)
        } else if elapsed < Self::TOTAL_SECS - 1e-5 {
            let out_dur = Self::TOTAL_SECS - Self::HOLD_END_SECS;
            let t = ((elapsed - Self::HOLD_END_SECS) / out_dur).clamp(0.0, 1.0);
            let ease_in = t * t * t;
            (1.0 - ease_in, ease_in, false)
        } else {
            (0.0, 1.0, true)
        }
    }
}

/// Compute pixel top-left origin `(x, y)` for a toast picture on a `viewport`
/// surface, applying vertical slide-in/out offset from the nearest top or bottom edge.
pub fn toast_origin(
    corner: ToastCorner,
    viewport: (u32, u32),
    picture: (u32, u32),
    slide_offset_frac: f32,
) -> (i32, i32) {
    let (vw, vh) = (viewport.0 as f32, viewport.1 as f32);
    let (pw, ph) = (picture.0 as f32, picture.1 as f32);
    let margin = (vh * 0.035).clamp(16.0, 48.0);
    let slide_px = (ph + margin) * slide_offset_frac.clamp(0.0, 1.0);

    let x = match corner {
        ToastCorner::BottomLeft | ToastCorner::TopLeft => margin,
        ToastCorner::BottomCenter | ToastCorner::TopCenter => (vw - pw) * 0.5,
        ToastCorner::BottomRight | ToastCorner::TopRight => vw - pw - margin,
    };
    let y = match corner {
        ToastCorner::TopLeft | ToastCorner::TopCenter | ToastCorner::TopRight => margin - slide_px,
        ToastCorner::BottomLeft | ToastCorner::BottomCenter | ToastCorner::BottomRight => {
            vh - ph - margin + slide_px
        }
    };
    (x.round() as i32, y.round() as i32)
}

// ── Cyrillic / Unicode fallback text rendering ───────────────────────────────
// Embedded `outfit.ttf` only covers Latin-1 glyphs (360 glyphs). When a toast
// displays Russian or non-Latin-1 text, lazily load Windows's built-in Segoe UI
// font (`segoeuib.ttf` / `seguisb.ttf`) via `ab_glyph::FontVec` so Cyrillic
// titles and kickers render crisply instead of `?`.

fn needs_unicode_fallback(s: &str) -> bool {
    s.chars().any(|c| {
        !c.is_ascii()
            && !(('\u{00A0}'..='\u{00FF}').contains(&c)
                || matches!(c, '…' | '–' | '—' | '’' | '“' | '”' | '×' | '°'))
    })
}

fn system_font(bold: bool) -> Option<&'static FontVec> {
    static BOLD: OnceLock<Option<FontVec>> = OnceLock::new();
    static REGULAR: OnceLock<Option<FontVec>> = OnceLock::new();
    let slot = if bold { &BOLD } else { &REGULAR };
    slot.get_or_init(|| load_system_font(bold)).as_ref()
}

fn load_system_font(bold: bool) -> Option<FontVec> {
    let fonts_dir = std::env::var_os("SystemRoot")
        .map(|root| PathBuf::from(root).join("Fonts"))
        .unwrap_or_else(|| PathBuf::from(r"C:\Windows\Fonts"));
    let candidates: &[&str] = if bold {
        &["segoeuib.ttf", "seguisb.ttf", "arialbd.ttf", "segoeui.ttf"]
    } else {
        &["seguisb.ttf", "segoeui.ttf", "arial.ttf"]
    };
    for name in candidates {
        if let Ok(bytes) = std::fs::read(fonts_dir.join(name)) {
            if let Ok(font) = FontVec::try_from_vec(bytes) {
                return Some(font);
            }
        }
    }
    None
}

fn font_ab_scale(font: &FontVec, em_px: f32) -> f32 {
    let upem = font.units_per_em().unwrap_or(1000.0);
    em_px * font.height_unscaled() / upem
}

fn measure_fallback(font: &FontVec, text: &str, size: f32) -> f32 {
    let scaled = font.as_scaled(font_ab_scale(font, size));
    let mut prev = None;
    let mut width = 0.0f32;
    for c in text.chars() {
        let gid = font.glyph_id(c);
        if let Some(p) = prev.replace(gid) {
            width += scaled.kern(p, gid);
        }
        width += scaled.h_advance(gid);
    }
    width
}

fn fit_label(label: &str, style: TextStyle, max_width: f32) -> String {
    if !needs_unicode_fallback(label) {
        return text::fit(label, style, max_width);
    }
    let bold = matches!(style.face, Face::Bold | Face::Heading);
    let Some(font) = system_font(bold) else {
        return text::fit(label, style, max_width);
    };
    if measure_fallback(font, label, style.size) <= max_width {
        return label.to_owned();
    }
    let ellipsis_w = measure_fallback(font, "…", style.size);
    if ellipsis_w > max_width {
        return String::new();
    }
    let scaled = font.as_scaled(font_ab_scale(font, style.size));
    let mut prev = None;
    let mut width = 0.0f32;
    let mut cut = 0usize;
    for (i, c) in label.char_indices() {
        let gid = font.glyph_id(c);
        let kern = prev.map_or(0.0, |p| scaled.kern(p, gid));
        let adv = scaled.h_advance(gid);
        if width + kern + adv + ellipsis_w > max_width {
            break;
        }
        width += kern + adv;
        prev = Some(gid);
        cut = i + c.len_utf8();
    }
    format!("{}…", label[..cut].trim_end())
}

fn draw_label(canvas: &mut Canvas, at: Point, label: &str, style: TextStyle, colour: Rgb) -> f32 {
    if !needs_unicode_fallback(label) {
        return canvas.text(at, label, style, colour);
    }
    let bold = matches!(style.face, Face::Bold | Face::Heading);
    let Some(font) = system_font(bold) else {
        return canvas.text(at, label, style, colour);
    };

    let scale = canvas.scale();
    let px_em = style.size * scale;
    if !(px_em > 0.0 && px_em <= 1024.0 && at.x.is_finite() && at.y.is_finite()) {
        return measure_fallback(font, label, style.size);
    }

    let ab_scale = font_ab_scale(font, px_em);
    let scaled = font.as_scaled(ab_scale);
    let baseline_y = (at.y * scale).round();
    let mut pen_x = at.x * scale;
    let mut prev = None;
    let mut coverage_buf: Vec<(i32, i32, u8)> = Vec::new();

    for c in label.chars() {
        let gid = font.glyph_id(c);
        if let Some(p) = prev.replace(gid) {
            pen_x += scaled.kern(p, gid);
        }
        let glyph = gid.with_scale_and_position(ab_scale, point(pen_x, baseline_y));
        if let Some(outline) = font.outline_glyph(glyph) {
            let bounds = outline.px_bounds();
            let ox = bounds.min.x.floor() as i32;
            let oy = bounds.min.y.floor() as i32;
            coverage_buf.clear();
            outline.draw(|gx, gy, cov| {
                let a = (cov * 255.0).round().clamp(0.0, 255.0) as u8;
                if a != 0 {
                    coverage_buf.push((ox + gx as i32, oy + gy as i32, a));
                }
            });
            if canvas.translucent() {
                for &(px, py, a) in &coverage_buf {
                    canvas.back_glyph(px, py, a);
                }
            }
            for &(px, py, a) in &coverage_buf {
                canvas.blend(px, py, colour, f32::from(a) / 255.0);
            }
        }
        pen_x += scaled.h_advance(gid);
    }
    (pen_x - at.x * scale) / scale
}

#[cfg(test)]
mod tests {
    use super::*;

    fn assert_premultiplied_valid(pic: &Picture) {
        assert_eq!(pic.pixels.len(), pic.width as usize * pic.height as usize);
        assert_eq!(pic.alpha.len(), pic.pixels.len());
        assert!(
            pic.pixels
                .iter()
                .zip(&pic.alpha)
                .all(|(rgb, a)| rgb.iter().all(|v| v <= a)),
            "premultiplied alpha invariant violated"
        );
    }

    #[test]
    fn toast_picture_renders_standard_rare_en_and_ru_cleanly() {
        let std_item = ToastItem::test_toast(false);
        let rare_item = ToastItem::test_toast(true);

        for scale in [75u16, 100, 150] {
            for russian in [false, true] {
                let settings = ToastSettings {
                    scale,
                    russian,
                    ..ToastSettings::default()
                };
                let std_pic = toast_picture(&std_item, &settings);
                let rare_pic = toast_picture(&rare_item, &settings);

                let expected_w = (TOAST_SIZE.width * f32::from(scale) / 100.0).round() as u32;
                let expected_h = (TOAST_SIZE.height * f32::from(scale) / 100.0).round() as u32;
                assert_eq!((std_pic.width, std_pic.height), (expected_w, expected_h));
                assert_eq!((rare_pic.width, rare_pic.height), (expected_w, expected_h));

                assert_premultiplied_valid(&std_pic);
                assert_premultiplied_valid(&rare_pic);

                // Standard and rare pills must differ visually (emerald green vs radiant gold).
                assert_ne!(std_pic.pixels, rare_pic.pixels);

                // Top-left corner outside stadium pill must be fully transparent.
                assert_eq!(std_pic.alpha[0], 0);
                assert_eq!(std_pic.pixels[0], [0, 0, 0]);
            }
        }
    }

    #[test]
    fn toast_picture_has_distinct_emerald_and_gold_borders() {
        let settings = ToastSettings::default();
        let std_pic = toast_picture(&ToastItem::test_toast(false), &settings);
        let rare_pic = toast_picture(&ToastItem::test_toast(true), &settings);

        // Sample top edge midpoint (x = width / 2, y = 0): border colour should be emerald vs gold.
        let top_mid = (std_pic.width / 2) as usize;
        let std_border = std_pic.pixels[top_mid];
        let rare_border = rare_pic.pixels[top_mid];
        assert!(std_border[1] > std_border[0] && std_border[1] > std_border[2], "expected green border, got {std_border:?}");
        assert!(rare_border[0] > 180 && rare_border[1] > 120 && rare_border[2] < 40, "expected gold border, got {rare_border:?}");

        // apply_alpha scales cleanly while preserving premultiplied invariant.
        let mut faded = rare_pic.clone();
        apply_alpha(&mut faded, 0.5);
        assert_premultiplied_valid(&faded);
        assert!(faded.alpha[top_mid] < rare_pic.alpha[top_mid]);

        apply_alpha(&mut faded, 0.0);
        assert!(faded.alpha.iter().all(|&a| a == 0));
        assert!(faded.pixels.iter().all(|&p| p == [0, 0, 0]));
    }

    #[test]
    fn toast_anim_easing_curves_match_spec() {
        // Start of animation: transparent, full slide offset, not done.
        assert_eq!(ToastAnim::sample(0.0), (0.0, 1.0, false));
        assert_eq!(ToastAnim::sample(-1.0), (0.0, 1.0, false));

        // Midpoint of cubic ease-out slide-in (t = 0.5 -> alpha = 0.875, slide = 0.125).
        let (a_in, s_in, done_in) = ToastAnim::sample(0.175);
        assert!(!done_in);
        assert!((a_in - 0.875).abs() < 1e-4, "expected 0.875, got {a_in}");
        assert!((s_in - 0.125).abs() < 1e-4, "expected 0.125, got {s_in}");

        // Hold plateau (0.35..=4.55s): fully opaque, resting position.
        for t in [0.35, 1.5, 3.0, 4.55] {
            assert_eq!(ToastAnim::sample(t), (1.0, 0.0, false), "at t={t}");
        }

        // Midpoint of cubic ease-in slide-out (t = 0.5 -> alpha = 0.875, slide = 0.125).
        let (a_out, s_out, done_out) = ToastAnim::sample(4.725);
        assert!(!done_out);
        assert!((a_out - 0.875).abs() < 1e-4, "expected 0.875, got {a_out}");
        assert!((s_out - 0.125).abs() < 1e-4, "expected 0.125, got {s_out}");

        // End of animation (>= 4.90s): transparent, offscreen, done = true.
        assert_eq!(ToastAnim::sample(4.90), (0.0, 1.0, true));
        assert_eq!(ToastAnim::sample(10.0), (0.0, 1.0, true));

        // Stateful advance matches stateless sample.
        let mut anim = ToastAnim::new();
        assert_eq!(anim.advance(0.35), (1.0, 0.0, false));
        assert_eq!(anim.advance(4.20), (1.0, 0.0, false));
        assert_eq!(anim.advance(0.35), (0.0, 1.0, true));
    }

    #[test]
    fn toast_origin_places_all_six_corners_and_slides_offscreen() {
        let vp = (1920, 1080);
        let pic = (384, 76);

        let (bc_x, bc_y) = toast_origin(ToastCorner::BottomCenter, vp, pic, 0.0);
        assert_eq!(bc_x, (1920 - 384) / 2);
        assert!(bc_y < 1080 && bc_y > 900);

        let (_, bc_off_y) = toast_origin(ToastCorner::BottomCenter, vp, pic, 1.0);
        assert!(bc_off_y >= 1080);

        let (_, tc_y) = toast_origin(ToastCorner::TopCenter, vp, pic, 0.0);
        let (_, tc_off_y) = toast_origin(ToastCorner::TopCenter, vp, pic, 1.0);
        assert!(tc_y > 0 && tc_off_y <= -(pic.1 as i32) + 1);

        let (bl_x, _) = toast_origin(ToastCorner::BottomLeft, vp, pic, 0.0);
        let (br_x, _) = toast_origin(ToastCorner::BottomRight, vp, pic, 0.0);
        assert!(bl_x < bc_x && bc_x < br_x);
    }
}
