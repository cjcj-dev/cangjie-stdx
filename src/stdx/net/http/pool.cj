/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.sync.{AtomicInt64, Timer, Mutex}

interface Pool<T> {
    func put(e: T): Unit
    func get(): T
}

// Multi-producer, multi-consumer thread-safe object pool with periodic cleanup.
class ConcurrentRingPool<T> <: Pool<T> {
    private let lock = Mutex()
    var ring: ?ConcurrentRing<T>
    var victim: ?ConcurrentRing<T> = None
    let capacity: Int64
    let threshold: Int64
    let newFn: () -> T
    let resetFn: ?((T) -> Unit)
    var timer: ?Timer = None
    var needClean = true

    init(capacity: Int64, threshold: Int64, newFn!: () -> T, resetFn!: ?((T) -> Unit) = None) {
        ring = ConcurrentRing<T>(capacity)
        this.capacity = capacity
        this.threshold = threshold
        this.newFn = newFn
        this.resetFn = resetFn
        timer = Timer.repeat(Duration.second * 2, Duration.second * 2, clean, style: Skip)
    }

    func clean(): Unit {
        synchronized(lock) {
            if (!needClean) {
                needClean = true

                if (let Some(r) <- ring) {
                    if (r.size > threshold) {
                        victim = ring
                        ring = None
                        return
                    }
                }
            } else {
                if (let Some(r) <- ring) {
                    victim = ring
                    ring = None
                    return
                }
            }
            victim = None
        }
    }

    public func put(elem: T): Unit {
        let targetRing = synchronized(lock) {
            needClean = false
            match (ring) {
                case Some(r) => r
                case None =>
                    let r = ConcurrentRing<T>(capacity)
                    ring = r
                    r
            }
        }
        targetRing.put(elem)
    }

    public func get(): T {
        let (r, v) = synchronized(lock) {
            needClean = false
            (ring, victim)
        }
        if (let Some(ringRef) <- r) {
            if (let Some(elem) <- ringRef.get()) {
                if (let Some(fn) <- resetFn) {
                    fn(elem)
                }
                return elem
            }
        }
        if (let Some(victimRef) <- v) {
            if (let Some(elem) <- victimRef.get()) {
                if (let Some(fn) <- resetFn) {
                    fn(elem)
                }
                return elem
            }
        }
        return newFn()
    }

    func close(): Unit {
        let t = synchronized(lock) {
            let cur = timer
            timer = None
            ring = None
            victim = None
            cur
        }
        t?.cancel()
    }
}

// Multi-producer, multi-consumer thread-safe bounded ring buffer.
class ConcurrentRing<T> {
    private let lock = Mutex()
    private let data: Array<Option<T>>
    private let capacity: Int64
    private var head: Int64 = 0
    private var tail: Int64 = 0
    private var count: Int64 = 0

    init(capacity: Int64) {
        if (capacity <= 0) {
            throw HttpException("Internal error: pool capacity '${capacity}' must be positive.")
        }
        this.data = Array<Option<T>>(capacity, repeat: None)
        this.capacity = capacity
    }

    prop size: Int64 {
        get() {
            synchronized(lock) {
                count
            }
        }
    }

    func put(elem: T): Unit {
        synchronized(lock) {
            if (count >= capacity) {
                return
            }
            data[tail] = Some(elem)
            tail = (tail + 1) % capacity
            count += 1
        }
    }

    func get(): ?T {
        synchronized(lock) {
            if (count == 0) {
                return None
            }
            let elem = data[head]
            data[head] = None
            head = (head + 1) % capacity
            count -= 1
            return elem
        }
    }
}

class PutSafeRingPool<T> <: Pool<T> {
    let data: Array<Option<T>>
    let capacity: Int64
    let newFn: () -> T
    let resetFn: ?((T) -> Unit)
    var putTicket: AtomicInt64 = AtomicInt64(0)
    var tail = 0

    init(capacity: Int64, newFn!: () -> T, resetFn!: ?((T) -> Unit) = None) {
        if (capacity <= 0) {
            throw HttpException("Internal error: pool capacity '${capacity}' must be positive.")
        }
        this.data = Array<Option<T>>(capacity + 1, repeat: None)
        this.capacity = capacity
        this.newFn = newFn
        this.resetFn = resetFn
    }

