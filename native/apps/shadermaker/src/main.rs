// VODKA Continued, 2026-12-28. Adapt Sinkleberg's launcher and tool fixes from #442 (10467411).
// VODKA Continued, 2026-12-27. Native rendering and settings integration for PR #340. See native/NOTICE.md for credits.
//! Makes `render.pack`, the PC programs the game is drawn with, on the player's own PC and from the player's own copy of the game: nothing
//! made from the game has to come with the port. `MAKE.cmd` starts it (docs/PC_RENDER.md, "A pack from your own game").
//!
//! `make` finds the console's programs in the game's files, cuts them into parts and starts itself again as `work`, which translates them,
//! a file a part. A part that is finished stays finished: whoever closes the window goes on where they were. If `work` dies (a driver or
//! a compiler can take the process with it), its part is made again one program at a time. A repeated failure stops preparation.

mod candidates;
#[allow(dead_code)]
#[path = "../../../crates/hustler-pc/src/render/fast.rs"]
mod fast;
#[allow(dead_code)]
#[path = "../../../crates/hustler-pc/src/render/stage.rs"]
mod desc;
#[allow(dead_code)]
#[path = "../../../crates/hustler-pc/src/render/required.rs"]
mod required;
mod fetch;
mod meta;

use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode};
use std::sync::atomic::{AtomicUsize, Ordering::Relaxed};
use std::time::Instant;

use larp_gpu::packmake;
use meta::PackMeta;

const HELP: &str = "\
shadermaker: makes render.pack from your own copy of the game

  shadermaker make <folder of the game> <new render.pack> [<option> ...]
  shadermaker fetch <bin folder> direct3d | nvidia | amd | intel
                       downloads and verifies pinned files from the vendors

  --work <folder>      where it keeps the finished parts until the pack is there (beside the pack)
  --cache <folder>     the port's cache folder: what the game was seen to draw with there is used too
  --base-pack <file>   an earlier render.pack to reuse unchanged programs from
  --threads <n>        how many programs at a time (half of what the processor has)

A second call with the same game does only what is new.";

/// The files of the game that have programs in them.
const FILES: [&str; 2] = ["shaders.rpf", "game_scarlett_master.exe"];
/// Programs of a part.
const PART: usize = 256;
/// Pairs of a mesh and a pixel program that are drawn together and need joined halves, by their hashes: the game's files do not say which
/// programs belong together. What this PC's own list of pipelines has comes on top.
const PAIRS: &str = include_str!("pairs.txt");
/// What the programs are translated with (the settings of the port's renderer).
/// `LARP_MESH_LS32=auto` folds compact (<= 8 KiB) safe mesh shaders to [32, 1, 1] while keeping
/// heavy (> 8 KiB) G-Buffer / foliage meshes at [128, 1, 1] for SM warp latency hiding
/// (use `"all"` only for explicit A/B sweeps).
const SETTINGS: [(&str, &str); 5] = [
    ("LARP_FP16_FULL", "1"),
    ("LARP_HEAP_AT_ROOT", "words"),
    ("LARP_MESH_EXACT", "0"),
    ("LARP_MESH_LS32", "auto"),
    ("LARP_PINGPONG_EXCHANGE", "0"),
];
/// How Windows ends a program whose window is closed or that is stopped with Ctrl+C.
const STOPPED: i32 = 0xC000_013A_u32 as i32;

type Result<T> = std::result::Result<T, String>;
type Pairs = BTreeSet<(u64, u64)>;

#[path = "../../runner_hint.rs"]
mod runner_hint;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if let Some(message) = runner_hint::explain_wrong_program(env!("CARGO_BIN_NAME"), &args) {
        eprintln!("{message}");
        return ExitCode::FAILURE;
    }
    let done = match args.first().map(String::as_str) {
        Some("settings") => Job::of(&args[1..]).and_then(|job| {
            println!("{}", asked_settings(&job)?);
            Ok(())
        }),
        Some("make") => Job::of(&args[1..]).and_then(|job| make(&job)),
        Some("work") => Job::of(&args[1..]).and_then(|job| work(&job)),
        Some("pairs") => Job::of(&args[1..]).and_then(|job| say_pairs(&job)),
        Some("stage") if args.len() == 4 => fetch::stage(Path::new(&args[1]), Path::new(&args[2]), &args[3]),
        Some("fetch") if args.len() > 2 => args[2..].iter().try_for_each(|name| fetch::fetch(Path::new(&args[1]), name)),
        // (By its end, for MAKE.cmd to ask before it fetches: 0 is there, 1 is not.)
        Some("has") if args.len() == 3 => {
            return match fetch::there(Path::new(&args[1]), &args[2]) {
                Ok(true) => ExitCode::SUCCESS,
                _ => ExitCode::FAILURE,
            };
        }
        None | Some("help" | "-h" | "--help" | "/?") => {
            println!("{HELP}");
            Ok(())
        }
        _ => Err(format!("I do not understand that.\n\n{HELP}")),
    };
    match done {
        Ok(()) => ExitCode::SUCCESS,
        Err(why) => {
            eprintln!("\n{why}");
            ExitCode::FAILURE
        }
    }
}

