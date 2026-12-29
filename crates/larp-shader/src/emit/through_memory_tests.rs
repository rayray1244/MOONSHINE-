//! Values from a mesh to a pixel program through memory ([`super::translate_through_memory`]),
//! over synthetic mesh/pixel programs validated by `dxil.dll`, plus an ignored full-corpus check
//! over the title's own programs when `LARP_TEST_CONTAINERS` names a file that holds console
//! containers anywhere in it (a pipeline folder's `created-shaders.bin`).

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};

use super::container::SigElement;
use super::{
    MeshLs32, SLOT_RING, TEST_MESH_LS32, lower, translate, translate_through_memory,
    translated_program, validator, values_handed_on,
};
use crate::dxbc::{Container, FourCC};
use crate::native::{HwStage, MeshIo, NativeProgram, PsInput, StageIo, Usage, VsOutput};
use crate::{io, ir, resource, structure};

/// The containers in `data`, wherever they lie.
pub(super) fn containers(data: &[u8]) -> Vec<&[u8]> {
    let mut found = Vec::new();
    let mut at = 0;
    while let Some(i) = data[at..].windows(4).position(|w| w == b"DXBC") {
        let begin = at + i;
        let size = data
            .get(begin + 24..begin + 28)
            .map_or(0, |b| u32::from_le_bytes([b[0], b[1], b[2], b[3]]) as usize);
        match data
            .get(begin..begin + size)
            .filter(|c| c.len() > 100 && Container::parse(c).is_ok())
        {
            Some(c) => {
                found.push(c);
                at = begin + size;
            }
            None => at = begin + 4,
        }
    }
    found
}

