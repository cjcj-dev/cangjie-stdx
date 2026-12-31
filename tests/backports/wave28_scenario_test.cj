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
class Wave28ScenarioTest {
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
