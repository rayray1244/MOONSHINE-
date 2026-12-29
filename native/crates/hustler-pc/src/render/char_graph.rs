// MOONSHINE v0.13.0 — Adapted from Larp More Better v0.9.1 (8e9044a), GPL-3.0-or-later.
// See ATTRIBUTION.md and LICENSE for upstream credit and license terms.
//! Native PC renderer (`hustler-pc`) fused two-dispatch character network runtime.
//!
//! Collapses ~184 character-network compute dispatches into 2 dispatches (`trunk` + `wide`)
//! with 100% bit-exact IEEE-754 FP16 output, sharing the program recogniser, plan compiler,
//! outcome counters, and precompiled DXIL shaders with `larp-gpu`.

#[path = "../../../../../crates/larp-gpu/src/char_graph/outcome.rs"]
mod outcome;
#[path = "../../../../../crates/larp-gpu/src/char_graph/plan.rs"]
mod plan;

use std::mem::ManuallyDrop;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Instant;

use windows::Win32::Graphics::Direct3D12::{
    D3D12_BARRIER_ACCESS, D3D12_BARRIER_ACCESS_COMMON, D3D12_BARRIER_ACCESS_COPY_DEST, D3D12_BARRIER_ACCESS_COPY_SOURCE,
    D3D12_BARRIER_ACCESS_SHADER_RESOURCE, D3D12_BARRIER_ACCESS_UNORDERED_ACCESS, D3D12_BARRIER_GROUP, D3D12_BARRIER_GROUP_0,
    D3D12_BARRIER_SYNC, D3D12_BARRIER_SYNC_ALL, D3D12_BARRIER_SYNC_ALL_SHADING, D3D12_BARRIER_SYNC_COMPUTE_SHADING,
    D3D12_BARRIER_SYNC_COPY, D3D12_BARRIER_TYPE_GLOBAL, D3D12_COMPUTE_PIPELINE_STATE_DESC, D3D12_GLOBAL_BARRIER,
    D3D12_HEAP_FLAG_NONE, D3D12_HEAP_PROPERTIES, D3D12_HEAP_TYPE, D3D12_HEAP_TYPE_DEFAULT, D3D12_HEAP_TYPE_READBACK,
    D3D12_HEAP_TYPE_UPLOAD, D3D12_RANGE, D3D12_RESOURCE_BARRIER, D3D12_RESOURCE_BARRIER_0,
    D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES, D3D12_RESOURCE_BARRIER_FLAG_NONE, D3D12_RESOURCE_BARRIER_TYPE_TRANSITION,
    D3D12_RESOURCE_DESC, D3D12_RESOURCE_DIMENSION_BUFFER, D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS,
    D3D12_RESOURCE_FLAG_NONE, D3D12_RESOURCE_FLAGS, D3D12_RESOURCE_STATE_COMMON, D3D12_RESOURCE_STATE_COPY_DEST,
    D3D12_RESOURCE_STATE_GENERIC_READ, D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE,
    D3D12_RESOURCE_STATE_VERTEX_AND_CONSTANT_BUFFER, D3D12_RESOURCE_STATES, D3D12_RESOURCE_TRANSITION_BARRIER,
    D3D12_SHADER_BYTECODE, D3D12_TEXTURE_LAYOUT_ROW_MAJOR, ID3D12Device, ID3D12GraphicsCommandList7, ID3D12PipelineState,
    ID3D12Resource, ID3D12RootSignature,
};
use windows::Win32::Graphics::Dxgi::Common::DXGI_SAMPLE_DESC;

use super::hooks;
use super::recorder::{Lists, Renderer};
use super::space::Space;

pub use outcome::{Outcome, count, report};

const TRUNK_CODE: &[u8] = include_bytes!("../../../../../crates/larp-gpu/src/char_graph/trunk.dxil");
const WIDE_CODE: &[u8] = include_bytes!("../../../../../crates/larp-gpu/src/char_graph/wide.dxil");
const WIDE_GROUP: u32 = 64;
const MODELS: usize = 16;
pub const JOBS: usize = 32;
const TRUNK_STRIDE: u64 = 4096;
const RETRY_AFTER: u32 = 60;
const UNSWEPT_MOST: u64 = 16;
const PLAN_READ: D3D12_RESOURCE_STATES =
    D3D12_RESOURCE_STATES(D3D12_RESOURCE_STATE_VERTEX_AND_CONSTANT_BUFFER.0 | D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE.0);

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Range {
    pub address: u64,
    pub bytes: u64,
}

impl Range {
    pub fn overlaps(&self, other: &Self) -> bool {
        let end = |range: &Self| range.address.saturating_add(range.bytes);
        self.address.max(other.address) < end(self).min(end(other))
    }
}

/// A place in the title's table of weight buffers and the asset it held.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Slot {
    pub index: u32,
    pub asset: u64,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Key {
    pub identity: u64,
    pub slots: [Slot; 2],
    pub weights: Range,
    pub table: Range,
}