    public func put(elem: T): Unit {
        while (true) {
            let h = putTicket.load()
            match (data[h]) {
                case Some(_) => return
                case None =>
                    if (putTicket.compareAndSwap(h, (h + 1) % capacity)) {
                        data[h] = elem
                        return
                    }
            }
        }
    }

    public func get(): T {
        return match (data[tail]) {
            case None => newFn()
            case Some(elem) =>
                data[tail] = None
                tail++
                tail %= capacity
                if (let Some(fn) <- resetFn) {
                    fn(elem)
                }
                elem
        }
    }
}

class ArrayWrapper {
    private let _raw: Array<Byte>
    private var _size: Int64 = 0 // the size to be used

    static let empty = ArrayWrapper(0)

    init(rawSize: Int64) {
        _raw = Array<Byte>(rawSize, repeat: 0)
        _size = rawSize
    }

    init(raw: Array<Byte>) {
        _raw = raw
        _size = raw.size
    }

    prop data: Array<Byte> {
        get() {
            _raw[.._size]
        }
    }

    mut prop size: Int64 {
        get() {
            _size
        }
        set(v) {
            _size = v
        }
    }

    prop rawSize: Int64 {
        get() {
            _raw.size
        }
    }
}

// cache h2 body
class ArrayPool {
    let array_9: ConcurrentRingPool<ArrayWrapper>
    let array_32: ConcurrentRingPool<ArrayWrapper>
    let array_128: ConcurrentRingPool<ArrayWrapper>
    let array_512: ConcurrentRingPool<ArrayWrapper>
    let array_2048: ConcurrentRingPool<ArrayWrapper>
    let array_4096: ConcurrentRingPool<ArrayWrapper>
    let array_8192: ConcurrentRingPool<ArrayWrapper>
    let array_16384: ConcurrentRingPool<ArrayWrapper>

    init(capacity: Int64, threshold: Int64) {
        array_9 = ConcurrentRingPool<ArrayWrapper>(capacity, threshold, newFn: {=> ArrayWrapper(9)})
        array_32 = ConcurrentRingPool<ArrayWrapper>(capacity, threshold, newFn: {=> ArrayWrapper(32)})
        array_128 = ConcurrentRingPool<ArrayWrapper>(capacity, threshold, newFn: {=> ArrayWrapper(128)})
        array_512 = ConcurrentRingPool<ArrayWrapper>(capacity, threshold, newFn: {=> ArrayWrapper(512)})
        array_2048 = ConcurrentRingPool<ArrayWrapper>(capacity, threshold, newFn: {=> ArrayWrapper(2048)})
        array_4096 = ConcurrentRingPool<ArrayWrapper>(capacity, threshold, newFn: {=> ArrayWrapper(4096)})
        array_8192 = ConcurrentRingPool<ArrayWrapper>(capacity, threshold, newFn: {=> ArrayWrapper(8192)})
        array_16384 = ConcurrentRingPool<ArrayWrapper>(capacity, threshold, newFn: {=> ArrayWrapper(16384)})
    }

    func get(size: Int64): ArrayWrapper {
        let array = match {
            case size <= 9 => array_9.get()
            case size <= 32 => array_32.get()
            case size <= 128 => array_128.get()
            case size <= 512 => array_512.get()
            case size <= 2048 => array_2048.get()
            case size <= 4096 => array_4096.get()
            case size <= 8192 => array_8192.get()
            case size <= 16384 => array_16384.get()
            case _ => ArrayWrapper(size)
        }
        array.size = size
        return array
    }

    func put(item: ArrayWrapper): Unit {
        match (item.rawSize) {
            case 9 => array_9.put(item)
            case 32 => array_32.put(item)
            case 128 => array_128.put(item)
            case 512 => array_512.put(item)
            case 2048 => array_2048.put(item)
            case 4096 => array_4096.put(item)
            case 8192 => array_8192.put(item)
            case 16384 => array_16384.put(item)
            case _ => ()
        }
    }

    func close(): Unit {
        array_9.close()
        array_32.close()
        array_128.close()
        array_512.close()
        array_2048.close()
        array_4096.close()
        array_8192.close()
        array_16384.close()
    }
}
