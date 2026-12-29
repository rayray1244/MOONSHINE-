// VODKA Continued (MOONSHINE v0.13.0), 2026-12-29.
// Adapted from Larp More Better v0.9.1 (8e9044a, crates/larp-gpu/src/mesh_multidraw.rs),
// licensed under GPL-3.0-or-later. See ATTRIBUTION.md and LICENSE.
//! Pure-D3D12 `ExecuteIndirect` batching for Native (`hustler-pc`) mesh draws.
//!
//! Two lossless batching paths share validated D3D12 command signatures here:
//!
//! * **Path A (Contiguous Indirect Mesh Coalescing):** Consecutive `Work::Indirect { kind: 3 }`
//!   mesh draws sharing identical pipeline, render targets, fixed state, and root arguments whose
//!   argument offsets advance by a constant 12-, 16-, or 32-byte stride within the same live
//!   buffer collapse into one `ExecuteIndirect(sig, count, buffer, base_offset, None, 0)`.
//! * **Path B (Direct Mesh MultiDraw Packing):** Runs of `>= MIN_PACKED` consecutive
//!   `Work::Groups { count }` draws with identical pipeline, targets, and fixed state where at
//!   most two ascending root arguments (root CBV, root SRV, or root 32-bit constants) vary per
//!   draw are packed into persistently mapped upload memory (`views.tables`) with an x86-64
//!   write-combining `sfence` and emitted via one `ExecuteIndirect`, followed by `DirtyRootMask`
//!   invalidation on the command-list root tracker.
//!
//! Kill switch: `LARP_PC_MESH_MULTIDRAW=0` disables all mesh draw batching with instant fallback
//! to sequential `DispatchMesh` / `ExecuteIndirect(..., 1, ...)`.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, OnceLock};

use windows::Win32::Graphics::Direct3D12::*;
use windows::core::Interface;

use super::plan::{Plan, WordsAt};
use crate::d3d::err;

/// Size in bytes of `D3D12_DISPATCH_MESH_ARGUMENTS` (`ThreadGroupCountX/Y/Z`).
pub(crate) const DISPATCH_BYTES: u32 = 12;
pub(crate) const SLOT16: u32 = 16;
pub(crate) const SLOT32: u32 = 32;
/// Minimum run length before packing direct `DispatchMesh` calls into an `ExecuteIndirect` buffer.
pub(crate) const MIN_PACKED: usize = 3;
/// Maximum commands per coalesced or packed `ExecuteIndirect` call.
/// Keeps packed upload runs strictly within one 64 KiB recorder piece (`256 * 144 = 36,864 <= 65,536`).
pub(crate) const MAX_BATCH: usize = 256;
/// Maximum total root payload dwords per packed record (32 dwords -> max stride 144 bytes).
pub(crate) const MAX_PACKED_DWORDS: usize = 32;
/// Required byte alignment for indirect `DispatchMesh` argument offsets.
pub(crate) const ARGUMENT_ALIGNMENT: u32 = 4;
/// Upper bound on cached root-modifying command signatures per renderer.
const MAX_PACKED_SIGNATURES: usize = 512;

/// `LARP_PC_MESH_MULTIDRAW=0` disables Native Mesh MultiDraw `ExecuteIndirect` batching.
#[inline]
pub(crate) fn enabled() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| {
        !std::env::var("LARP_PC_MESH_MULTIDRAW")
            .is_ok_and(|v| matches!(v.trim().to_ascii_lowercase().as_str(), "0" | "off" | "false" | "no"))
    })
}