pub struct Model {
    pub key: Key,
    pub features: Vec<u8>,
    pub program: Vec<u8>,
    pub scratch_halves: usize,
    pub inputs: u32,
    pub outputs: u32,
}

pub struct Job {
    pub model: Arc<Bound>,
    pub input: Range,
    pub output: Range,
}

pub enum Found {
    Ready(Arc<Bound>),
    Unknown,
    Left(Outcome),
}

struct Reading {
    lists: Arc<dyn Lists>,
    after: Instant,
    buffer: ID3D12Resource,
}

impl Reading {
    fn is_complete(&self) -> bool {
        self.lists.through(self.after)
    }
}

/// A model whose plan is made and whose buffers exist on the host GPU.
pub struct Bound {
    plan: ID3D12Resource,
    upload: ID3D12Resource,
    address: u64,
    bytes: u64,
    uploaded: AtomicBool,
    upload_submitted: Mutex<Option<Instant>>,
    weights: Range,
    inputs: u32,
    outputs: u32,
}

struct HeldResource(#[allow(dead_code)] ID3D12Resource);

// SAFETY: D3D12 resources are free-threaded.
unsafe impl Send for Reading {}
unsafe impl Sync for Reading {}
unsafe impl Send for Bound {}
unsafe impl Sync for Bound {}
unsafe impl Send for HeldResource {}
unsafe impl Sync for HeldResource {}

struct Source {
    device: ID3D12Device,
    model: Model,
    network: plan::Network,
    reading: OnceLock<Reading>,
}

// SAFETY: `ID3D12Device` is free-threaded.
unsafe impl Send for Source {}
unsafe impl Sync for Source {}

enum Stage {
    Reading(Arc<Source>),
    Building(Arc<Made>),
    Ready(Arc<Bound>),
    CopyFailed { why: Outcome, asked: u32 },
    Refused(Outcome),
}

type Made = OnceLock<Result<Arc<Bound>, Outcome>>;

struct Entry {
    key: Key,
    used: u64,
    stage: Stage,
}

struct Models {
    entries: Vec<Entry>,
    clock: u64,
    swept: u64,
}

static KNOWN: Mutex<Models> = Mutex::new(Models::new());
static RENDERER: OnceLock<Arc<Renderer>> = OnceLock::new();
static IN_FLIGHT: Mutex<Vec<(Instant, Arc<dyn Send + Sync>)>> = Mutex::new(Vec::new());
static FIRST_FUSED_LOGGED: AtomicBool = AtomicBool::new(false);

fn keep_in_flight(lists: &dyn Lists, after: Instant, item: Arc<dyn Send + Sync>) {
    let mut held = IN_FLIGHT.lock().unwrap_or_else(|e| e.into_inner());
    held.retain(|(when, _)| !lists.through(*when));
    held.push((after, item));
}

fn drain_in_flight() {
    let Some(renderer) = RENDERER.get() else { return };
    if let Ok(mut held) = IN_FLIGHT.try_lock() {
        held.retain(|(when, _)| !renderer.lists.through(*when));
    }
}

impl Models {
    const fn new() -> Self {
        Self { entries: Vec::new(), clock: 0, swept: 0 }
    }

    fn find(&mut self, key: &Key) -> Found {
        self.clock += 1;
        let Some(at) = self.entries.iter().position(|entry| entry.key == *key) else { return Found::Unknown };
        let entry = &mut self.entries[at];
        entry.used = self.clock;
        match &mut entry.stage {
            Stage::Ready(bound) => Found::Ready(bound.clone()),
            Stage::Refused(why) => Found::Left(*why),
            Stage::CopyFailed { asked, .. } if *asked == RETRY_AFTER => Found::Unknown,
            Stage::CopyFailed { why, asked } => {
                *asked += 1;
                Found::Left(*why)
            }
            Stage::Reading(source) => match source.reading.get() {
                Some(reading) if reading.is_complete() => {
                    entry.stage = Stage::Building(build(source.clone()));
                    Found::Left(Outcome::WaitingPlan)
                }
                None if Arc::strong_count(source) == 1 => {
                    self.entries.swap_remove(at);
                    Found::Unknown
                }
                _ => Found::Left(Outcome::WaitingReadback),
            },
            Stage::Building(made) => match made.get().cloned() {
                Some(Ok(bound)) => {
                    entry.stage = Stage::Ready(bound.clone());
                    Found::Ready(bound)
                }
                Some(Err(why)) => {
                    entry.stage = Stage::Refused(why);
                    Found::Left(why)
                }
                None => Found::Left(Outcome::WaitingPlan),
            },
        }
    }

    fn add(&mut self, key: Key, stage: Stage) {
        if let Some(held) = self.entries.iter().position(|entry| entry.key == key) {
            self.entries.swap_remove(held);
        } else if self.entries.len() == MODELS
            && let Some(oldest) = (0..MODELS).min_by_key(|&at| self.entries[at].used)
        {
            self.entries.swap_remove(oldest);
        }
        self.clock += 1;
        self.entries.push(Entry { key, used: self.clock, stage });
    }

    fn copy_failed(&mut self, key: Key, why: Outcome) {
        let retried = self.entries.iter().any(|entry| entry.key == key && matches!(entry.stage, Stage::CopyFailed { .. }));
        self.add(key, if retried { Stage::Refused(why) } else { Stage::CopyFailed { why, asked: 0 } });
    }

    fn keep_live(&mut self, frame: u64, asset: impl Fn(u32) -> u64) {
        let unwatched = frame.saturating_sub(self.swept) > UNSWEPT_MOST;
        self.swept = frame;
        self.entries.retain(|entry| !unwatched && entry.key.slots.iter().all(|slot| asset(slot.index) == slot.asset));
    }
}

pub fn find(key: &Key) -> Found {
    KNOWN.try_lock().map_or(Found::Left(Outcome::ModelLockContended), |mut known| known.find(key))
}

/// Forgets every model whose weight slots no longer hold the assets it was read from.
/// `asset` gives what a slot holds now. False if the models were in use and nothing was checked.
pub fn keep_live(asset: impl Fn(u32) -> u64) -> bool {
    drain_in_flight();
    let frame = RENDERER.get().map_or(0, |r| r.ends.all());
    KNOWN.try_lock().map(|mut known| known.keep_live(frame, asset)).is_ok()
}

fn build(source: Arc<Source>) -> Arc<Made> {
    let made = Arc::new(OnceLock::new());
    let into = made.clone();
    std::thread::spawn(move || {
        let bound = bound(&source).map(Arc::new);
        tracing::info!(refused = ?bound.as_ref().err(), "character graph (native): model bound");
        let _ = into.set(bound);
    });
    made
}

fn committed_buffer(
    device: &ID3D12Device,
    heap: D3D12_HEAP_TYPE,
    bytes: u64,
    flags: D3D12_RESOURCE_FLAGS,
    state: D3D12_RESOURCE_STATES,
) -> Option<ID3D12Resource> {
    let desc = D3D12_RESOURCE_DESC {
        Dimension: D3D12_RESOURCE_DIMENSION_BUFFER,
        Width: bytes.max(1),
        Height: 1,
        DepthOrArraySize: 1,
        MipLevels: 1,
        SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
        Layout: D3D12_TEXTURE_LAYOUT_ROW_MAJOR,
        Flags: flags,
        ..Default::default()
    };
    let props = D3D12_HEAP_PROPERTIES { Type: heap, ..Default::default() };
    let mut resource: Option<ID3D12Resource> = None;
    // SAFETY: plain committed buffer creation on a live device.
    unsafe { device.CreateCommittedResource(&props, D3D12_HEAP_FLAG_NONE, &desc, state, None, &mut resource) }.ok()?;
    resource
}

fn upload_buffer(device: &ID3D12Device, bytes: u64) -> Option<(ID3D12Resource, *mut u8)> {
    let buffer = committed_buffer(
        device,
        D3D12_HEAP_TYPE_UPLOAD,
        bytes,
        D3D12_RESOURCE_FLAG_NONE,
        D3D12_RESOURCE_STATE_GENERIC_READ,
    )?;
    let mut mapped = std::ptr::null_mut();
    // SAFETY: upload heap buffer may remain persistently mapped for CPU writes.
    unsafe { buffer.Map(0, Some(&D3D12_RANGE { Begin: 0, End: 0 }), Some(&mut mapped)) }.ok()?;
    if mapped.is_null() {
        return None;
    }
    Some((buffer, mapped.cast()))
}

fn uav_buffer(device: &ID3D12Device, bytes: u64) -> Option<ID3D12Resource> {
    committed_buffer(
        device,
        D3D12_HEAP_TYPE_DEFAULT,
        bytes,
        D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS,
        D3D12_RESOURCE_STATE_COMMON,
    )
}

fn read_back_buffer(device: &ID3D12Device, bytes: u64) -> Option<ID3D12Resource> {
    committed_buffer(
        device,
        D3D12_HEAP_TYPE_READBACK,
        bytes,
        D3D12_RESOURCE_FLAG_NONE,
        D3D12_RESOURCE_STATE_COPY_DEST,
    )
}

fn bound(source: &Source) -> Result<Bound, Outcome> {
    pipelines(&source.device).ok_or(Outcome::PipelineCreateFailed)?;
    trunk_buffer(&source.device).ok_or(Outcome::GpuBufferAllocFailed)?;
    let model = &source.model;
    let split = Tables::of(&source.network, model).ok_or(Outcome::PlanValidationFailed)?;
    let reading = source.reading.get().ok_or(Outcome::ReadbackMapFailed)?;
    let tables = read_back(&reading.buffer, split.bytes()).ok_or(Outcome::ReadbackMapFailed)?;
    let plan = planned(source, &split, &tables).ok_or(Outcome::PlanValidationFailed)?;
    let bytes = plan.bytes.len() as u64;
    let (upload, mapped) = upload_buffer(&source.device, bytes).ok_or(Outcome::GpuBufferAllocFailed)?;
    // SAFETY: `mapped` has room for `bytes` and is uniquely owned here.
    unsafe { std::ptr::copy_nonoverlapping(plan.bytes.as_ptr(), mapped, plan.bytes.len()) };
    let held = uav_buffer(&source.device, bytes).ok_or(Outcome::GpuBufferAllocFailed)?;
    // SAFETY: live default-heap buffer.
    let address = unsafe { held.GetGPUVirtualAddress() };
    Ok(Bound {
        plan: held,
        upload,
        address,
        bytes,
        uploaded: AtomicBool::new(false),
        upload_submitted: Mutex::new(None),
        weights: model.key.weights,
        inputs: model.inputs,
        outputs: model.outputs,
    })
}

fn planned(source: &Source, split: &Tables, bytes: &[u8]) -> Option<plan::Plan> {
    let (model, network) = (&source.model, &source.network);
    let (table, rest) = bytes.split_at(split.table);
    let table: Vec<u16> = table.chunks_exact(2).map(|b| u16::from_le_bytes([b[0], b[1]])).collect();
    let header = plan::feature_table(&model.features)?;
    let features = plan::Features::read(&table, header, network.small as usize)?;
    let picks = |at: u32| rest.get(at as usize..);
    let plan = plan::plan(network, &features, picks(network.input_ids)?, picks(network.output_ids)?)?;
    tracing::info!(cells = plan.cells, trunk = plan.trunk_halves, outputs = plan.outputs, "character graph (native): plan made");
    let agreed = features.inputs == model.inputs && plan.outputs == model.outputs;
    (agreed && u64::from(plan.trunk_halves) * 2 <= TRUNK_STRIDE).then_some(plan)
}

struct Tables {
    table: usize,
    picks: usize,
}

impl Tables {
    fn of(network: &plan::Network, model: &Model) -> Option<Self> {
        let end = |at: u32, count: u32| at as usize + count as usize * 4;
        let picks = end(network.input_ids, network.gathered).max(end(network.output_ids, network.outputs));
        let table = usize::try_from(model.key.table.bytes).ok()?;
        (table <= 1 << 16 && table.is_multiple_of(4) && picks <= 1 << 20).then_some(Self { table, picks })
    }

    fn bytes(&self) -> usize {
        self.table + self.picks
    }
}

fn read_back(buffer: &ID3D12Resource, bytes: usize) -> Option<Vec<u8>> {
    let mut from = std::ptr::null_mut();
    // SAFETY: readback buffer has at least `bytes` and GPU copy fence has already retired.
    unsafe {
        buffer.Map(0, Some(&D3D12_RANGE { Begin: 0, End: bytes }), Some(&mut from)).ok()?;
        let held = (!from.is_null()).then(|| std::slice::from_raw_parts(from.cast::<u8>(), bytes).to_vec());
        buffer.Unmap(0, Some(&D3D12_RANGE { Begin: 0, End: 0 }));
        held
    }
}

struct Pipelines {
    root: ID3D12RootSignature,
    trunk: ID3D12PipelineState,
    wide: ID3D12PipelineState,
}
// SAFETY: D3D12 root signatures and pipeline states are free-threaded.
unsafe impl Send for Pipelines {}
unsafe impl Sync for Pipelines {}

impl Pipelines {
    fn new(device: &ID3D12Device) -> windows::core::Result<Self> {
        // SAFETY: DXC embedded the root signature in `TRUNK_CODE`.
        let root: ID3D12RootSignature = unsafe { device.CreateRootSignature(0, TRUNK_CODE)? };
        let pipeline = |code: &'static [u8]| {
            let mut description = D3D12_COMPUTE_PIPELINE_STATE_DESC {
                pRootSignature: ManuallyDrop::new(Some(root.clone())),
                CS: D3D12_SHADER_BYTECODE { pShaderBytecode: code.as_ptr().cast(), BytecodeLength: code.len() },
                ..Default::default()
            };
            // SAFETY: valid root signature and precompiled DXIL bytecode.
            let made = unsafe { device.CreateComputePipelineState(&description) };
            // SAFETY: release our ManuallyDrop clone after pipeline creation.
            unsafe { ManuallyDrop::drop(&mut description.pRootSignature) };
            made
        };
        let (trunk, wide) = (pipeline(TRUNK_CODE)?, pipeline(WIDE_CODE)?);
        Ok(Self { root, trunk, wide })
    }
}

