// VODKA Continued, 2026-12-27. Native rendering and settings integration for PR #340. See native/NOTICE.md for credits.
// VODKA Continued, 2026-12-26. Register waits with the fence lookup and guard late memory polling.
// VODKA Continued, 2026-12-26. Reuse an outstanding fence notification across late-word timeouts.
//! Our lists on the card's queues, in the engine's order (`docs/PC_RENDER.md`, "Submission").
//!
//! The engine takes lists, closes them, publishes them in batches, and a thread of its own gives those to its queues. It still does, but the
//! lists and queues it has are ours ([`super::objects`]). A list of the engine's is no more than an order: which lists of ours run, which
//! word it waits for, which it writes behind that ([`Order`]). Its five queues are five of the card's, and each gets that order as it is.
//! (With one of the card's for the four that only have dispatches a frame took as long; and what waits there for a word that is written later
//! has to be held back here, for a queue that waits does nothing else.)
//!
//! **Words.** The engine's queues wait for each other with words in memory whose values only rise. On the card each is a fence
//! ([`Signals`]): the write is a signal, the wait a wait, and either may come first. The memory follows when the card has come that far,
//! which a thread sees to ([`Submission::work`]): the engine's processor looks at some, and at the words of the batches.
//!
//! A list and its memory are used again when the card is through with their batch. What was used last is used next, so that few are in use. To begin
//! them anew takes the driver up to half a millisecond after a long list, so a thread of its own does it ahead ([`Submission::make_ready`]).
use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering::AcqRel, Ordering::Acquire, Ordering::Relaxed, Ordering::Release};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use windows::Win32::Foundation::{CloseHandle, HANDLE, WAIT_EVENT, WAIT_TIMEOUT};
use windows::Win32::Graphics::Direct3D12::*;
use windows::Win32::System::Threading::{
    CreateEventW, GetCurrentThread, INFINITE, SetEvent, SetThreadPriority, THREAD_PRIORITY_ABOVE_NORMAL, THREAD_PRIORITY_HIGHEST, WaitForSingleObject, WaitOnAddress,
    WakeByAddressAll,
};
use windows::core::Interface;

use super::clock;
use super::files::word;
use super::labels;
use super::mapper::Mapper;
use super::objects;
use super::recorder::{Lists, Open};
use super::slow::{self, On};
use crate::d3d::err;
use crate::system::pieces;

/// The engine's queues: the one for graphics, four for dispatches alone.
pub(crate) const QUEUES: usize = 5;
/// How often words are looked at that no signal of a batch tells of (milliseconds).
const LOOK: u32 = 1;

/// How long [`Submission::still`] waits for the card, and for lists that are not sent yet: another thread may be about to.
const THROUGH: Duration = Duration::from_millis(500);
const UNSENT: Duration = Duration::from_millis(20);

pub(super) fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// Whether `[address, address + bytes)` lies entirely inside a permanently committed piece
/// of the title's memory (`pieces`), with `address` aligned to `bytes` (power of two).
/// Pieces stay committed `PAGE_READWRITE` for the lifetime of the process, so these words
/// can be accessed directly without `ReadProcessMemory`.
fn in_permanent_piece(address: u64, bytes: usize) -> bool {
    let Ok(at) = usize::try_from(address) else { return false };
    if at == 0 || at & (bytes - 1) != 0 {
        return false;
    }
    let Some(end) = at.checked_add(bytes) else { return false };
    pieces::end_at(at).is_some_and(|to| end <= to)
}

/// One thing the engine's list has its queue do.
pub(crate) enum Order {
    /// Run a list of ours.
    Run(Open),
    /// Go on when the word there is at least so much.
    Wait { address: u64, value: u64 },
    /// Write it when all before is done. Others may wait for it.
    Write { address: u64, value: u64 },
    /// The same for a word nobody waits for: it may be late.
    Note { address: u64, value: u32 },
}

/// The most a thread sleeps on a word before it looks again by itself (milliseconds): should nobody wake it, that costs a moment and not the game.
const ASLEEP: u32 = 25;

/// How the engine's threads waited for words of ours: over at once, soon, by our call, by the time ([`ASLEEP`]); how long they slept in all.
static WAITS: [AtomicU64; 4] = [const { AtomicU64::new(0) }; 4];
static SLEPT: AtomicU64 = AtomicU64::new(0);

/// A word of ours that the engine's processor looks at: how far a queue is.
#[repr(C, align(64))]
#[derive(Default)]
pub(crate) struct Word {
    value: AtomicU64,
    /// Events that somebody wants to be set, and from what value on.
    events: Mutex<Vec<(u64, usize)>>,
}

impl Word {
    pub(crate) fn address(&self) -> u64 {
        self.value.as_ptr() as u64
    }

    pub(crate) fn now(&self) -> u64 {
        self.value.load(Acquire)
    }

    pub(crate) fn reached(&self, value: u64) {
        self.value.store(value, Release);
        // Threads sleep on the word until it changes ([`Word::wait`]): Windows tells them, not the store.
        // SAFETY: an address is all this is: nothing is read there.
        unsafe { WakeByAddressAll(self.value.as_ptr().cast()) };
        lock(&self.events).retain(|&(from, event)| from > value || !set(event));
    }