struct Job {
    game: PathBuf,
    pack: PathBuf,
    work: PathBuf,
    cache: Option<PathBuf>,
    base_pack: Option<PathBuf>,
    threads: usize,
}

impl Job {
    fn of(args: &[String]) -> Result<Job> {
        let [game, pack, options @ ..] = args else { return Err(HELP.to_owned()) };
        let pack = PathBuf::from(pack);
        let half = std::thread::available_parallelism().map_or(1, |n| n.get().div_ceil(2));
        let mut job = Job {
            game: game.into(),
            work: pack.with_extension("making"),
            pack,
            cache: None,
            base_pack: None,
            threads: half,
        };
        for option in options.chunks(2) {
            match option {
                [name, value] if name == "--work" => job.work = value.into(),
                [name, value] if name == "--cache" => job.cache = Some(value.into()),
                [name, value] if name == "--base-pack" => job.base_pack = Some(value.into()),
                [name, value] if name == "--threads" => job.threads = value.parse().ok().filter(|n| (1..=256).contains(n)).ok_or("--threads: a number from 1 to 256")?,
                _ => return Err(format!("I do not understand {}.\n\n{HELP}", option.join(" "))),
            }
        }
        Ok(job)
    }

    /// The note beside the pack that says what it was made of.
    fn note(&self) -> PathBuf {
        self.pack.with_extension("pack.txt")
    }

    /// A file of what this PC's own runs brought up.
    fn seen(&self, name: &str) -> Option<Vec<u8>> {
        std::fs::read(self.cache.as_ref()?.join("pipelines").join("pc").join(name)).ok()
    }
}

fn at<E: std::fmt::Display>(path: &Path) -> impl FnOnce(E) -> String + '_ {
    move |e| format!("{}: {e}", path.display())
}

/// The console's programs in `data`, as they lie there or packed as the engine's shader files have them.
fn programs_in(data: &[u8], into: &mut BTreeMap<u64, Vec<u8>>) {
    let mut add = |one: &[u8]| {
        if one.len() > 100 && one.starts_with(b"DXBC") {
            let hash = u64::from_be_bytes(blake3::hash(one).as_bytes()[..8].try_into().expect("eight of 32 bytes"));
            into.entry(hash).or_insert_with(|| one.to_vec());
        }
    };
    for record in larp_game::sgd5::records(data) {
        if let Some(one) = record.unpack() {
            add(&one);
        }
    }
    for at in memchr::memmem::find_iter(data, b"DXBC") {
        let size = data.get(at + 24..at + 28).map_or(0, |b| u32::from_le_bytes([b[0], b[1], b[2], b[3]]) as usize);
        if let Some(one) = data.get(at..at.saturating_add(size)) {
            add(one);
        }
    }
}

fn programs(job: &Job) -> Result<BTreeMap<u64, Vec<u8>>> {
    let mut all = BTreeMap::new();
    for name in FILES {
        let file = job.game.join(name);
        let before = all.len();
        programs_in(&std::fs::read(&file).map_err(at(&file))?, &mut all);
        if all.len() == before {
            return Err(format!("{}: there are no graphics programs in it. Is this the Xbox Series version of the game, and whole?", file.display()));
        }
    }
    if let Some(data) = job.seen("programs-wanted.bin") {
        programs_in(&data, &mut all);
    }
    Ok(all)
}

/// Speculative pipeline creation is useful for discovery only. A failed join
/// is fatal for a known pair or an actual draw with that pixel variant.
fn requirements(job: &Job) -> Result<candidates::Required> {
    let history = match &job.cache {
        None => Vec::new(),
        Some(root) => {
            let path = root.join("pipelines/pc").join(required::FILE);
            match std::fs::read(&path) {
                Ok(bytes) => bytes,
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => Vec::new(),
                Err(e) => return Err(at(&path)(e)),
            }
        }
    };
    candidates::required(PAIRS, &history)
}

fn pairs(job: &Job, all: &BTreeMap<u64, Vec<u8>>, required: &candidates::Required) -> Pairs {
    let mut pairs: Pairs = required.iter().map(|&(mesh, pixel, _)| (mesh, pixel)).collect();
    if let Some(list) = job.seen("created.bin") {
        match packmake::pairs(&list) {
            Ok(more) => pairs.extend(more),
            Err(why) => println!("Ignoring unavailable pipeline discovery data: {why}"),
        }
    }
    pairs.retain(|(mesh, pixel)| all.contains_key(mesh) && all.contains_key(pixel));
    pairs
}

/// The parts: what they are called, and the programs of each.
fn parts(all: &BTreeMap<u64, Vec<u8>>) -> Vec<(String, Vec<(u64, &[u8])>)> {
    let all: Vec<(u64, &[u8])> = all.iter().map(|(&hash, one)| (hash, &one[..])).collect();
    all.chunks(PART).enumerate().map(|(i, part)| (format!("{i:03}"), part.to_vec())).collect()
}

fn text_of(file: &Path) -> String {
    std::fs::read_to_string(file).unwrap_or_default()
}

fn temp_new(file: &Path) -> PathBuf {
    let mut os = file.as_os_str().to_os_string();
    os.push(".new");
    PathBuf::from(os)
}

