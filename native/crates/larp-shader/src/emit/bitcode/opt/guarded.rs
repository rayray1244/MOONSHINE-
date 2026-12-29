//! Recover structured fast-skip branches around expensive private lighting,
//! shadow, and material dependency cones feeding one or more `Select` ops.
//!
//! Adapted from @frizzynero (nerofrizzy/Whiskey v0.1.1).
//!
//! Supports:
//! - Statically wave-uniform predicates (`CondBr(cond, ...)`), merging via
//!   direct `Phi([(taken, arm), (bypass, pre)])`.
//! - Spatially coherent per-lane predicates (`LARP_WAVE_FAST_SKIP`, default on
//!   for compute; `LARP_PIXEL_WAVE_SKIP=1` opt-in for derivative-free pixel
//!   regions): emits `dx.op.waveAnyTrue(113, pred)` so an entire Wave32 skips
//!   heavy texture/buffer/ALU evaluation when no active lane needs it, while
//!   preserving exact per-lane `Select(cond, t, f)` inside `arm` when mixed
//!   lanes are active.
//! - Natural-loop interior blocks (`LARP_LOOP_LIGHTING_GATES`, default on),
//!   preserving loop headers, backedges, and self-loop PHIs cleanly.
//!
//! Safety invariants:
//! - Only pure ALU/math intrinsics and explicit-LOD read-only resource loads
//!   move into the gated arm.
//! - Implicit-LOD `Sample`/`SampleBias`/`SampleCmp`, derivatives, quad ops,
//!   wave ops, UAV/memory stores, atomics, barriers, and `discard` are never
//!   moved and act as hard collection fences.

use super::{
    Attr, Bin, Effect, FxHashMap, FxHasher, Inst, Module, Op, Term, TypeDef, V, for_each_operand,
    successors,
};

type FxHashSet<T> = std::collections::HashSet<T, std::hash::BuildHasherDefault<FxHasher>>;

/// Weighted cost thresholds for hoisting a private dependency cone into a branch.
const UNIFORM_MIN_COST: u32 = 16;
const UNIFORM_MIN_PURE_INSTS: usize = 10;
const WAVE_SKIP_MIN_COST: u32 = 24;
const WAVE_SKIP_MIN_PURE_INSTS: usize = 18;
const MAX_GROUP_SELECTS: usize = 16;
const MAX_SELECT_SPAN: usize = 48;
const MAX_SCAN_BACK: usize = 192;
const MAX_GATES_PER_SHADER: usize = 48;
const MAX_BLOCKS_FOR_GATING: usize = 8192;

struct Gate {
    condition: V,
    take_true: bool,
    /// True when `condition` is per-lane and requires `dx.op.waveAnyTrue` + in-arm `Select`.
    dynamic_uniform: bool,
    /// Sorted indices in `blocks[b].body` of the `Select`s converted to PHIs at `join`.
    select_positions: Vec<usize>,
    /// Index right after the last grouped `Select` (`select_positions.last() + 1`).
    split_at: usize,
    moved: Vec<u32>,
}

#[derive(Clone, Copy)]
struct ConeStats {
    cost: u32,
    tex_ops: u32,
    mem_ops: u32,
    insts: usize,
}

pub(crate) fn lighting_gates_enabled() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| {
        // Explicit `LARP_LIGHTING_GATES=0`/`off`/`false` disables all gating.
        // Default on when `LARP_LIGHTING_GATES` is unset or `1`/`on`, or when
        // `LARP_WAVE_FAST_SKIP` is enabled.
        match std::env::var("LARP_LIGHTING_GATES").ok().as_deref().map(str::trim) {
            Some(v) if v == "0" || v.eq_ignore_ascii_case("off") || v.eq_ignore_ascii_case("false") => {
                false
            }
            Some(_) => true,
            None => wave_fast_skip_enabled(),
        }
    })
}

pub(crate) fn wave_fast_skip_enabled() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| crate::emit::lower::env_switch_on("LARP_WAVE_FAST_SKIP"))
}

pub(crate) fn loop_lighting_gates_enabled() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| crate::emit::lower::env_switch_on("LARP_LOOP_LIGHTING_GATES"))
}

pub(crate) fn pixel_wave_skip_enabled() -> bool {
    static ON: std::sync::OnceLock<Option<bool>> = std::sync::OnceLock::new();
    ON.get_or_init(|| {
        std::env::var("LARP_PIXEL_WAVE_SKIP")
            .ok()
            .as_deref()
            .map(str::trim)
            .map(|v| {
                !(v == "0"
                    || v.eq_ignore_ascii_case("off")
                    || v.eq_ignore_ascii_case("false"))
            })
    })
    .unwrap_or_else(crate::emit::host_uses_wave32)
}

impl Module {
    pub(crate) fn guard_material_work(&mut self) {
        if !lighting_gates_enabled()
            || self.blocks.is_empty()
            || self.blocks.len() > MAX_BLOCKS_FOR_GATING
        {
            return;
        }
        // In pixel shaders, `dx.op.waveAnyTrue` excludes helper lanes, so dynamic
        // wave skipping is permitted only where our static helper-lane safety proof
        // guarantees neither the skipped cone nor any downstream consumer of the
        // gated selects uses implicit-LOD sampling, screen-space derivatives, or
        // quad ops. Static wave-uniform conditions are always helper-safe.
        let allow_wave_skip =
            wave_fast_skip_enabled() && (!self.pixel_stage || pixel_wave_skip_enabled());
        let allow_loops = loop_lighting_gates_enabled();
        let allow_uniform = true;
        self.guard_material_work_with(allow_uniform, allow_wave_skip, allow_loops);
    }

    /// Returns true if instruction `id` can observe pixel helper lanes (implicit-LOD
    /// texture sampling, screen-space derivatives, quad exchanges, or arbitrary lane reads).
    fn uses_helper_lanes(&self, id: u32) -> bool {
        let Op::Call(f, args) = &self.insts[id as usize].op else {
            return false;
        };
        let name = self.funcs[*f as usize].name.as_str();
        if name.starts_with("dx.op.quad")
            || name.starts_with("dx.op.sample.")
            || name.starts_with("dx.op.sampleBias.")
            || name.starts_with("dx.op.sampleCmp.")
            || name.starts_with("dx.op.calculateLOD")
            || name.starts_with("dx.op.waveReadLaneAt.")
        {
            return true;
        }
        if name == "dx.op.unary.f32" || name == "dx.op.unary.f16" {
            let code = args.first().and_then(|&v| self.int_k(v)).map(|(_, k)| k);
            if matches!(code, Some(83..=86)) {
                return true;
            }
        }
        false
    }