    /// The calling thread sleeps until the word is at least `value`, compared as the engine does it: 56 bits, which may begin anew.
    pub(crate) fn wait(&self, value: u64) {
        let there = |now: u64| now.wrapping_sub(value) & 1 << 55 == 0;
        let over = |how: usize| {
            WAITS[how].fetch_add(1, Relaxed);
        };
        if there(self.now()) {
            return over(0);
        }
        // (Going to sleep and being woken takes longer than what is left of many of these waits.)
        for _ in 0..64 {
            std::hint::spin_loop();
            if there(self.now()) {
                return over(1);
            }
        }
        let since = Instant::now();
        let mut late = false;
        loop {
            let now = self.now();
            if there(now) {
                break;
            }
            // SAFETY: the word, and what it was, for as long as the call takes. (It comes back at once if that is not what is there any more.)
            late = unsafe { WaitOnAddress(self.value.as_ptr().cast(), (&raw const now).cast(), 8, Some(ASLEEP)) }.is_err();
        }
        SLEPT.fetch_add(since.elapsed().as_micros() as u64, Relaxed);
        slow::spent(On::Card, since.elapsed());
        over(if late { 3 } else { 2 });
    }

    /// `event` is set as soon as the word is at least `value`.
    pub(crate) fn tell(&self, value: u64, event: usize) {
        let mut events = lock(&self.events);
        // (Under the lock: what is reached meanwhile finds it there.)
        if self.now() >= value {
            set(event);
        } else {
            events.push((value, event));
        }
    }
}

/// Sets an event of the engine's. `true`: it is done with.
fn set(event: usize) -> bool {
    // SAFETY: an event the engine gave us for this.
    let _ = unsafe { SetEvent(HANDLE(event as *mut _)) };
    true
}

/// A list and the memory its commands are in.
struct Pair {
    // May own descriptors, command signatures, and pipelines referenced by this batch until the fence passes.
    keep_alive: Vec<Arc<dyn Send + Sync>>,
    scene: Option<Arc<super::framegen::Copies>>,
    allocator: ID3D12CommandAllocator,
    list: ID3D12GraphicsCommandList7,
    /// Cached `ID3D12CommandList` interface for `ExecuteCommandLists` (avoids per-submission `QueryInterface`).
    as_list: ID3D12CommandList,
    kind: usize,
    /// It is begun, and the card is not through with it; and whether it was sent to a queue.
    begun: bool,
    sent: bool,
    since: Instant,
}

/// Kept from recording through the fence of the batch that actually ran it.
struct Ran {
    pair: usize,
    marks: Vec<u64>,
    _sharpen: Option<Arc<super::sharpen::Flight>>,
}

/// What goes out with the next call, and what is told of with the next signal.
#[derive(Default)]
struct Going {
    group: Vec<Option<ID3D12CommandList>>,
    ran: Vec<Ran>,
    notes: Vec<(u64, u32)>,
    signalled: u64,
    /// Last tile-mapping fence value this queue has already waited for.
    last_mapped: u64,
}

/// What happens when a queue has come to signal `n`.
struct Landing {
    n: u64,
    /// The pairs that are free again, and what was in them ([`Open::marks`]).
    ran: Vec<Ran>,
    notes: Vec<(u64, u32)>,
    word: Arc<Word>,
    value: u64,
}

/// One of the card's queues.
struct Card {
    queue: ID3D12CommandQueue,
    kind: usize,
    done: ID3D12Fence,
    going: Mutex<Going>,
    landing: Mutex<VecDeque<Landing>>,
}

/// Since the start.
#[derive(Default)]
pub(crate) struct Counts {
    ran: [AtomicU64; QUEUES],
    calls: [AtomicU64; QUEUES],
    signals: AtomicU64,
    /// Lists that never ran: the engine's began anew or was none of ours, or they are of the wrong kind for the queue.
    stale: AtomicU64,
    nowhere: AtomicU64,
    wrong: AtomicU64,
    /// Time in the queues' `ExecuteCommandLists`.
    microseconds: AtomicU64,
    /// The longest time from a list's beginning until the card was through with it, in microseconds, since the last line. (What lists use is given
    /// back some frames after its last use: they have to be through by then.)
    longest: AtomicU64,
    /// Lists that were begun anew when somebody wanted one, not ahead of that, and the microseconds that took.
    unready: AtomicU64,
    waited: AtomicU64,
}

/// See the module.
pub(crate) struct Submission {
    device: ID3D12Device1,
    /// Who puts memory behind addresses our lists use: the queues wait for it.
    mapper: Arc<Mapper>,
    pairs: Mutex<Vec<Pair>>,
    /// Pairs nobody uses, by kind: as the card left them, and begun anew.
    free: [Mutex<Vec<usize>>; 2],
    ready: [Mutex<Vec<usize>>; 2],
    /// Whether there are more of the first kind since [`Self::make_ready`] looked.
    more: (Mutex<bool>, Condvar),
    cards: [Card; QUEUES],
    signals: Signals,
    pub(crate) counts: Counts,
}

/// A late word can take several polls while the five queues stand still. A timeout does not
/// consume the auto-reset event, and this worker is its only waiter. Keep the registration
/// only in that case. On any wake (including a new late word) or error, arm it afresh.
fn wait_for_queues(
    pending: &mut Option<[u64; QUEUES]>,
    done: [u64; QUEUES],
    arm: impl FnOnce([u64; QUEUES]) -> bool,
    late: impl FnOnce() -> bool,
    wait: impl FnOnce(u32) -> WAIT_EVENT,
) {
    let reuse = pending.as_ref() == Some(&done);
    let armed = reuse || arm(done.map(|d| d + 1));
    let limit = if armed && !late() { INFINITE } else { LOOK };
    let result = wait(limit);
    if result != WAIT_TIMEOUT || !armed {
        *pending = None;
    } else if !reuse {
        *pending = Some(done);
    }
}

