/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.collection.ArrayList
import std.math.trailingZeros
import std.sync.{Condition, Mutex}
import std.time.MonoTime

// Sentinel prev/next/head/tail index marking the end of a bucket list.
private const WHEEL_NONE: UInt32 = 0xFFFF_FFFFu32

private const NANOS_PER_MS: UInt64 = 1_000_000u64

// Tier 0: 64 buckets x 250 ms = 16,000 ms (16 s) span.
private const L0_BITS: UInt64 = 6u64
private const L0_LEN: Int64 = 64
private const L0_MASK: UInt64 = 63u64
private const L0_TICK_MS: UInt64 = 250u64

// Tier 1: 64 buckets x 16,000 ms = 1,024,000 ms (1,024 s) span.
private const L1_BITS: UInt64 = 6u64
private const L1_MASK: UInt64 = 63u64
private const L1_OFFSET: Int64 = 64
private const L2_SHIFT: UInt64 = 12u64

// Overflow bucket for deadlines beyond the active 1,024 s L2 epoch (0..63 L0, 64..127 L1).
private const OVF_BUCKET: Int64 = 128
private const BUCKET_COUNT: Int64 = 129

// Bucket tag for an unarmed slot (1 byte per slot, stored outside WheelSlot).
private const BUCKET_UNARMED: UInt8 = 255u8

// Exact millisecond deadline and intrusive doubly-linked list links for one slot (16 bytes).
private struct WheelSlot {
    var due: UInt64
    var prev: UInt32
    var next: UInt32

    init(due: UInt64, prev: UInt32, next: UInt32) {
        this.due = due
        this.prev = prev
        this.next = next
    }
}

private let EMPTY_SLOTS = Array<WheelSlot>()
private let EMPTY_BUCKETS = Array<UInt8>()

/**
 * Zero-allocation 2-tier hierarchical timing wheel for HTTP connection deadlines:
 * 64 x 250 ms L0 buckets (16 s span), 64 x 16 s L1 buckets (1,024 s span),
 * and one overflow bucket beyond 1,024 s, with 64-bit occupancy and dirty bitmasks.
 *
 * Exact millisecond deadlines are preserved per dense caller-owned slot:
 * - `set(slot, Some(dueMs))` arms or moves a deadline in O(1) (zero allocs once capacity covers slot).
 * - `set(slot, None)` cancels a deadline in O(1).
 * - `next()` / `nextCached()` return the exact global minimum `dueMs`.
 * - `popDue(nowMs)` removes and returns one armed slot with `dueMs <= nowMs`, or `None`.
 */
class TimerWheel {
    private var slots: Array<WheelSlot>
    private var buckets: Array<UInt8>
    private let heads: Array<UInt32>
    private let tails: Array<UInt32>
    // Exact minimum due when the bucket's dirty bit is clear; strict lower bound when dirty.
    private let minDue: Array<UInt64>
    // Count of slots equal to minDue[b] when clean (>= 1 for a non-empty clean bucket).
    private let minCount: Array<UInt32>
    private var l0Mask: UInt64 = 0u64
    private var l1Mask: UInt64 = 0u64
    private var l0Dirty: UInt64 = 0u64
    private var l1Dirty: UInt64 = 0u64
    private var ovfDirty: Bool = false
    private var curTick: UInt64 = 0u64
    private var curTickSpeculative: Bool = false
    private var _len: Int64 = 0

    init(initialCapacity!: Int64 = 0) {
        if (initialCapacity > 0) {
            slots = Array<WheelSlot>(initialCapacity, repeat: WheelSlot(0u64, WHEEL_NONE, WHEEL_NONE))
            buckets = Array<UInt8>(initialCapacity, repeat: BUCKET_UNARMED)
        } else {
            slots = EMPTY_SLOTS
            buckets = EMPTY_BUCKETS
        }
        heads = Array<UInt32>(BUCKET_COUNT, repeat: WHEEL_NONE)
        tails = Array<UInt32>(BUCKET_COUNT, repeat: WHEEL_NONE)
        minDue = Array<UInt64>(BUCKET_COUNT, repeat: 0u64)
        minCount = Array<UInt32>(BUCKET_COUNT, repeat: 0u32)
    }