fn pipelines(device: &ID3D12Device) -> Option<&'static Pipelines> {
    static PIPELINES: OnceLock<Option<Pipelines>> = OnceLock::new();
    PIPELINES
        .get_or_init(|| {
            Pipelines::new(device)
                .inspect_err(|error| tracing::warn!(%error, "character graph (native): no pipelines"))
                .ok()
        })
        .as_ref()
}

struct Trunk {
    _buffer: ID3D12Resource,
    address: u64,
}
// SAFETY: D3D12 resources are free-threaded.
unsafe impl Send for Trunk {}
unsafe impl Sync for Trunk {}

fn trunk_buffer(device: &ID3D12Device) -> Option<&'static Trunk> {
    static TRUNK: OnceLock<Option<Trunk>> = OnceLock::new();
    TRUNK
        .get_or_init(|| {
            let buffer = uav_buffer(device, TRUNK_STRIDE * JOBS as u64)?;
            // SAFETY: live default-heap buffer.
            let address = unsafe { buffer.GetGPUVirtualAddress() };
            Some(Trunk { _buffer: buffer, address })
        })
        .as_ref()
}

fn global_barrier(
    list: &ID3D12GraphicsCommandList7,
    sync_before: D3D12_BARRIER_SYNC,
    sync_after: D3D12_BARRIER_SYNC,
    access_before: D3D12_BARRIER_ACCESS,
    access_after: D3D12_BARRIER_ACCESS,
) {
    let barrier = D3D12_GLOBAL_BARRIER {
        SyncBefore: sync_before,
        SyncAfter: sync_after,
        AccessBefore: access_before,
        AccessAfter: access_after,
    };
    let group = D3D12_BARRIER_GROUP {
        Type: D3D12_BARRIER_TYPE_GLOBAL,
        NumBarriers: 1,
        Anonymous: D3D12_BARRIER_GROUP_0 { pGlobalBarriers: &barrier },
    };
    // SAFETY: `list` is open and `barrier` lives through `Barrier`.
    unsafe { list.Barrier(&[group]) };
}

