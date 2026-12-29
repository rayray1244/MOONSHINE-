//! Makes the programs of a pack out of the game's own, on the PC that has the game (`apps/shadermaker`, `docs/PC_RENDER.md`, "A pack from your
//! own game"). Only that tool has it (feature `packmaker`): the game's PC program translates nothing.
//!
//! The pack's format is described in [`crate::native_pack`]. What the renderer of `crates/hustler-pc` binds for a program is all in the data
//! before its code, so whatever it has to know stands there: also the structures a program traces rays through ([`described`]).

use std::cmp::Reverse;
use std::collections::{BTreeMap, BTreeSet};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::sync::atomic::{AtomicUsize, Ordering::Relaxed};

use larp_shader::RootType;
use larp_shader::emit::sites::{RTAS_VIEWS, SLOT_RTAS, USER_RTAS};
use larp_shader::emit::{HostShader, Strips, USER_MEMORY_BASE, USER_VIEW_BIAS, USER_ZERO};

use crate::native_pack::{Form, Pack, check_of};
use crate::shader_replace::{fingerprint, stage_name};

/// The sun shadow's tile programs (depth pass and classifier): with views promoted into the
/// root signature, whole 16x16 tiles of lit pixels come out in shadow. Match Normal's
/// `sun_tile_lean_compute_guard` and Tequila's `SUN_TILES` by translating unpromoted (heap-only)
/// and never applying hand-written replacements to these two hashes.
const SUN_TILES: [&str; 2] = ["2f03a2df10503cef", "9991e29feaa26e3e"];

/// Hashes of the sun shadow tile programs excluded from binding promotion and replacements.
pub fn sun_tiles() -> BTreeSet<u64> {
    SUN_TILES
        .iter()
        .map(|h| u64::from_str_radix(h, 16).expect("valid 16-hex SUN_TILES hash"))
        .collect()
}

/// Places of the stages in the pack.
const PLACES: [&str; 5] = ["quad", "vertex", "pixel", "compute", "mesh"];
const QUAD: u8 = 0;
const PIXEL: u8 = 2;
const MESH: u8 = 4;

type Result<T> = std::result::Result<T, String>;

/// A finished program.
#[derive(Clone)]
pub struct Made {
    pub hash: u64,
    /// The place of its stage, and the form.
    pub stage: u8,
    pub form: u8,
    mark: [u8; 16],
    bindings: Vec<u8>,
    code: Vec<u8>,
}

/// What became of the programs, for the log.
pub type Counts = BTreeMap<String, usize>;

/// Adapter LUID and core translator settings (without `shader-replace` or `sun-heap`),
/// used to decide whether an existing `render.pack` can be updated incrementally.
pub fn core_settings() -> Result<String> {
    crate::shader_cache::prepare_host_for_cache()?;
    // SAFETY: this process keeps the selected hardware device alive.
    let id = unsafe { crate::host::offline_host()?.device.GetAdapterLuid() };
    let adapter = format!("{:08x}{:08x}", id.HighPart as u32, id.LowPart);
    if std::env::var("VODKA_NATIVE_ADAPTER").is_ok_and(|wanted| wanted != adapter) {
        return Err("The graphics adapter changed during preparation. Retry prepare.".into());
    }
    Ok(format!("{adapter} {}", crate::shader_cache::settings()))
}

/// The settings programs are made with, asked of the card. Made under others a program is another one.
pub fn settings() -> Result<String> {
    let core = core_settings()?;
    let _ = crate::shader_replace::open();
    let rep = blake3::Hash::from_bytes(crate::shader_replace::identity()).to_hex();
    Ok(format!("{core} rep:{} sun-heap", &rep[..16]))
}

/// Per-hash digests of `larp_shader::emit::rules_for` for every program with non-empty
/// per-hash rules (truncated to the first 8 bytes of the BLAKE3 digest).
pub fn rules_digests(game: &BTreeMap<u64, &[u8]>, threads: usize) -> BTreeMap<u64, [u8; 8]> {
    let items: Vec<(u64, &[u8])> = game.iter().map(|(&hash, &container)| (hash, container)).collect();
    let results = on_threads(
        &items,
        threads,
        |&(_, container)| container.len(),
        |&(hash, container)| {
            let digest = larp_shader::emit::rules_for(container);
            (digest != [0u8; 32]).then(|| {
                let short: [u8; 8] = digest[..8].try_into().expect("8 of 32 bytes");
                (hash, short)
            })
        },
    );
    results.into_iter().flatten().collect()
}

fn plain() -> Form {
    Form::new(false, Strips::default())
}

fn mark_of(host: &HostShader) -> [u8; 16] {
    u128::from_str_radix(&fingerprint(host), 16).expect("a fingerprint is 32 digits").to_be_bytes()
}