    prop size: Int64 {
        get() { _len }
    }

    func isEmpty(): Bool {
        _len == 0
    }

    func dueOf(slot: Int64): ?UInt64 {
        if (slot < 0 || slot >= buckets.size || buckets[slot] == BUCKET_UNARMED) {
            return None
        }
        return Some(slots[slot].due)
    }

    private func ensureCapacity(slot: Int64): Unit {
        if (slot < buckets.size) {
            return
        }
        var newCap = if (buckets.size == 0) { 16 } else { buckets.size }
        while (newCap <= slot) {
            newCap <<= 1
        }
        let newSlots = Array<WheelSlot>(newCap, repeat: WheelSlot(0u64, WHEEL_NONE, WHEEL_NONE))
        let newBuckets = Array<UInt8>(newCap, repeat: BUCKET_UNARMED)
        if (buckets.size > 0) {
            slots.copyTo(newSlots, 0, 0, slots.size)
            buckets.copyTo(newBuckets, 0, 0, buckets.size)
        }
        slots = newSlots
        buckets = newBuckets
    }

    func set(slot: Int64, due: ?UInt64): Unit {
        if (slot < 0 || UInt64(slot) >= UInt64(WHEEL_NONE)) {
            throw IllegalArgumentException("Invalid timer wheel slot: ${slot}.")
        }
        match (due) {
            case Some(value) =>
                ensureCapacity(slot)
                if (buckets[slot] != BUCKET_UNARMED) {
                    if (slots[slot].due == value) {
                        return
                    }
                    unlinkSlot(slot)
                }
                if (_len == 0) {
                    curTick = value / L0_TICK_MS
                    curTickSpeculative = true
                }
                let dst = bucketFor(curTick, value)
                linkInto(UInt32(slot), value, dst)
                _len++
            case None =>
                if (slot >= buckets.size || buckets[slot] == BUCKET_UNARMED) {
                    return
                }
                unlinkSlot(slot)
        }
    }

    func next(): ?UInt64 {
        let b = firstBucket()
        if (b == BUCKET_COUNT) {
            return None
        }
        if (!isDirty(b)) {
            return Some(minDue[b])
        }
        let (best, _) = scanBucketMin(b)
        return Some(best)
    }

    func nextCached(): ?UInt64 {
        let b = firstBucket()
        if (b == BUCKET_COUNT) {
            return None
        }
        if (isDirty(b)) {
            refreshBucketMin(b)
        }
        return Some(minDue[b])
    }