/// Exact overflow-safe bounds check ensuring `[offset, offset + (count - 1) * stride + 12]`
/// fits inside a buffer span of `len` bytes.
#[inline]
pub(crate) fn argument_fits(len: u64, offset: u64, count: usize, stride: u32) -> bool {
    count != 0
        && (count as u64 - 1)
            .checked_mul(u64::from(stride))
            .and_then(|last| offset.checked_add(last))
            .and_then(|last| last.checked_add(u64::from(DISPATCH_BYTES)))
            .is_some_and(|end| end <= len)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum RootParameter {
    Constants(u32),
    Cbv,
    Srv,
    Uav,
    DescriptorTable,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[allow(dead_code)]
pub(crate) enum RootArgument {
    Constants { index: u32, offset: u32, count: u32 },
    Cbv(u32),
    Srv(u32),
    Uav(u32),
    DescriptorTable(u32),
}

/// Bitmask of graphics root parameters modified by an `ExecuteIndirect` call.
/// Per D3D12 spec, those root parameters become undefined after `ExecuteIndirect`
/// and must be invalidated in the recorder's root-state tracker.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[must_use]
pub(crate) struct DirtyRootMask(u64);

impl DirtyRootMask {
    #[inline]
    pub(crate) const fn bits(self) -> u64 {
        self.0
    }

    #[inline]
    pub(crate) fn slots(self) -> impl Iterator<Item = u32> {
        let mut bits = self.0;
        std::iter::from_fn(move || {
            if bits == 0 {
                return None;
            }
            let index = bits.trailing_zeros();
            bits &= bits - 1;
            Some(index)
        })
    }
}

/// Validated `D3D12_COMMAND_SIGNATURE_DESC` builder for mesh dispatches with optional
/// root constant / root view prefixes.
pub(crate) struct SignaturePlan {
    stride: u32,
    dirty: DirtyRootMask,
    arguments: Vec<D3D12_INDIRECT_ARGUMENT_DESC>,
}

impl SignaturePlan {
    #[inline]
    pub(crate) fn byte_stride(&self) -> u32 {
        self.stride
    }

    #[inline]
    pub(crate) fn dirty_roots(&self) -> DirtyRootMask {
        self.dirty
    }

    /// Validates ascending non-overlapping root arguments and appends `DispatchMesh`.
    /// Adjacent writes to one constant parameter coalesce into a single native descriptor.
    pub(crate) fn dispatch_mesh(parameters: &[RootParameter], roots: &[RootArgument], stride: u32) -> Result<Self, String> {
        let mut arguments: Vec<D3D12_INDIRECT_ARGUMENT_DESC> = Vec::with_capacity(roots.len() + 1);
        let mut previous: Option<(u32, Option<u32>)> = None;
        let mut dirty = DirtyRootMask::default();
        let mut at = 0u32;
        let mut alignment = 4u32;
        for &root in roots {
            let (index, constants) = match root {
                RootArgument::Constants { index, offset, count } => (index, Some((offset, count))),
                RootArgument::Cbv(index) | RootArgument::Srv(index) | RootArgument::Uav(index) => (index, None),
                RootArgument::DescriptorTable(_) => return Err("descriptor tables cannot be indirect arguments".into()),
            };
            if index >= 64 {
                return Err(format!("invalid root parameter index {index}"));
            }
            let parameter = parameters.get(index as usize);
            if let Some((offset, count)) = constants {
                let end = offset.checked_add(count).filter(|_| count > 0);
                if !matches!((end, parameter), (Some(end), Some(RootParameter::Constants(limit))) if end <= *limit && *limit <= 64) {
                    return Err(format!("invalid root constant range for parameter {index}"));
                }
            }
            let packed = match root {
                RootArgument::Constants { offset, count, .. } => Some((offset, count)),
                _ => None,
            };
            let mut merge = false;
            if let Some((last, last_end)) = previous {
                let after = last_end.zip(packed).is_some_and(|(end, (offset, _))| end <= offset);
                if !(last < index || (last == index && after)) {
                    return Err("indirect root arguments must ascend without overlap".into());
                }
                merge = last == index && last_end == packed.map(|(offset, _)| offset);
            }
            previous = Some((index, packed.map(|(offset, count)| offset + count)));
            dirty.0 |= 1u64 << index;
            let (ty, anonymous) = match root {
                RootArgument::Constants { offset, count, .. } => {
                    at = at.checked_add(count.checked_mul(4).ok_or("root constant byte overflow")?).ok_or("indirect record overflow")?;
                    if merge {
                        // SAFETY: previous argument was `D3D12_INDIRECT_ARGUMENT_TYPE_CONSTANT`.
                        unsafe {
                            arguments.last_mut().expect("previous constant argument").Anonymous.Constant.Num32BitValuesToSet += count;
                        }
                        continue;
                    }
                    (
                        D3D12_INDIRECT_ARGUMENT_TYPE_CONSTANT,
                        D3D12_INDIRECT_ARGUMENT_DESC_0 {
                            Constant: D3D12_INDIRECT_ARGUMENT_DESC_0_1 {
                                RootParameterIndex: index,
                                DestOffsetIn32BitValues: offset,
                                Num32BitValuesToSet: count,
                            },
                        },
                    )
                }
                RootArgument::Cbv(_) | RootArgument::Srv(_) | RootArgument::Uav(_) => {
                    if !at.is_multiple_of(8) {
                        return Err(format!("root view for parameter {index} is not 8-byte aligned in the record"));
                    }
                    at = at.checked_add(8).ok_or("indirect record overflow")?;
                    alignment = 8;
                    let (kind, ty, anonymous) = match root {
                        RootArgument::Cbv(_) => (
                            RootParameter::Cbv,
                            D3D12_INDIRECT_ARGUMENT_TYPE_CONSTANT_BUFFER_VIEW,
                            D3D12_INDIRECT_ARGUMENT_DESC_0 {
                                ConstantBufferView: D3D12_INDIRECT_ARGUMENT_DESC_0_2 { RootParameterIndex: index },
                            },
                        ),
                        RootArgument::Srv(_) => (
                            RootParameter::Srv,
                            D3D12_INDIRECT_ARGUMENT_TYPE_SHADER_RESOURCE_VIEW,
                            D3D12_INDIRECT_ARGUMENT_DESC_0 {
                                ShaderResourceView: D3D12_INDIRECT_ARGUMENT_DESC_0_3 { RootParameterIndex: index },
                            },
                        ),
                        _ => (
                            RootParameter::Uav,
                            D3D12_INDIRECT_ARGUMENT_TYPE_UNORDERED_ACCESS_VIEW,
                            D3D12_INDIRECT_ARGUMENT_DESC_0 {
                                UnorderedAccessView: D3D12_INDIRECT_ARGUMENT_DESC_0_4 { RootParameterIndex: index },
                            },
                        ),
                    };
                    if parameter != Some(&kind) {
                        return Err(format!("wrong root parameter type for index {index}"));
                    }
                    (ty, anonymous)
                }
                RootArgument::DescriptorTable(_) => unreachable!(),
            };
            if at > 64 * 4 {
                return Err("indirect root arguments exceed the D3D12 root budget".into());
            }
            arguments.push(D3D12_INDIRECT_ARGUMENT_DESC { Type: ty, Anonymous: anonymous });
        }
        let size = at.checked_add(DISPATCH_BYTES).ok_or("indirect record overflow")?;
        if stride < size || !stride.is_multiple_of(alignment) {
            return Err(format!("invalid indirect byte stride {stride} for {size} bytes and {alignment}-byte alignment"));
        }
        arguments.push(D3D12_INDIRECT_ARGUMENT_DESC { Type: D3D12_INDIRECT_ARGUMENT_TYPE_DISPATCH_MESH, ..Default::default() });
        Ok(Self { stride, dirty, arguments })
    }

    pub(crate) fn create(&self, device: &ID3D12Device, root: Option<&ID3D12RootSignature>) -> Result<ID3D12CommandSignature, String> {
        if root.is_some() != (self.dirty.0 != 0) {
            return Err("indirect root signature presence does not match the plan".into());
        }
        let desc = D3D12_COMMAND_SIGNATURE_DESC {
            ByteStride: self.stride,
            NumArgumentDescs: self.arguments.len() as u32,
            pArgumentDescs: self.arguments.as_ptr(),
            NodeMask: 0,
        };
        let mut signature: Option<ID3D12CommandSignature> = None;
        // SAFETY: `self.arguments` lives through the synchronous `CreateCommandSignature` call.
        unsafe { device.CreateCommandSignature(&desc, root, &mut signature) }.map_err(err("a mesh multidraw command signature"))?;
        signature.ok_or_else(|| "no mesh command signature returned".into())
    }
}

/// Reconstructs the root parameter table of a `hustler-pc` [`Plan`] for signature validation.
pub(crate) fn plan_root_parameters(plan: &Plan) -> Option<Vec<RootParameter>> {
    let mut params: Vec<Option<RootParameter>> = Vec::new();
    let mut set = |index: u32, kind: RootParameter| -> Option<()> {
        let idx = usize::try_from(index).ok()?;
        if idx >= 64 {
            return None;
        }
        if idx >= params.len() {
            params.resize(idx + 1, None);
        }
        params[idx] = Some(kind);
        Some(())
    };
    for stage in &plan.stages {
        if let Some(w) = &stage.words {
            match w.at {
                WordsAt::Constants { param } => set(param, RootParameter::Constants(w.count))?,
                WordsAt::View { param } => set(param, RootParameter::Cbv)?,
            }
        }
        for v in &stage.cbvs {
            set(v.param, RootParameter::Cbv)?;
        }
        for v in &stage.root_cbvs {
            set(v.param, RootParameter::Cbv)?;
        }
        for v in &stage.raw_srvs {
            set(v.param, RootParameter::Srv)?;
        }
        for v in &stage.structures {
            set(v.param, RootParameter::Srv)?;
            if let Some(places) = v.places {
                set(places, RootParameter::Uav)?;
            }
        }
        if let Some(pool) = stage.pool {
            set(pool, RootParameter::Uav)?;
        }
        if let Some(rt_counts) = stage.rt_counts {
            set(rt_counts, RootParameter::Uav)?;
        }
        for v in &stage.root_srvs {
            set(v.param, RootParameter::Srv)?;
        }
        for v in &stage.root_uavs {
            set(v.param, RootParameter::Uav)?;
        }
        for run in stage.srvs.iter().chain(&stage.uavs) {
            set(run.param, RootParameter::DescriptorTable)?;
        }
        for s in &stage.samplers {
            set(s.param, RootParameter::DescriptorTable)?;
        }
    }
    if let Some(param) = plan.words_root {
        set(param, RootParameter::Srv)?;
    }
    if let Some(param) = plan.system {
        set(param, RootParameter::DescriptorTable)?;
    }
    params.into_iter().collect()
}

/// One root argument packed per draw in a direct mesh multidraw upload record.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) enum PackedArg {
    Cbv { param: u32 },
    Srv { param: u32 },
    Constants { param: u32, count: u32 },
}

impl PackedArg {
    #[inline]
    pub(crate) const fn param(self) -> u32 {
        match self {
            Self::Cbv { param } | Self::Srv { param } | Self::Constants { param, .. } => param,
        }
    }

    #[inline]
    pub(crate) const fn dwords(self) -> u32 {
        match self {
            Self::Cbv { .. } | Self::Srv { .. } => 2,
            Self::Constants { count, .. } => count,
        }
    }

    #[inline]
    pub(crate) const fn is_view(self) -> bool {
        matches!(self, Self::Cbv { .. } | Self::Srv { .. })
    }

    #[inline]
    pub(crate) const fn to_root_argument(self) -> RootArgument {
        match self {
            Self::Cbv { param } => RootArgument::Cbv(param),
            Self::Srv { param } => RootArgument::Srv(param),
            Self::Constants { param, count } => RootArgument::Constants { index: param, offset: 0, count },
        }
    }
}

/// One or two strictly ascending root arguments packed before `DispatchMesh`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) struct PackedKey {
    pub(crate) first: PackedArg,
    pub(crate) second: Option<PackedArg>,
}