#[test]
fn synthetic_mesh_and_pixel_ring_pair_validate_and_skip_ls32() {
    struct ResetState(Option<bool>, Option<MeshLs32>);
    impl Drop for ResetState {
        fn drop(&mut self) {
            lower::TEST_HOST_WAVE32.set(self.0);
            TEST_MESH_LS32.set(self.1);
        }
    }
    let _guard = ResetState(lower::TEST_HOST_WAVE32.get(), TEST_MESH_LS32.get());
    lower::TEST_HOST_WAVE32.set(Some(true));
    TEST_MESH_LS32.set(Some(MeshLs32::All));

    // GFX10 helpers:
    // exp target, v0, v1, v2, v3 (en mask in bits 0..3, target in bits 4..9, done in bit 11).
    let exp = |target: u32, en: u32, done: bool, v: [u8; 4]| -> [u32; 2] {
        [
            0xF800_0000 | (u32::from(done) << 11) | ((target & 0x3F) << 4) | (en & 0xF),
            u32::from(v[0])
                | (u32::from(v[1]) << 8)
                | (u32::from(v[2]) << 16)
                | (u32::from(v[3]) << 24),
        ]
    };
    let v_mov_imm = |vdst: u8, imm: u8| -> u32 { 0x7E00_0200 | ((vdst as u32) << 17) | (imm as u32 + 128) };
    // VINTRP: 0xC800_0000 | vdst<<18 | op<<16 | attr<<10 | attrchan<<8 | vsrc
    let vintrp = |op: u32, vdst: u8, attr: u8, ch: u8, vsrc: u8| -> u32 {
        0xC800_0000
            | ((vdst as u32) << 18)
            | ((op & 3) << 16)
            | ((attr as u32) << 10)
            | ((ch as u32) << 8)
            | (vsrc as u32)
    };
    const S_ENDPGM: u32 = 0xBF81_0000;

    // 1) Synthetic mesh shader: 128 threads, 64 vertices, 32 triangles, exporting SV_Position (row 0)
    //    plus 2 float4 attributes (rows 1 and 2, 8 dwords handed on).
    let mut ms_words = vec![
        v_mov_imm(1, 1),
        v_mov_imm(2, 2),
        v_mov_imm(3, 3),
        v_mov_imm(4, 4),
    ];
    // exp pos0, v1, v2, v3, v4
    ms_words.extend(exp(12, 0xF, false, [1, 2, 3, 4]));
    // exp param0, v1, v2, v3, v4 (row 1)
    ms_words.extend(exp(32, 0xF, false, [1, 2, 3, 4]));
    // exp param1, v4, v3, v2, v1 (row 2)
    ms_words.extend(exp(33, 0xF, false, [4, 3, 2, 1]));
    // exp prim, v0 (primitive indices), done
    ms_words.extend(exp(20, 0x1, true, [0, 0, 0, 0]));
    ms_words.push(S_ENDPGM);

    let ms_native = NativeProgram {
        stage: HwStage::Ms,
        wave64: false,
        vgprs: 8,
        layout: Vec::new(),
        used: Vec::new(),
        io: StageIo::Ms(MeshIo {
            outputs: vec![
                VsOutput {
                    usage: Usage::Generic,
                    row: 1,
                    param: 0,
                    fp16: false,
                    pack2: false,
                },
                VsOutput {
                    usage: Usage::Generic,
                    row: 2,
                    param: 1,
                    fp16: false,
                    pack2: false,
                },
            ],
            clip_cntl: 0,
            threads: 128,
            max_vertices: 64,
            max_primitives: 32,
            topology: 2,
            lds_bytes: 0,
        }),
        code: ms_words.iter().flat_map(|w| w.to_le_bytes()).collect(),
    };
    let ms_outputs = vec![
        SigElement {
            name: "SV_Position".into(),
            index: 0,
            kind: 3,
            comp: 9,
            interp: 4,
            row: Some(0),
            col: 0,
            cols: 4,
            usage: 0,
            half: false,
        },
        SigElement {
            name: "TEXCOORD".into(),
            index: 0,
            kind: 0,
            comp: 9,
            interp: 2,
            row: Some(1),
            col: 0,
            cols: 4,
            usage: 0,
            half: false,
        },
        SigElement {
            name: "TEXCOORD".into(),
            index: 1,
            kind: 0,
            comp: 9,
            interp: 2,
            row: Some(2),
            col: 0,
            cols: 4,
            usage: 0,
            half: false,
        },
    ];
    let ms_p = ir::build(&ms_native.code, ms_native.wave64, ms_native.vgprs).expect("ms IR");
    let ms_st = structure::structure(&ms_p).expect("ms structure");
    let ms_res =
        resource::track(&ms_p, &ms_native.layout, ms_native.stage, Some(&ms_st)).expect("ms res");
    let ms_io = io::raise(&ms_p, &ms_native).expect("ms io");

    // Normal mesh form: `values_handed_on` counts the 8 non-system dwords!
    let ms_plain = lower::lower(&lower::Parts {
        native: &ms_native,
        p: &ms_p,
        st: &ms_st,
        io: &ms_io,
        res: &ms_res,
        inputs: Vec::new(),
        outputs: ms_outputs.clone(),
        prims: Vec::new(),
        mesh_stride: 128,
        ring: false,
    })
    .expect("plain mesh");
    assert_eq!(values_handed_on(&ms_plain.dxil), 8);

    // Through-memory mesh form:
    let ms_ring = lower::lower(&lower::Parts {
        native: &ms_native,
        p: &ms_p,
        st: &ms_st,
        io: &ms_io,
        res: &ms_res,
        inputs: Vec::new(),
        outputs: ms_outputs.clone(),
        prims: Vec::new(),
        mesh_stride: 128,
        ring: true,
    })
    .expect("ring mesh");
    assert!(
        ms_ring.root_uavs.contains(&SLOT_RING),
        "ring mesh must bind u<SLOT_RING>: {:?}",
        ms_ring.root_uavs
    );
    let ms_out = Container::parse(&ms_ring.dxil).expect("ring mesh container");
    let ms_sig = super::signature(ms_out.part(FourCC::OSG1).expect("OSG1").data).expect("OSG1");
    let ms_vals: u32 = ms_sig.iter().filter(|e| e.kind == 0).map(|e| u32::from(e.cols)).sum();
    assert_eq!(ms_vals, 1, "ring mesh must hand on only 1-dword LARP_RECORD");
    let sfi0 = u64::from_le_bytes(
        ms_out.part(FourCC::SFI0).expect("SFI0").data[..8]
            .try_into()
            .unwrap(),
    );
    assert_ne!(sfi0 & 0x4, 0, "SFI0 must declare UAVS_AT_EVERY_STAGE (0x4)");
    assert_eq!(values_handed_on(&ms_ring.dxil), 1);

    // Verify `MeshLs32` did NOT fold the ring mesh shader (stays 128 threads in PSV0/bitcode!).
    let psv0 = ms_out.part(FourCC::PSV0).expect("PSV0").data;
    let threads_x = u32::from_le_bytes(psv0[4 + 36..4 + 40].try_into().unwrap());
    assert_eq!(
        threads_x, 128,
        "ring mesh must stay at [128,1,1] and never fold under MeshLs32::All"
    );

    // 2) Synthetic pixel shader: reads perspective barycentrics (v0, v1) via SPI_PS_INPUT_ADDR = 2,
    //    interpolates row 1 (attr 0, channels 0..3) and row 2 (attr 1, channel 0), exports MRT0.
    let mut ps_words = Vec::new();
    for ch in 0..4u8 {
        ps_words.push(vintrp(0, 4 + ch, 0, ch, 0)); // v_interp_p1_f32 v(4+ch), v0, attr0.ch
        ps_words.push(vintrp(1, 4 + ch, 0, ch, 1)); // v_interp_p2_f32 v(4+ch), v1, attr0.ch
    }
    ps_words.extend(exp(0, 0xF, true, [4, 5, 6, 7]));
    ps_words.push(S_ENDPGM);

    let ps_native = NativeProgram {
        stage: HwStage::Ps,
        wave64: false,
        vgprs: 12,
        layout: Vec::new(),
        used: Vec::new(),
        io: StageIo::Ps {
            inputs: vec![PsInput {
                usage: Usage::Generic,
                row: 1,
                mask: 0xF,
                attr: 0,
                flat: false,
                fp16: false,
                pack2: false,
                row2: 0,
            }],
            input_addr: 1 << 1, // PERSP_CENTER (i=v0, j=v1)
            db_shader_control: 0,
            cb_shader_mask: 0xF,
            patches: Vec::new(),
        },
        code: ps_words.iter().flat_map(|w| w.to_le_bytes()).collect(),
    };
    let ps_target = SigElement {
        name: "SV_Target".into(),
        index: 0,
        kind: 16,
        comp: 9,
        interp: 0,
        row: Some(0),
        col: 0,
        cols: 4,
        usage: 15,
        half: false,
    };
    let ps_p = ir::build(&ps_native.code, ps_native.wave64, ps_native.vgprs).expect("ps IR");
    let ps_st = structure::structure(&ps_p).expect("ps structure");
    let ps_res =
        resource::track(&ps_p, &ps_native.layout, ps_native.stage, Some(&ps_st)).expect("ps res");
    let ps_io = io::raise(&ps_p, &ps_native).expect("ps io");
    let ps_ring = lower::lower(&lower::Parts {
        native: &ps_native,
        p: &ps_p,
        st: &ps_st,
        io: &ps_io,
        res: &ps_res,
        inputs: ms_outputs.clone(),
        outputs: vec![ps_target],
        prims: Vec::new(),
        mesh_stride: 0,
        ring: true,
    })
    .expect("ring pixel");
    assert!(
        ps_ring.root_srvs.contains(&SLOT_RING),
        "ring pixel must bind t<SLOT_RING>: {:?}",
        ps_ring.root_srvs
    );
    let ps_out = Container::parse(&ps_ring.dxil).expect("ring pixel container");
    let ps_sig = super::signature(ps_out.part(FourCC::ISG1).expect("ISG1").data).expect("ISG1");
    let ps_vals: u32 = ps_sig.iter().filter(|e| e.kind == 0).map(|e| u32::from(e.cols)).sum();
    assert_eq!(ps_vals, 1, "ring pixel must take only 1-dword LARP_RECORD");

    // Verify exact row matching between ring MS OSG1 and ring PS ISG1!
    let check_rows = |sig: &[SigElement]| {
        let rows: BTreeSet<u32> = sig.iter().filter_map(|e| e.row).collect();
        let pos = sig.iter().find(|e| e.kind == 3).and_then(|e| e.row);
        let addr = sig.iter().find(|e| e.kind == 0).and_then(|e| e.row);
        assert_eq!(pos, Some(0));
        assert_eq!(addr, Some(1));
        assert!(rows.iter().copied().eq(0..rows.len() as u32));
    };
    check_rows(&ms_sig);
    check_rows(&ps_sig);

    // 3) Validate BOTH emitted DXIL containers with Microsoft's dxil.dll!
    #[cfg(windows)]
    if let Some(path) = validator::Validator::default_path() {
        let mut v = validator::Validator::load(Some(&path)).expect("load dxil.dll");
        let mut ms_dxil = ms_ring.dxil.clone();
        v.validate(&mut ms_dxil)
            .expect("ring mesh shader must pass dxil.dll validation");
        let mut ps_dxil = ps_ring.dxil.clone();
        v.validate(&mut ps_dxil)
            .expect("ring pixel shader must pass dxil.dll validation");
    }

    // 4) Refusals: mesh with primitive output or zero non-system outputs must be refused cleanly.
    let prim_el = SigElement {
        name: "PRIMATTR".into(),
        index: 0,
        kind: 0,
        comp: 5,
        interp: 1,
        row: Some(0),
        col: 0,
        cols: 1,
        usage: 0,
        half: false,
    };
    assert!(
        lower::lower(&lower::Parts {
            native: &ms_native,
            p: &ms_p,
            st: &ms_st,
            io: &ms_io,
            res: &ms_res,
            inputs: Vec::new(),
            outputs: ms_outputs.clone(),
            prims: vec![prim_el],
            mesh_stride: 128,
            ring: true,
        })
        .is_err()
    );
    assert!(
        lower::lower(&lower::Parts {
            native: &ms_native,
            p: &ms_p,
            st: &ms_st,
            io: &ms_io,
            res: &ms_res,
            inputs: Vec::new(),
            outputs: vec![ms_outputs[0].clone()],
            prims: Vec::new(),
            mesh_stride: 128,
            ring: true,
        })
        .is_err()
    );
}