    func popDue(nowMs: UInt64): ?Int64 {
        if (_len == 0) {
            return None
        }
        let nowTick = nowMs / L0_TICK_MS
        if (curTickSpeculative) {
            curTickSpeculative = false
            if (nowTick < curTick) {
                var chainHead = WHEEL_NONE
                var chainTail = WHEEL_NONE
                for (b in 0..OVF_BUCKET) {
                    if (heads[b] == WHEEL_NONE) {
                        continue
                    }
                    let bTail = tails[b]
                    let bHead = detachBucket(b)
                    if (chainHead == WHEEL_NONE) {
                        chainHead = bHead
                    } else {
                        var tSlot = slots[Int64(chainTail)]
                        tSlot.next = bHead
                        slots[Int64(chainTail)] = tSlot
                    }
                    chainTail = bTail
                }
                curTick = nowTick
                reinsertChain(chainHead)
            }
        }
        let nowL1 = nowTick >> L0_BITS
        let nowL2 = nowL1 >> L1_BITS
        while (true) {
            let b = firstBucket()
            if (b == BUCKET_COUNT) {
                return None
            }
            let c0 = Int64(curTick & L0_MASK)
            let c1 = curTick >> L0_BITS
            let c2 = c1 >> L1_BITS
            if (b < L0_LEN) {
                let bTick = (c1 << L0_BITS) | UInt64(b)
                if (b == c0) {
                    if (bTick < nowTick) {
                        return popHead(b)
                    }
                    return popDueInBucket(b, nowMs)
                }
                if (bTick > nowTick) {
                    return None
                }
                curTick = bTick
                if (bTick < nowTick) {
                    return popHead(b)
                }
                return popDueInBucket(b, nowMs)
            }
            if (b < OVF_BUCKET) {
                let bL1 = (c2 << L1_BITS) | UInt64(b - L1_OFFSET)
                if (bL1 > nowL1) {
                    if (nowTick > curTick) {
                        curTick = nowTick
                    }
                    return None
                }
                if (bL1 < nowL1) {
                    return popHead(b)
                }
                let chain = detachBucket(b)
                curTick = bL1 << L0_BITS
                reinsertChain(chain)
                continue
            }
            if (nowL2 <= c2) {
                return None
            }
            if (ovfDirty && minDue[OVF_BUCKET] < nowMs) {
                refreshBucketMin(OVF_BUCKET)
            }
            if (minDue[OVF_BUCKET] > nowMs || (ovfDirty && minDue[OVF_BUCKET] == nowMs)) {
                let minL2 = (minDue[OVF_BUCKET] / L0_TICK_MS) >> L2_SHIFT
                if (nowL2 < minL2) {
                    if (nowTick > curTick) {
                        curTick = nowTick
                    }
                    return None
                }
            }
            let chain = detachBucket(OVF_BUCKET)
            curTick = nowL2 << L2_SHIFT
            reinsertChain(chain)
        }
        return None
    }

    private static func bucketFor(curTick: UInt64, due: UInt64): Int64 {
        let t = due / L0_TICK_MS
        if (t <= curTick) {
            return Int64(curTick & L0_MASK)
        }
        let c1 = curTick >> L0_BITS
        let t1 = t >> L0_BITS
        if (t1 == c1) {
            return Int64(t & L0_MASK)
        }
        if ((t1 >> L1_BITS) == (c1 >> L1_BITS)) {
            return L1_OFFSET + Int64(t1 & L1_MASK)
        }
        return OVF_BUCKET
    }

    private func firstBucket(): Int64 {
        if (l0Mask != 0u64) {
            return trailingZeros(l0Mask)
        }
        if (l1Mask != 0u64) {
            return L1_OFFSET + trailingZeros(l1Mask)
        }
        if (heads[OVF_BUCKET] != WHEEL_NONE) {
            return OVF_BUCKET
        }
        return BUCKET_COUNT
    }

    private func isDirty(b: Int64): Bool {
        if (b < L0_LEN) {
            return (l0Dirty & (1u64 << UInt64(b))) != 0u64
        }
        if (b < OVF_BUCKET) {
            return (l1Dirty & (1u64 << UInt64(b - L1_OFFSET))) != 0u64
        }
        return ovfDirty
    }

    private func setDirty(b: Int64): Unit {
        if (b < L0_LEN) {
            l0Dirty |= 1u64 << UInt64(b)
        } else if (b < OVF_BUCKET) {
            l1Dirty |= 1u64 << UInt64(b - L1_OFFSET)
        } else {
            ovfDirty = true
        }
    }

    private func clearDirty(b: Int64): Unit {
        if (b < L0_LEN) {
            l0Dirty &= !(1u64 << UInt64(b))
        } else if (b < OVF_BUCKET) {
            l1Dirty &= !(1u64 << UInt64(b - L1_OFFSET))
        } else {
            ovfDirty = false
        }
    }

    private func setMask(b: Int64): Unit {
        if (b < L0_LEN) {
            l0Mask |= 1u64 << UInt64(b)
        } else if (b < OVF_BUCKET) {
            l1Mask |= 1u64 << UInt64(b - L1_OFFSET)
        }
    }

