/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.collection.*
import std.collection.concurrent.*
import std.sync.{AtomicBool, AtomicInt64, Condition, Mutex}

extend<K, V> HashMap<K, V> {
    func computeIfAbsent(key: K, genValByKey: (K) -> V): V {
        match (get(key)) {
            case Some(val) => return val
            case None =>
                let val = genValByKey(key)
                add(key, val)
                return val
        }
    }

    func getIfAbsent(key: K, value: V): V {
        var view = this.entryView(key)
        if (view.value.isNone()) {
            view.value = value
        }
        view.value.getOrThrow()
    }
}

class ClosableBlockingQueue<E> <: Resource {
    let queue: LinkedBlockingQueue<E>
    let capacity: Int64
    let quit = AtomicBool(false)
    private let stateMtx = Mutex()
    private let notFullCond: Condition
    private let waitingEnqueuers = AtomicInt64(0)

    init(capacity: Int64) {
        queue = LinkedBlockingQueue<E>(capacity)
        this.capacity = capacity
        synchronized(stateMtx) {
            notFullCond = stateMtx.condition()
        }
    }

    prop size: Int64 {
        get() {
            queue.size
        }
    }

    func enqueue(element: E): Bool {
        synchronized(stateMtx) {
            if (isClosed()) {
                return false
            }
            if (queue.tryAdd(element)) {
                return true
            }
            waitingEnqueuers.fetchAdd(1)
            try {
                while (true) {
                    if (isClosed()) {
                        return false
                    }
                    if (queue.tryAdd(element)) {
                        return true
                    }
                    notFullCond.wait()
                }
            } finally {
                waitingEnqueuers.fetchSub(1)
            }
        }
        return false
    }

    func tryEnqueue(element: E): Bool {
        synchronized(stateMtx) {
            if (isClosed()) {
                return false
            }
            return queue.tryAdd(element)
        }
    }

    private func notifyNotFullIfWaiting(): Unit {
        if (waitingEnqueuers.load() > 0) {
            synchronized(stateMtx) {
                notFullCond.notify()
            }
        }
    }

    func dequeue(): Option<E> {
        while (!isClosed() || queue.size > 0) {
            if (let Some(v) <- queue.remove(Duration.millisecond * 100)) {
                notifyNotFullIfWaiting()
                return v
            }
        }
        return None
    }

    func dequeue(timeout: Duration): Option<E> {
        let item = queue.remove(timeout)
        if (item.isSome()) {
            notifyNotFullIfWaiting()
        }
        return item
    }

    func tryDequeue(): Option<E> {
        let item = queue.tryRemove()
        if (item.isSome()) {
            notifyNotFullIfWaiting()
        }
        return item
    }

    func isFull(): Bool {
        return queue.size == capacity
    }

    func reset(): Unit {
        synchronized(stateMtx) {
            while (queue.tryRemove().isSome()) {}
            quit.store(false)
            notFullCond.notifyAll()
        }
    }

    func closeAndDrain(onDrop: (E) -> Unit): Unit {
        synchronized(stateMtx) {
            quit.store(true)
            while (let Some(v) <- queue.tryRemove()) {
                onDrop(v)
            }
            notFullCond.notifyAll()
        }
    }

    public func close(): Unit {
        synchronized(stateMtx) {
            quit.store(true)
            notFullCond.notifyAll()
        }
    }

    public func isClosed(): Bool {
        return quit.load()
    }
}

class ClosableNonBlockingQueue<E> <: Resource {
    let queue: ConcurrentLinkedQueue<E> = ConcurrentLinkedQueue<E>()
    let quit = AtomicBool(false)

    func enqueue(element: E): Bool {
        if (isClosed()) {
            return false
        }
        return queue.add(element)
    }

    func dequeue(): Option<E> {
        queue.remove()
    }

    public func close(): Unit {
        quit.store(true)
        while (let Some(v) <- queue.remove()) {}
    }

    public func isClosed(): Bool {
        return quit.load()
    }
}