impl Submission {
    /// `graphics`: the card's queue that runs the engine's graphics queue. Those for its compute queues are made here.
    pub(crate) fn new(device: &ID3D12Device, graphics: ID3D12CommandQueue, mapper: Arc<Mapper>) -> Result<Submission, String> {
        let card = |queue: ID3D12CommandQueue, kind| -> Result<Card, String> {
            // SAFETY: a plain creation.
            let done = unsafe { device.CreateFence(0, D3D12_FENCE_FLAG_NONE) }.map_err(err("a fence for our lists"))?;
            Ok(Card { queue, kind, done, going: Mutex::default(), landing: Mutex::default() })
        };
        let compute = || {
            let desc = D3D12_COMMAND_QUEUE_DESC { Type: D3D12_COMMAND_LIST_TYPE_COMPUTE, ..Default::default() };
            // SAFETY: a plain creation.
            card(unsafe { device.CreateCommandQueue(&desc) }.map_err(err("a queue for dispatches"))?, 1)
        };
        Ok(Submission {
            cards: [card(graphics, 0)?, compute()?, compute()?, compute()?, compute()?],
            device: device.cast().map_err(err("a device that waits for several fences"))?,
            mapper,
            pairs: Mutex::default(),
            free: Default::default(),
            ready: Default::default(),
            more: Default::default(),
            signals: Signals::new(device)?,
            counts: Counts::default(),
        })
    }

    /// The card's queue for one of the engine's.
    pub(crate) fn queue(&self, which: usize) -> &ID3D12CommandQueue {
        &self.cards[which].queue
    }

    /// For a game that stands still: how far each of the card's queues is, and the words between them. (Whoever stands still may have a lock.)
    pub(crate) fn standing(&self) -> String {
        let queue = |(n, c): (usize, &Card)| {
            // SAFETY: a plain query.
            let at = unsafe { c.done.GetCompletedValue() };
            match c.going.try_lock() {
                Ok(g) => format!("queue {n}: at {at} of {} ends, {} lists not sent", g.signalled, g.group.len()),
                Err(_) => format!("queue {n}: at {at}, and somebody is at it"),
            }
        };
        let queues: Vec<_> = self.cards.iter().enumerate().map(queue).collect();
        format!("{}; {}", queues.join("; "), self.signals.standing())
    }

    /// The engine's queue `which` is given a list with this in it. (It may stay here until [`Self::sent`].)
    #[cfg(test)]
    pub(crate) fn go(&self, which: usize, orders: Vec<Order>) {
        let card = &self.cards[which];
        let mut g = lock(&card.going);
        self.apply_orders(which, card, &mut g, orders);
    }

    /// Processes every non-empty order list in `batches` and flushes the queue under a single
    /// `card.going` lock, preserving exact `Order::Wait`/`Order::Write`/`sent()` ordering.
    pub(crate) fn go_batch(&self, which: usize, batches: impl IntoIterator<Item = Vec<Order>>) {
        let card = &self.cards[which];
        let mut g = lock(&card.going);
        for orders in batches {
            if !orders.is_empty() {
                self.apply_orders(which, card, &mut g, orders);
            }
        }
        self.flush(which, &mut g);
    }

    fn apply_orders(&self, which: usize, card: &Card, g: &mut Going, orders: Vec<Order>) {
        for order in orders {
            match order {
                Order::Run(mut open) => {
                    let list = {
                        let pair = &mut lock(&self.pairs)[open.number];
                        if pair.kind == card.kind {
                            pair.sent = true;
                            if let Some(kept) = open.take_keep_alive() {
                                pair.keep_alive.push(kept);
                            }
                            Some(pair.as_list.clone())
                        } else {
                            None
                        }
                    };
                    match list {
                        Some(list) => {
                            if let Some(inputs) = open.scene {
                                lock(&self.pairs)[open.number].scene = Some(super::framegen::went(*inputs));
                            }
                            super::listing::ran(open.name, which);
                            labels::went("run", which, open.name, 0);
                            g.group.push(Some(list));
                            g.ran.push(Ran { pair: open.number, marks: open.marks, _sharpen: open.sharpen });
                            self.counts.ran[which].fetch_add(1, Relaxed);
                        }
                        None => self.lost(open, &self.counts.wrong),
                    }
                }
                Order::Wait { address, value } => {
                    self.flush(which, g);
                    labels::went("waits", which, address, value);
                    self.signals.wait(&card.queue, address, value);
                }
                Order::Write { address, value } => {
                    self.flush(which, g);
                    labels::went("writes", which, address, value);
                    self.signals.write(&card.queue, address, value);
                }
                Order::Note { address, value } => g.notes.push((address, value)),
            }
        }
    }

    /// That was all of a call of the engine's: it goes out.
    #[cfg(test)]
    pub(crate) fn sent(&self, which: usize) {
        self.flush(which, &mut lock(&self.cards[which].going));
    }

    fn flush(&self, which: usize, g: &mut Going) {
        if g.group.is_empty() {
            return;
        }
        let queue = &self.cards[which].queue;
        let began = Instant::now();
        // (If that fails the device is gone, and the next call says it.)
        let _ = self.mapper.before_for(queue, &mut g.last_mapped);
        // SAFETY: closed lists of the queue's kind, which nobody records into before the card is through with them.
        unsafe { queue.ExecuteCommandLists(&g.group) };
        labels::went("called", which, began.elapsed().as_micros() as u64, g.group.len() as u64);
        g.group.clear();
        self.counts.calls[which].fetch_add(1, Relaxed);
        self.counts.microseconds.fetch_add(began.elapsed().as_micros() as u64, Relaxed);
        slow::spent(On::Lists, began.elapsed());
    }