impl PackedKey {
    /// Builds a validated ascending `PackedKey` for 1 or 2 distinct root arguments.
    /// Returns `None` if parameters collide, exceed [`MAX_PACKED_DWORDS`], or if a second
    /// root view would fall on a non-8-byte-aligned offset.
    pub(crate) fn from_args(a: PackedArg, b: Option<PackedArg>) -> Option<Self> {
        let (first, second) = match b {
            None => (a, None),
            Some(b) if a.param() < b.param() => (a, Some(b)),
            Some(b) if b.param() < a.param() => (b, Some(a)),
            Some(_) => return None,
        };
        let mut dwords = first.dwords();
        if dwords == 0 {
            return None;
        }
        if let Some(s) = second {
            if s.dwords() == 0 {
                return None;
            }
            if s.is_view() && !dwords.is_multiple_of(2) {
                return None;
            }
            dwords = dwords.checked_add(s.dwords())?;
        }
        if (dwords as usize) > MAX_PACKED_DWORDS {
            return None;
        }
        Some(Self { first, second })
    }

    /// Computes the minimal `PackedKey` covering `existing` plus up to two new `PackedArg`s.
    /// Returns `None` if more than two distinct parameters are involved, if the same parameter
    /// disagrees on kind/count, or if alignment/budget constraints fail.
    pub(crate) fn merge(existing: Option<Self>, added: &[PackedArg]) -> Option<Self> {
        let mut slots: [Option<PackedArg>; 2] = match existing {
            Some(k) => [Some(k.first), k.second],
            None => [None, None],
        };
        for &arg in added {
            if slots[0] == Some(arg) || slots[1] == Some(arg) {
                continue;
            }
            if slots[0].is_some_and(|s| s.param() == arg.param()) || slots[1].is_some_and(|s| s.param() == arg.param()) {
                return None;
            }
            if slots[0].is_none() {
                slots[0] = Some(arg);
            } else if slots[1].is_none() {
                slots[1] = Some(arg);
            } else {
                return None;
            }
        }
        let a = slots[0]?;
        Self::from_args(a, slots[1])
    }