/// Puts a finished file in its place, so that one with this name is always whole.
fn put(file: &Path, write: impl FnOnce(&Path) -> Result<()>) -> Result<()> {
    let new = temp_new(file);
    write(&new)?;
    std::fs::rename(&new, file).map_err(at(file))
}

fn put_synced(file: &Path, bytes: &[u8]) -> Result<()> {
    put(file, |new| {
        let mut out = std::fs::File::create(new).map_err(at(new))?;
        out.write_all(bytes).map_err(at(new))?;
        out.sync_all().map_err(at(new))
    })
}

fn same_file_path(a: &Path, b: &Path) -> bool {
    a == b || a.canonicalize().ok().zip(b.canonicalize().ok()).is_some_and(|(ca, cb)| ca == cb)
}

fn copy_or_hardlink_pack(base: &Path, out: &Path) -> Result<()> {
    if same_file_path(base, out) {
        return Ok(());
    }
    let new = temp_new(out);
    let _ = std::fs::remove_file(&new);
    if std::fs::hard_link(base, &new).is_err() {
        std::fs::copy(base, &new).map_err(at(&new))?;
        std::fs::File::options()
            .write(true)
            .open(&new)
            .and_then(|f| f.sync_all())
            .map_err(at(&new))?;
    }
    std::fs::rename(&new, out).map_err(at(out))
}

struct Probe {
    settings: String,
    core_settings: String,
    replacements: BTreeMap<(u64, u8), [u8; 16]>,
    rules: BTreeMap<u64, [u8; 8]>,
}

fn backup_unknown_pack(job: &Job, made: bool, known: &str) -> Result<()> {
    if made && known.is_empty() {
        // (One that this program did not make: somebody may want it back.)
        let before = job.pack.with_extension("pack.before");
        if !before.exists() {
            std::fs::rename(&job.pack, &before).map_err(at(&job.pack))?;
            println!("The pack that was here is now {}.", before.display());
        }
    }
    Ok(())
}

/// Attempts an incremental rebuild reusing unchanged programs from `base`.
/// Returns `Ok(true)` if `job.pack` (plus `.txt` and `.meta`) was written, or
/// `Ok(false)` on any metadata/base mismatch or base payload corruption so the
/// caller falls back cleanly to a full rebuild.
fn try_incremental(
    job: &Job,
    base: &Path,
    of: &str,
    note: &str,
    made: bool,
    known: &str,
    current_meta: &mut PackMeta,
) -> Result<bool> {
    let base_meta_path = meta::meta_path(base);
    let base_meta = match PackMeta::load(&base_meta_path) {
        Ok(m) => m,
        Err(why) => {
            println!("  Base pack metadata unavailable ({why}); performing full build.");
            return Ok(false);
        }
    };
    if base_meta.core_settings != current_meta.core_settings {
        println!("  Core translator settings changed; performing full build.");
        return Ok(false);
    }

    let diff = PackMeta::diff(&base_meta, current_meta);
    let (base_len, reusable_len) =
        match packmake::inspect_base(base, &diff.dirty_hashes, &diff.invalidated_pairs) {
            Ok(Some(counts)) if counts.0 == base_meta.pack_len => counts,
            Ok(Some((actual, _))) => {
                println!(
                    "  Base pack count mismatch (expected {}, found {actual}); performing full build.",
                    base_meta.pack_len
                );
                return Ok(false);
            }
            Ok(None) => {
                println!("  Base pack missing; performing full build.");
                return Ok(false);
            }
            Err(why) => {
                println!("  Base pack unreadable ({why}); performing full build.");
                return Ok(false);
            }
        };

    if diff.dirty_hashes.is_empty() && diff.changed_pairs == 0 {
        println!(
            "  incremental pack: 0 changed shaders, 0 changed pairs, reusing {base_len} unchanged programs"
        );
        if !same_file_path(base, &job.pack) {
            backup_unknown_pack(job, made, known)?;
        }
        if let Err(why) = copy_or_hardlink_pack(base, &job.pack) {
            println!("  Could not copy base pack ({why}); performing full build.");
            return Ok(false);
        }
        match packmake::pack_len(&job.pack) {
            Ok(Some(len)) if len == base_len => {}
            _ => {
                println!("  Copied base pack failed verification; performing full build.");
                return Ok(false);
            }
        }
        current_meta.pack_len = base_len;
        put_synced(&meta::meta_path(&job.pack), current_meta.encode().as_bytes())?;
        put_synced(&job.note(), note.as_bytes())?;
        println!("Done: {base_len} PC programs in {}", job.pack.display());
        return Ok(true);
    }

    println!(
        "  incremental pack: {} changed shaders, {} changed pairs, reusing {reusable_len} unchanged programs",
        diff.dirty_hashes.len(),
        diff.changed_pairs
    );

    let to_translate: Vec<u64> = diff
        .dirty_hashes
        .iter()
        .copied()
        .filter(|h| current_meta.programs.contains(h))
        .collect();
    let delta_pairs_text = diff
        .pairs_to_build
        .iter()
        .map(|(mesh, pixel)| format!("{mesh:016x} {pixel:016x}\n"))
        .collect::<String>();

    let mut work_key = blake3::Hasher::new();
    work_key.update(b"delta\0");
    work_key.update(of.as_bytes());
    work_key.update(b"\0");
    for &h in &to_translate {
        work_key.update(&h.to_le_bytes());
    }
    work_key.update(b"\0");
    work_key.update(delta_pairs_text.as_bytes());
    let work = job.work.join(&work_key.finalize().to_hex()[..16]);
    std::fs::create_dir_all(&work).map_err(at(&work))?;
    std::fs::write(work.join("pairs"), &delta_pairs_text).map_err(at(&work))?;
    let _ = std::fs::remove_file(work.join("halves.pack"));
    let _ = std::fs::remove_file(work.join("halves.trying"));

    let mut wanted = Vec::new();
    for (i, chunk) in to_translate.chunks(PART).enumerate() {
        let name = format!("delta-{i:03}");
        let hashes = chunk.iter().map(|h| format!("{h:016x}\n")).collect::<String>();
        std::fs::write(work.join(format!("{name}.hashes")), hashes).map_err(at(&work))?;
        let _ = std::fs::remove_file(work.join(format!("{name}.trying")));
        wanted.push(name);
    }
    std::fs::write(work.join("parts"), wanted.join("\n")).map_err(at(&work))?;

    if !wanted.is_empty() || !diff.pairs_to_build.is_empty() {
        let ready = wanted
            .iter()
            .filter(|name| work.join(format!("{name}.pack")).exists())
            .count();
        if ready > 0 {
            println!("  {ready} of {} delta parts are there from before.", wanted.len());
        }
        run(job, &work)?;
    }

    if !same_file_path(base, &job.pack) {
        backup_unknown_pack(job, made, known)?;
    }
    println!("Putting the pack together...");
    let mut files = Vec::new();
    if !diff.pairs_to_build.is_empty() {
        files.push(work.join("halves.pack"));
    }
    files.extend(wanted.iter().map(|name| work.join(format!("{name}.pack"))));

    let mut count = 0;
    let merge = put(&job.pack, |new| {
        packmake::join_excluding(
            new,
            &files,
            Some((base, &diff.dirty_hashes, &diff.invalidated_pairs)),
        )
        .map(|n| count = n)
    });
    if let Err(why) = merge {
        let _ = std::fs::remove_file(temp_new(&job.pack));
        let _ = std::fs::remove_dir_all(&work);
        println!("  Incremental merge failed ({why}); falling back to full build.");
        return Ok(false);
    }

    current_meta.pack_len = count;
    put_synced(&meta::meta_path(&job.pack), current_meta.encode().as_bytes())?;
    put_synced(&job.note(), note.as_bytes())?;
    let log = job.pack.with_extension("pack.log");
    let _ = append(&log, &text_of(&work.join("log.txt")));
    let _ = std::fs::remove_dir_all(&work);
    let _ = std::fs::remove_dir(&job.work);
    println!("Done: {count} PC programs in {}", job.pack.display());
    Ok(true)
}