    /// The engine wants `word` to say `value` when its queue has come so far: the end of a batch.
    pub(crate) fn signal(&self, which: usize, word: &Arc<Word>, value: u64) {
        let card = &self.cards[which];
        let mut g = lock(&card.going);
        self.flush(which, &mut g);
        g.signalled += 1;
        let n = g.signalled;
        labels::went("ends", which, word.address(), value);
        let (ran, notes) = (std::mem::take(&mut g.ran), std::mem::take(&mut g.notes));
        lock(&card.landing).push_back(Landing { n, ran, notes, word: word.clone(), value });
        self.counts.signals.fetch_add(1, Relaxed);
        // SAFETY: the queue's own fence. (If it fails the device is gone, and the next call says it.)
        let _ = unsafe { card.queue.Signal(&card.done, n) };
    }

    /// The engine's processor wrote a word that a queue may wait for.
    pub(crate) fn told(&self, address: u64, value: u64) {
        labels::went("told", 0, address, value);
        self.signals.told(address, value);
    }

    /// Does what waited for the card, as far as it has come. How far that is.
    pub(crate) fn land(&self) -> [u64; QUEUES] {
        // SAFETY: plain queries. (A device that is gone says all ones: nothing of it matters any more.)
        let done = std::array::from_fn(|which| unsafe { self.cards[which].done.GetCompletedValue() });
        // (Behind that: a batch that is through finds the words it wrote in memory before its own is.)
        self.signals.look();
        for (card, &done) in self.cards.iter().zip(&done) {
            loop {
                let l = {
                    let mut landing = lock(&card.landing);
                    if landing.front().is_none_or(|l| l.n > done) {
                        break;
                    }
                    landing.pop_front().expect("just seen")
                };
                for &(address, value) in &l.notes {
                    if in_permanent_piece(address, 4) || word(address & !7).is_some() {
                        // SAFETY: memory of the title's, which its card's queue was told to write.
                        unsafe { AtomicU32::from_ptr(address as *mut u32) }.store(value, Release);
                    }
                }
                labels::went("through", card.kind, l.word.address(), l.value);
                // Wake sleeping engine threads FIRST (strictly after `signals.look()` and `l.notes`)
                // so they observe all updated words immediately without waiting behind pair recycling.
                l.word.reached(l.value);
                if let Some(clock) = clock::there() {
                    for Ran { pair, marks, .. } in &l.ran {
                        clock.landed(card.kind, *pair, marks);
                    }
                }
                self.give_back_batch(&l.ran);
            }
        }
        done
    }