/// `host`, with the structures it traces rays through where the renderer looks for them: in the list of raw buffers, each with its register, the
/// table and the entry its view comes from, and whether the program looks up the triangles it hits (`render/bindings.rs`, `FIRST_STRUCTURE`).
/// The translator names them in words of the user data instead, which no program reads; such a word is nought from here on. `None`: it traces none.
fn described(host: &HostShader) -> Option<HostShader> {
    let structures = USER_RTAS..USER_RTAS + u32::from(RTAS_VIEWS);
    let mut new = host.clone();
    new.dxil = Vec::new();
    let mut changed = false;
    for word in &mut new.user_data {
        let RootType::Other(what) = word.root else { continue };
        if structures.contains(&what) {
            let register = SLOT_RTAS + (what - USER_RTAS) as u8;
            // (An entry of a table is 32 bytes, eight words.)
            new.promoted_srvs.push((register, word.slot, word.dword / 8, u32::from(host.root_uavs.contains(&register))));
            (word.root, word.slot, word.dword) = (RootType::Other(USER_ZERO), 0, 0);
            changed = true;
        } else if matches!(what, USER_VIEW_BIAS | USER_MEMORY_BASE) {
            // Native binds exact addresses and has no host memory base table; match Tequila `bindings.rs`.
            (word.root, word.slot, word.dword) = (RootType::Other(USER_ZERO), 0, 0);
            changed = true;
        }
    }
    changed.then_some(new)
}

fn native_program(container: &[u8]) -> Option<larp_shader::NativeProgram> {
    let parsed = larp_shader::Container::parse(container).ok()?;
    let dxil = parsed.part(larp_shader::FourCC::DXIL)?;
    larp_shader::native_programs(dxil.data).ok()?.into_iter().next()
}

/// The program of `container` as it is, or (`quad`) the one that covers one pixel of each four.
/// Applies hand-written `shader-replace/` replacements (including promoted SM 6.6 shaders and
/// `.interface` shaders that do not translate) whenever `!quad`.
fn translated(container: &[u8], quad: bool) -> Result<(HostShader, Vec<u8>)> {
    let hash_hex = blake3::hash(container).to_hex();
    let hash = &hash_hex[..16];
    if SUN_TILES.contains(&hash) {
        let (host, bindings) = crate::shader_cache::interface(container, quad, Form::new(true, Strips::default()))?;
        let bindings = match described(&host) {
            Some(new) => crate::shader_cache::interface_of(container, quad, &new),
            None => bindings,
        };
        return Ok((host, bindings));
    }
    let replacement_stage = if quad {
        None
    } else {
        native_program(container)
            .and_then(|p| stage_name(p.stage).map(|s| (p, s)))
            .filter(|(_, stage)| crate::shader_replace::has_loaded(hash, stage))
    };

    if let Some((native, stage)) = replacement_stage {
        // Translate unpromoted first so stock/promoted replacements see the canonical guest interface,
        // falling back to `.interface` (`without_translation`) for programs the translator skips.
        let base = crate::shader_cache::interface(container, false, Form::new(true, Strips::default()))
            .map(|(h, _)| h);
        let host = match base {
            Ok(mut h) => {
                if crate::shader_replace::apply(hash, stage, &mut h).is_some() {
                    h
                } else {
                    // Replacement was refused; fall back to normal promoted translation.
                    let (host, bindings) = crate::shader_cache::interface(container, false, plain())?;
                    let bindings = match described(&host) {
                        Some(new) => crate::shader_cache::interface_of(container, false, &new),
                        None => bindings,
                    };
                    return Ok((host, bindings));
                }
            }
            Err(why) => {
                let mut h = crate::shader_replace::without_translation(hash, stage, &native).ok_or(why)?;
                if crate::shader_replace::apply(hash, stage, &mut h).is_none() {
                    return Err(format!("replacement {hash}.{stage} refused after without_translation"));
                }
                h
            }
        };
        let bindings = match described(&host) {
            Some(new) => crate::shader_cache::interface_of(container, false, &new),
            None => {
                let mut bare = host.clone();
                bare.dxil = Vec::new();
                crate::shader_cache::interface_of(container, false, &bare)
            }
        };
        return Ok((host, bindings));
    }

    let (host, bindings) = crate::shader_cache::interface(container, quad, plain())?;
    let bindings = match described(&host) {
        Some(new) => crate::shader_cache::interface_of(container, quad, &new),
        None => bindings,
    };
    Ok((host, bindings))
}

/// Take the most costly jobs first, breaking ties by hash. Return results in input order.
fn on_threads<T: Sync, R: Send + Sync, K: Ord>(
    items: &[(u64, T)], threads: usize, cost: impl Fn(&(u64, T)) -> K, f: impl Fn(&(u64, T)) -> R + Sync,
) -> Vec<R> {
    if items.is_empty() {
        return Vec::new();
    }
    let mut jobs: Vec<_> = (0..items.len()).collect();
    jobs.sort_by_cached_key(|&i| (Reverse(cost(&items[i])), items[i].0));
    let results: Vec<_> = items.iter().map(|_| OnceLock::new()).collect();
    let next = AtomicUsize::new(0);
    std::thread::scope(|scope| {
        for _ in 0..threads.max(1) {
            let run = || {
                while let Some(&i) = jobs.get(next.fetch_add(1, Relaxed)) {
                    results[i].set(f(&items[i])).unwrap_or_else(|_| unreachable!("a job was taken twice"));
                }
            };
            // Large programs go deep.
            std::thread::Builder::new().stack_size(64 << 20).spawn_scoped(scope, run).expect("Windows gives a thread");
        }
    });
    results.into_iter().map(|slot| slot.into_inner().expect("every job ran")).collect()
}