    private func clearMask(b: Int64): Unit {
        if (b < L0_LEN) {
            l0Mask &= !(1u64 << UInt64(b))
        } else if (b < OVF_BUCKET) {
            l1Mask &= !(1u64 << UInt64(b - L1_OFFSET))
        }
    }

    private func linkInto(slotU32: UInt32, due: UInt64, b: Int64): Unit {
        let slot = Int64(slotU32)
        let tail = tails[b]
        slots[slot] = WheelSlot(due, tail, WHEEL_NONE)
        buckets[slot] = UInt8(b)
        if (tail == WHEEL_NONE) {
            heads[b] = slotU32
            tails[b] = slotU32
            minDue[b] = due
            minCount[b] = 1u32
            setMask(b)
            clearDirty(b)
            return
        }
        var tailEntry = slots[Int64(tail)]
        tailEntry.next = slotU32
        slots[Int64(tail)] = tailEntry
        tails[b] = slotU32
        let curMin = minDue[b]
        if (isDirty(b)) {
            if (due <= curMin) {
                minDue[b] = due
                minCount[b] = 1u32
                clearDirty(b)
            }
        } else if (due < curMin) {
            minDue[b] = due
            minCount[b] = 1u32
        } else if (due == curMin) {
            minCount[b] = minCount[b] + 1u32
        }
    }

    private func unlinkSlot(slot: Int64): Unit {
        let b = Int64(buckets[slot])
        if (b >= BUCKET_COUNT) {
            return
        }
        let entry = slots[slot]
        let prev = entry.prev
        let next = entry.next
        if (prev == WHEEL_NONE) {
            heads[b] = next
        } else {
            var pEntry = slots[Int64(prev)]
            pEntry.next = next
            slots[Int64(prev)] = pEntry
        }
        if (next == WHEEL_NONE) {
            tails[b] = prev
        } else {
            var nEntry = slots[Int64(next)]
            nEntry.prev = prev
            slots[Int64(next)] = nEntry
        }
        buckets[slot] = BUCKET_UNARMED
        slots[slot] = WheelSlot(0u64, WHEEL_NONE, WHEEL_NONE)
        _len--
        if (heads[b] == WHEEL_NONE) {
            minDue[b] = 0u64
            minCount[b] = 0u32
            clearMask(b)
            clearDirty(b)
        } else if (!isDirty(b) && entry.due == minDue[b]) {
            if (minCount[b] > 1u32) {
                minCount[b] = minCount[b] - 1u32
            } else {
                minCount[b] = 0u32
                setDirty(b)
            }
        }
    }

    private func popHead(b: Int64): ?Int64 {
        let head = heads[b]
        if (head == WHEEL_NONE) {
            return None
        }
        let slot = Int64(head)
        unlinkSlot(slot)
        return Some(slot)
    }

    private func popDueInBucket(b: Int64, nowMs: UInt64): ?Int64 {
        if (isDirty(b)) {
            if (nowMs <= minDue[b]) {
                return None
            }
        } else if (nowMs < minDue[b]) {
            return None
        }
        let origTail = tails[b]
        if (origTail == WHEEL_NONE) {
            return None
        }
        var best = UInt64.Max
        var count: UInt32 = 0u32
        while (true) {
            let cur = heads[b]
            let slot = Int64(cur)
            let entry = slots[slot]
            if (entry.due <= nowMs) {
                unlinkSlot(slot)
                return Some(slot)
            }
            if (count == 0u32 || entry.due < best) {
                best = entry.due
                count = 1u32
            } else if (entry.due == best) {
                count++
            }
            if (cur == origTail) {
                break
            }
            // Rotate skipped future head to tail so repeated popDue calls do not re-walk it.
            let nh = entry.next
            let t = tails[b]
            heads[b] = nh
            var nhEntry = slots[Int64(nh)]
            nhEntry.prev = WHEEL_NONE
            slots[Int64(nh)] = nhEntry
            var tEntry = slots[Int64(t)]
            tEntry.next = cur
            slots[Int64(t)] = tEntry
            slots[slot] = WheelSlot(entry.due, t, WHEEL_NONE)
            tails[b] = cur
        }
        minDue[b] = best
        minCount[b] = count
        clearDirty(b)
        return None
    }