    #[inline]
    pub(crate) const fn payload_dwords(self) -> usize {
        self.first.dwords() as usize
            + match self.second {
                Some(s) => s.dwords() as usize,
                None => 0,
            }
    }

    #[inline]
    pub(crate) const fn byte_stride(self) -> u32 {
        let raw = (self.payload_dwords() as u32) * 4 + DISPATCH_BYTES;
        let align = if self.first.is_view() || matches!(self.second, Some(s) if s.is_view()) { 8 } else { 4 };
        raw.next_multiple_of(align)
    }

    #[inline]
    pub(crate) const fn stride_dwords(self) -> usize {
        (self.byte_stride() / 4) as usize
    }
}

/// Cached root-modifying command signature for packed direct mesh multidraw.
pub(crate) struct PackedCommandSignature {
    pub(crate) signature: ID3D12CommandSignature,
    pub(crate) stride: u32,
    pub(crate) dirty: DirtyRootMask,
}

/// Shared D3D12 command signatures for Native mesh multidraw (built once on `Renderer::new`).
pub(crate) struct MeshSignatureCache {
    stride12: ID3D12CommandSignature,
    stride16: ID3D12CommandSignature,
    stride32: ID3D12CommandSignature,
    packed: Mutex<HashMap<(usize, PackedKey), Option<Arc<PackedCommandSignature>>>>,
}