/// `f`, whose panic is an error like any other: one program the translator gives up on is no reason to go without the rest.
fn caught<T>(f: impl FnOnce() -> Result<T>) -> Result<T> {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)).unwrap_or_else(|_| Err("the translator gave up".to_owned()))
}

/// The programs of `game` (hash and container), a pixel program in both its kinds. `done` is told after each.
pub fn programs(game: &[(u64, &[u8])], threads: usize, done: &(dyn Fn() + Sync)) -> (Vec<Made>, Counts) {
    let counts = Mutex::new(Counts::new());
    let count = |what: &str| *counts.lock().unwrap_or_else(|e| e.into_inner()).entry(what.to_owned()).or_default() += 1;
    let one = |&(hash, container): &(u64, &[u8])| {
        let mut made = Vec::new();
        for quad in [false, true] {
            let (host, bindings) = match caught(|| translated(container, quad)) {
                Ok(both) => both,
                Err(why) => {
                    count("not translated");
                    eprintln!("{hash:016x}{}: {why}", if quad { ", quad" } else { "" });
                    break;
                }
            };
            let Some(stage) = stage_name(host.stage).and_then(|name| PLACES.iter().position(|p| *p == name)) else {
                count("of a stage no pack has");
                eprintln!("{hash:016x}: unsupported stage {:?}", host.stage);
                break;
            };
            let stage = if quad { QUAD } else { stage as u8 };
            count(PLACES[usize::from(stage)]);
            made.push(Made { hash, stage, form: plain().number(), mark: mark_of(&host), bindings, code: host.dxil });
            if stage != PIXEL {
                break;
            }
        }
        done();
        made
    };
    let made = on_threads(game, threads, |(_, container)| container.len(), one).into_iter().flatten().collect();
    (made, counts.into_inner().unwrap_or_else(|e| e.into_inner()))
}

/// Whether two programs bind the same: a half goes in the place of the whole program, with that one's binding data.
fn binds_alike(half: &HostShader, whole: &HostShader) -> bool {
    fingerprint(half) == fingerprint(whole)
}

/// A mesh may need the pixel signature without needing a joined pixel half.
#[derive(Default)]
struct PixelSlot {
    whole: OnceLock<Result<HostShader>>,
    linked: OnceLock<Result<Made>>,
}

/// Cache even a translator panic. Each pair decides separately whether the error is fatal.
fn cached<T>(slot: &OnceLock<Result<T>>, make: impl FnOnce() -> Result<T>) -> Result<&T> {
    slot.get_or_init(|| caught(make)).as_ref().map_err(Clone::clone)
}

impl PixelSlot {
    /// The mesh half depends only on the link key for this mesh. Link the pixel only if it needs a half.
    fn link(
        &self, by_key: &mut BTreeMap<u64, Result<Option<Made>>>, key: u64,
        make_mesh: impl FnOnce() -> Result<Option<Made>>, make_pixel: impl FnOnce() -> Result<Made>,
    ) -> Result<Option<&Made>> {
        match by_key.entry(key).or_insert_with(|| caught(make_mesh)) {
            Ok(Some(_)) => cached(&self.linked, make_pixel).map(Some),
            Ok(None) => Ok(None),
            Err(why) => Err(why.clone()),
        }
    }
}