    private func scanBucketMin(b: Int64): (UInt64, UInt32) {
        let head = heads[b]
        if (head == WHEEL_NONE) {
            return (0u64, 0u32)
        }
        let first = slots[Int64(head)]
        var cur = first.next
        var best = first.due
        var count: UInt32 = 1u32
        while (cur != WHEEL_NONE) {
            let entry = slots[Int64(cur)]
            if (entry.due < best) {
                best = entry.due
                count = 1u32
            } else if (entry.due == best) {
                count++
            }
            cur = entry.next
        }
        return (best, count)
    }

    private func refreshBucketMin(b: Int64): Unit {
        let (best, count) = scanBucketMin(b)
        minDue[b] = best
        minCount[b] = count
        clearDirty(b)
    }

    private func detachBucket(b: Int64): UInt32 {
        let head = heads[b]
        heads[b] = WHEEL_NONE
        tails[b] = WHEEL_NONE
        minDue[b] = 0u64
        minCount[b] = 0u32
        clearMask(b)
        clearDirty(b)
        return head
    }

    private func reinsertChain(head: UInt32): Unit {
        var cur = head
        while (cur != WHEEL_NONE) {
            let entry = slots[Int64(cur)]
            let dst = bucketFor(curTick, entry.due)
            if (dst < BUCKET_COUNT) {
                linkInto(cur, entry.due, dst)
            }
            cur = entry.next
        }
    }
}

/**
 * Shared HTTP connection timeout scheduler backed by TimerWheel.
 * Steady-state arm and cancel operations reuse dense slots with zero heap allocations
 * and run a single on-demand driver coroutine that exits cleanly when no timers remain.
 */
class HttpTimeoutWheel {
    private let mtx = Mutex()
    private let cond: Condition
    private let wheel = TimerWheel(initialCapacity: 64)
    private let baseMono = MonoTime.now()
    private var callbacks = Array<?(() -> Unit)>(64, repeat: None)
    private var generations = Array<UInt64>(64, repeat: 0u64)
    private let freeSlots = ArrayList<Int32>(64)
    private var nextSlot: Int32 = 0
    private var workerRunning = false
    private var workerWakeMs: UInt64 = UInt64.Max

    init() {
        synchronized(mtx) {
            cond = mtx.condition()
        }
    }

    private func nowNanos(): UInt64 {
        let ns = (MonoTime.now() - baseMono).toNanoseconds()
        return if (ns <= 0) { 0u64 } else { UInt64(ns) }
    }

    private func nowMillis(): UInt64 {
        nowNanos() / NANOS_PER_MS
    }

    // The driver compares deadlines with the floored millisecond clock. Round up the sum,
    // not the delay alone, so the sub-millisecond part of now cannot fire a timer early.
    static func dueMillis(nowNs: UInt64, delay: Duration): UInt64 {
        if (delay <= Duration.Zero) {
            return nowNs / NANOS_PER_MS
        }
        // Longer delays do not fit in Int64 nanoseconds; 292 years is as good as never.
        let delayNs = UInt64(min(delay, Duration.nanosecond * Int64.Max).toNanoseconds())
        let fraction = nowNs % NANOS_PER_MS + delayNs % NANOS_PER_MS
        return nowNs / NANOS_PER_MS + delayNs / NANOS_PER_MS + (fraction + NANOS_PER_MS - 1u64) / NANOS_PER_MS
    }

    private func growSlots(): Unit {
        let oldSize = callbacks.size
        let newSize = oldSize << 1
        let newCbs = Array<?(() -> Unit)>(newSize, repeat: None)
        let newGens = Array<UInt64>(newSize, repeat: 0u64)
        callbacks.copyTo(newCbs, 0, 0, oldSize)
        generations.copyTo(newGens, 0, 0, oldSize)
        callbacks = newCbs
        generations = newGens
    }