impl MeshSignatureCache {
    pub(crate) fn new(device: &ID3D12Device) -> Result<Self, String> {
        let dispatch = |stride| SignaturePlan::dispatch_mesh(&[], &[], stride)?.create(device, None);
        Ok(Self {
            stride12: dispatch(DISPATCH_BYTES)?,
            stride16: dispatch(SLOT16)?,
            stride32: dispatch(SLOT32)?,
            packed: Mutex::default(),
        })
    }

    #[inline]
    pub(crate) fn stride12(&self) -> &ID3D12CommandSignature {
        &self.stride12
    }

    /// Dispatch-only command signature for stride 12, 16, or 32 bytes.
    #[inline]
    pub(crate) fn dispatch_only(&self, stride: u32) -> &ID3D12CommandSignature {
        match stride {
            SLOT32 => &self.stride32,
            SLOT16 => &self.stride16,
            _ => &self.stride12,
        }
    }

    /// Resolves (or lazily creates and caches) a root-modifying packed mesh command signature
    /// for `(root_signature, key)`. Returns `None` if validation fails, the driver refuses it,
    /// or the cache cap is reached (caller falls back losslessly to sequential `DispatchMesh`).
    pub(crate) fn get_or_create_packed(
        &self,
        device: &ID3D12Device,
        root: &ID3D12RootSignature,
        plan: &Plan,
        key: PackedKey,
    ) -> Option<Arc<PackedCommandSignature>> {
        let map_key = (root.as_raw() as usize, key);
        {
            let guard = self.packed.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(found) = guard.get(&map_key) {
                return found.clone();
            }
            if guard.len() >= MAX_PACKED_SIGNATURES {
                return None;
            }
        }
        let made = Self::build_packed(device, root, plan, key);
        let mut guard = self.packed.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(existing) = guard.get(&map_key) {
            return existing.clone();
        }
        if guard.len() >= MAX_PACKED_SIGNATURES {
            return made;
        }
        guard.insert(map_key, made.clone());
        made
    }

    fn build_packed(device: &ID3D12Device, root: &ID3D12RootSignature, plan: &Plan, key: PackedKey) -> Option<Arc<PackedCommandSignature>> {
        let parameters = plan_root_parameters(plan)?;
        let mut roots = [key.first.to_root_argument(); 2];
        let count = if let Some(second) = key.second {
            roots[1] = second.to_root_argument();
            2
        } else {
            1
        };
        let sig_plan = SignaturePlan::dispatch_mesh(&parameters, &roots[..count], key.byte_stride()).ok()?;
        let signature = sig_plan.create(device, Some(root)).ok()?;
        Some(Arc::new(PackedCommandSignature {
            signature,
            stride: sig_plan.byte_stride(),
            dirty: sig_plan.dirty_roots(),
        }))
    }
}