fn make(job: &Job) -> Result<()> {
    println!("Looking for the graphics programs in your copy of the game...");
    let all = programs(job)?;
    let required = requirements(job)?;
    let pairs = pairs(job, &all, &required);
    println!("  {} programs found.", all.len());
    // The same programs, made in the same way by the same translator, give the same pack.
    let probe = asked_probe(job)?;
    let settings = &probe.settings;
    let mut digest = blake3::Hasher::new();
    all.keys().for_each(|hash| {
        digest.update(&hash.to_le_bytes());
    });
    for &(mesh, pixel, quad) in &required {
        digest.update(&mesh.to_le_bytes()).update(&pixel.to_le_bytes()).update(&[u8::from(quad)]);
    }
    let of = format!("vodka-native-v2 {} {settings}", &digest.finalize().to_hex()[..16]);
    let with = pairs.iter().map(|(mesh, pixel)| format!("{mesh:016x} {pixel:016x}\n")).collect::<String>();
    let note = format!("{of}\n{with}");
    let mut current_meta = PackMeta {
        core_settings: probe.core_settings,
        pack_len: 0,
        sun_tiles: packmake::sun_tiles(),
        replacements: probe.replacements,
        rules: probe.rules,
        pairs: PackMeta::pairs_with_flags(&pairs, &required),
        programs: all.keys().copied().collect(),
    };
    let program_count = all.len();
    drop(all);

    let (known, made) = (text_of(&job.note()), job.pack.exists());
    if made && known == note {
        if !meta::meta_path(&job.pack).exists()
            && let Ok(Some(len)) = packmake::pack_len(&job.pack)
        {
            current_meta.pack_len = len;
            let _ = put_synced(&meta::meta_path(&job.pack), current_meta.encode().as_bytes());
        }
        println!("  The pack is there already and nothing is new.");
        return Ok(());
    }

    if let Some(base) = job.base_pack.as_deref()
        && try_incremental(job, base, &of, &note, made, &known, &mut current_meta)?
    {
        return Ok(());
    }

    let same = made && known.lines().next() == Some(&of[..]);
    let work = job.work.join(&blake3::hash(of.as_bytes()).to_hex()[..16]);
    std::fs::create_dir_all(&work).map_err(at(&work))?;
    std::fs::write(work.join("pairs"), &with).map_err(at(&work))?;
    // The joined halves depend on the pairs, all else on `of`; a pack that has all else is only added to.
    let _ = std::fs::remove_file(work.join("halves.pack"));
    let wanted: Vec<String> = if same {
        Vec::new()
    } else {
        (0..program_count.div_ceil(PART)).map(|i| format!("{i:03}")).collect()
    };
    std::fs::write(work.join("parts"), wanted.join("\n")).map_err(at(&work))?;
    for name in &wanted {
        let _ = std::fs::remove_file(work.join(format!("{name}.trying")));
    }
    let _ = std::fs::remove_file(work.join("halves.trying"));
    let total = wanted.len();
    let ready = wanted.iter().filter(|name| work.join(format!("{name}.pack")).exists()).count();
    if ready > 0 {
        println!("  {ready} of {total} parts are there from before.");
    }
    run(job, &work)?;

    backup_unknown_pack(job, made, &known)?;
    println!("Putting the pack together...");
    let mut files = vec![work.join("halves.pack")];
    files.extend(wanted.iter().map(|name| work.join(format!("{name}.pack"))));
    if same {
        files.push(job.pack.clone());
    }
    let mut count = 0;
    put(&job.pack, |new| packmake::join(new, &files).map(|n| count = n))?;
    current_meta.pack_len = count;
    put_synced(&meta::meta_path(&job.pack), current_meta.encode().as_bytes())?;
    put_synced(&job.note(), note.as_bytes())?;
    let log = job.pack.with_extension("pack.log");
    let _ = append(&log, &text_of(&work.join("log.txt")));
    let _ = std::fs::remove_dir_all(&work);
    // (Only if nothing else is in it.)
    let _ = std::fs::remove_dir(&job.work);
    println!("Done: {count} PC programs in {}", job.pack.display());
    Ok(())
}