fn transition_plan(
    list: &ID3D12GraphicsCommandList7,
    resource: &ID3D12Resource,
    before: D3D12_RESOURCE_STATES,
    after: D3D12_RESOURCE_STATES,
) {
    let barrier = D3D12_RESOURCE_BARRIER {
        Type: D3D12_RESOURCE_BARRIER_TYPE_TRANSITION,
        Flags: D3D12_RESOURCE_BARRIER_FLAG_NONE,
        Anonymous: D3D12_RESOURCE_BARRIER_0 {
            Transition: ManuallyDrop::new(D3D12_RESOURCE_TRANSITION_BARRIER {
                // SAFETY: borrowed COM pointer that lives through `ResourceBarrier`; never released here.
                pResource: unsafe { std::mem::transmute_copy(resource) },
                Subresource: D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES,
                StateBefore: before,
                StateAfter: after,
            }),
        },
    };
    // SAFETY: `list` is open and `resource` stays alive until GPU retirement.
    unsafe { list.ResourceBarrier(&[barrier]) };
}

fn resolve_space<'a>(space: &'a Space, range: Range) -> Option<(&'a ID3D12Resource, u64, u64)> {
    let address = space.title_address(range.address);
    if address == 0 || range.bytes == 0 || !space.backed(address, range.bytes) {
        return None;
    }
    let (resource, offset, room, va) = space.window_place_room_va(address)?;
    (room >= range.bytes && va != 0).then_some((resource, offset, va))
}

