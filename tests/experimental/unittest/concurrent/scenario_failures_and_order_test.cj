/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

import std.unittest.*
import std.unittest.testmacro.*

// For the partial concurrent backport, compile the local package sources together
// with the missing files listed in its CMakeLists.txt from upstream 793d9786.
@Test
class ScenarioFailuresAndOrderTest {
    @TestCase
    func resetExceptionCountsOnce(): Unit {
        let modes: Array<TestMode> = [Stress, PCT, DPOR]
        for (mode in modes) {
            let result = scenario("reset").mode(mode).iterations(3)
                .reset({ => throw Exception("reset failed") })
                .actor({ => 1 })
                .build().run()
            @Expect(result.passed, false)
            @Expect(result.iterationsExecuted, 1)
            let report = result.report().toString()
            @Expect(report.contains("Total failures: 1\n"), true)
            @Expect(report.contains("Actor iteration_setup:"), true)
            @Expect(report.contains("reset failed"), true)
            if (let DPOR <- mode) {
                @Expect(result.dporReport.getOrThrow().exhausted, false)
                @Expect(result.dporReport.getOrThrow().schedulesExplored, 0)
            }
        }
    }

    @TestCase
    func stateFactoryExceptionCountsOnce(): Unit {
        let result = scenario("factory").withState<Int64>({ => throw Exception("factory failed") })
            .actor({ state => state })
            .build().run()
        @Expect(result.passed, false)
        let report = result.report().toString()
        @Expect(report.contains("Total failures: 1\n"), true)
        @Expect(report.contains("factory failed"), true)
    }

    @TestCase
    func independentActorAndVerifyFailuresBothCount(): Unit {
        let result = scenario("independent")
            .actor<Int64>({ => throw Exception("actor failed") })
            .verify({ => false })
            .build().run()
        @Expect(result.report().toString().contains("Total failures: 2\n"), true)
    }
}

@Test
class DporOrderTest {
    @TestCase
    func spawnChainCrossesWordBoundary(): Unit {
        let data = DporRunData()
        @Expect(DporPopHb(data).notablePositions().size, 0)
        for (actor in 0..66) {
            data.segments.add(DporSegmentData(actor: actor, ordinal: 0, keyNotes: [],
                decisionIndex: actor, accesses: []))
            if (actor > 0) {
                data.spawnEdges.add(DporSpawnEdge(spawner: actor - 1, spawnerOrdinal: 0, child: actor))
            }
        }
        let order = DporPopHb(data)
        @Expect(order.notablePositions().size, 66)
        @Expect(order.hbEdge(0, 65))
        @Expect(!order.hbEdge(65, 0))
        @Expect(order.adjacent(63, 64))
        @Expect(!order.adjacent(63, 65))
    }

    @TestCase
    func dependentActorsProduceOneReversal(): Unit {
        let data = DporRunData()
        let note = DporKeyNote(key: data, kind: AtomicWrite, offsetValid: false, offset: 0)
        for (actor in 0..2) {
            data.segments.add(DporSegmentData(actor: actor, ordinal: 0, keyNotes: [note],
                decisionIndex: actor, accesses: []))
            data.decisions.add(DporDecisionData(index: actor, kind: Switch, from: actor - 1,
                chosen: actor, enabled: [0, 1]))
        }
        let driver = DporPopDriver()
        driver.recordWindow(driver.nextTask().getOrThrow(), data)
        let child = driver.nextTask().getOrThrow()
        @Expect(child.guide.size, 1)
        @Expect(dporGuideMatchesDecision(child.guide[0], data.decisions[1]))
        @Expect(child.marks[0] && child.heads[0])
        @Expect(driver.nextTask().isNone())
    }
}
