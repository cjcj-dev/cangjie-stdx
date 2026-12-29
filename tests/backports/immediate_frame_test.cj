/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/effect/*.cj.
package stdx.effect

import std.unittest.*
import std.unittest.testmacro.*

private class Depth <: Command<Int64> {
    public override func defaultImpl(): Int64 { 0 }
}

private class Other <: Command<Int64> {}

private func depth(): Int64 {
    HandlerFrame.perf<Depth, Int64>(Depth())
}

@Test
func reverseOrderAndScope() {
    let outer = ImmediateFrame<Int64>({ =>
        let inner = ImmediateFrame<Int64>({ => depth() })
        inner.setImmediateHandler<Depth, Int64, Int64>({ _ => Result(99) })
        inner.setImmediateHandler<Depth, Int64, Int64>({ _ => Result(depth() + 1) })
        @Assert(inner.start(), 2)
        inner.setImmediateHandler<Other, Int64, Int64>({ _ => Result(42) })
        @Assert(inner.start(), 2)
        inner.setImmediateHandler<Depth, Int64, Int64>({ _ => Result(depth() + 2) })
        @Assert(inner.start(), 3)
        inner.setImmediateHandler<Depth, Int64, Int64>({ _ => Result(depth() + 3) })
        @Assert(inner.start(), 4)
        depth()
    })
    outer.setImmediateHandler<Depth, Int64, Int64>({ _ => Result(depth() + 1) })
    @Assert(outer.start(), 1)
    @Assert(depth(), 0)
}

@Test
func restoreAfterException() {
    let finalized = [false]
    let frame = ImmediateFrame<Int64>({ => depth() })
    frame.setImmediateHandler<Depth, Int64, Int64>({ _ => Exc(IllegalStateException("stop")) })
    frame.setFinally({ => finalized[0] = true })
    var caught = false
    try {
        frame.start()
    } catch (_: IllegalStateException) {
        caught = true
    }
    @Assert(caught && finalized[0])
    @Assert(depth(), 0)
}

@Test
func returnFromFrame() {
    let finalized = [false]
    let frame = ImmediateFrame<Int64>({ =>
        if (depth() == 1) {
            return HandlerFrame.perf<Other, Int64>(Other())
        }
        0
    })
    frame.setImmediateHandler<Depth, Int64, Int64>({ _ => Result(0) })
    frame.setImmediateHandler<Depth, Int64, Int64>({ _ => Result(1) })
    frame.setImmediateHandler<Other, Int64, Int64>({ _ => Result(42) })
    frame.setFinally({ => finalized[0] = true })
    @Assert(frame.start(), 42)
    @Assert(finalized[0])
    @Assert(depth(), 0)
}
