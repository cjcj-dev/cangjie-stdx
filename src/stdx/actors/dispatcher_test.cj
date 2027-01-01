/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.actors

import std.sync.SyncCounter
import std.unittest.*
import std.unittest.testmacro.*

@Test
class FutureTimeoutsMailboxTest {
    @TestCase
    func actorFutureGetZeroOrNegativeTimeoutDoesNotBlock(): Unit {
        let release = SyncCounter(1)
        let dispatcher = SequentialDispatcher()
        let fut = dispatcher.post<Int64>({ =>
            release.waitUntilZero()
            42
        })
        // Zero and negative timeouts must poll non-blockingly and return None while pending.
        @Expect(fut.get(Duration.Zero).isNone(), true)
        @Expect(fut.get(Duration.Zero - Duration.millisecond).isNone(), true)
        release.dec()
        @Expect(fut.get(), 42)
        // Once ready, get(Duration.Zero) returns Some(42) immediately.
        @Expect(fut.get(Duration.Zero), Some(42))
        dispatcher.threadHandle.cancel()
        dispatcher.threadHandle.get()
    }

    @TestCase
    func actorLoopDrainsQueuedFuturesOnCancellation(): Unit {
        let release = SyncCounter(1)
        let dispatcher = SequentialDispatcher()
        let f1 = dispatcher.post<Int64>({ =>
            release.waitUntilZero()
            1
        })
        let f2 = dispatcher.post<Int64>({ => 2 })
        let f3 = dispatcher.post<Int64>({ => 3 })
        // Cancel the actor loop while f2 and f3 are queued behind f1.
        dispatcher.threadHandle.cancel()
        release.dec()
        // All queued futures must still be drained and completed (no deadlock).
        @Expect(f1.get(), 1)
        @Expect(f2.get(), 2)
        @Expect(f3.get(), 3)
        dispatcher.threadHandle.get()
    }

    @TestCase
    func boundedMailboxValidatesPriorityRange(): Unit {
        let dispatcher = SequentialDispatcher(enableReceiverPriority: false)
        @ExpectThrows[IllegalArgumentException](dispatcher.post<Int64>({ => 1 }, priority: 0))
        @ExpectThrows[IllegalArgumentException](dispatcher.post<Int64>({ => 1 }, priority: 11))

        let ok = dispatcher.post<Int64>({ => 7 }, priority: 1)
        @Expect(ok.get(), 7)
        dispatcher.threadHandle.cancel()
        dispatcher.threadHandle.get()
    }
}