/// Itself again for `what`, with the renderer's settings and none that happen to be set here.
fn again(what: &str, job: &Job) -> Result<Command> {
    let mut command = Command::new(std::env::current_exe().map_err(|e| e.to_string())?);
    for (name, _) in std::env::vars_os().filter(|(name, _)| {
        let upper = name.to_string_lossy().to_ascii_uppercase();
        upper.starts_with("LARP_") && upper != "LARP_SHADER_REPLACE"
    }) {
        command.env_remove(name);
    }
    command.envs(SETTINGS).arg(what).arg(&job.game).arg(&job.pack).arg("--threads").arg(job.threads.to_string());
    if let Some(cache) = &job.cache {
        command.arg("--cache").arg(cache);
    }
    // Below everything else that runs (BELOW_NORMAL_PRIORITY_CLASS).
    std::os::windows::process::CommandExt::creation_flags(&mut command, 0x4000);
    Ok(command)
}

fn asked_settings(job: &Job) -> Result<String> {
    let said = again("work", job)?.arg("--work").arg("settings").output().map_err(|e| e.to_string())?;
    let text = String::from_utf8_lossy(&said.stdout);
    match text.lines().find_map(|l| l.strip_prefix("settings: ")) {
        Some(settings) if said.status.success() => Ok(settings.to_owned()),
        _ => Err(format!("The graphics card cannot be asked what it takes:\n{}", String::from_utf8_lossy(&said.stderr).trim())),
    }
}

fn asked_probe(job: &Job) -> Result<Probe> {
    let said = again("work", job)?.arg("--work").arg("probe").output().map_err(|e| e.to_string())?;
    if !said.status.success() {
        return Err(format!(
            "The graphics card cannot be asked what it takes:\n{}",
            String::from_utf8_lossy(&said.stderr).trim()
        ));
    }
    let text = String::from_utf8_lossy(&said.stdout);
    let mut settings = None;
    let mut core_settings = None;
    let mut replacements = BTreeMap::new();
    let mut rules = BTreeMap::new();
    for line in text.lines() {
        if let Some(rest) = line.strip_prefix("settings: ") {
            settings = Some(rest.to_owned());
        } else if let Some(rest) = line.strip_prefix("core: ") {
            let (adapter, opts) = rest.split_once(' ').ok_or("Invalid core settings line")?;
            if adapter.len() != 16 || !adapter.bytes().all(|b| b.is_ascii_hexdigit()) || opts.is_empty() {
                return Err("Invalid graphics adapter or core settings".to_owned());
            }
            core_settings = Some(opts.to_owned());
        } else if let Some(rest) = line.strip_prefix("rep: ") {
            let parts: Vec<&str> = rest.split(' ').collect();
            let [h_s, stage_s, digest_s] = parts.as_slice() else {
                return Err("Malformed replacement probe line".to_owned());
            };
            let hash = u64::from_str_radix(h_s, 16).map_err(|_| "Invalid replacement hash")?;
            let stage: u8 = stage_s.parse().map_err(|_| "Invalid replacement stage")?;
            let digest = meta::hex_decode::<16>(digest_s)?;
            replacements.insert((hash, stage), digest);
        } else if let Some(rest) = line.strip_prefix("rule: ") {
            let (h_s, digest_s) = rest.split_once(' ').ok_or("Malformed rule probe line")?;
            let hash = u64::from_str_radix(h_s, 16).map_err(|_| "Invalid rule hash")?;
            let digest = meta::hex_decode::<8>(digest_s)?;
            rules.insert(hash, digest);
        }
    }
    Ok(Probe {
        settings: settings.ok_or("Missing settings from worker probe")?,
        core_settings: core_settings.ok_or("Missing core settings from worker probe")?,
        replacements,
        rules,
    })
}