/// Writes `groups_x.len()` 12-byte `D3D12_DISPATCH_MESH_ARGUMENTS` records `(x, 1, 1)` into
/// persistently mapped upload memory `dst` and issues an x86-64 `sfence` to publish WC writes.
///
/// # Safety
/// `dst` must be 4-byte aligned, writable for `groups_x.len() * 3` `u32` values, and exclusively
/// owned until the submitted GPU batch completes.
pub(crate) unsafe fn pack_dispatch_only(dst: *mut u32, groups_x: &[u32]) {
    // SAFETY: caller guarantees `dst` spans `groups_x.len() * 3` writable `u32`s.
    unsafe {
        let mut out = dst;
        for &x in groups_x {
            out.write(x);
            out.add(1).write(1);
            out.add(2).write(1);
            out = out.add(3);
        }
        #[cfg(target_arch = "x86_64")]
        std::arch::x86_64::_mm_sfence();
    }
}

/// Writes `groups_x.len()` packed `(root_args..., DispatchMesh(x, 1, 1), optional pad)` records
/// into persistently mapped upload memory `dst` and issues an x86-64 `sfence` to publish WC writes.
///
/// # Safety
/// `dst` must be writable for `groups_x.len() * key.stride_dwords()` `u32` values, 8-byte aligned
/// when `key` contains a root view, and exclusively owned until the submitted GPU batch completes.
pub(crate) unsafe fn pack_with_roots(dst: *mut u32, key: PackedKey, payload_words: &[u32], groups_x: &[u32]) {
    let payload_dwords = key.payload_dwords();
    let stride_dwords = key.stride_dwords();
    debug_assert_eq!(payload_words.len(), groups_x.len() * payload_dwords);
    debug_assert!(stride_dwords == payload_dwords + 3 || stride_dwords == payload_dwords + 4);
    let has_pad = stride_dwords == payload_dwords + 4;
    // SAFETY: caller guarantees `dst` spans `groups_x.len() * stride_dwords` writable `u32`s.
    unsafe {
        let mut out = dst;
        for (i, &x) in groups_x.iter().enumerate() {
            let src = payload_words.as_ptr().add(i * payload_dwords);
            std::ptr::copy_nonoverlapping(src, out, payload_dwords);
            out.add(payload_dwords).write(x);
            out.add(payload_dwords + 1).write(1);
            out.add(payload_dwords + 2).write(1);
            if has_pad {
                out.add(payload_dwords + 3).write(0);
            }
            out = out.add(stride_dwords);
        }
        #[cfg(target_arch = "x86_64")]
        std::arch::x86_64::_mm_sfence();
    }
}

#[cfg(test)]
mod tests {
    use super::super::bindings::tests::{Data, MESH, PIXEL};
    use super::super::desc::Stage;
    use super::super::rootsig;
    use super::*;

    const PARAMETERS: &[RootParameter] = &[
        RootParameter::Cbv,
        RootParameter::Cbv,
        RootParameter::DescriptorTable,
        RootParameter::Cbv,
        RootParameter::Constants(12),
        RootParameter::Srv,
        RootParameter::Uav,
    ];

    const CBV: RootArgument = RootArgument::Cbv(3);
    const CONSTANTS: RootArgument = RootArgument::Constants { index: 4, offset: 7, count: 4 };

    #[test]
    fn argument_fits_checks_exact_span_and_overflow() {
        for stride in [DISPATCH_BYTES, SLOT16, SLOT32] {
            for count in [1, 2, 9] {
                let end = 32 + (count as u64 - 1) * u64::from(stride) + u64::from(DISPATCH_BYTES);
                assert!(argument_fits(end, 32, count, stride));
                assert!(!argument_fits(end - 1, 32, count, stride));
            }
        }
        assert!(!argument_fits(32, 0, 0, SLOT16));
        assert!(!argument_fits(u64::MAX, u64::MAX - 8, 1, SLOT16));
        assert!(!argument_fits(u64::MAX, 0, usize::MAX, SLOT32));
    }

    #[test]
    fn signature_plan_accepts_ascending_roots_and_dispatch_last() {
        let plan = SignaturePlan::dispatch_mesh(
            PARAMETERS,
            &[CBV, CONSTANTS, RootArgument::Srv(5), RootArgument::Uav(6)],
            56,
        )
        .unwrap();
        assert_eq!(plan.byte_stride(), 56);
        assert_eq!(plan.dirty_roots().slots().collect::<Vec<_>>(), [3, 4, 5, 6]);
        assert_eq!(
            plan.arguments.iter().map(|arg| arg.Type).collect::<Vec<_>>(),
            [
                D3D12_INDIRECT_ARGUMENT_TYPE_CONSTANT_BUFFER_VIEW,
                D3D12_INDIRECT_ARGUMENT_TYPE_CONSTANT,
                D3D12_INDIRECT_ARGUMENT_TYPE_SHADER_RESOURCE_VIEW,
                D3D12_INDIRECT_ARGUMENT_TYPE_UNORDERED_ACCESS_VIEW,
                D3D12_INDIRECT_ARGUMENT_TYPE_DISPATCH_MESH,
            ],
        );
        // SAFETY: argument 1 is `D3D12_INDIRECT_ARGUMENT_TYPE_CONSTANT`.
        let constant = unsafe { plan.arguments[1].Anonymous.Constant };
        assert_eq!((constant.RootParameterIndex, constant.DestOffsetIn32BitValues, constant.Num32BitValuesToSet), (4, 7, 4));
    }

