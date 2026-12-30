/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.collection.{ArrayList, LinkedList, LinkedListNode}
import std.sync.{AtomicBool, AtomicInt64, Mutex}
import stdx.log.{Logger, getGlobalLogger, LogLevel}

enum RejectPolicy {
    | Reject // ThreadPoolRejectException
    | Block // block until processed
    | Discard // discard this task
}

interface Task {
    func run(): Unit
    func close(): Unit
    func closeGracefully(): Unit
}

// a Task is a simple interface to run some task
// a Task will run by a Worker
open class FutureTask<T> <: Task {
    var value: ?T = None
    var closed = false

    FutureTask(let fn: () -> T, let connId!: ?UInt64, let onClose!: ?(() -> Unit), let onCloseGracefully!: ?(() -> Unit)) {}

    public open func run(): Unit {
        ThreadContext.connId = connId // set connection id for server logger
        value = fn()
        ThreadContext.connId = None // clear connection id
    }

    public open func close(): Unit {
        if (let Some(f) <- onClose) {
            f() // should not block
        }
        closed = true
    }

    public open func closeGracefully(): Unit {
        if (let Some(f) <- onCloseGracefully) {
            f()
        }
        closed = true
    }

    public open func get(): T {
        while (!closed) {
            return value ?? continue
        }
        throw ConcurrentException("Failed to get from FutureTask: task is cancelled.")
    }

    public open func tryGet(): ?T {
        return value
    }
}

class DummyFutureTask<T> <: FutureTask<T> {
    DummyFutureTask() {
        super({=> throw NoneValueException()}, connId: None, onClose: {=>}, onCloseGracefully: {=>})
    }

    public func run(): Unit { /* nothing to do here */ }
    public func close(): Unit { /* nothing to do here */ }
    public func closeGracefully(): Unit { /* nothing to do here */ }

    public func get(): T {
        throw MethodUnsupportedException("Cannot get from DummyFutureTask.")
    }

    public func tryGet(): ?T {
        return None
    }
}

// a Blocking Queue
type TaskQueue = ClosableBlockingQueue<Task>

// a Worker will take Task from TaskQueue, and keep running until TaskQueue closed
class Worker {
    let taskQueue: TaskQueue
    let pool: CoroutinePool
    var runningTask: ?Task = None
    let taskMutex = Mutex()
    var selfNode: ?LinkedListNode<Worker> = None

    init(pool: CoroutinePool) {
        this.pool = pool
        this.taskQueue = pool.taskQueue
    }

    init(task: Task, pool: CoroutinePool) {
        this.pool = pool
        this.taskQueue = pool.taskQueue
        runningTask = task
    }

    func start(): Unit {
        if (let Some(task) <- runningTask) {
            pool.actives.fetchAdd(1)
            spawn {
                try {
                    try {
                        task.run()
                    } catch (e: Exception) {
                        if (pool.logger.enabled(LogLevel.WARN)) {
                            httpLogWarn(pool.logger, "[CoroutinePool#Worker] task threw exception: ${e}")
                        }
                    } catch (e: Error) {
                        if (pool.logger.enabled(LogLevel.WARN)) {
                            httpLogWarn(pool.logger, "[CoroutinePool#Worker] task threw error: ${e}")
                        }
                    } finally {
                        pool.actives.fetchSub(1)
                        synchronized(taskMutex) {
                            runningTask = None
                        }
                    }
                    run()
                } finally {
                    unlinkSelf()
                }
            }
        } else {
            spawn {
                try {
                    run()
                } finally {
                    unlinkSelf()
                }
            }
        }
    }

    private func unlinkSelf(): Unit {
        synchronized(pool.workersMutex) {
            if (let Some(v) <- selfNode) {
                pool.workers.remove(v)
                selfNode = None
                pool.workerCount.fetchSub(1)
            }
        }
    }

    // run until TaskQueue closed - receive None from TaskQueue
    private func runTask(task: Task): Unit {
        let cancelledWhileClaiming = synchronized(taskMutex) {
            if (pool.isClosed()) {
                true
            } else {
                runningTask = task
                false
            }
        }
        if (cancelledWhileClaiming) {
            if (pool.closingGracefully.load()) {
                task.closeGracefully()
            } else {
                task.close()
            }
            return
        }
        pool.actives.fetchAdd(1)
        try {
            task.run()
        } catch (e: Exception) {
            if (pool.logger.enabled(LogLevel.WARN)) {
                httpLogWarn(pool.logger, "[CoroutinePool#Worker] task threw exception: ${e}")
            }
        } catch (e: Error) {
            if (pool.logger.enabled(LogLevel.WARN)) {
                httpLogWarn(pool.logger, "[CoroutinePool#Worker] task threw error: ${e}")
            }
        } finally {
            pool.actives.fetchSub(1)
            synchronized(taskMutex) {
                runningTask = None
            }
        }
    }