    /// Sound static proof that skipping `group_ids` via `dx.op.waveAnyTrue` in a
    /// pixel shader cannot corrupt any helper-lane-dependent operation:
    /// - Fast path: if the entire pixel shader contains zero helper-lane ops, safe.
    /// - General path: walks the forward def-use cone of `group_ids` and rejects
    ///   if any reachable instruction observes helper lanes, writes local/group
    ///   memory, or controls a branch (conservative control-dependence barrier).
    fn pixel_gate_helper_safe(
        &self,
        group_ids: &FxHashSet<u32>,
        forward_uses: &[Vec<u32>],
        feeds_branch: &[bool],
        shader_has_helper_op: bool,
    ) -> bool {
        if !shader_has_helper_op {
            return true;
        }
        let mut visited: FxHashSet<u32> = FxHashSet::default();
        let mut stack: Vec<u32> = Vec::with_capacity(group_ids.len());
        for &id in group_ids {
            if visited.insert(id) {
                stack.push(id);
            }
        }
        while let Some(u) = stack.pop() {
            if feeds_branch[u as usize]
                || self.uses_helper_lanes(u)
                || matches!(
                    self.insts[u as usize].op,
                    Op::Store(..) | Op::AtomicRmw(..) | Op::CmpXchg(..)
                )
            {
                return false;
            }
            for &next in &forward_uses[u as usize] {
                if visited.insert(next) {
                    stack.push(next);
                }
            }
        }
        true
    }

    pub(crate) fn guard_material_work_with(
        &mut self,
        allow_uniform: bool,
        allow_wave_skip: bool,
        allow_loops: bool,
    ) {
        if (!allow_uniform && !allow_wave_skip)
            || self.blocks.is_empty()
            || self.blocks.len() > MAX_BLOCKS_FOR_GATING
        {
            return;
        }
        let mut remaining = MAX_GATES_PER_SHADER;
        let mut skip_arms: FxHashSet<usize> =
            FxHashSet::default();
        for _round in 0..2 {
            if remaining == 0 || self.blocks.len() > MAX_BLOCKS_FOR_GATING {
                break;
            }
            let facts = self.wave_uniformity();
            let effects = self.effects();
            let mut uses = vec![0usize; self.insts.len()];
            let check_pixel_helpers = self.pixel_stage && allow_wave_skip;
            let mut forward_uses: Vec<Vec<u32>> = if check_pixel_helpers {
                vec![Vec::new(); self.insts.len()]
            } else {
                Vec::new()
            };
            let mut feeds_branch: Vec<bool> = if check_pixel_helpers {
                vec![false; self.insts.len()]
            } else {
                Vec::new()
            };
            let mut shader_has_helper_op = false;
            for block in &self.blocks {
                for &id in block.phis.iter().chain(&block.body) {
                    if check_pixel_helpers && !shader_has_helper_op && self.uses_helper_lanes(id) {
                        shader_has_helper_op = true;
                    }
                    for_each_operand(&self.insts[id as usize].op, |v| {
                        if let V::Inst(i) = v {
                            uses[i as usize] += 1;
                            if check_pixel_helpers {
                                forward_uses[i as usize].push(id);
                            }
                        }
                    });
                }
                if let Some(Term::CondBr(V::Inst(i), ..)) = block.term {
                    uses[i as usize] += 1;
                    if check_pixel_helpers {
                        feeds_branch[i as usize] = true;
                    }
                }
            }

            let mut round_emitted = false;
            let orig_blocks = self.blocks.len();
            for b in 0..orig_blocks {
                if remaining == 0 {
                    break;
                }
                if skip_arms.contains(&b)
                    || (!allow_loops && !facts.loops_of[b].is_empty())
                    || self.blocks[b].term.is_none()
                {
                    continue;
                }
                let body = &self.blocks[b].body;
                let mut best: Option<(u32, Gate)> = None;
                let mut visited_sel = vec![false; body.len()];
                for start in 0..body.len() {
                    if visited_sel[start] {
                        continue;
                    }
                    let Op::Select(cond @ V::Inst(_), _, _) = self.insts[body[start] as usize].op
                    else {
                        continue;
                    };
                    if !matches!(
                        self.types[self.insts[body[start] as usize].ty.0 as usize],
                        TypeDef::Int(32) | TypeDef::Int(1) | TypeDef::Float | TypeDef::Half
                    ) {
                        continue;
                    }
                    let is_uniform = allow_uniform && facts.at(cond, b);
                    if !is_uniform && !allow_wave_skip {
                        continue;
                    }
                    // Group same-condition Selects within a fence-free span, stopping at the
                    // first instruction that consumes any already-grouped Select so every
                    // remaining instruction before `split_at` stays SSA-valid in `b`.
                    let mut select_positions = vec![start];
                    let mut group_ids: FxHashSet<u32> =
                        FxHashSet::default();
                    group_ids.insert(body[start]);
                    visited_sel[start] = true;
                    let limit = (start + MAX_SELECT_SPAN).min(body.len());
                    for idx in (start + 1)..limit {
                        if select_positions.len() >= MAX_GROUP_SELECTS {
                            break;
                        }
                        let id = body[idx];
                        if self.safe_speculative_op(id, &effects).is_none() {
                            break;
                        }
                        let mut reads_group = false;
                        for_each_operand(&self.insts[id as usize].op, |v| {
                            if let V::Inst(src) = v
                                && group_ids.contains(&src)
                            {
                                reads_group = true;
                            }
                        });
                        if reads_group {
                            break;
                        }
                        if matches!(self.insts[id as usize].op, Op::Select(c, ..) if c == cond)
                            && matches!(
                                self.types[self.insts[id as usize].ty.0 as usize],
                                TypeDef::Int(32) | TypeDef::Int(1) | TypeDef::Float | TypeDef::Half
                            )
                        {
                            select_positions.push(idx);
                            group_ids.insert(id);
                            visited_sel[idx] = true;
                        }
                    }

                    let split_at = *select_positions.last().unwrap() + 1;
                    let dynamic_uniform = !is_uniform;
                    if dynamic_uniform
                        && self.pixel_stage
                        && !self.pixel_gate_helper_safe(
                            &group_ids,
                            &forward_uses,
                            &feeds_branch,
                            shader_has_helper_op,
                        )
                    {
                        continue;
                    }
                    for take_true in [true, false] {
                        if let Some((moved, stats)) = self.private_material_arm(
                            body,
                            &select_positions,
                            &group_ids,
                            take_true,
                            dynamic_uniform,
                            &uses,
                            &effects,
                        ) {
                            if best.as_ref().is_none_or(|(c, _)| stats.cost > *c) {
                                best = Some((
                                    stats.cost,
                                    Gate {
                                        condition: cond,
                                        take_true,
                                        dynamic_uniform,
                                        select_positions: select_positions.clone(),
                                        split_at,
                                        moved,
                                    },
                                ));
                            }
                        }
                    }
                }
                if let Some((_, gate)) = best {
                    let arm = self.split_material_arm(b, gate);
                    skip_arms.insert(arm);
                    remaining -= 1;
                    round_emitted = true;
                }
            }
            if !round_emitted {
                break;
            }
        }
    }