/// `work` until all is there.
fn run(job: &Job, work: &Path) -> Result<()> {
    loop {
        // (What it says of single programs goes into the log; how far it is, and why it ended, stand on the screen.)
        let log = std::fs::OpenOptions::new().create(true).append(true).open(work.join("log.txt")).map_err(at(work))?;
        let status = again("work", job)?.arg("--work").arg(work).stderr(log).status().map_err(|e| e.to_string())?;
        if status.success() {
            return Ok(());
        }
        if status.code() == Some(STOPPED) {
            return Err("Stopped. The next start goes on from here.".to_owned());
        }
        // What it was at: a part, or in a part made with care one program.
        let names = std::fs::read_dir(work).map_err(at(work))?.filter_map(|e| e.ok()?.file_name().into_string().ok());
        let trying: Vec<String> = names.filter_map(|n| n.strip_suffix(".trying").map(str::to_owned)).collect();
        // (It ended by itself, and said why.)
        let [name] = &trying[..] else { return Err(failed(work)) };
        if status.code() == Some(1) || name == "halves" {
            return Err(failed(work));
        }
        let (trying, careful) = (work.join(format!("{name}.trying")), work.join(format!("{name}.careful")));
        if careful.exists() {
            let hash = text_of(&trying);
            let hash = hash.trim();
            if hash.is_empty() {
                return Err(format!("Part {name} cannot be made (code {:?}).", status.code()));
            }
            return Err(format!("Program {hash} failed twice (code {:?}). Keeping the last complete pack.", status.code()));
        } else {
            println!("\n  Part {name} broke off (code {:?}); I make it again one program at a time.", status.code());
            std::fs::write(&careful, "").map_err(at(&careful))?;
        }
        std::fs::remove_file(&trying).map_err(at(&trying))?;
    }
}

/// `pairs <game> <file> --cache <folder>`: the pairs that need joined halves, for `src/pairs.txt` (numbers alone, nothing of the game).
fn say_pairs(job: &Job) -> Result<()> {
    SETTINGS.iter().for_each(|(name, value)| {
        // SAFETY: no other thread runs yet.
        unsafe { std::env::set_var(name, value) }
    });
    packmake::settings()?;
    let all = programs(job)?;
    let refs: BTreeMap<u64, &[u8]> = all.iter().map(|(&hash, one)| (hash, &one[..])).collect();
    let required = requirements(job)?;
    let needed = packmake::joined_halves(&refs, &pairs(job, &all, &required), &required, job.threads)?.1;
    std::fs::write(&job.pack, needed.iter().map(|(mesh, pixel)| format!("{mesh:016x} {pixel:016x}\n")).collect::<String>()).map_err(at(&job.pack))
}

/// Why `work` ended, from the end of its log.
fn failed(work: &Path) -> String {
    let log = text_of(&work.join("log.txt"));
    let last: Vec<&str> = log.lines().rev().filter(|l| !l.trim().is_empty()).take(4).collect();
    format!("The graphics programs could not be made. What was said last:\n{}\n(All of it: {})", last.into_iter().rev().collect::<Vec<_>>().join("\n"), work.join("log.txt").display())
}

fn append(file: &Path, text: &str) -> Result<()> {
    std::fs::OpenOptions::new().create(true).append(true).open(file).and_then(|mut f| f.write_all(text.as_bytes())).map_err(at(file))
}

fn time_of(seconds: u64) -> String {
    match seconds {
        0..90 => "about a minute".to_owned(),
        90..5400 => format!("about {} minutes", (seconds + 30) / 60),
        _ => format!("about {}.{} hours", seconds / 3600, seconds % 3600 / 360),
    }
}