    func arm(delay: Duration, task: () -> Unit): (Int32, UInt64) {
        let dueMs = dueMillis(nowNanos(), delay)
        synchronized(mtx) {
            let slot: Int32 = if (!freeSlots.isEmpty()) {
                let lastIdx = freeSlots.size - 1
                let s = freeSlots[lastIdx]
                freeSlots.remove(at: lastIdx)
                s
            } else {
                let s = nextSlot
                if (Int64(s) >= callbacks.size) {
                    growSlots()
                }
                nextSlot++
                s
            }
            let idx = Int64(slot)
            let gen = generations[idx] + 1u64
            generations[idx] = gen
            callbacks[idx] = task
            wheel.set(idx, Some(dueMs))
            if (!workerRunning) {
                startWorker(ArrayList<() -> Unit>(16), dueMs)
            } else if (dueMs < workerWakeMs) {
                workerWakeMs = dueMs
                cond.notify()
            }
            return (slot, gen)
        }
    }

    func cancel(slot: Int32, gen: UInt64): Unit {
        if (slot < 0) {
            return
        }
        synchronized(mtx) {
            let idx = Int64(slot)
            if (idx >= generations.size || generations[idx] != gen) {
                return
            }
            generations[idx] = gen + 1u64
            callbacks[idx] = None
            wheel.set(idx, None)
            freeSlots.add(slot)
        }
    }

    // The caller holds mtx. The flag is set last so that a failed spawn can be retried by arm.
    private func startWorker(dueTasks: ArrayList<() -> Unit>, wakeMs: UInt64): Unit {
        spawn {
            this.runLoop(dueTasks)
        }
        workerRunning = true
        workerWakeMs = wakeMs
    }

    private func runLoop(dueTasks: ArrayList<() -> Unit>): Unit {
        var next = 0
        var idle = false
        try {
            while (true) {
                synchronized(mtx) {
                    let nowMs = nowMillis()
                    while (let Some(idx) <- wheel.popDue(nowMs)) {
                        generations[idx] = generations[idx] + 1u64
                        if (let Some(cb) <- callbacks[idx]) {
                            callbacks[idx] = None
                            dueTasks.add(cb)
                        }
                        freeSlots.add(Int32(idx))
                    }
                    if (dueTasks.isEmpty()) {
                        match (wheel.nextCached()) {
                            case None =>
                                workerRunning = false
                                idle = true
                                workerWakeMs = UInt64.Max
                                return
                            case Some(nextDue) =>
                                let now2 = nowMillis()
                                if (nextDue <= now2) {
                                    continue
                                }
                                workerWakeMs = nextDue
                                let waitMs = nextDue - now2
                                let clampedMs = if (waitMs > 3_600_000u64) { 3_600_000 } else { Int64(waitMs) }
                                cond.wait(timeout: Duration.millisecond * clampedMs)
                                continue
                        }
                    }
                }
                for (cb in dueTasks) {
                    next++
                    try {
                        cb()
                    } catch (_: Exception) {}
                }
                dueTasks.clear()
                next = 0
            }
        } finally {
            // After an idle exit arm may already have started another worker, so leave its state alone.
            if (!idle) {
                recoverWorker(dueTasks, next)
            }
        }
    }

    // An Error escaped the driver. Hand the callbacks it had already dequeued and the armed
    // timers to a new worker. Without progress, wait for the next arm instead of respawning in a loop.
    private func recoverWorker(dueTasks: ArrayList<() -> Unit>, next: Int64): Unit {
        synchronized(mtx) {
            workerRunning = false
            workerWakeMs = UInt64.Max
            let rest = ArrayList<() -> Unit>(16)
            for (i in next..dueTasks.size) {
                rest.add(dueTasks[i])
            }
            if (!rest.isEmpty() || (next > 0 && !wheel.isEmpty())) {
                startWorker(rest, 0u64)
            }
        }
    }
}

let httpTimeoutWheel = HttpTimeoutWheel()