/// The joined halves of the pairs (mesh program, pixel program) that need them. Some mesh programs hand on more than a mesh program may here;
/// by itself such a one hands on its position alone, and what is drawn with it has a depth and no color. Which of its values are needed depends
/// on the pixel program, so each half is made for the pair, as `crate::pipeline::host` does it when it makes a pipeline: the mesh half stands
/// under its program's hash changed by the pair's `link_key`, the pixel half under its own, both in the form [`Form::joined`]. They come without
/// binding data. Also says which pairs those are.
pub fn joined_halves(game: &BTreeMap<u64, &[u8]>, pairs: &BTreeSet<(u64, u64)>, required: &BTreeSet<(u64, u64, bool)>, threads: usize) -> Result<(Vec<Made>, BTreeSet<(u64, u64)>)> {
    use larp_shader::emit::{link_key, link_mesh, link_pixel, values_handed_on, with_direct_tables, with_postfx_strips};
    let as_is = |make: &dyn Fn() -> std::result::Result<Option<HostShader>, larp_shader::ShaderError>| {
        with_postfx_strips(Strips::default(), || with_direct_tables(false, make)).map_err(|e| e.to_string())
    };
    let half = |hash, stage, host: HostShader| Made {
        hash, stage, form: Form::joined(false).number(), mark: mark_of(&host), bindings: Vec::new(), code: host.dxil,
    };
    let mut by_mesh: BTreeMap<u64, Vec<u64>> = BTreeMap::new();
    let mut slots = BTreeMap::<_, PixelSlot>::new();
    for &(mesh, pixel) in pairs.iter().filter(|(mesh, pixel)| game.contains_key(mesh) && game.contains_key(pixel)) {
        by_mesh.entry(mesh).or_default().push(pixel);
        for quad in [false, true] {
            slots.entry((pixel, quad)).or_default();
        }
    }
    let by_mesh: Vec<(u64, Vec<u64>)> = by_mesh.into_iter().collect();
    let of_mesh = |(mesh, pixels): &(u64, Vec<u64>)| {
        let (mesh, original) = (*mesh, game[mesh]);
        let mut by_key = BTreeMap::new();
        let mut made = Vec::new();
        let mut failures = Vec::new();
        let (usual, _) = match caught(|| translated(original, false)) {
            Ok(pair) => pair,
            Err(why) => {
                if pixels.iter().any(|&pixel| [false, true].iter().any(|&quad| required.contains(&(mesh, pixel, quad)))) {
                    failures.push(format!("mesh {mesh:016x}: {why}"));
                } else {
                    eprintln!("skipping speculative mesh {mesh:016x}: {why}");
                }
                return (by_key, made, failures);
            }
        };
        if values_handed_on(&usual.dxil) >= values_handed_on(original) {
            return (by_key, made, failures);
        }
        for &pixel in pixels {
            for quad in [false, true] {
                let pair = caught(|| {
                    let slot = &slots[&(pixel, quad)];
                    let whole = cached(&slot.whole, || translated(game[&pixel], quad).map(|(host, _)| host))?;
                    let key = link_key(original, &whole.dxil).map_err(|e| e.to_string())?;
                    let make_mesh = || {
                        let Some(first) = as_is(&|| link_mesh(original, &usual.dxil, &whole.dxil, false))? else { return Ok(None) };
                        if !binds_alike(&first, &usual) {
                            return Err("a half binds otherwise than its program".to_owned());
                        }
                        Ok(Some(half(mesh ^ key, MESH, first)))
                    };
                    let make_pixel = || {
                        let linked = as_is(&|| link_pixel(game[&pixel], quad, false).map(Some))?.ok_or("no pixel half")?;
                        if !binds_alike(&linked, whole) {
                            return Err("a half binds otherwise than its program".to_owned());
                        }
                        Ok(half(pixel, if quad { QUAD } else { PIXEL }, linked))
                    };
                    Ok(slot.link(&mut by_key, key, make_mesh, make_pixel)?.map(|second| (key, second)))
                });
                match pair {
                    Ok(Some(halves)) => made.push(((mesh, pixel), halves)),
                    Ok(None) => {}
                    Err(why) => {
                        let reason = format!("{mesh:016x} with {pixel:016x}{}: not joined, {why}", if quad { ", quad" } else { "" });
                        if required.contains(&(mesh, pixel, quad)) {
                            failures.push(reason);
                        } else {
                            eprintln!("skipping speculative pair: {reason}");
                        }
                    }
                }
            }
        }
        (by_key, made, failures)
    };
    let cost = |(mesh, pixels): &(u64, Vec<u64>)| (pixels.len(), game[mesh].len());
    let (mut halves, mut needed) = (BTreeMap::new(), BTreeSet::new());
    let mut failures = Vec::new();
    for (mut by_key, made, errors) in on_threads(&by_mesh, threads, cost, of_mesh) {
        failures.extend(errors);
        for (pair, (key, second)) in made {
            needed.insert(pair);
            // Move the mesh half once, and only if at least one pixel linked successfully.
            if let Some(Ok(Some(first))) = by_key.remove(&key) {
                halves.entry((first.hash, first.stage)).or_insert(first);
            }
            halves.entry((second.hash, second.stage)).or_insert_with(|| second.clone());
        }
    }
    eprintln!("{} pairs need joined halves: {} halves", needed.len(), halves.len());
    if !failures.is_empty() {
        return Err(failures.join("\n"));
    }
    Ok((halves.into_values().collect(), needed))
}

/// The mesh and pixel programs that are drawn with each other in a list of pipelines as the port keeps it (`crates/hustler-pc`,
/// `render/created.rs`): `VICPSOS1`, then each pipeline behind its length (u32), first the number of its programs, for each the stage and the hash.
pub fn pairs(list: &[u8]) -> Result<BTreeSet<(u64, u64)>> {
    let mut rest = list.strip_prefix(b"VICPSOS1").ok_or("this is no list of pipelines")?;
    let mut all = BTreeSet::new();
    // (Its last pipeline may be cut off.)
    while let Some((len, behind)) = rest.split_first_chunk::<4>() {
        let Some((one, next)) = behind.split_at_checked(u32::from_le_bytes(*len) as usize) else { break };
        rest = next;
        let (&count, stages) = one.split_first().ok_or("an empty pipeline")?;
        let stages = stages.get(..usize::from(count) * 9).ok_or("a pipeline cut off among its programs")?;
        let (mut mesh, mut pixel) = (None, None);
        for stage in stages.chunks_exact(9) {
            let hash = u64::from_le_bytes(stage[1..].try_into().expect("nine bytes a stage"));
            match stage[0] {
                1 => pixel = Some(hash),
                7 => mesh = Some(hash),
                _ => {}
            }
        }
        all.extend(mesh.zip(pixel));
    }
    Ok(all)
}

mod writer;
use writer::Writer;

fn at<E: std::fmt::Display>(path: &Path) -> impl Fn(E) -> String + '_ {
    move |e| format!("{}: {e}", path.display())
}