    /// Returns `(cost, is_tex, is_mem)` if `id` is a side-effect-free,
    /// derivative-free, wave-independent operation safe to move into a
    /// guarded branch arm. Returns `None` for any disallowed operation.
    fn safe_speculative_op(&self, id: u32, effects: &[Effect]) -> Option<(u32, bool, bool)> {
        if matches!(self.class(effects, id), Effect::Writes | Effect::Lanes) {
            return None;
        }
        match &self.insts[id as usize].op {
            Op::Bin(Bin::SDiv | Bin::UDiv | Bin::URem, ..) => Some((2, false, false)),
            Op::Bin(..) | Op::Cast(..) | Op::Cmp(..) | Op::Extract(..) | Op::Select(..) => {
                Some((1, false, false))
            }
            Op::Call(f, args) => {
                let name = self.funcs[*f as usize].name.as_str();
                if self.material_read(id).is_some()
                    || name.starts_with("dx.op.textureLoad.")
                    || name.starts_with("dx.op.sampleLevel.")
                    || name.starts_with("dx.op.sampleCmpLevelZero.")
                    || name.starts_with("dx.op.textureGather.")
                    || name.starts_with("dx.op.textureGatherCmp.")
                {
                    return Some((10, true, true));
                }
                if name.starts_with("dx.op.rawBufferLoad.") || name.starts_with("dx.op.bufferLoad.")
                {
                    return Some((4, false, true));
                }
                if name.starts_with("dx.op.cbufferLoadLegacy.")
                    || name.starts_with("dx.op.cbufferLoad.")
                {
                    return Some((2, false, true));
                }
                if matches!(
                    name,
                    "dx.op.createHandleFromBinding"
                        | "dx.op.createHandleFromHeap"
                        | "dx.op.annotateHandle"
                        | "dx.op.getDimensions"
                ) {
                    return Some((1, false, false));
                }
                if matches!(
                    name,
                    "dx.op.dot2.f32"
                        | "dx.op.dot3.f32"
                        | "dx.op.dot4.f32"
                        | "dx.op.tertiary.f32"
                        | "dx.op.tertiary.f16"
                ) {
                    return Some((2, false, false));
                }
                if name == "dx.op.unary.f32" || name == "dx.op.unary.f16" {
                    let code = args.first().and_then(|&v| self.int_k(v)).map(|(_, k)| k);
                    // DXIL unary opcodes 83..=86 are screen-space derivatives
                    // (DerivCoarseX/Y, DerivFineX/Y); never hoist across control flow.
                    if matches!(code, Some(83..=86)) {
                        return None;
                    }
                    let cost = if matches!(code, Some(12..=25)) { 2 } else { 1 };
                    return Some((cost, false, false));
                }
                if matches!(
                    name,
                    "dx.op.binary.f32"
                        | "dx.op.binary.f16"
                        | "dx.op.unary.i32"
                        | "dx.op.binary.i32"
                        | "dx.op.tertiary.i32"
                        | "dx.op.unaryBits.i32"
                        | "dx.op.isSpecialFloat.f32"
                        | "dx.op.isSpecialFloat.f16"
                        | "dx.op.legacyF16ToF32"
                        | "dx.op.legacyF32ToF16"
                        | "dx.op.makeDouble"
                        | "dx.op.splitDouble"
                ) {
                    return Some((1, false, false));
                }
                None
            }
            _ => None,
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn private_material_arm(
        &self,
        body: &[u32],
        select_positions: &[usize],
        group_ids: &FxHashSet<u32>,
        take_true: bool,
        dynamic_uniform: bool,
        uses: &[usize],
        effects: &[Effect],
    ) -> Option<(Vec<u32>, ConeStats)> {
        let last_pos = *select_positions.last()?;
        let mut needed: FxHashMap<u32, usize> = FxHashMap::default();
        for &pos in select_positions {
            let id = body[pos];
            let Op::Select(_, t, f) = self.insts[id as usize].op else {
                return None;
            };
            // All results become parallel PHIs at the join. A later select in this
            // group cannot consume an earlier result in the same group.
            if [t, f]
                .iter()
                .any(|v| matches!(v, V::Inst(i) if group_ids.contains(i)))
            {
                return None;
            }
            let chosen = if take_true { t } else { f };
            if let V::Inst(src) = chosen {
                *needed.entry(src).or_default() += 1;
            }
        }
        if needed.is_empty() {
            return None;
        }
        let mut moved = Vec::new();
        let mut cost = 0u32;
        let mut tex_ops = 0u32;
        let mut mem_ops = 0u32;
        for &id in body[..last_pos].iter().rev().take(MAX_SCAN_BACK) {
            if group_ids.contains(&id) {
                continue;
            }
            let Some((op_cost, is_tex, is_mem)) = self.safe_speculative_op(id, effects) else {
                // Hard fence: never move loads or expressions across stores,
                // barriers, wave ops, derivatives, or unknown calls.
                break;
            };
            // Only move instructions whose EVERY user in the entire function is
            // already inside this private arm (external uses pin the def in `b`).
            if needed.get(&id) != Some(&uses[id as usize]) {
                continue;
            }
            moved.push(id);
            cost = cost.saturating_add(op_cost);
            tex_ops += u32::from(is_tex);
            mem_ops += u32::from(is_mem);
            for_each_operand(&self.insts[id as usize].op, |v| {
                if let V::Inst(src) = v {
                    *needed.entry(src).or_default() += 1;
                }
            });
        }
        let stats = ConeStats {
            cost,
            tex_ops,
            mem_ops,
            insts: moved.len(),
        };
        let worthwhile = if dynamic_uniform {
            stats.cost >= WAVE_SKIP_MIN_COST
                && (stats.tex_ops >= 1
                    || stats.mem_ops >= 3
                    || stats.insts >= WAVE_SKIP_MIN_PURE_INSTS)
        } else {
            stats.cost >= UNIFORM_MIN_COST
                && (stats.mem_ops >= 1 || stats.insts >= UNIFORM_MIN_PURE_INSTS)
        };
        if !worthwhile {
            return None;
        }
        moved.reverse();
        Some((moved, stats))
    }

    fn split_material_arm(&mut self, b: usize, gate: Gate) -> usize {
        let arm = self.new_block();
        let join = self.new_block();
        let mut body = std::mem::take(&mut self.blocks[b].body);
        self.blocks[join].body = body.split_off(gate.split_at);
        let selects: Vec<u32> = gate.select_positions.iter().map(|&p| body[p]).collect();
        let select_set: FxHashSet<u32> = selects.iter().copied().collect();
        let mut moving = gate.moved.iter().copied().peekable();
        body.retain(|id| {
            if moving.next_if_eq(id).is_some() {
                return false;
            }
            !select_set.contains(id)
        });
        self.blocks[b].body = body;
        self.blocks[arm].body = gate.moved;

        // Retarget outgoing edges of `b` (including self-loops `b -> b`) so PHIs
        // in successors receive incoming edges from `join`.
        let term = self.blocks[b].term.take();
        for &succ in successors(term).iter() {
            for &phi in &self.blocks[succ].phis {
                if let Op::Phi(ref mut incoming) = self.insts[phi as usize].op {
                    for (_, pred) in incoming {
                        if *pred == b {
                            *pred = join;
                        }
                    }
                }
            }
        }
        self.blocks[join].term = term;
        self.blocks[arm].term = Some(Term::Br(join));

        if gate.dynamic_uniform {
            // Emit `pred = take_true ? cond : !cond`, `any = waveAnyTrue(pred)`,
            // `CondBr(any, arm, join)`. Inside `arm`, keep exact per-lane
            // `Select(cond, t, f)` so inactive lanes in a mixed wave still
            // produce `bypass` identically.
            let i1_ty = self.int(1);
            let i32_ty = self.int(32);
            let vote_pred = if gate.take_true {
                gate.condition
            } else {
                let true_v = self.bool(true);
                let not_id = self.insts.len() as u32;
                self.insts.push(Inst {
                    ty: i1_ty,
                    op: Op::Bin(Bin::Xor, gate.condition, true_v),
                });
                self.blocks[b].body.push(not_id);
                V::Inst(not_id)
            };
            let sig = self.func_ty(i1_ty, vec![i32_ty, i1_ty]);
            self.ptr(sig);
            let V::Func(f_any) =
                self.function("dx.op.waveAnyTrue", sig, Some(Attr::NoUnwind), false)
            else {
                unreachable!()
            };
            let op_any = self.i32(113);
            let any_id = self.insts.len() as u32;
            self.insts.push(Inst {
                ty: i1_ty,
                op: Op::Call(f_any, vec![op_any, vote_pred]),
            });
            self.blocks[b].body.push(any_id);
            self.blocks[b].term = Some(Term::CondBr(V::Inst(any_id), arm, join));

            for &id in &selects {
                let ty = self.insts[id as usize].ty;
                let Op::Select(cond, t, f) = self.insts[id as usize].op else {
                    unreachable!()
                };
                let bypass = if gate.take_true { f } else { t };
                let arm_sel_id = self.insts.len() as u32;
                self.insts.push(Inst {
                    ty,
                    op: Op::Select(cond, t, f),
                });
                self.blocks[arm].body.push(arm_sel_id);
                self.insts[id as usize].op = Op::Phi(vec![(V::Inst(arm_sel_id), arm), (bypass, b)]);
            }
        } else {
            let (yes, no) = if gate.take_true { (arm, join) } else { (join, arm) };
            self.blocks[b].term = Some(Term::CondBr(gate.condition, yes, no));
            for &id in &selects {
                let Op::Select(_, t, f) = self.insts[id as usize].op else {
                    unreachable!()
                };
                let (taken, bypass) = if gate.take_true { (t, f) } else { (f, t) };
                self.insts[id as usize].op = Op::Phi(vec![(taken, arm), (bypass, b)]);
            }
        }
        self.blocks[join].phis = selects;
        arm
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::emit::bitcode::pred;

    #[test]
    fn wave_fast_skip_emits_wave_any_true_and_preserves_mixed_lane_select() {
        let mut s = crate::emit::shader::Shader::new(false);
        let b = s.entry;
        let ptr_c = s.m.global("gc", s.t.i32, 3);
        let ptr_x = s.m.global("gx", s.t.f32, 3);
        let ptr_o0 = s.m.global("go0", s.t.f32, 3);
        let ptr_o1 = s.m.global("go1", s.t.f32, 3);
        let lane = s.op(b, "waveGetLaneIndex", Attr::ReadNone, s.t.i32, 111, &[]);
        let c_val = s.m.load(b, ptr_c);
        let x = s.m.load(b, ptr_x);
        let sum_lane = s.m.bin(b, Bin::Add, c_val, lane);
        let zero_i = s.m.i32(0);
        let cond = s.m.cmp(b, pred::NE, sum_lane, zero_i);
        // Build an expensive private RGB cone (18 pure ALU + FMad ops) feeding two selects.
        let one = s.m.f32(1.0f32.to_bits());
        let mut acc = x;
        for _ in 0..16 {
            acc = s.op(b, "tertiary.f32", Attr::ReadNone, s.t.f32, 46, &[acc, x, one]);
        }
        let r0 = s.op(b, "unary.f32", Attr::ReadNone, s.t.f32, 24, &[acc]);
        let r1 = s.m.bin(b, Bin::Mul, acc, one);
        let zero_f = s.m.f32(0.0f32.to_bits());
        let sel0 = s.m.select(b, cond, r0, zero_f);
        let sel1 = s.m.select(b, cond, r1, zero_f);
        s.m.store(b, ptr_o0, sel0);
        s.m.store(b, ptr_o1, sel1);
        s.m.terminate(b, Term::Ret);

        let before_blocks = s.m.blocks.len();
        s.m.guard_material_work_with(false, true, true);
        assert_eq!(s.m.blocks.len(), before_blocks + 2, "expected arm + join blocks");
        let any_calls: usize = s.m.blocks[b]
            .body
            .iter()
            .filter(|&&id| s.m.call_args(V::Inst(id), "dx.op.waveAnyTrue").is_some())
            .count();
        assert_eq!(any_calls, 1, "per-lane gate must emit dx.op.waveAnyTrue");
        // Verify arm still executes per-lane Select(cond, t, f) for both results.
        let arm = before_blocks;
        let arm_selects = s.m.blocks[arm]
            .body
            .iter()
            .filter(|&&id| matches!(s.m.insts[id as usize].op, Op::Select(c, _, _) if c == cond))
            .count();
        assert_eq!(arm_selects, 2, "arm must preserve per-lane selects for mixed waves");
        // Join block has both PHIs merging arm select and bypass zero.
        let join = before_blocks + 1;
        assert_eq!(s.m.blocks[join].phis.len(), 2);
    }

    #[test]
    fn inverted_polarity_wave_fast_skip_emits_xor_and_wave_any_true() {
        let mut s = crate::emit::shader::Shader::new(false);
        let b = s.entry;
        let ptr_x = s.m.global("ix", s.t.f32, 3);
        let ptr_o = s.m.global("io", s.t.f32, 3);
        let lane = s.op(b, "waveGetLaneIndex", Attr::ReadNone, s.t.i32, 111, &[]);
        let zero_i = s.m.i32(0);
        let cond = s.m.cmp(b, pred::EQ, lane, zero_i);
        let x = s.m.load(b, ptr_x);
        let one = s.m.f32(1.0f32.to_bits());
        let mut acc = x;
        for _ in 0..18 {
            acc = s.op(b, "tertiary.f32", Attr::ReadNone, s.t.f32, 46, &[acc, x, one]);
        }
        let zero_f = s.m.f32(0.0f32.to_bits());
        // Heavy cone is on the FALSE arm (`take_true == false`).
        let sel = s.m.select(b, cond, zero_f, acc);
        s.m.store(b, ptr_o, sel);
        s.m.terminate(b, Term::Ret);

        let before = s.m.blocks.len();
        s.m.guard_material_work_with(false, true, true);
        assert_eq!(s.m.blocks.len(), before + 2);
        let has_not = s.m.blocks[b]
            .body
            .iter()
            .any(|&id| matches!(s.m.insts[id as usize].op, Op::Bin(Bin::Xor, c, _) if c == cond));
        assert!(has_not, "false-arm wave skip must negate cond before waveAnyTrue");
    }

    #[test]
    fn loop_lighting_gate_retargets_self_loop_phis_cleanly() {
        let mut s = crate::emit::shader::Shader::new(false);
        let entry = s.entry;
        let loop_b = s.m.new_block();
        let exit_b = s.m.new_block();
        let ptr_x = s.m.global("lx", s.t.f32, 3);
        let ptr_o = s.m.global("lo", s.t.f32, 3);
        let x = s.m.load(entry, ptr_x);
        let zero_i = s.m.i32(0);
        let one_i = s.m.i32(1);
        let four_i = s.m.i32(4);
        s.m.terminate(entry, Term::Br(loop_b));

        let iv_id = s.m.insts.len() as u32;
        s.m.insts.push(Inst { ty: s.t.i32, op: Op::Phi(vec![(zero_i, entry)]) });
        s.m.blocks[loop_b].phis.push(iv_id);
        let iv = V::Inst(iv_id);
        let lane = s.op(loop_b, "waveGetLaneIndex", Attr::ReadNone, s.t.i32, 111, &[]);
        let cond = s.m.cmp(loop_b, pred::NE, lane, iv);
        let one_f = s.m.f32(1.0f32.to_bits());
        let mut acc = x;
        for _ in 0..18 {
            acc = s.op(loop_b, "tertiary.f32", Attr::ReadNone, s.t.f32, 46, &[acc, x, one_f]);
        }
        let zero_f = s.m.f32(0.0f32.to_bits());
        let sel = s.m.select(loop_b, cond, acc, zero_f);
        s.m.store(loop_b, ptr_o, sel);
        let next_iv = s.m.bin(loop_b, Bin::Add, iv, one_i);
        let keep = s.m.cmp(loop_b, pred::IULT, next_iv, four_i);
        if let Op::Phi(ref mut inc) = s.m.insts[iv_id as usize].op {
            inc.push((next_iv, loop_b));
        }
        s.m.terminate(loop_b, Term::CondBr(keep, loop_b, exit_b));
        s.m.terminate(exit_b, Term::Ret);

        let before = s.m.blocks.len();
        s.m.guard_material_work_with(false, true, true);
        assert_eq!(s.m.blocks.len(), before + 2, "loop block must split when allow_loops=true");
        let join = before + 1;
        // Self-loop backedge PHI in `loop_b` must now name `join` instead of `loop_b`.
        let Op::Phi(ref inc) = s.m.insts[iv_id as usize].op else { unreachable!() };
        assert!(inc.contains(&(zero_i, entry)));
        assert!(inc.contains(&(next_iv, join)));
        assert!(!inc.iter().any(|&(_, p)| p == loop_b));
    }

    #[test]
    fn side_effect_fence_blocks_moving_across_store() {
        let mut s = crate::emit::shader::Shader::new(false);
        let b = s.entry;
        let ptr_x = s.m.global("fx", s.t.f32, 3);
        let ptr_side = s.m.global("fside", s.t.f32, 3);
        let ptr_o = s.m.global("fo", s.t.f32, 3);
        let lane = s.op(b, "waveGetLaneIndex", Attr::ReadNone, s.t.i32, 111, &[]);
        let zero_i = s.m.i32(0);
        let cond = s.m.cmp(b, pred::NE, lane, zero_i);
        let x = s.m.load(b, ptr_x);
        let one = s.m.f32(1.0f32.to_bits());
        let mut acc = x;
        for _ in 0..18 {
            acc = s.op(b, "tertiary.f32", Attr::ReadNone, s.t.f32, 46, &[acc, x, one]);
        }
        // Intervening store acts as a hard fence between `acc` and `sel`.
        s.m.store(b, ptr_side, one);
        let zero_f = s.m.f32(0.0f32.to_bits());
        let sel = s.m.select(b, cond, acc, zero_f);
        s.m.store(b, ptr_o, sel);
        s.m.terminate(b, Term::Ret);

        let before = s.m.blocks.len();
        s.m.guard_material_work_with(false, true, true);
        assert_eq!(s.m.blocks.len(), before, "store fence must block speculative motion");
    }

    #[test]
    fn wave_fast_skip_compute_shader_passes_dxil_validation() {
        let mut s = crate::emit::shader::Shader::new(false);
        s.threads = Some([64, 1, 1]);
        s.lds_dwords = 4;
        let b = s.entry;
        let lds = s.lds();
        let tid = s.op(b, "flattenedThreadIdInGroup.i32", Attr::ReadNone, s.t.i32, 96, &[]);
        let zero_i = s.m.i32(0);
        let one_i = s.m.i32(1);
        let p0 = s.m.element(b, lds, zero_i);
        let p1 = s.m.element(b, lds, one_i);
        let raw_x = s.m.load(b, p0);
        let x = s.m.cast(b, super::super::Cast::Bitcast, raw_x, s.t.f32);
        let cond = s.m.cmp(b, pred::NE, tid, zero_i);
        let one_f = s.m.f32(1.0f32.to_bits());
        let mut acc = x;
        for _ in 0..18 {
            acc = s.op(b, "tertiary.f32", Attr::ReadNone, s.t.f32, 46, &[acc, x, one_f]);
        }
        let zero_f = s.m.f32(0.0f32.to_bits());
        let sel = s.m.select(b, cond, acc, zero_f);
        let out_bits = s.m.cast(b, super::super::Cast::Bitcast, sel, s.t.i32);
        s.m.store(b, p1, out_bits);
        s.m.terminate(b, Term::Ret);

        // `finish()` runs `optimise`, then `guard_material_work()`, then sets `WAVE_OPS`.
        let mut blob = s.finish();
        if let Some(path) = crate::emit::validator::Validator::default_path() {
            let mut v = crate::emit::validator::Validator::load(Some(&path))
                .expect("load dxil.dll");
            v.validate(&mut blob)
                .expect("DXIL validation of wave-fast-skip guarded compute shader");
        }
    }

    #[test]
    fn pixel_stage_allows_derivative_free_wave_any_true_skip_and_blocks_derivatives() {
        // 1. Derivative-free pixel shader (e.g. deferred PBR lighting) MUST allow dynamic waveAnyTrue skip.
        let mut s = crate::emit::shader::Shader::new(true);
        let b = s.entry;
        let ptr_x = s.m.global("px", s.t.f32, 3);
        let ptr_o = s.m.global("po", s.t.f32, 3);
        let lane = s.op(b, "waveGetLaneIndex", Attr::ReadNone, s.t.i32, 111, &[]);
        let zero_i = s.m.i32(0);
        let cond = s.m.cmp(b, pred::NE, lane, zero_i);
        let x = s.m.load(b, ptr_x);
        let one = s.m.f32(1.0f32.to_bits());
        let mut acc = x;
        for _ in 0..18 {
            acc = s.op(b, "tertiary.f32", Attr::ReadNone, s.t.f32, 46, &[acc, x, one]);
        }
        let zero_f = s.m.f32(0.0f32.to_bits());
        let sel = s.m.select(b, cond, acc, zero_f);
        s.m.store(b, ptr_o, sel);
        s.m.terminate(b, Term::Ret);

        let before = s.m.blocks.len();
        s.m.guard_material_work_with(false, true, true);
        assert_eq!(
            s.m.blocks.len(),
            before + 2,
            "derivative-free pixel shader must allow dynamic waveAnyTrue skip"
        );

        // 2. Pixel shader whose gated select feeds a downstream derivative (`DerivCoarseX`, op 83)
        //    MUST block dynamic waveAnyTrue skip to protect helper-lane quad finite differences.
        let mut sd = crate::emit::shader::Shader::new(true);
        let bd = sd.entry;
        let ptr_xd = sd.m.global("pxd", sd.t.f32, 3);
        let ptr_od = sd.m.global("pod", sd.t.f32, 3);
        let laned = sd.op(bd, "waveGetLaneIndex", Attr::ReadNone, sd.t.i32, 111, &[]);
        let zero_id = sd.m.i32(0);
        let condd = sd.m.cmp(bd, pred::NE, laned, zero_id);
        let xd = sd.m.load(bd, ptr_xd);
        let oned = sd.m.f32(1.0f32.to_bits());
        let mut accd = xd;
        for _ in 0..18 {
            accd = sd.op(bd, "tertiary.f32", Attr::ReadNone, sd.t.f32, 46, &[accd, xd, oned]);
        }
        let zero_fd = sd.m.f32(0.0f32.to_bits());
        let seld = sd.m.select(bd, condd, accd, zero_fd);
        let ddx = sd.op(bd, "unary.f32", Attr::ReadNone, sd.t.f32, 83, &[seld]);
        sd.m.store(bd, ptr_od, ddx);
        sd.m.terminate(bd, Term::Ret);

        let before_d = sd.m.blocks.len();
        sd.m.guard_material_work_with(false, true, true);
        assert_eq!(
            sd.m.blocks.len(),
            before_d,
            "downstream derivative must block dynamic pixel waveAnyTrue skip"
        );

        // 3. Pixel shader whose gated select feeds an implicit-LOD sample (`dx.op.sample.f32`, op 60)
        //    MUST block dynamic waveAnyTrue skip.
        let mut ss = crate::emit::shader::Shader::new(true);
        let bs = ss.entry;
        let ptr_xs = ss.m.global("pxs", ss.t.f32, 3);
        let ptr_os = ss.m.global("pos", ss.t.f32, 3);
        let lanes = ss.op(bs, "waveGetLaneIndex", Attr::ReadNone, ss.t.i32, 111, &[]);
        let zero_is = ss.m.i32(0);
        let conds = ss.m.cmp(bs, pred::NE, lanes, zero_is);
        let xs = ss.m.load(bs, ptr_xs);
        let ones = ss.m.f32(1.0f32.to_bits());
        let mut accs = xs;
        for _ in 0..18 {
            accs = ss.op(bs, "tertiary.f32", Attr::ReadNone, ss.t.f32, 46, &[accs, xs, ones]);
        }
        let zero_fs = ss.m.f32(0.0f32.to_bits());
        let sels = ss.m.select(bs, conds, accs, zero_fs);
        let h_ty = ss.m.named_struct("dx.types.Handle", vec![ss.t.i32]);
        let r_ty = ss.m.named_struct("dx.types.ResRet.f32", vec![ss.t.f32; 4]);
        let undef_h = ss.m.undef(h_ty);
        let undef_f = ss.m.undef(ss.t.f32);
        let undef_i = ss.m.undef(ss.t.i32);
        let smp = ss.op(
            bs,
            "sample.f32",
            Attr::ReadOnly,
            r_ty,
            60,
            &[undef_h, undef_h, sels, zero_fs, undef_f, undef_f, undef_i, undef_i, undef_i, undef_f],
        );
        let smp0 = ss.m.extract(bs, smp, 0);
        ss.m.store(bs, ptr_os, smp0);
        ss.m.terminate(bs, Term::Ret);

        let before_s = ss.m.blocks.len();
        ss.m.guard_material_work_with(false, true, true);
        assert_eq!(
            ss.m.blocks.len(),
            before_s,
            "downstream implicit-LOD sample must block dynamic pixel waveAnyTrue skip"
        );
    }

    #[test]
    fn interleaved_rgb_selects_group_to_gate_shared_texture_load() {
        let mut s = crate::emit::shader::Shader::new(false);
        let b = s.entry;
        let ptr_c = s.m.global("gc", s.t.i32, 3);
        let ptr_o = s.m.global("go", s.t.f32, 3);
        let h_ty = s.m.named_struct("dx.types.Handle", vec![s.t.i32]);
        let r_ty = s.m.named_struct("dx.types.ResRet.f32", vec![s.t.f32; 4]);
        let i8t = s.m.int(8);
        let bind_ty = s.m.named_struct("dx.types.ResBind", vec![s.t.i32, s.t.i32, s.t.i32, i8t]);
        let k0 = s.m.i32(0);
        let k8_0 = s.m.i8(0);
        let bfalse = s.m.bool(false);
        let bind = s.m.aggregate(bind_ty, &[k0, k0, k0, k8_0]);
        let tex_h = s.op(b, "createHandleFromBinding", Attr::ReadNone, h_ty, 217, &[bind, k0, bfalse]);
        let samp_h = s.op(b, "createHandleFromBinding", Attr::ReadNone, h_ty, 217, &[bind, k0, bfalse]);
        let _ = ptr_c;
        let gid = s.op(b, "groupId.i32", Attr::ReadNone, s.t.i32, 94, &[k0]);
        let cond = s.m.cmp(b, pred::NE, gid, k0);
        let zero_f = s.m.f32(0.0f32.to_bits());
        let two_f = s.m.f32(2.0f32.to_bits());
        let undef_i = s.m.undef(s.t.i32);
        let undef_f = s.m.undef(s.t.f32);
        // Shared texture sample whose R/G/B extracts & selects are interleaved with ALU ops.
        let sample = s.op(
            b,
            "sampleLevel.f32",
            Attr::ReadOnly,
            r_ty,
            62,
            &[tex_h, samp_h, zero_f, zero_f, undef_f, undef_f, undef_i, undef_i, undef_i, zero_f],
        );
        let r0 = s.m.extract(b, sample, 0);
        let r1 = s.m.bin(b, Bin::Mul, r0, two_f);
        let sel_r = s.m.select(b, cond, r1, zero_f);
        let g0 = s.m.extract(b, sample, 1);
        let g1 = s.m.bin(b, Bin::Mul, g0, two_f);
        let sel_g = s.m.select(b, cond, g1, zero_f);
        let b0 = s.m.extract(b, sample, 2);
        let b1 = s.m.bin(b, Bin::Mul, b0, two_f);
        let sel_b = s.m.select(b, cond, b1, zero_f);
        let rg = s.m.bin(b, Bin::Add, sel_r, sel_g);
        let rgb = s.m.bin(b, Bin::Add, rg, sel_b);
        s.m.store(b, ptr_o, rgb);
        s.m.terminate(b, Term::Ret);

        let before = s.m.blocks.len();
        s.m.guard_material_work_with(true, true, true);
        assert_eq!(s.m.blocks.len(), before + 2, "interleaved RGB selects must group into one gate");
        let arm = before;
        let arm_has_sample = s.m.blocks[arm]
            .body
            .iter()
            .any(|&id| s.m.call_args(V::Inst(id), "dx.op.sampleLevel.f32").is_some());
        assert!(arm_has_sample, "shared sampleLevel must move into the guarded arm");
    }

    #[test]
    fn derivative_opcode_blocks_hoisting_into_gate() {
        let mut s = crate::emit::shader::Shader::new(false);
        let b = s.entry;
        let ptr_x = s.m.global("dx", s.t.f32, 3);
        let ptr_o = s.m.global("do", s.t.f32, 3);
        let lane = s.op(b, "waveGetLaneIndex", Attr::ReadNone, s.t.i32, 111, &[]);
        let zero_i = s.m.i32(0);
        let cond = s.m.cmp(b, pred::NE, lane, zero_i);
        let x = s.m.load(b, ptr_x);
        let one = s.m.f32(1.0f32.to_bits());
        let mut acc = x;
        for _ in 0..18 {
            acc = s.op(b, "tertiary.f32", Attr::ReadNone, s.t.f32, 46, &[acc, x, one]);
        }
        // DXIL opcode 83 = DerivCoarseX; must act as a hard non-movable op.
        let ddx = s.op(b, "unary.f32", Attr::ReadNone, s.t.f32, 83, &[acc]);
        let zero_f = s.m.f32(0.0f32.to_bits());
        let sel = s.m.select(b, cond, ddx, zero_f);
        s.m.store(b, ptr_o, sel);
        s.m.terminate(b, Term::Ret);

        let before = s.m.blocks.len();
        s.m.guard_material_work_with(false, true, true);
        assert_eq!(s.m.blocks.len(), before, "derivative opcodes 83..=86 must never move into a gate");
    }

    #[test]
    fn wave_fast_skip_derivative_free_pixel_shader_passes_dxil_validation() {
        struct ResetWave(Option<bool>);
        impl Drop for ResetWave {
            fn drop(&mut self) {
                crate::emit::lower::TEST_HOST_WAVE32.set(self.0);
            }
        }
        let _wave_guard = ResetWave(crate::emit::lower::TEST_HOST_WAVE32.get());
        crate::emit::lower::TEST_HOST_WAVE32.set(Some(true));

        let mut s = crate::emit::shader::Shader::new(true);
        s.outputs.push(crate::emit::container::SigElement {
            name: "SV_Target".into(),
            index: 0,
            kind: 16,
            comp: 9,
            interp: 0,
            row: Some(0),
            col: 0,
            cols: 4,
            usage: 0xF,
            half: false,
        });
        let b = s.entry;
        let (i32t, f32t, void) = (s.t.i32, s.t.f32, s.t.void);
        let srv = s.root_srv_handle(0);
        let undef = s.m.undef(i32t);
        let k0 = s.m.i32(0);
        let k4 = s.m.i32(4);
        let m2 = s.m.i8(3);
        let ld = s.op(b, "rawBufferLoad.f32", Attr::ReadOnly, s.t.res_ret, 139, &[srv, k0, undef, m2, k4]);
        let x = s.m.extract(b, ld, 0);
        let flag = s.m.extract(b, ld, 1);
        let zero_f = s.m.f32(0.0f32.to_bits());
        let one_f = s.m.f32(1.0f32.to_bits());
        let cond = s.m.cmp(b, pred::OGT, flag, zero_f);
        let mut acc = x;
        for _ in 0..18 {
            acc = s.op(b, "tertiary.f32", Attr::ReadNone, f32t, 46, &[acc, x, one_f]);
        }
        let sel = s.m.select(b, cond, acc, zero_f);
        for col in 0..4u8 {
            let c8 = s.m.i8(col);
            s.op(b, "storeOutput.f32", Attr::NoUnwind, void, 5, &[k0, k0, c8, sel]);
        }
        s.m.terminate(b, Term::Ret);

        let before = s.m.blocks.len();
        s.m.guard_material_work_with(false, true, true);
        assert_eq!(s.m.blocks.len(), before + 2, "derivative-free pixel shader must emit waveAnyTrue fast-skip");
        assert!(
            s.m.blocks.iter().flat_map(|blk| blk.body.iter()).any(|&id| s.m.dx_code(id) == Some(113)),
            "pixel wave fast-skip must emit dx.op.waveAnyTrue (113)"
        );

        let mut blob = s.finish();
        #[cfg(windows)]
        if let Some(path) = crate::emit::validator::Validator::default_path() {
            let mut v = crate::emit::validator::Validator::load(Some(&path))
                .expect("load dxil.dll");
            v.validate(&mut blob)
                .expect("DXIL validation of derivative-free pixel wave fast-skip shader");
        }
    }

    #[test]
    fn large_rt_shader_above_2048_blocks_and_16_gates_gets_full_wave_fast_skip() {
        let mut s = crate::emit::shader::Shader::new(false);
        let entry = s.entry;
        let ptr_x = s.m.global("rx", s.t.f32, 3);
        let ptr_o = s.m.global("ro", s.t.f32, 3);
        let lane = s.op(entry, "waveGetLaneIndex", Attr::ReadNone, s.t.i32, 111, &[]);
        let zero_i = s.m.i32(0);
        let cond = s.m.cmp(entry, pred::NE, lane, zero_i);
        let x = s.m.load(entry, ptr_x);
        let one = s.m.f32(1.0f32.to_bits());
        let zero_f = s.m.f32(0.0f32.to_bits());

        // Create >2048 blocks (2100 linear blocks) containing 20 gateable cones (> old 16 cap).
        let mut prev = entry;
        let mut acc_out = zero_f;
        for idx in 0..2100usize {
            let blk = s.m.new_block();
            s.m.terminate(prev, Term::Br(blk));
            if idx < 20 {
                let mut acc = x;
                for _ in 0..18 {
                    acc = s.op(blk, "tertiary.f32", Attr::ReadNone, s.t.f32, 46, &[acc, x, one]);
                }
                let sel = s.m.select(blk, cond, acc, zero_f);
                acc_out = s.m.bin(blk, Bin::Add, acc_out, sel);
            }
            prev = blk;
        }
        s.m.store(prev, ptr_o, acc_out);
        s.m.terminate(prev, Term::Ret);

        let before = s.m.blocks.len();
        assert!(before > 2048 && before < MAX_BLOCKS_FOR_GATING);
        s.m.guard_material_work_with(false, true, true);
        // All 20 gates emitted -> 40 new blocks (arm + join per gate).
        assert_eq!(
            s.m.blocks.len(),
            before + 40,
            "all 20 gates in >2048-block shader must be emitted under 8192-block / 48-gate caps"
        );
    }
}