/// Whether `context` can accept a direct graphics command list on the native renderer.
pub fn takes(context: usize) -> bool {
    if context == 0 {
        return false;
    }
    let mut ok = false;
    hooks::with_graphics(context, "character graph probe", |recorder| {
        let _ = RENDERER.set(recorder.renderer());
        ok = true;
    });
    ok
}

struct Copying {
    source: Arc<Source>,
    ranges: [Range; 2],
    buffer: ID3D12Resource,
}

impl Copying {
    fn new(renderer: &Renderer, model: Model, network: plan::Network) -> Result<Self, Outcome> {
        let split = Tables::of(&network, &model).ok_or(Outcome::PlanValidationFailed)?;
        let Key { table, weights, .. } = model.key;
        let weights = Range { address: weights.address, bytes: split.picks as u64 };
        for range in [table, weights] {
            if resolve_space(&renderer.space, range).is_none() {
                return Err(Outcome::FirstSightShadowMissing);
            }
        }
        let buffer = read_back_buffer(&renderer.device, split.bytes() as u64).ok_or(Outcome::FirstSightNoReadback)?;
        Ok(Self {
            source: Arc::new(Source { device: renderer.device.clone(), model, network, reading: OnceLock::new() }),
            ranges: [table, weights],
            buffer,
        })
    }