    /// Follows the queues until the process ends.
    pub(crate) fn work(&self) {
        // SAFETY: this thread's own. (The engine's threads wait for what it writes.)
        let _ = unsafe { SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST) };
        let fences: [Option<ID3D12Fence>; QUEUES] = std::array::from_fn(|which| Some(self.cards[which].done.clone()));
        let mut pending = None;
        let mut gone = false;
        loop {
            let done = self.land();
            if done.contains(&u64::MAX) {
                pending = None;
                if !std::mem::replace(&mut gone, true) {
                    tracing::error!("PC renderer: the card's device is gone: nothing that was sent to it comes back");
                }
                std::thread::sleep(Duration::from_millis(5));
                continue;
            }
            wait_for_queues(
                &mut pending,
                done,
                // SAFETY: one target per fence. The fences and the event live as long as self.
                |next| unsafe {
                    self.device
                        .SetEventOnMultipleFenceCompletion(
                            fences.as_ptr(),
                            next.as_ptr(),
                            QUEUES as u32,
                            D3D12_MULTIPLE_FENCE_WAIT_FLAG_ANY,
                            self.signals.wake.0,
                        )
                        .is_ok()
                },
                || self.signals.any_poll(),
                // SAFETY: this worker's event, as above.
                |limit| unsafe { WaitForSingleObject(self.signals.wake.0, limit) },
            );
        }
    }

    /// Whether the card is through with every list that was begun before `when`, and none of those is still being written.
    pub(crate) fn through(&self, when: Instant) -> bool {
        lock(&self.pairs).iter().all(|p| !p.begun || p.since > when)
    }

    fn give_back(&self, pair: usize) {
        let (kind, scene, keep_alive) = {
            let pair = &mut lock(&self.pairs)[pair];
            (pair.begun, pair.sent) = (false, false);
            self.counts.longest.fetch_max(pair.since.elapsed().as_micros() as u64, Relaxed);
            (pair.kind, pair.scene.take(), std::mem::take(&mut pair.keep_alive))
        };
        drop(scene);
        drop(keep_alive);
        lock(&self.free[kind]).push(pair);
        *lock(&self.more.0) = true;
        self.more.1.notify_one();
    }

    /// Recycles all pairs of a completed batch in one lock acquisition per shared structure.
    fn give_back_batch(&self, ran: &[Ran]) {
        if ran.is_empty() {
            return;
        }
        let now = Instant::now();
        let mut max_us = 0u64;
        let mut scenes = Vec::new();
        let mut keep_alive = Vec::new();
        let mut same_kind: Option<usize> = None;
        let mut mixed = false;
        {
            let mut pairs = lock(&self.pairs);
            for r in ran {
                let p = &mut pairs[r.pair];
                if let Some(scene) = p.scene.take() {
                    scenes.push(scene);
                }
                if !p.keep_alive.is_empty() {
                    keep_alive.append(&mut p.keep_alive);
                }
                (p.begun, p.sent) = (false, false);
                max_us = max_us.max(now.saturating_duration_since(p.since).as_micros() as u64);
                match same_kind {
                    None => same_kind = Some(p.kind),
                    Some(k) if k != p.kind => mixed = true,
                    Some(_) => {}
                }
            }
        }
        if max_us != 0 {
            self.counts.longest.fetch_max(max_us, Relaxed);
        }
        drop(scenes);
        drop(keep_alive);
        if !mixed {
            if let Some(kind) = same_kind {
                lock(&self.free[kind]).extend(ran.iter().map(|r| r.pair));
            }
        } else {
            let mut by_kind: [Vec<usize>; 2] = [Vec::new(), Vec::new()];
            {
                let pairs = lock(&self.pairs);
                for r in ran {
                    by_kind[pairs[r.pair].kind].push(r.pair);
                }
            }
            for (kind, freed) in by_kind.into_iter().enumerate() {
                if !freed.is_empty() {
                    lock(&self.free[kind]).extend(freed);
                }
            }
        }
        *lock(&self.more.0) = true;
        self.more.1.notify_one();
    }

    /// Begins a pair anew that nobody uses.
    fn anew(&self, number: usize) -> Result<(), String> {
        let (allocator, list) = {
            let p = &lock(&self.pairs)[number];
            (p.allocator.clone(), p.list.clone())
        };
        // SAFETY: the card is through with them, and nobody else has them.
        unsafe {
            allocator.Reset().map_err(err("a list's memory again"))?;
            list.Reset(&allocator, None).map_err(err("a list again"))
        }
    }

    /// Begins those anew that are not, so far. `false`: the device is gone.
    pub(crate) fn all_ready(&self) -> bool {
        for (free, ready) in self.free.iter().zip(&self.ready) {
            loop {
                let Some(number) = lock(free).pop() else { break };
                if self.anew(number).is_err() {
                    // (Whoever wants one says what is wrong.)
                    lock(free).push(number);
                    return false;
                }
                lock(ready).push(number);
            }
        }
        true
    }

    /// Begins lists anew as soon as the card is through with them, until the process ends.
    pub(crate) fn make_ready(&self) {
        // SAFETY: this thread's own.
        let _ = unsafe { SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_ABOVE_NORMAL) };
        while self.all_ready() {
            let mut more = lock(&self.more.0);
            while !std::mem::take(&mut *more) {
                more = self.more.1.wait(more).unwrap_or_else(|e| e.into_inner());
            }
        }
    }

    /// A list of ours that will not run.
    fn lost(&self, open: Open, how: &AtomicU64) {
        how.fetch_add(1, Relaxed);
        self.give_back(open.number);
    }

    /// What the engine's list had in it when it began anew.
    pub(crate) fn forgotten(&self, orders: Vec<Order>) {
        for order in orders {
            if let Order::Run(open) = order {
                self.lost(open, &self.counts.stale);
            }
        }
    }

    pub(crate) fn line(&self) -> String {
        let c = &self.counts;
        let n = |v: &AtomicU64| v.load(Relaxed);
        let all = |v: &[AtomicU64]| v.iter().map(|v| n(v).to_string()).collect::<Vec<_>>().join("+");
        let (open, oldest) = lock(&self.pairs).iter().filter(|p| p.begun).fold((0, Duration::ZERO), |(n, o), p| (n + 1, o.max(p.since.elapsed())));
        format!(
            "lists: {} run in {} calls, on the graphics queue and the four compute queues; {:.1} ms in those calls; {} signals; {} lists made, {} begun anew only \
             when wanted, {:.1} ms; the card was \
             through with one {} ms after its beginning at the latest since the last line, {open} are begun now, the oldest {} ms ago; {} \
             never ran because the engine's list began anew, {} had none to run in, {} of the wrong kind; {}; the engine's threads waited for a queue {} times \
             (over at once + soon + woken + not woken), {:.0} ms asleep in all",
            all(&c.ran),
            all(&c.calls),
            n(&c.microseconds) as f64 / 1000.0,
            n(&c.signals),
            lock(&self.pairs).len(),
            n(&c.unready),
            n(&c.waited) as f64 / 1000.0,
            c.longest.swap(0, Relaxed) / 1000,
            oldest.as_millis(),
            n(&c.stale),
            n(&c.nowhere),
            n(&c.wrong),
            self.signals.line(),
            all(&WAITS),
            n(&SLEPT) as f64 / 1000.0,
        )
    }
}

impl Lists for Submission {
    fn through(&self, when: Instant) -> bool {
        Submission::through(self, when)
    }