/// Reads the list of a finished pack again.
fn has(path: &Path, count: usize) -> Result<()> {
    match Pack::open(path)? {
        Some(pack) if pack.len() == count => Ok(()),
        _ => Err(format!("{}: not what was written", path.display())),
    }
}

/// Writes `programs` as a pack.
pub fn write(to: &Path, mut programs: Vec<Made>) -> Result<()> {
    programs.sort_by_key(|p| (p.hash, p.stage, p.form));
    let mut pack = Writer::new(programs.len());
    for p in &programs {
        pack.add((p.hash, p.stage, p.form), p.mark, check_of(&p.code), p.bindings.len() as u32, p.code.len() as u32);
    }
    let mut bytes = pack.list;
    for p in &programs {
        bytes.extend_from_slice(&p.bindings);
        bytes.extend_from_slice(&p.code);
    }
    std::fs::write(to, bytes).map_err(at(to))?;
    has(to, programs.len())
}

/// Opens `path` as a pack and returns its program count if it exists and is structurally valid.
pub fn pack_len(path: &Path) -> Result<Option<usize>> {
    Ok(Pack::open(path).map_err(at(path))?.map(|pack| pack.len()))
}

/// Whether a `base` pack entry must be skipped given `exclude_hashes` and `exclude_pairs`.
/// Joined mesh halves are stored under `mesh_hash ^ link_key` (not raw `mesh_hash`), so any
/// non-empty `exclude_pairs` drops all joined-half entries (`form & 2 != 0`) from `base` and
/// lets freshly built halves in `inputs` replace them cleanly.
fn excluded_from_base(
    key: crate::native_pack::Key,
    exclude_hashes: &BTreeSet<u64>,
    drop_joined: bool,
) -> bool {
    exclude_hashes.contains(&key.0) || (drop_joined && (key.2.number() & 2) != 0)
}

/// Opens `path` as a pack and returns `(total_entries, kept_entries)` under the same exclusion
/// filter used by [`join_excluding`].
pub fn inspect_base(
    path: &Path,
    exclude_hashes: &BTreeSet<u64>,
    exclude_pairs: &BTreeSet<(u64, u64)>,
) -> Result<Option<(usize, usize)>> {
    let Some(pack) = Pack::open(path).map_err(at(path))? else {
        return Ok(None);
    };
    let drop_joined = !exclude_pairs.is_empty();
    let total = pack.len();
    let kept = pack
        .keys()
        .filter(|&key| !excluded_from_base(key, exclude_hashes, drop_joined))
        .count();
    Ok(Some((total, kept)))
}

/// One pack of several, and how many programs it has. A program that is in more than one is taken from the first. Each program's code is
/// compared with its check on the way.
pub fn join(to: &Path, from: &[PathBuf]) -> Result<usize> {
    join_excluding(to, from, None)
}