    fn record(&self, list: &ID3D12GraphicsCommandList7, space: &Space) -> bool {
        let Some((table_res, table_off, _)) = resolve_space(space, self.ranges[0]) else { return false };
        let Some((weights_res, weights_off, _)) = resolve_space(space, self.ranges[1]) else { return false };
        global_barrier(
            list,
            D3D12_BARRIER_SYNC_ALL,
            D3D12_BARRIER_SYNC_COPY,
            D3D12_BARRIER_ACCESS_COMMON,
            D3D12_BARRIER_ACCESS_COMMON,
        );
        // SAFETY: both source slices are verified backed and within their window room; destination has exact total size.
        unsafe {
            list.CopyBufferRegion(&self.buffer, 0, table_res, table_off, self.ranges[0].bytes);
            list.CopyBufferRegion(&self.buffer, self.ranges[0].bytes, weights_res, weights_off, self.ranges[1].bytes);
        }
        global_barrier(
            list,
            D3D12_BARRIER_SYNC_COPY,
            D3D12_BARRIER_SYNC_ALL,
            D3D12_BARRIER_ACCESS(D3D12_BARRIER_ACCESS_COPY_SOURCE.0 | D3D12_BARRIER_ACCESS_COPY_DEST.0),
            D3D12_BARRIER_ACCESS_COMMON,
        );
        true
    }
}

fn first_sight(renderer: &Renderer, model: Model, record: impl FnOnce(Copying) -> bool) -> Outcome {
    let Ok(mut known) = KNOWN.try_lock() else { return Outcome::ModelLockContended };
    let key = model.key;
    let Some(network) = plan::recognise(&model.program, model.scratch_halves, key.weights.bytes) else {
        tracing::info!(bytes = model.program.len(), "character graph (native): another program, left to the title");
        known.add(key, Stage::Refused(Outcome::UnrecognisedProgram));
        return Outcome::UnrecognisedProgram;
    };
    let queued = Copying::new(renderer, model, network).and_then(|copying| {
        let source = copying.source.clone();
        if record(copying) { Ok(source) } else { Err(Outcome::FirstSightListClosed) }
    });
    match queued {
        Ok(source) => {
            known.add(key, Stage::Reading(source));
            Outcome::FirstSightQueued
        }
        Err(why) => {
            tracing::warn!(?why, "character graph (native): a model's tables were not copied");
            known.copy_failed(key, why);
            why
        }
    }
}

/// Queues the GPU readback copy of a newly seen model's feature table and gather indices on `context`.
///
/// # Safety
/// `context` is the live engine graphics context owned by this thread.
pub unsafe fn bind(context: usize, model: Model) -> Outcome {
    let mut result = Outcome::NoDirectList;
    let mut model = Some(model);
    hooks::with_graphics(context, "character graph readback", |recorder| {
        let Some(model) = model.take() else { return };
        let renderer = recorder.renderer();
        let _ = RENDERER.set(renderer.clone());
        // SAFETY: `context` is this thread's live graphics context.
        unsafe { recorder.barriers() };
        result = first_sight(&renderer, model, |copying| {
            let source = copying.source.clone();
            let buffer = copying.buffer.clone();
            let mut copied = false;
            // SAFETY: `context` is owned by this thread and `aside` submits in engine order.
            let recorded = unsafe {
                recorder.aside(&[], |list| {
                    copied = copying.record(list, &renderer.space);
                })
            };
            if recorded && copied {
                let after = Instant::now();
                keep_in_flight(renderer.lists.as_ref(), after, Arc::new(HeldResource(buffer.clone())));
                let _ = source.reading.set(Reading { lists: renderer.lists.clone(), after, buffer });
                true
            } else {
                false
            }
        });
    });
    result
}

struct Work {
    job: Job,
    weights_va: u64,
    input_va: u64,
    output_va: u64,
}

/// Validated batch of character-network jobs ready for synchronous recording on `hustler-pc`.
pub struct Reserved {
    work: Vec<Work>,
}

impl Reserved {
    pub fn new(jobs: [Option<Job>; JOBS]) -> Result<Self, Outcome> {
        let renderer = RENDERER.get().ok_or(Outcome::NoDirectList)?;
        let mut work = Vec::new();
        for job in jobs.into_iter().flatten() {
            work.push(prepared(&renderer.space, job)?);
        }
        Ok(Self { work })
    }

    /// Records the two-dispatch fused pass onto `context`'s graphics recorder.
    ///
    /// # Safety
    /// `context` is the live engine graphics context owned by this thread.
    pub unsafe fn record(self, context: usize) -> bool {
        if self.work.is_empty() {
            return false;
        }
        let mut recorded = false;
        let work = self.work;
        hooks::with_graphics(context, "character graph", |recorder| {
            let renderer = recorder.renderer();
            let (Some(pipelines), Some(trunk)) = (pipelines(&renderer.device), trunk_buffer(&renderer.device)) else {
                return;
            };
            // SAFETY: `context` is owned by this thread; flush any barriers queued by `0x8c_f630`.
            unsafe { recorder.barriers() };
            let mut uploaded_now: Vec<Arc<Bound>> = Vec::new();
            let mut keep_models: Vec<Arc<Bound>> = Vec::new();
            // SAFETY: `context` is owned by this thread and `aside` submits in engine order.
            let ok = unsafe {
                recorder.aside(&[], |list| {
                    dispatch(list, renderer.lists.as_ref(), pipelines, trunk, &work, &mut uploaded_now, &mut keep_models);
                })
            };
            if ok {
                let after = Instant::now();
                for model in uploaded_now {
                    let mut submitted = model.upload_submitted.lock().unwrap_or_else(|e| e.into_inner());
                    if submitted.is_none() {
                        *submitted = Some(after);
                    }
                }
                for model in keep_models {
                    keep_in_flight(renderer.lists.as_ref(), after, model);
                }
                outcome::DISPATCHED.add(work.len() as u32);
                if !FIRST_FUSED_LOGGED.swap(true, Ordering::Relaxed) {
                    tracing::info!(jobs = work.len(), "character graph (native): fused 2-dispatch pass active");
                }
                recorded = true;
            }
        });
        recorded
    }
}