    fn open(&self, compute: bool) -> Result<Open, String> {
        let kind = usize::from(compute);
        let ready = lock(&self.ready[kind]).pop();
        let number = match ready {
            Some(number) => Some(number),
            None => {
                let number = lock(&self.free[kind]).pop();
                if let Some(number) = number {
                    let began = Instant::now();
                    self.anew(number)?;
                    self.counts.unready.fetch_add(1, Relaxed);
                    self.counts.waited.fetch_add(began.elapsed().as_micros() as u64, Relaxed);
                }
                number
            }
        };
        if let Some(number) = number {
            let p = &mut lock(&self.pairs)[number];
            debug_assert!(p.keep_alive.is_empty());
            (p.begun, p.since) = (true, Instant::now());
            return Ok(Open { list: p.list.clone(), number, name: 0, beside: compute, marks: Vec::new(), crumbs: Vec::new(), scene: None, upscaler: None, sharpen: None });
        }
        let kind_of = [D3D12_COMMAND_LIST_TYPE_DIRECT, D3D12_COMMAND_LIST_TYPE_COMPUTE][kind];
        // SAFETY: plain creations.
        let (allocator, list, as_list) = unsafe {
            let allocator: ID3D12CommandAllocator = self.device.CreateCommandAllocator(kind_of).map_err(err("memory for a list"))?;
            let list: ID3D12GraphicsCommandList = self.device.CreateCommandList(0, kind_of, &allocator, None).map_err(err("a list"))?;
            let as_list: ID3D12CommandList = list.cast().map_err(err("a list"))?;
            (allocator, list.cast::<ID3D12GraphicsCommandList7>().map_err(err("a list that knows barriers"))?, as_list)
        };
        let mut pairs = lock(&self.pairs);
        pairs.push(Pair { scene: None, keep_alive: Vec::new(), allocator, list: list.clone(), as_list, kind, begun: true, sent: false, since: Instant::now() });
        Ok(Open { list, number: pairs.len() - 1, name: 0, beside: compute, marks: Vec::new(), crumbs: Vec::new(), scene: None, upscaler: None, sharpen: None })
    }

    fn send(&self, open: Open, token: usize) {
        // SAFETY: the list a context of the engine's has open.
        match unsafe { objects::List::at(token) } {
            Some(list) => list.put(Order::Run(open)),
            None => self.lost(open, &self.counts.nowhere),
        }
    }

    fn waste(&self, open: Open) {
        self.give_back(open.number);
    }

    fn still(&self, f: &mut dyn FnMut()) -> Result<(), [usize; 2]> {
        let began = Instant::now();
        loop {
            {
                // (Whoever begins a list needs these.)
                let pairs = lock(&self.pairs);
                let sent = pairs.iter().filter(|p| p.begun && p.sent).count();
                let unsent = pairs.iter().filter(|p| p.begun).count() - sent;
                if unsent + sent == 0 {
                    f();
                    return Ok(());
                }
                if began.elapsed() >= if unsent != 0 { UNSENT } else { THROUGH } {
                    return Err([unsent, sent]);
                }
            }
            // (The thread that follows the queues gives them back.)
            std::thread::sleep(Duration::from_micros(200));
        }
    }
}

/// An event, given back in the end.
struct Event(HANDLE);

// SAFETY: a handle of the process, for any of its threads.
unsafe impl Send for Event {}
// SAFETY: as above.
unsafe impl Sync for Event {}

impl Drop for Event {
    fn drop(&mut self) {
        // SAFETY: ours.
        let _ = unsafe { CloseHandle(self.0) };
    }
}

/// A word of the engine's, as the card has it.
struct Signal {
    fence: ID3D12Fence,
    /// Whether somebody signals the fence as the word is written: a queue, or [`Signals::told`].
    followed: bool,
    /// Cached check that `[address, address + 8)` lies in permanently committed `pieces` memory
    /// (8-byte aligned). Once `true`, it remains valid for the lifetime of the process.
    in_pieces: bool,
    last: u64,
    /// The last value a queue was told to wait for.
    asked: u64,
}

enum FenceUse {
    Wait(u64),
    Write(u64),
}

/// A word and its fence that do not say the same yet.
struct Late {
    address: u64,
    value: u64,
    fence: ID3D12Fence,
    /// The card writes it: the memory follows the fence. Else a queue waits for one that nobody was seen to write: the fence follows the memory.
    by_card: bool,
    /// For `by_card` entries, whether `self.wake` was armed on `fence` for `value`.
    /// If arming failed, fall back to polling so completion is never missed.
    armed: bool,
    /// Cached check that `[address, address + 8)` lies in permanently committed `pieces` memory.
    in_pieces: bool,
}

impl Late {
    fn needs_poll(&self) -> bool {
        !self.by_card || !self.armed
    }
}

/// The words the engine's queues wait for each other with, by address.
struct Signals {
    device: ID3D12Device,
    all: Mutex<HashMap<u64, Signal>>,
    late: Mutex<Vec<Late>>,
    /// Number of words with a writer. The table never removes a word, so this cannot wrap.
    first_writers: AtomicU64,
    /// Whether `late` has any pending entry (GPU-signalled or CPU-polled).
    any: AtomicBool,
    /// Whether `late` has any entry requiring 1 ms polling (`!by_card` or failed fence event arm).
    has_poll: AtomicBool,
    wake: Event,
    waits: AtomicU64,
    writes: AtomicU64,
    told: AtomicU64,
    /// Waits for words nobody was seen to write; writes of less than was there; words whose memory was gone.
    strange: AtomicU64,
    fell: AtomicU64,
    gone: AtomicU64,
}

impl Signals {
    fn new(device: &ID3D12Device) -> Result<Signals, String> {
        // SAFETY: a plain creation.
        let wake = Event(unsafe { CreateEventW(None, false, false, None) }.map_err(err("an event for our lists"))?);
        Ok(Signals {
            device: device.clone(),
            all: Mutex::default(),
            late: Mutex::default(),
            first_writers: AtomicU64::new(0),
            any: AtomicBool::new(false),
            has_poll: AtomicBool::new(false),
            wake,
            waits: AtomicU64::new(0),
            writes: AtomicU64::new(0),
            told: AtomicU64::new(0),
            strange: AtomicU64::new(0),
            fell: AtomicU64::new(0),
            gone: AtomicU64::new(0),
        })
    }