    #[test]
    fn signature_plan_rejects_invalid_root_orders_alignment_and_types() {
        let const_at = |offset| RootArgument::Constants { index: 4, offset, count: 2 };
        for roots in [
            &[CONSTANTS, CBV][..],
            &[CBV, CBV],
            &[const_at(7), const_at(6)],
            &[const_at(7), const_at(8)],
            &[RootArgument::Cbv(2)],
            &[RootArgument::DescriptorTable(2)],
            &[const_at(11)],
            &[const_at(u32::MAX)],
            &[RootArgument::Constants { index: 4, offset: 0, count: 3 }, RootArgument::Srv(5)],
        ] {
            assert!(SignaturePlan::dispatch_mesh(PARAMETERS, roots, 64).is_err(), "{roots:?}");
        }
        // Adjacent constants on the same parameter coalesce into one descriptor.
        let plan = SignaturePlan::dispatch_mesh(PARAMETERS, &[const_at(7), const_at(9)], 28).unwrap();
        assert_eq!(plan.arguments.len(), 2);
        // SAFETY: argument 0 is `D3D12_INDIRECT_ARGUMENT_TYPE_CONSTANT`.
        assert_eq!(unsafe { plan.arguments[0].Anonymous.Constant.Num32BitValuesToSet }, 4);
    }

    #[test]
    fn signature_plan_validates_stride_and_root_presence() {
        assert!(SignaturePlan::dispatch_mesh(PARAMETERS, &[CBV, CONSTANTS], 36).is_err());
        assert!(SignaturePlan::dispatch_mesh(PARAMETERS, &[CBV, CONSTANTS], 32).is_err());
        assert!(SignaturePlan::dispatch_mesh(PARAMETERS, &[RootArgument::Srv(5)], 20).is_err());
        assert!(SignaturePlan::dispatch_mesh(PARAMETERS, &[CBV, CONSTANTS], 40).is_ok());
        assert!(SignaturePlan::dispatch_mesh(PARAMETERS, &[CONSTANTS], 28).is_ok());
        assert!(SignaturePlan::dispatch_mesh(PARAMETERS, &[CONSTANTS], 30).is_err());
        for stride in [DISPATCH_BYTES, SLOT16, SLOT32] {
            let plan = SignaturePlan::dispatch_mesh(&[], &[], stride).unwrap();
            assert_eq!(plan.arguments.len(), 1);
            assert!(plan.dirty_roots().slots().next().is_none());
        }
    }

    #[test]
    fn packed_key_enforces_ascending_order_alignment_and_budget() {
        let c0 = PackedArg::Constants { param: 0, count: 4 };
        let c0_odd = PackedArg::Constants { param: 0, count: 3 };
        let c1 = PackedArg::Constants { param: 1, count: 6 };
        let cbv2 = PackedArg::Cbv { param: 2 };
        let srv3 = PackedArg::Srv { param: 3 };

        // Single CBV: 8B VA + 12B DispatchMesh -> 24B stride (8-byte aligned).
        let k_cbv = PackedKey::from_args(cbv2, None).unwrap();
        assert_eq!((k_cbv.payload_dwords(), k_cbv.byte_stride(), k_cbv.stride_dwords()), (2, 24, 6));

        // Out-of-order inputs normalize to ascending parameter index.
        let k_pair = PackedKey::from_args(cbv2, Some(c0)).unwrap();
        assert_eq!((k_pair.first, k_pair.second), (c0, Some(cbv2)));
        assert_eq!((k_pair.payload_dwords(), k_pair.byte_stride()), (6, 40));

        // Odd constant count before a root view violates 8-byte alignment -> rejected.
        assert_eq!(PackedKey::from_args(c0_odd, Some(cbv2)), None);
        // Odd constant count before another constant parameter is 4-byte aligned -> accepted.
        let k_consts = PackedKey::from_args(c0_odd, Some(c1)).unwrap();
        assert_eq!((k_consts.payload_dwords(), k_consts.byte_stride()), (9, 48));

        // Merging covers 0 -> 1 -> 2 args and rejects a 3rd distinct param.
        let m1 = PackedKey::merge(None, &[c0]).unwrap();
        assert_eq!(m1, PackedKey { first: c0, second: None });
        let m2 = PackedKey::merge(Some(m1), &[cbv2]).unwrap();
        assert_eq!(m2, k_pair);
        assert_eq!(PackedKey::merge(Some(m2), &[c0, cbv2]), Some(m2));
        assert_eq!(PackedKey::merge(Some(m2), &[srv3]), None);
        assert_eq!(PackedKey::merge(Some(m1), &[c0_odd]), None);

        // Max packed stride fits inside one 64 KiB piece for MAX_BATCH items.
        let max_key = PackedKey::from_args(PackedArg::Constants { param: 0, count: MAX_PACKED_DWORDS as u32 - 2 }, Some(cbv2)).unwrap();
        assert!((MAX_BATCH as u64) * u64::from(max_key.byte_stride()) <= (64 << 10));
    }