/// The parts of `job.work` that are not there yet. `--work settings`: only says the settings.
fn work(job: &Job) -> Result<()> {
    if let Err(why) = larp_gpu::shader_replace::open() {
        eprintln!("[shader-replace] unavailable ({why}); translating without hand-written replacements");
    }
    let core = packmake::core_settings()?;
    let settings = packmake::settings()?;
    if job.work == Path::new("settings") {
        println!("settings: {settings}");
        return Ok(());
    }
    if job.work == Path::new("probe") {
        let all = programs(job)?;
        let refs: BTreeMap<u64, &[u8]> = all.iter().map(|(&hash, one)| (hash, &one[..])).collect();
        let rules = packmake::rules_digests(&refs, job.threads);
        let reps = larp_gpu::shader_replace::active_fingerprints();
        println!("settings: {settings}");
        println!("core: {core}");
        for (hash, stage, digest) in reps {
            println!("rep: {hash:016x} {stage} {}", meta::hex_encode(&digest));
        }
        for (hash, digest) in rules {
            println!("rule: {hash:016x} {}", meta::hex_encode(&digest));
        }
        return Ok(());
    }
    let file = |name: &str| job.work.join(name);
    let all = programs(job)?;
    let refs: BTreeMap<u64, &[u8]> = all.iter().map(|(&hash, one)| (hash, &one[..])).collect();
    let pairs: Pairs = text_of(&file("pairs")).lines().filter_map(|l| l.split_once(' ')).filter_map(|(a, b)| Some((u64::from_str_radix(a, 16).ok()?, u64::from_str_radix(b, 16).ok()?))).collect();
    let trying = file("halves.trying");
    std::fs::write(&trying, "").map_err(at(&trying))?;
    if !file("halves.pack").exists() {
        let halves = if pairs.is_empty() {
            Vec::new()
        } else {
            packmake::joined_halves(&refs, &pairs, &requirements(job)?, job.threads)?.0
        };
        put(&file("halves.pack"), |new| packmake::write(new, halves))?;
    }
    std::fs::remove_file(&trying).map_err(at(&trying))?;

    let wanted = text_of(&file("parts"));
    let wanted_list: Vec<&str> = wanted.lines().filter(|l| !l.is_empty()).collect();
    let parts: Vec<(String, Vec<(u64, &[u8])>)> = if wanted_list
        .iter()
        .any(|name| file(&format!("{name}.hashes")).exists())
    {
        let mut delta = Vec::new();
        for name in wanted_list {
            if file(&format!("{name}.pack")).exists() {
                continue;
            }
            let hashes = text_of(&file(&format!("{name}.hashes")));
            let part: Vec<(u64, &[u8])> = hashes
                .lines()
                .filter_map(|l| u64::from_str_radix(l.trim(), 16).ok())
                .filter_map(|h| all.get(&h).map(|bytes| (h, &bytes[..])))
                .collect();
            delta.push((name.to_owned(), part));
        }
        delta
    } else {
        let wanted_set: HashSet<&str> = wanted_list.into_iter().collect();
        parts(&all)
            .into_iter()
            .filter(|(name, _)| wanted_set.contains(&name[..]) && !file(&format!("{name}.pack")).exists())
            .collect()
    };
    let (total, began) = (parts.iter().map(|p| p.1.len()).sum::<usize>(), Instant::now());
    let done = AtomicUsize::new(0);
    for (name, part) in parts {

        let (trying, careful) = (file(&format!("{name}.trying")), file(&format!("{name}.careful")).exists());
        std::fs::write(&trying, "").map_err(at(&trying))?;
        let tell = || {
            let n = done.fetch_add(1, Relaxed) + 1;
            if std::env::var_os("VODKA_NATIVE_PROGRESS").is_some() {
                if n % 64 == 0 || n == total {
                    println!("PROGRESS {n}/{total}");
                }
            } else if n % 16 == 0 || n == total {
                let left = began.elapsed().as_secs_f64() / n as f64 * (total - n) as f64;
                print!("\r  {n} of {total} programs ({}%), {} left          ", n * 100 / total, time_of(left as u64));
                let _ = std::io::stdout().flush();
            }
        };
        let (made, counts) = if careful {
            let (mut made, mut counts) = (Vec::new(), packmake::Counts::new());
            for one in &part {
                std::fs::write(&trying, format!("{:016x}", one.0)).map_err(at(&trying))?;
                let (some, of) = packmake::programs(&[*one], 1, &tell);
                made.extend(some);
                of.into_iter().for_each(|(what, n)| *counts.entry(what).or_default() += n);
            }
            (made, counts)
        } else {
            packmake::programs(&part, job.threads, &tell)
        };
        eprintln!("part {name}: {} programs, {counts:?}", part.len());
        let skipped = candidates::skipped(&counts);
        if skipped != 0 {
            println!("Part {name}: {skipped} unsupported shader candidates. See render.pack.log.");
        }
        put(&file(&format!("{name}.pack")), |new| packmake::write(new, made))?;
        std::fs::remove_file(&trying).map_err(at(&trying))?;
    }
    println!();
    Ok(())
}

#[cfg(test)]
mod incremental_tests {
    use super::*;

    fn write_test_pack(path: &Path, entries: &[(u64, u8, u8, &[u8], &[u8])]) {
        let mut sorted = entries.to_vec();
        sorted.sort_by_key(|&(h, s, f, _, _)| (h, s, f));
        let mut offset = (16 + 56 * sorted.len()) as u64;
        let mut bytes = Vec::new();
        bytes.extend_from_slice(b"HUSTLER2");
        bytes.extend_from_slice(&(sorted.len() as u32).to_le_bytes());
        bytes.extend_from_slice(&0u32.to_le_bytes());
        for &(hash, stage, form, bindings, code) in &sorted {
            let check = blake3::hash(code);
            bytes.extend_from_slice(&hash.to_le_bytes());
            bytes.extend_from_slice(&[stage, form, 0, 0]);
            bytes.extend_from_slice(&(code.len() as u32).to_le_bytes());
            bytes.extend_from_slice(&offset.to_le_bytes());
            bytes.extend_from_slice(&[stage; 16]);
            bytes.extend_from_slice(&check.as_bytes()[..8]);
            bytes.extend_from_slice(&(bindings.len() as u32).to_le_bytes());
            bytes.extend_from_slice(&0u32.to_le_bytes());
            offset += (bindings.len() + code.len()) as u64;
        }
        for &(_, _, _, bindings, code) in &sorted {
            bytes.extend_from_slice(bindings);
            bytes.extend_from_slice(code);
        }
        std::fs::write(path, bytes).unwrap();
    }