/// One pack of several, optionally reusing unchanged entries from `base`.
/// Entries from `inputs` are taken first (first-wins), then entries from `base` are copied
/// skipping any entry whose `hash` is in `exclude_hashes` and (when `exclude_pairs` is non-empty)
/// any joined-half entry (`form & 2 != 0`) so deleted replacements or removed pairs never leak.
pub fn join_excluding(
    out: &Path,
    inputs: &[PathBuf],
    base: Option<(&Path, &BTreeSet<u64>, &BTreeSet<(u64, u64)>)>,
) -> Result<usize> {
    let mut sources: Vec<(&Path, Pack)> = Vec::with_capacity(inputs.len() + usize::from(base.is_some()));
    for path in inputs {
        let pack = Pack::open(path)
            .map_err(at(path))?
            .ok_or_else(|| format!("{}: it is not there", path.display()))?;
        sources.push((path.as_path(), pack));
    }
    let mut all = BTreeMap::new();
    for (i, (_, pack)) in sources.iter().enumerate() {
        for key in pack.keys() {
            all.entry((key.0, key.1, key.2.number())).or_insert((i, key));
        }
    }
    if let Some((base_path, exclude_hashes, exclude_pairs)) = base {
        let base_pack = Pack::open(base_path)
            .map_err(at(base_path))?
            .ok_or_else(|| format!("{}: it is not there", base_path.display()))?;
        let base_idx = sources.len();
        let drop_joined = !exclude_pairs.is_empty();
        for key in base_pack.keys() {
            if excluded_from_base(key, exclude_hashes, drop_joined) {
                continue;
            }
            all.entry((key.0, key.1, key.2.number())).or_insert((base_idx, key));
        }
        sources.push((base_path, base_pack));
    }
    let mut list = Writer::new(all.len());
    for (&of, &(i, key)) in &all {
        let (mark, check, bindings, code) = sources[i].1.sizes(key).expect("its own key");
        list.add(of, mark, check, bindings, code);
    }
    let mut writer = std::io::BufWriter::with_capacity(1 << 20, std::fs::File::create(out).map_err(at(out))?);
    writer.write_all(&list.list).map_err(at(out))?;
    for &(i, key) in all.values() {
        writer.write_all(&sources[i].1.face(key).unwrap_or_default()).map_err(at(out))?;
        writer.write_all(&sources[i].1.code(key).map_err(at(sources[i].0))?).map_err(at(out))?;
    }
    writer.into_inner().map_err(|e| at(out)(e.into_error()))?.sync_all().map_err(at(out))?;
    has(out, all.len())?;
    Ok(all.len())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn made(hash: u64, stage: u8, bindings: &[u8], code: &[u8]) -> Made {
        Made { hash, stage, form: 0, mark: [stage; 16], bindings: bindings.to_vec(), code: code.to_vec() }
    }

    #[test]
    fn longest_jobs_start_first_and_each_result_keeps_its_place() {
        let jobs = [(5, (1, 90)), (3, (2, 10)), (2, (2, 50)), (1, (2, 10))];
        for threads in [0, 1, 4] {
            let visits = Mutex::new(Vec::new());
            let results = on_threads(&jobs, threads, |&(_, cost)| cost, |&(hash, _)| {
                visits.lock().unwrap().push(hash);
                hash
            });
            assert_eq!(results, [5, 3, 2, 1]);
            let mut visits = visits.into_inner().unwrap();
            if threads <= 1 {
                assert_eq!(visits, [2, 1, 3, 5]);
            }
            visits.sort_unstable();
            assert_eq!(visits, [1, 2, 3, 5]);
        }
    }

    #[test]
    fn pixel_variants_share_successes_errors_and_panics_across_meshes() {
        let slots: BTreeMap<_, _> = [(7, false), (7, true), (8, false), (8, true), (9, false)]
            .map(|key| (key, PixelSlot::default())).into();
        let calls = [const { AtomicUsize::new(0) }; 4];
        let meshes = [(1, ()), (2, ()), (3, ()), (4, ())];
        let ready = std::sync::Barrier::new(meshes.len());
        let results = on_threads(&meshes, meshes.len(), |_| 0, |_| {
            ready.wait();
            let pixel = cached(&slots[&(7, false)].linked, || {
                calls[0].fetch_add(1, Relaxed);
                Ok(made(7, PIXEL, b"", b"DXBC pixel"))
            });
            let quad = cached(&slots[&(7, true)].linked, || {
                calls[1].fetch_add(1, Relaxed);
                Err("no pixel half".to_owned())
            });
            let failed = cached(&slots[&(8, false)].whole, || {
                calls[2].fetch_add(1, Relaxed);
                Err("bad container".to_owned())
            });
            let panicked = cached(&slots[&(8, true)].whole, || {
                calls[3].fetch_add(1, Relaxed);
                panic!("translator panic")
            });
            (pixel.map(|p| p.code.as_slice()), quad.map(|_| ()), failed.map(|_| ()), panicked.map(|_| ()))
        });
        for (pixel, quad, failed, panicked) in results {
            assert_eq!(pixel, Ok(&b"DXBC pixel"[..]));
            assert_eq!(quad, Err("no pixel half".to_owned()));
            assert_eq!(failed, Err("bad container".to_owned()));
            assert_eq!(panicked, Err("the translator gave up".to_owned()));
        }
        assert_eq!(calls.map(AtomicUsize::into_inner), [1; 4]);
        assert!(slots[&(8, false)].linked.get().is_none());
        assert!(slots[&(9, false)].whole.get().is_none());
        assert!(slots[&(9, false)].linked.get().is_none());
    }

    #[test]
    fn pixels_share_mesh_results_only_within_one_mesh_and_link_key() {
        for mesh in [10, 20] {
            let mut by_key = BTreeMap::new();
            let mut calls = [0; 4];
            for pixel in [7, 8] {
                for (key, call) in calls.iter_mut().enumerate() {
                    let slot = PixelSlot::default();
                    let key = key as u64;
                    let result = slot.link(&mut by_key, key, || {
                        *call += 1;
                        match key {
                            0 => Ok(Some(made(mesh ^ key, MESH, b"", b"mesh"))),
                            1 => Ok(None),
                            2 => Err("mesh failed".to_owned()),
                            _ => panic!("mesh panic"),
                        }
                    }, || Ok(made(pixel, PIXEL, b"", b"pixel")));
                    let expected = match key {
                        0 => Ok(Some(pixel)),
                        1 => Ok(None),
                        2 => Err("mesh failed".to_owned()),
                        _ => Err("the translator gave up".to_owned()),
                    };
                    assert_eq!(result.map(|half| half.map(|p| p.hash)), expected);
                    assert_eq!(slot.linked.get().is_some(), key == 0);
                }
            }
            assert_eq!(calls, [1; 4]);
            assert!(matches!(&by_key[&0], Ok(Some(first)) if first.hash == mesh));
        }
    }

    #[test]
    fn only_required_mesh_failures_are_returned_in_hash_order() {
        let game = BTreeMap::from([(1, &b"x"[..]), (2, b"xx"), (3, b"xxx"), (7, b"p"), (8, b"q")]);
        let pairs = BTreeSet::from([(1, 7), (2, 7), (3, 7), (3, 8), (4, 7)]);
        let required = BTreeSet::from([(1, 7, true), (3, 8, false), (4, 7, false)]);
        let why = |mesh| translated(game[&mesh], false).unwrap_err();
        let expected = format!("mesh 0000000000000001: {}\nmesh 0000000000000003: {}", why(1), why(3));
        for threads in [1, 4] {
            assert_eq!(joined_halves(&game, &pairs, &required, threads).err(), Some(expected.clone()));
            let (made, needed) = joined_halves(&game, &pairs, &BTreeSet::new(), threads).unwrap();
            assert!(made.is_empty() && needed.is_empty());
        }
    }

    #[test]
    fn packs_are_joined_and_the_first_counts() {
        let folder = std::env::temp_dir().join(format!("packmake-{}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let [a, b, c] = ["a", "b", "c"].map(|n| folder.join(n));
        write(&a, vec![made(9, 2, b"nine", b"DXBC nine"), made(3, 3, b"", b"DXBC three")]).unwrap();
        write(&b, vec![made(9, 2, b"else", b"DXBC another"), made(9, 0, b"quad", b"DXBC quad")]).unwrap();
        assert_eq!(join(&c, &[a.clone(), b.clone()]), Ok(3));
        let pack = Pack::open(&c).unwrap().unwrap();
        assert_eq!(pack.code((9, 2, plain())).unwrap(), b"DXBC nine");
        assert_eq!(pack.face((9, 2, plain())).unwrap(), b"nine");
        assert_eq!(pack.code((9, 0, plain())).unwrap(), b"DXBC quad");
        assert_eq!(pack.code((3, 3, plain())).unwrap(), b"DXBC three");
        drop(pack);
        // A part whose code is not what its list says is not taken.
        let mut bytes = std::fs::read(&a).unwrap();
        *bytes.last_mut().unwrap() ^= 1;
        std::fs::write(&a, bytes).unwrap();
        assert!(join(&c, &[a, b]).is_err());
        std::fs::remove_dir_all(&folder).unwrap();
    }

    #[test]
    fn the_pairs_of_a_list_are_those_with_a_mesh_and_a_pixel_program() {
        let pipeline = |stages: &[(u8, u64)]| {
            let mut one = vec![stages.len() as u8];
            stages.iter().for_each(|(stage, hash)| {
                one.push(*stage);
                one.extend(hash.to_le_bytes());
            });
            one.extend(b"the rest");
            [&(one.len() as u32).to_le_bytes()[..], &one].concat()
        };
        let list = [&b"VICPSOS1"[..], &pipeline(&[(7, 1), (1, 2)]), &pipeline(&[(0, 3), (1, 4)]), &pipeline(&[(7, 5)]), &pipeline(&[(7, 8), (1, 9)])].concat();
        assert_eq!(pairs(&list), Ok(BTreeSet::from([(1, 2), (8, 9)])));
        assert_eq!(pairs(&list[..list.len() - 3]), Ok(BTreeSet::from([(1, 2)])));
        assert!(pairs(b"something else").is_err());
    }

    #[test]
    fn join_excluding_matches_clean_join_bit_for_bit_across_add_edit_delete_and_half_removal() {
        let stamp = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let folder = std::env::temp_dir().join(format!("packmake-excl-{}-{stamp}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();

        let joined_form = Form::joined(false).number();
        let entry = |hash: u64, stage: u8, form: u8, bindings: &[u8], code: &[u8]| Made {
            hash,
            stage,
            form,
            mark: [stage ^ form; 16],
            bindings: bindings.to_vec(),
            code: code.to_vec(),
        };

        // Initial base pack:
        // - compute 0x10 (unchanged)
        // - pixel 0x20 + quad 0x20 (will be edited)
        // - compute 0x30 (will be deleted, e.g. deleted .interface replacement)
        // - mesh 0x40 + pixel 0x50 + joined pair (0x40 ^ 0xdead, 0x50) (kept pair)
        // - mesh 0x60 + pixel 0x70 + joined pair (0x60 ^ 0xbeef, 0x70) (pair will be removed)
        let base_entries = vec![
            entry(0x10, 3, 0, b"b10", b"DXBC c10"),
            entry(0x20, PIXEL, 0, b"b20-old", b"DXBC p20-old"),
            entry(0x20, QUAD, 0, b"q20-old", b"DXBC q20-old"),
            entry(0x30, 3, 0, b"b30-del", b"DXBC c30-deleted"),
            entry(0x40, MESH, 0, b"b40", b"DXBC m40"),
            entry(0x50, PIXEL, 0, b"b50", b"DXBC p50"),
            entry(0x40 ^ 0xdead, MESH, joined_form, b"", b"DXBC m40-half"),
            entry(0x50, PIXEL, joined_form, b"", b"DXBC p50-half"),
            entry(0x60, MESH, 0, b"b60", b"DXBC m60"),
            entry(0x70, PIXEL, 0, b"b70", b"DXBC p70"),
            entry(0x60 ^ 0xbeef, MESH, joined_form, b"", b"DXBC m60-half-removed"),
            entry(0x70, PIXEL, joined_form, b"", b"DXBC p70-half-removed"),
        ];
        let base_pack = folder.join("base.pack");
        write(&base_pack, base_entries).unwrap();
        assert_eq!(pack_len(&base_pack), Ok(Some(12)));

        // Delta inputs:
        // - edited pixel 0x20 (+ quad)
        // - added compute 0x80
        // - deleted 0x30 is ABSENT from delta_programs (must NOT leak from base!)
        // - fresh halves.pack with ONLY kept pair (0x40, 0x50) and newly added pair (0x40, 0x70)
        let delta_programs = folder.join("delta.pack");
        write(&delta_programs, vec![
            entry(0x20, PIXEL, 0, b"b20-new", b"DXBC p20-new"),
            entry(0x20, QUAD, 0, b"q20-new", b"DXBC q20-new"),
            entry(0x80, 3, 0, b"b80-add", b"DXBC c80-added"),
        ]).unwrap();
        let fresh_halves = folder.join("halves.pack");
        write(&fresh_halves, vec![
            entry(0x40 ^ 0xdead, MESH, joined_form, b"", b"DXBC m40-half"),
            entry(0x50, PIXEL, joined_form, b"", b"DXBC p50-half"),
            entry(0x40 ^ 0xcafe, MESH, joined_form, b"", b"DXBC m40-half-p70"),
            entry(0x70, PIXEL, joined_form, b"", b"DXBC p70-half-new"),
        ]).unwrap();

        let exclude_hashes = BTreeSet::from([0x20, 0x30, 0x80]);
        let exclude_pairs = BTreeSet::from([(0x60, 0x70)]);

        // Inspect base counts: 12 total, excluding 0x20(2) + 0x30(1) + all 4 joined halves = 5 kept.
        assert_eq!(inspect_base(&base_pack, &exclude_hashes, &exclude_pairs), Ok(Some((12, 5))));

        let incremental_out = folder.join("incremental.pack");
        let inc_count = join_excluding(
            &incremental_out,
            &[fresh_halves.clone(), delta_programs.clone()],
            Some((&base_pack, &exclude_hashes, &exclude_pairs)),
        ).unwrap();

        // Build exact clean reference pack from scratch using `join`.
        let clean_all = folder.join("clean_all.pack");
        write(&clean_all, vec![
            entry(0x10, 3, 0, b"b10", b"DXBC c10"),
            entry(0x20, PIXEL, 0, b"b20-new", b"DXBC p20-new"),
            entry(0x20, QUAD, 0, b"q20-new", b"DXBC q20-new"),
            entry(0x40, MESH, 0, b"b40", b"DXBC m40"),
            entry(0x50, PIXEL, 0, b"b50", b"DXBC p50"),
            entry(0x60, MESH, 0, b"b60", b"DXBC m60"),
            entry(0x70, PIXEL, 0, b"b70", b"DXBC p70"),
            entry(0x80, 3, 0, b"b80-add", b"DXBC c80-added"),
        ]).unwrap();
        let clean_out = folder.join("clean.pack");
        let clean_count = join(&clean_out, &[fresh_halves, clean_all]).unwrap();

        assert_eq!(inc_count, clean_count);
        assert_eq!(inc_count, 12);
        // Bit-for-bit parity!
        assert_eq!(
            std::fs::read(&incremental_out).unwrap(),
            std::fs::read(&clean_out).unwrap(),
        );

        // Verify deleted entry and removed mesh half are truly absent.
        let pack = Pack::open(&incremental_out).unwrap().unwrap();
        assert!(pack.code((0x30, 3, plain())).is_err());
        assert!(pack.code((0x60 ^ 0xbeef, MESH, Form::joined(false))).is_err());
        assert_eq!(pack.code((0x20, PIXEL, plain())).unwrap(), b"DXBC p20-new");
        assert_eq!(pack.code((0x80, 3, plain())).unwrap(), b"DXBC c80-added");
        assert_eq!(pack.code((0x40 ^ 0xcafe, MESH, Form::joined(false))).unwrap(), b"DXBC m40-half-p70");
        drop(pack);

        // When exclude_pairs is EMPTY, unchanged joined halves in base are preserved.
        let keep_halves_out = folder.join("keep_halves.pack");
        let kept_count = join_excluding(
            &keep_halves_out,
            &[delta_programs],
            Some((&base_pack, &BTreeSet::from([0x20, 0x30]), &BTreeSet::new())),
        ).unwrap();
        assert_eq!(kept_count, 12);
        let kept_pack = Pack::open(&keep_halves_out).unwrap().unwrap();
        assert_eq!(kept_pack.code((0x60 ^ 0xbeef, MESH, Form::joined(false))).unwrap(), b"DXBC m60-half-removed");
        assert!(kept_pack.code((0x30, 3, plain())).is_err());
        drop(kept_pack);

        std::fs::remove_dir_all(&folder).unwrap();
    }

    #[test]
    fn sun_tiles_and_rules_digests_helpers_return_expected_entries() {
        let tiles = sun_tiles();
        assert_eq!(tiles.len(), SUN_TILES.len());
        assert!(tiles.contains(&0x2f03_a2df_1050_3cef));
        assert!(tiles.contains(&0x9991_e29f_eaa2_6e3e));

        // Invalid/unruled containers produce no rules entries.
        let empty = rules_digests(&BTreeMap::new(), 1);
        assert!(empty.is_empty());
        let dummy = BTreeMap::from([(1u64, &b"not-a-dxbc-container"[..])]);
        assert!(rules_digests(&dummy, 2).is_empty());
    }
}