    /// Record the wait or write while looking up the fence, whether a writer follows the word,
    /// and whether the word lies in permanently committed `pieces` memory.
    fn fence_entry(&self, address: u64, use_of: FenceUse) -> Option<(ID3D12Fence, bool, bool)> {
        let mut all = lock(&self.all);
        let s = match all.entry(address) {
            std::collections::hash_map::Entry::Occupied(e) => e.into_mut(),
            std::collections::hash_map::Entry::Vacant(e) => {
                // SAFETY: a plain creation. (If it fails the device is gone, and the next call says it.)
                let fence = unsafe { self.device.CreateFence(0, D3D12_FENCE_FLAG_NONE) }.ok()?;
                let in_pieces = in_permanent_piece(address, 8);
                e.insert(Signal { fence, followed: false, in_pieces, last: 0, asked: 0 })
            }
        };
        match use_of {
            FenceUse::Wait(value) => s.asked = value,
            FenceUse::Write(value) => {
                if value < s.last {
                    self.fell.fetch_add(1, Relaxed);
                }
                s.last = value;
                if !std::mem::replace(&mut s.followed, true) {
                    // Nothing may set the fence to what memory said before the first writer took over.
                    let mut late = lock(&self.late);
                    self.first_writers.fetch_add(1, Relaxed);
                    late.retain(|l| l.by_card || l.address != address);
                    self.any.store(!late.is_empty(), Release);
                    self.has_poll.store(late.iter().any(Late::needs_poll), Release);
                }
            }
        }
        Some((s.fence.clone(), s.followed, s.in_pieces))
    }

    /// Record the wait or write while looking up the fence. The flag says whether a writer follows the word.
    fn fence(&self, address: u64, use_of: FenceUse) -> Option<(ID3D12Fence, bool)> {
        self.fence_entry(address, use_of).map(|(fence, followed, _)| (fence, followed))
    }

    fn write(&self, queue: &ID3D12CommandQueue, address: u64, value: u64) {
        self.writes.fetch_add(1, Relaxed);
        let Some((fence, _, in_pieces)) = self.fence_entry(address, FenceUse::Write(value)) else { return };
        // SAFETY: a fence that lives as long as `self`.
        let _ = unsafe { queue.Signal(&fence, value) };
        self.push_late(address, value, fence, None, in_pieces);
    }

    fn wait(&self, queue: &ID3D12CommandQueue, address: u64, value: u64) {
        self.waits.fetch_add(1, Relaxed);
        let before = self.first_writers.load(Relaxed);
        let Some((fence, followed, in_pieces)) = self.fence_entry(address, FenceUse::Wait(value)) else { return };
        // SAFETY: the queue waits on a live fence even when a writer already signals it.
        let _ = unsafe { queue.Wait(&fence, value) };
        // SAFETY: only a word without a known writer needs a completion check for polling.
        if !followed && unsafe { fence.GetCompletedValue() } < value {
            self.strange.fetch_add(1, Relaxed);
            self.push_late(address, value, fence, Some(before), in_pieces);
        }
    }

    fn told(&self, address: u64, value: u64) {
        self.told.fetch_add(1, Relaxed);
        let Some((fence, _)) = self.fence(address, FenceUse::Write(value)) else { return };
        // SAFETY: as above.
        let _ = unsafe { fence.Signal(value) };
    }

    /// Only memory polls carry a count of first writers from before the wait.
    #[cfg(test)]
    fn is_late(&self, address: u64, value: u64, fence: ID3D12Fence, before: Option<u64>) {
        self.push_late(address, value, fence, before, in_permanent_piece(address, 8));
    }

    fn push_late(&self, address: u64, value: u64, fence: ID3D12Fence, before: Option<u64>, in_pieces: bool) {
        let by_card = before.is_none();
        let mut late = lock(&self.late);
        // First writers change the count under both locks. The late lock orders the comparison
        // with their cleanup. A writer that comes later will remove the poll itself.
        if before.is_some_and(|n| n != self.first_writers.load(Relaxed)) {
            // A writer appeared during the wait. Recheck this word in the writer's lock order.
            drop(late);
            let all = lock(&self.all);
            if all.get(&address).is_none_or(|s| s.followed) {
                return;
            }
            late = lock(&self.late);
        }
        late.push(Late { address, value, fence, by_card, armed: by_card, in_pieces });
        // Publish `any = true` BEFORE arming `SetEventOnCompletion` so if the fence has already
        // reached `value` and wakes `pc-landed` immediately, `look()` is guaranteed to see `any == true`.
        self.any.store(true, Release);
        let wake_for_poll = if by_card {
            // SAFETY: `fence` stays alive in `late` (and `all`) and `self.wake.0` lives as long as `self`.
            let armed = unsafe { late.last().expect("just pushed").fence.SetEventOnCompletion(value, self.wake.0) }.is_ok();
            if !armed {
                late.last_mut().expect("just pushed").armed = false;
                !self.has_poll.swap(true, AcqRel)
            } else {
                false
            }
        } else {
            !self.has_poll.swap(true, AcqRel)
        };
        drop(late);
        if wake_for_poll {
            // SAFETY: ours.
            let _ = unsafe { SetEvent(self.wake.0) };
        }
    }

    fn any_late(&self) -> bool {
        self.any.load(Acquire)
    }