    private func run(): Unit {
        while (!pool.isClosed()) {
            if (let Some(task) <- taskQueue.dequeue(Duration.second * 5)) {
                runTask(task)
            } else {
                let maybeTask: ?Task = synchronized(pool.workersMutex) {
                    if (pool.isClosed()) {
                        if (let Some(v) <- selfNode) {
                            pool.workers.remove(v)
                            selfNode = None
                            pool.workerCount.fetchSub(1)
                        }
                        None
                    } else if (let Some(t) <- taskQueue.tryDequeue()) {
                        Some(t)
                    } else {
                        if (let Some(v) <- selfNode) {
                            pool.workers.remove(v)
                            selfNode = None
                            pool.workerCount.fetchSub(1)
                        }
                        None
                    }
                }
                if (let Some(task) <- maybeTask) {
                    runTask(task)
                    continue
                }
                return
            }
        }
        synchronized(pool.workersMutex) {
            if (let Some(v) <- selfNode) {
                pool.workers.remove(v)
                selfNode = None
                pool.workerCount.fetchSub(1)
            }
        }
    }

    func close() {
        let task = synchronized(taskMutex) {
            runningTask
        }
        if (let Some(t) <- task) {
            t.close()
        }
    }

    func closeGracefully() {
        let task = synchronized(taskMutex) {
            runningTask
        }
        if (let Some(t) <- task) {
            t.closeGracefully()
        }
    }
}

class CoroutinePool {
    let taskQueue: TaskQueue
    let workers = LinkedList<Worker>()
    let workersMutex = Mutex()
    let workerCount = AtomicInt64(0)
    var closed: AtomicBool = AtomicBool(false)
    let closingGracefully: AtomicBool = AtomicBool(false)

    let actives = AtomicInt64(0)

    var _logger: Logger = getGlobalLogger()

    CoroutinePool(
        let preheatSize: Int64, // preheat size while start
        let capacity: Int64, // pool capacity
        let queueCapacity: Int64, // queue capacity
        let rejectPolicy!: RejectPolicy = Reject
    ) { // reject policy while queue is full
        assert(0 < capacity, "Invalid argument 'capacity': expected a positive value, got '${capacity}'.")
        assert(0 < queueCapacity, "Invalid argument 'queueCapacity': expected a positive value, got '${queueCapacity}'.")
        assert(0 <= preheatSize && preheatSize <= capacity,
            "Invalid argument 'preheatSize': expected 0-'${capacity}', got '${preheatSize}'.")

        taskQueue = TaskQueue(queueCapacity)
        start()
    }

    mut prop logger: Logger {
        get() {
            return _logger
        }
        set(v) {
            _logger = v
        }
    }

    private func start(): Unit {
        // preheat
        for (_ in 0..preheatSize) {
            let worker = Worker(this)
            worker.selfNode = workers.addLast(worker)
            workerCount.fetchAdd(1)
            worker.start()
        }
    }