fn prepared(space: &Space, mut job: Job) -> Result<Work, Outcome> {
    let (input, output) = (u64::from(job.model.inputs) * 2, u64::from(job.model.outputs) * 2);
    let weights = job.model.weights;
    let aligned = [job.input.address, job.output.address, weights.address].iter().all(|address| address.is_multiple_of(4));
    if job.input.bytes < input || job.output.bytes < output || !aligned {
        return Err(Outcome::BufferTooShortOrMisaligned);
    }
    job.input.bytes = input.next_multiple_of(4).min(job.input.bytes);
    job.output.bytes = output;
    let va_of = |range| resolve_space(space, range).map(|(_, _, va)| va).ok_or(Outcome::ShadowLookupFailed);
    let (weights_va, input_va, output_va) = (va_of(weights)?, va_of(job.input)?, va_of(job.output)?);
    Ok(Work { job, weights_va, input_va, output_va })
}

fn dispatch(
    list: &ID3D12GraphicsCommandList7,
    lists: &dyn Lists,
    pipelines: &Pipelines,
    trunk: &Trunk,
    work: &[Work],
    uploaded_now: &mut Vec<Arc<Bound>>,
    keep_models: &mut Vec<Arc<Bound>>,
) {
    for (at, item) in work.iter().enumerate() {
        let model = &item.job.model;
        if !work[..at].iter().any(|before| Arc::ptr_eq(&before.job.model, model)) {
            if open_plan(list, lists, model) {
                uploaded_now.push(model.clone());
            }
            keep_models.push(model.clone());
        }
    }
    let mut views = [[0u64; 5]; JOBS];
    for (at, item) in work.iter().enumerate() {
        views[at] = [
            item.job.model.address,
            item.weights_va,
            item.input_va,
            trunk.address + TRUNK_STRIDE * at as u64,
            item.output_va,
        ];
    }
    let bind = |[plan, weights, input, trunk_va, result]: [u64; 5]| {
        // SAFETY: `list` is open with `pipelines.root` bound and all GPU virtual addresses are valid.
        unsafe {
            list.SetComputeRootConstantBufferView(0, plan);
            list.SetComputeRootShaderResourceView(1, plan);
            list.SetComputeRootShaderResourceView(2, weights);
            list.SetComputeRootShaderResourceView(3, input);
            list.SetComputeRootUnorderedAccessView(4, trunk_va);
            list.SetComputeRootUnorderedAccessView(5, result);
        }
    };
    // Ensure any earlier shader/copy writes to input/weight buffers are visible to compute.
    global_barrier(
        list,
        D3D12_BARRIER_SYNC(D3D12_BARRIER_SYNC_ALL_SHADING.0 | D3D12_BARRIER_SYNC_COPY.0),
        D3D12_BARRIER_SYNC_COMPUTE_SHADING,
        D3D12_BARRIER_ACCESS(D3D12_BARRIER_ACCESS_UNORDERED_ACCESS.0 | D3D12_BARRIER_ACCESS_COPY_DEST.0),
        D3D12_BARRIER_ACCESS(D3D12_BARRIER_ACCESS_SHADER_RESOURCE.0 | D3D12_BARRIER_ACCESS_UNORDERED_ACCESS.0),
    );
    // SAFETY: `pipelines.root` and `pipelines.trunk` live for the process.
    unsafe {
        list.SetComputeRootSignature(&pipelines.root);
        list.SetPipelineState(&pipelines.trunk);
    }
    for &view in &views[..work.len()] {
        bind(view);
        // SAFETY: valid compute dispatch of 1 threadgroup (256 threads).
        unsafe { list.Dispatch(1, 1, 1) };
    }
    // Compute-to-compute UAV barrier between trunk and wide passes.
    global_barrier(
        list,
        D3D12_BARRIER_SYNC_COMPUTE_SHADING,
        D3D12_BARRIER_SYNC_COMPUTE_SHADING,
        D3D12_BARRIER_ACCESS_UNORDERED_ACCESS,
        D3D12_BARRIER_ACCESS_UNORDERED_ACCESS,
    );
    // SAFETY: `pipelines.wide` shares `pipelines.root` and lives for the process.
    unsafe { list.SetPipelineState(&pipelines.wide) };
    for (&view, item) in views.iter().zip(work) {
        let outputs = item.job.model.outputs;
        bind(view);
        // SAFETY: valid compute dispatch covering all `outputs` at 64 threads per group.
        unsafe { list.Dispatch(outputs.div_ceil(WIDE_GROUP), 1, 1) };
    }
    // Publish compute UAV outputs for all subsequent shader stages (SRV + UAV).
    global_barrier(
        list,
        D3D12_BARRIER_SYNC_COMPUTE_SHADING,
        D3D12_BARRIER_SYNC_ALL_SHADING,
        D3D12_BARRIER_ACCESS_UNORDERED_ACCESS,
        D3D12_BARRIER_ACCESS(D3D12_BARRIER_ACCESS_SHADER_RESOURCE.0 | D3D12_BARRIER_ACCESS_UNORDERED_ACCESS.0),
    );
    for model in keep_models.iter() {
        transition_plan(list, &model.plan, PLAN_READ, D3D12_RESOURCE_STATE_COMMON);
    }
}

