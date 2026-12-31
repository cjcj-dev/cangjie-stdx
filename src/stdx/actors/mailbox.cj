/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

/**
 * @file
 *
 * This file defines the abstraction and implementation of different mailbox.
 *
 */

package stdx.actors

import std.collection.concurrent.ArrayBlockingQueue

private type Item = (SequentialDispatcher, () -> Unit)

private const DEFAULT_MAILBOX_CAPACITY = 1000
private const MAX_MAILBOX_PRIORITY = 10

interface Mailbox {
    func add(item: Item, priority: Int64): Unit
    func remove(timeout!: Duration): Option<Item>
}

class BoundedMailbox <: Mailbox {
    private let queue: ArrayBlockingQueue<Item>

    init(capacity!: Int64 = DEFAULT_MAILBOX_CAPACITY) {
        this.queue = ArrayBlockingQueue<Item>(capacity)
    }

    public func add(item: Item, priority: Int64): Unit {
        if (priority <= 0 || priority > MAX_MAILBOX_PRIORITY) {
            throw IllegalArgumentException("Invalid argument 'priority': expected a value in [1..${MAX_MAILBOX_PRIORITY}], got '${priority}'.")
        }
        queue.add(item)
    }

    public func remove(timeout!: Duration = Duration.Zero): Option<Item> {
        if (timeout <= Duration.Zero) {
            return queue.tryRemove()
        }
        queue.remove(timeout)
    }
}

class BoundedPriorityMailbox <: Mailbox {
    private let queue: ConcurrentPriorityQueue<Item>

    init(capacity!: Int64 = DEFAULT_MAILBOX_CAPACITY) {
        this.queue = ConcurrentPriorityQueue<Item>(capacity)
    }

    public func add(item: Item, priority: Int64): Unit {
        queue.add(item, priority)
    }

    public func remove(timeout!: Duration = Duration.Zero): Option<Item> {
        queue.remove(timeout)
    }
}