    #[test]
    fn pack_helpers_emit_exact_d3d12_layouts() {
        let mut out = [0xffff_ffffu32; 16];
        // SAFETY: `out` has room for 3 * 3 = 9 u32s.
        unsafe { pack_dispatch_only(out.as_mut_ptr(), &[5, 11, 23]) };
        assert_eq!(&out[..9], &[5, 1, 1, 11, 1, 1, 23, 1, 1]);

        let key = PackedKey::from_args(PackedArg::Cbv { param: 0 }, None).unwrap();
        let va0 = 0x1234_5678_9abc_de00u64;
        let va1 = 0x0000_0001_0000_0100u64;
        let payload = [va0 as u32, (va0 >> 32) as u32, va1 as u32, (va1 >> 32) as u32];
        let mut cbv_out = [0xffff_ffffu32; 12];
        // SAFETY: `cbv_out` has room for 2 * 6 = 12 u32s.
        unsafe { pack_with_roots(cbv_out.as_mut_ptr(), key, &payload, &[7, 9]) };
        assert_eq!(
            cbv_out,
            [
                va0 as u32, (va0 >> 32) as u32, 7, 1, 1, 0,
                va1 as u32, (va1 >> 32) as u32, 9, 1, 1, 0,
            ]
        );

        let key_c = PackedKey::from_args(PackedArg::Constants { param: 0, count: 2 }, Some(PackedArg::Constants { param: 1, count: 1 })).unwrap();
        assert_eq!(key_c.stride_dwords(), 6);
        let mut const_out = [0xffff_ffffu32; 12];
        // SAFETY: `const_out` has room for 2 * 6 = 12 u32s.
        unsafe { pack_with_roots(const_out.as_mut_ptr(), key_c, &[10, 20, 30, 40, 50, 60], &[3, 4]) };
        assert_eq!(const_out, [10, 20, 30, 3, 1, 1, 40, 50, 60, 4, 1, 1]);
    }

    #[test]
    fn plan_root_parameters_matches_rootsig_layout() {
        let mut mesh = Data::of(MESH).with_words(6);
        mesh.roots = [vec![128], vec![128], vec![]];
        mesh.cbvs = vec![[128, 0, 1]];
        mesh.raw_srvs = vec![[128, 0, 2, 0]];
        let pixel = Data::of(PIXEL).with_words(4);
        let (mesh, pixel) = (mesh.read().unwrap(), pixel.read().unwrap());
        let made = rootsig::build(&[(Stage::Mesh, &mesh), (Stage::Pixel, &pixel)], false).unwrap();
        let params = plan_root_parameters(&made.plan).unwrap();
        assert_eq!(
            params,
            vec![
                RootParameter::Constants(8),
                RootParameter::Constants(4),
                RootParameter::Cbv,
                RootParameter::Srv,
            ]
        );
        let key = PackedKey::from_args(PackedArg::Constants { param: 0, count: 8 }, Some(PackedArg::Cbv { param: 2 })).unwrap();
        let plan = SignaturePlan::dispatch_mesh(
            &params,
            &[key.first.to_root_argument(), key.second.unwrap().to_root_argument()],
            key.byte_stride(),
        )
        .unwrap();
        assert_eq!(plan.dirty_roots().slots().collect::<Vec<_>>(), [0, 2]);
    }
}