/// Every mesh and pixel program that translates also does as half of a pair, or says why not; what
/// comes out passes Microsoft's validator, and hands on one value in place of those in memory.
#[test]
#[ignore = "needs LARP_TEST_CONTAINERS"]
fn the_titles_programs_hand_their_values_on_through_memory() {
    let path = std::env::var_os("LARP_TEST_CONTAINERS").expect("LARP_TEST_CONTAINERS");
    let data = std::fs::read(path).expect("the file of containers");
    let all = containers(&data);
    let next = AtomicUsize::new(0);
    // (the host the second form is for; the setting is the process's)
    let was_nvidia = super::host_nvidia();
    super::set_host_nvidia(true);
    // (by stage and outcome)
    let counts: Mutex<BTreeMap<(String, String), usize>> = Mutex::default();
    let bad: Mutex<Vec<String>> = Mutex::default();
    std::thread::scope(|s| {
        for _ in 0..12 {
            s.spawn(|| {
                lower::TEST_HOST_WAVE32.set(Some(true));
                let mut v = validator::Validator::load(validator::Validator::default_path().as_deref())
                    .expect("dxil.dll");
                while let Some(&bytes) = all.get(next.fetch_add(1, Ordering::Relaxed)) {
                    let c = Container::parse(bytes).expect("parsed before");
                    let Ok(native) = translated_program(&c) else {
                        continue;
                    };
                    if !matches!(native.stage, HwStage::Ms | HwStage::Ps) {
                        continue;
                    }
                    let stage = format!("{:?}", native.stage);
                    let hash = blake3::hash(bytes).to_hex()[..16].to_owned();
                    let count = |what: String| {
                        *counts
                            .lock()
                            .unwrap()
                            .entry((stage.clone(), what))
                            .or_insert(0) += 1
                    };
                    if translate(bytes).is_err() {
                        count("does not translate as it is".into());
                        continue;
                    }
                    let shader = match translate_through_memory(bytes) {
                        Ok(shader) => shader,
                        Err(e) => {
                            let what = e.to_string();
                            count(format!(
                                "not half of a pair: {}",
                                what.split_once(": ").map_or(&what[..], |w| w.1)
                            ));
                            continue;
                        }
                    };
                    // (`LARP_TEST_WRITE=<folder>` with `LARP_TEST_HASHES=<hash>,..`: those, for a look)
                    if let (Some(dir), Ok(hashes)) = (
                        std::env::var_os("LARP_TEST_WRITE"),
                        std::env::var("LARP_TEST_HASHES"),
                    ) && hashes.split(',').any(|h| h == hash)
                    {
                        let _ = std::fs::write(
                            std::path::Path::new(&dir).join(format!("{stage}-{hash}.dxil")),
                            &shader.dxil,
                        );
                    }
                    let mut copy = shader.dxil.clone();
                    if let Err(e) = v.validate(&mut copy) {
                        // (the message without its numbers, which tell one program from the next)
                        let same: String = e
                            .lines()
                            .next()
                            .unwrap_or_default()
                            .chars()
                            .map(|c| if c.is_ascii_digit() { '#' } else { c })
                            .collect();
                        count(format!(
                            "INVALID: {}",
                            same.chars().take(150).collect::<String>()
                        ));
                        if let Some(dir) = std::env::var_os("LARP_TEST_WRITE") {
                            let _ = std::fs::write(
                                std::path::Path::new(&dir).join(format!("{stage}-{hash}.dxil")),
                                &shader.dxil,
                            );
                        }
                        bad.lock().unwrap().push(format!("{stage} {hash}: {e}"));
                        continue;
                    }
                    // what is left to hand on: the address
                    let out = Container::parse(&shader.dxil).expect("our container");
                    let part = if native.stage == HwStage::Ms {
                        FourCC::OSG1
                    } else {
                        FourCC::ISG1
                    };
                    let left = super::signature(out.part(part).expect("a signature").data)
                        .expect("ours");
                    let values: u32 = left
                        .iter()
                        .filter(|e| e.kind == 0)
                        .map(|e| u32::from(e.cols))
                        .sum();
                    if values != 1 {
                        bad.lock().unwrap().push(format!(
                            "{stage} {hash}: {values} values are still handed on"
                        ));
                    }
                    // (and the rows are close: the address behind the position's, nothing past it)
                    let rows: BTreeSet<u32> = left.iter().filter_map(|e| e.row).collect();
                    let position = left.iter().find(|e| e.kind == 3).and_then(|e| e.row);
                    let address = left.iter().find(|e| e.kind == 0).and_then(|e| e.row);
                    if rows.iter().copied().ne(0..rows.len() as u32)
                        || address != position.map(|r| r + 1)
                        || address != rows.last().copied()
                    {
                        bad.lock().unwrap().push(format!(
                            "{stage} {hash}: rows {rows:?}, position {position:?}, address {address:?}"
                        ));
                    }
                    count(match values_handed_on(bytes) {
                        _ if native.stage == HwStage::Ps => "ok".into(),
                        n => format!("ok, {:>2} to {:>2} values before", n / 8 * 8, n / 8 * 8 + 7),
                    });
                }
            });
        }
    });
    super::set_host_nvidia(was_nvidia);
    for ((stage, what), n) in counts.into_inner().unwrap() {
        eprintln!("{n:6}  {stage}: {what}");
    }
    let bad = bad.into_inner().unwrap();
    let of = |stage: &'static str| bad.iter().filter(move |b| b.starts_with(stage)).take(4);
    for b in of("Ms").chain(of("Ps")) {
        eprintln!("{}", b.chars().take(600).collect::<String>());
    }
    assert!(bad.is_empty(), "{} programs came out wrong", bad.len());
}