/// Transitions `model.plan` from `COMMON` to `PLAN_READ`, uploading from `model.upload` first
/// until a prior upload list has retired on the GPU. Returns true if an upload copy was recorded.
fn open_plan(list: &ID3D12GraphicsCommandList7, lists: &dyn Lists, model: &Bound) -> bool {
    if model.uploaded.load(Ordering::Acquire) {
        transition_plan(list, &model.plan, D3D12_RESOURCE_STATE_COMMON, PLAN_READ);
        return false;
    }
    let done = {
        let submitted = model.upload_submitted.lock().unwrap_or_else(|e| e.into_inner());
        submitted.is_some_and(|when| lists.through(when))
    };
    if done {
        model.uploaded.store(true, Ordering::Release);
        transition_plan(list, &model.plan, D3D12_RESOURCE_STATE_COMMON, PLAN_READ);
        return false;
    }
    transition_plan(list, &model.plan, D3D12_RESOURCE_STATE_COMMON, D3D12_RESOURCE_STATE_COPY_DEST);
    // SAFETY: `model.upload` and `model.plan` are kept alive in `IN_FLIGHT` until GPU retirement.
    unsafe { list.CopyBufferRegion(&model.plan, 0, &model.upload, 0, model.bytes) };
    transition_plan(list, &model.plan, D3D12_RESOURCE_STATE_COPY_DEST, PLAN_READ);
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    fn keyed(identity: u64) -> Key {
        Key { identity, ..Key::default() }
    }

    #[test]
    fn embedded_dxil_shaders_have_exact_expected_sizes() {
        assert_eq!(TRUNK_CODE.len(), 9160);
        assert_eq!(WIDE_CODE.len(), 25_828);
        assert_eq!(&TRUNK_CODE[..4], b"DXBC");
        assert_eq!(&WIDE_CODE[..4], b"DXBC");
    }

    #[test]
    fn lru_retry_and_eviction_match_normal_runtime() {
        let refused = || Stage::Refused(Outcome::UnrecognisedProgram);
        let held = |found| matches!(found, Found::Left(Outcome::UnrecognisedProgram));
        let mut models = Models::new();
        (0..MODELS as u64).for_each(|id| models.add(keyed(id), refused()));
        assert!(held(models.find(&keyed(0))));
        models.add(keyed(99), refused());
        assert_eq!(models.entries.len(), MODELS);
        assert!(matches!(models.find(&keyed(1)), Found::Unknown));

        let why = Outcome::FirstSightShadowMissing;
        models.copy_failed(keyed(500), why);
        for _ in 0..RETRY_AFTER {
            assert!(matches!(models.find(&keyed(500)), Found::Left(left) if left == why));
        }
        assert!(matches!(models.find(&keyed(500)), Found::Unknown));
        models.copy_failed(keyed(500), why);
        assert!(matches!(models.find(&keyed(500)), Found::Left(left) if left == why));
    }

    #[test]
    fn keep_live_evicts_on_slot_change_or_unswept_gap() {
        let slots = [Slot { index: 3, asset: 30 }, Slot { index: 4, asset: 40 }];
        let filled = |table: [u64; 2]| move |index: u32| table[index as usize - 3];
        let mut models = Models::new();
        models.keep_live(100, filled([30, 40]));
        models.add(Key { slots, ..keyed(1) }, Stage::Refused(Outcome::PlanValidationFailed));
        models.keep_live(105, filled([30, 40]));
        assert_eq!(models.entries.len(), 1);
        models.keep_live(106, filled([30, 41]));
        assert_eq!(models.entries.len(), 0);
    }

    #[test]
    fn ranges_overlap_only_where_they_share_a_byte() {
        let r = |address, bytes| Range { address, bytes };
        assert!(!r(100, 10).overlaps(&r(110, 10)));
        assert!(r(100, 11).overlaps(&r(110, 10)));
        assert!(!r(100, 100).overlaps(&r(150, 0)));
    }
}