    fn any_poll(&self) -> bool {
        self.has_poll.load(Acquire)
    }

    /// Lets memory and fences say the same.
    fn look(&self) {
        if !self.any_late() {
            return;
        }
        let mut late = lock(&self.late);
        late.retain(|l| {
            // SAFETY: a plain query.
            if l.by_card && unsafe { l.fence.GetCompletedValue() } < l.value {
                return true;
            }
            if l.by_card {
                if !l.in_pieces && word(l.address).is_none() {
                    self.gone.fetch_add(1, Relaxed);
                    return false;
                }
                // SAFETY: memory of the title's with a word its queues use, which is there
                // (either permanently committed 8-byte aligned `pieces` memory or verified via `word`).
                unsafe { AtomicU64::from_ptr(l.address as *mut u64) }.store(l.value, Release);
                labels::went("in memory", 0, l.address, l.value);
                return false;
            }
            let now = if l.in_pieces {
                // SAFETY: `[l.address, l.address + 8)` is 8-byte aligned in permanently committed `pieces`.
                unsafe { AtomicU64::from_ptr(l.address as *mut u64) }.load(Acquire)
            } else {
                let Some(now) = word(l.address) else {
                    self.gone.fetch_add(1, Relaxed);
                    return false;
                };
                now
            };
            if now >= l.value {
                // SAFETY: nobody else signals it (see [`Self::fence_entry`], which takes this lock).
                let _ = unsafe { l.fence.Signal(now) };
            }
            now < l.value
        });
        self.any.store(!late.is_empty(), Release);
        self.has_poll.store(late.iter().any(Late::needs_poll), Release);
    }

    /// The words, as they are now.
    fn standing(&self) -> String {
        let Ok(all) = self.all.try_lock() else { return "somebody has the words between the queues".into() };
        let one = |(address, s): (&u64, &Signal)| {
            // SAFETY: a plain query.
            let at = unsafe { s.fence.GetCompletedValue() };
            format!("the word at {address:#x}: a queue waits for {}, {} was written last{}, the card has it at {at}, memory says {:?}", s.asked, s.last, if s.followed { "" } else { " by nobody we saw" }, word(*address))
        };
        all.iter().map(one).collect::<Vec<_>>().join("; ")
    }

    fn line(&self) -> String {
        let n = |v: &AtomicU64| v.load(Relaxed);
        format!(
            "{} words between the queues: {} waits, {} writes of the card's, {} of the processor's; {} waits for one nobody was seen to write, {} \
             writes of less than was there, {} words whose memory was gone",
            lock(&self.all).len(),
            n(&self.waits),
            n(&self.writes),
            n(&self.told),
            n(&self.strange),
            n(&self.fell),
            n(&self.gone),
        )
    }
}

#[cfg(test)]
#[path = "submit_tests.rs"]
mod tests;

#[cfg(test)]
mod event_driven_tests {
    use super::super::testgpu::Gpu;
    use super::*;

    #[test]
    fn permanent_piece_check_enforces_alignment_and_bounds() {
        let at = pieces::new(64 << 10, 0).expect("a permanent piece");
        let end = pieces::end_at(at).expect("piece end");
        assert!(!in_permanent_piece(0, 8));
        assert!(in_permanent_piece(at as u64, 8));
        assert!(!in_permanent_piece(at as u64 + 1, 8));
        assert!(!in_permanent_piece(at as u64 + 4, 8));
        assert!(in_permanent_piece(at as u64 + 4, 4));
        assert!(!in_permanent_piece(at as u64 + 2, 4));
        assert!(in_permanent_piece((end - 8) as u64, 8));
        assert!(!in_permanent_piece((end - 4) as u64, 8));
        assert!(in_permanent_piece((end - 4) as u64, 4));
        assert!(!in_permanent_piece(end as u64, 8));
        let stack = AtomicU64::new(0);
        assert!(!in_permanent_piece(stack.as_ptr() as u64, 8));
    }

    #[test]
    fn gpu_write_wakes_worker_without_polling_or_landing() {
        let _card_test = crate::d3d::tests::one_at_a_time();
        let Some(gpu) = Gpu::get() else { return };
        let s = Arc::new(Submission::new(&gpu.device, gpu.queue.clone(), Mapper::new(&gpu.device).unwrap()).unwrap());
        let at = pieces::new(64 << 10, 0).expect("a permanent piece") as u64;
        // SAFETY: 8-byte aligned word in a freshly allocated permanent piece.
        let slot = unsafe { AtomicU64::from_ptr(at as *mut u64) };
        slot.store(0, Release);
        assert!(in_permanent_piece(at, 8));

        // Start the worker first so it enters `WaitForSingleObject(..., INFINITE)` before the write.
        let worker = s.clone();
        std::thread::spawn(move || worker.work());
        std::thread::sleep(Duration::from_millis(5));

        // Submit a GPU write with NO subsequent `Submission::signal()` landing.
        s.go_batch(0, [vec![Order::Write { address: at, value: 42 }]]);
        assert!(!s.signals.any_poll(), "GPU-signalled writes must not trigger 1 ms polling");

        let began = Instant::now();
        while slot.load(Acquire) != 42 {
            assert!(began.elapsed() < Duration::from_secs(5), "pc-landed did not wake on GPU fence event");
            std::thread::yield_now();
        }
        assert_eq!(s.signals.gone.load(Relaxed), 0);
        assert!(!s.signals.any_poll());
        let said = gpu.complaints();
        assert!(said.is_empty(), "{}", said.join(" | "));
    }
}