    func submit<T>(
        fn: () -> T,
        connId!: ?UInt64,
        onClose!: ?(() -> Unit) = None,
        onCloseGracefully!: ?(() -> Unit) = None,
        rejectPolicy!: ?RejectPolicy = None
    ): FutureTask<T> {
        if (taskQueue.isClosed()) {
            throw ConcurrentException("Failed to execute task: queue is closed.")
        }

        let task = FutureTask(fn, connId: connId, onClose: onClose, onCloseGracefully: onCloseGracefully)

        // have idle worker && task queue not full  ==> add to queue
        // have idle worker && task queue is full   ==> !!!impossible!!!
        // no idle worker && task queue not full &&  worker.size < capacity  ==> create new worker
        // no idle worker && task queue not full &&  worker.size >= capacity ==> add to queue
        // no idle worker && task queue is full && worker.size < capacity    ==> create new worker
        // no idle worker && task queue is full && worker.size >= capacity   ==> !!!reject!!!

        var workerToStart: ?Worker = None
        var needBlockingEnqueue = false
        synchronized(workersMutex) {
            if (isClosed() || taskQueue.isClosed()) {
                throw ConcurrentException("Failed to execute task: coroutine pool is closed.")
            }
            match {
                case workerIsFree() =>
                    if (!taskQueue.tryEnqueue(task)) {
                        needBlockingEnqueue = true
                    }
                case workerCount.load() < capacity =>
                    if (logger.enabled(LogLevel.TRACE)) {
                        httpLogTrace(logger, "[CoroutinePool#submit] Create new worker")
                    }
                    let worker = Worker(task, this)
                    worker.selfNode = workers.addLast(worker)
                    workerCount.fetchAdd(1)
                    workerToStart = Some(worker)
                case taskQueue.isFull() =>
                    let policy = rejectPolicy ?? this.rejectPolicy
                    match (policy) {
                        case Reject => throw CoroutinePoolRejectException("Coroutine pool is busy.")
                        case Block => needBlockingEnqueue = true
                        case Discard =>
                            if (logger.enabled(LogLevel.TRACE)) {
                                httpLogTrace(logger, "[CoroutinePool#submit] Pool is busy, discard task")
                            }
                            return DummyFutureTask<T>()
                    }
                case _ =>
                    if (!taskQueue.tryEnqueue(task)) {
                        needBlockingEnqueue = true
                    }
            }
        }
        if (let Some(worker) <- workerToStart) {
            worker.start()
            if (logger.enabled(LogLevel.TRACE)) {
                httpLogTrace(logger,
                    "[CoroutinePool#submit] Created new worker, current size/capacity: ${workerCount.load()}/${capacity}")
            }
        } else if (needBlockingEnqueue) {
            taskEnqueue(task, "pool is busy, waiting...")
            ensureWorkerForQueuedTask()
        }
        return task
    }

    private func ensureWorkerForQueuedTask(): Unit {
        var workerToStart: ?Worker = None
        synchronized(workersMutex) {
            if (!isClosed() && workerCount.load() == 0 && taskQueue.size > 0) {
                let worker = Worker(this)
                worker.selfNode = workers.addLast(worker)
                workerCount.fetchAdd(1)
                workerToStart = Some(worker)
            }
        }
        workerToStart?.start()
    }

    func close(): Unit {
        let queuedTasks = ArrayList<Task>()
        let activeWorkers = ArrayList<Worker>()
        synchronized(workersMutex) {
            closed.store(true) // mark first
            taskQueue.close() // close input stream
            while (let Some(task) <- taskQueue.tryDequeue()) { // cancel remaining task
                queuedTasks.add(task)
            }
            for (worker in workers) { // snapshot running workers
                worker.selfNode = None
                activeWorkers.add(worker)
            }
            workers.clear()
            workerCount.store(0)
        }
        for (task in queuedTasks) {
            task.close()
        }
        for (worker in activeWorkers) {
            worker.close()
        }
    }

    func closeGracefully(): Unit {
        let queuedTasks = ArrayList<Task>()
        let activeWorkers = ArrayList<Worker>()
        synchronized(workersMutex) {
            closingGracefully.store(true)
            closed.store(true) // mark first
            taskQueue.close() // workers will close after queue closed and emptied
            while (let Some(task) <- taskQueue.tryDequeue()) {
                queuedTasks.add(task)
            }
            for (worker in workers) {
                worker.selfNode = None
                activeWorkers.add(worker)
            }
            workers.clear()
            workerCount.store(0)
        }

        let futureList = ArrayList<Future<Unit>>()
        for (task in queuedTasks) {
            let f = spawn {
                task.closeGracefully()
            }
            futureList.add(f)
        }
        for (worker in activeWorkers) {
            let f = spawn {
                worker.closeGracefully()
            }
            futureList.add(f)
        }
        for (f in futureList) {
            f.get()
        }
    }

    func isClosed(): Bool {
        return closed.load()
    }

    private func taskEnqueue(task: Task, reason: String): Unit {
        if (logger.enabled(LogLevel.TRACE)) {
            httpLogTrace(logger, "[CoroutinePool#taskEnqueue] Begin, ${reason}")
        }
        if (!taskQueue.enqueue(task)) {
            throw ConcurrentException("Failed to execute task: queue is closed.")
        }
        if (logger.enabled(LogLevel.TRACE)) {
            httpLogTrace(logger, "[CoroutinePool#taskEnqueue] End")
        }
    }

    private func workerIsFree(): Bool {
        let size = workerCount.load()
        return size > 10 && (size / 2 > actives.load()) // 10 and 2 is magic number, should be adjustment
    }
}

func assert(flag: Bool, msg: String): Unit {
    if (flag) {
        return
    }
    throw IllegalArgumentException(msg)
}