    #[test]
    fn job_parses_base_pack_option() {
        let args = [
            "game".to_owned(),
            "out/render.pack".to_owned(),
            "--base-pack".to_owned(),
            "live/render.pack".to_owned(),
            "--threads".to_owned(),
            "4".to_owned(),
        ];
        let job = Job::of(&args).unwrap();
        assert_eq!(job.base_pack.as_deref(), Some(Path::new("live/render.pack")));
        assert_eq!(job.threads, 4);
        assert!(Job::of(&["game".into(), "out.pack".into(), "--base-pack".into()]).is_err());
    }

    #[test]
    fn try_incremental_reuses_unchanged_filters_deletions_and_falls_back_on_mismatch() {
        let stamp = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("shadermaker-inc-{}-{stamp}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();

        let base = dir.join("base.pack");
        let out = dir.join("out.pack");
        write_test_pack(&base, &[
            (0x10, 3, 0, b"b10", b"DXBC keep10"),
            (0x20, 3, 0, b"b20", b"DXBC drop20"),
        ]);

        let base_meta = PackMeta {
            core_settings: "sources aaaa1111 loops 4096".to_owned(),
            pack_len: 2,
            sun_tiles: BTreeSet::new(),
            replacements: BTreeMap::new(),
            rules: BTreeMap::new(),
            pairs: BTreeMap::new(),
            programs: BTreeSet::from([0x10, 0x20]),
        };

        let job = Job {
            game: dir.join("game"),
            pack: out.clone(),
            work: dir.join("work"),
            cache: None,
            base_pack: Some(base.clone()),
            threads: 1,
        };

        // 1. Missing .meta -> clean fallback (Ok(false)).
        let mut cur = base_meta.clone();
        cur.pack_len = 0;
        assert_eq!(try_incremental(&job, &base, "of", "note\n", false, "", &mut cur), Ok(false));

        // 2. Corrupt .meta -> clean fallback (Ok(false)).
        std::fs::write(meta::meta_path(&base), "corrupted\n").unwrap();
        assert_eq!(try_incremental(&job, &base, "of", "note\n", false, "", &mut cur), Ok(false));

        // 3. Write valid .meta, but mismatch core_settings -> clean fallback (Ok(false)).
        put_synced(&meta::meta_path(&base), base_meta.encode().as_bytes()).unwrap();
        let mut diff_core = base_meta.clone();
        diff_core.core_settings = "sources bbbb2222 loops 4096".to_owned();
        assert_eq!(try_incremental(&job, &base, "of", "note\n", false, "", &mut diff_core), Ok(false));

        // 4. Exact match (0 dirty hashes, 0 changed pairs) -> fast copy/hardlink, Ok(true).
        let mut same = base_meta.clone();
        same.pack_len = 0;
        assert_eq!(try_incremental(&job, &base, "of", "note-same\n", false, "", &mut same), Ok(true));
        assert_eq!(same.pack_len, 2);
        assert_eq!(std::fs::read(&out).unwrap(), std::fs::read(&base).unwrap());
        assert_eq!(PackMeta::load(&meta::meta_path(&out)).unwrap(), base_meta);
        assert_eq!(std::fs::read_to_string(job.note()).unwrap(), "note-same\n");

        // 5. Removal-only diff (0x20 removed from programs) -> filters via join_excluding without spawning work!
        let out_filtered = dir.join("filtered.pack");
        let job_filtered = Job { pack: out_filtered.clone(), ..Job::of(&[dir.to_string_lossy().into(), out_filtered.to_string_lossy().into()]).unwrap() };
        let mut removed = base_meta.clone();
        removed.programs.remove(&0x20);
        removed.pack_len = 0;
        assert_eq!(try_incremental(&job_filtered, &base, "of2", "note-filtered\n", false, "", &mut removed), Ok(true));
        assert_eq!(removed.pack_len, 1);
        assert_eq!(packmake::pack_len(&out_filtered), Ok(Some(1)));
        assert_eq!(PackMeta::load(&meta::meta_path(&out_filtered)).unwrap().pack_len, 1);

        // 6. Corrupt payload in kept entry of base -> join_excluding fails -> clean fallback (Ok(false)).
        let mut damaged = std::fs::read(&base).unwrap();
        let pos = damaged.windows(6).position(|w| w == b"keep10").unwrap();
        damaged[pos] ^= 1;
        std::fs::write(&base, damaged).unwrap();
        let out_fb = dir.join("fallback.pack");
        let job_fb = Job { pack: out_fb.clone(), ..Job::of(&[dir.to_string_lossy().into(), out_fb.to_string_lossy().into()]).unwrap() };
        let mut removed2 = base_meta.clone();
        removed2.programs.remove(&0x20);
        removed2.pack_len = 0;
        assert_eq!(try_incremental(&job_fb, &base, "of3", "note-fb\n", false, "", &mut removed2), Ok(false));
        assert!(!out_fb.exists());
        assert!(!temp_new(&out_fb).exists());

        let _ = std::fs::remove_dir_all(&dir);
    }
}
