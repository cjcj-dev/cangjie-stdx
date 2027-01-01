/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.chir

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class LiteralInternAndSerializationInternalTest {
    @TestCase
    func floatLiteralsKeepTheSignOfZero(): Unit {
        for (values in [[0.0, -0.0], [-0.0, 0.0]]) {
            let _ = Package("zero", AccessLevel.Public)
            let ty = FloatType.getFloat64()
            let first = FloatLiteral.get(ty, values[0])
            let second = FloatLiteral.get(ty, values[1])
            @Expect(first.value.toBits(), values[0].toBits())
            @Expect(second.value.toBits(), values[1].toBits())
            @Expect(!refEq(first, second))
            @Expect(refEq(first, FloatLiteral.get(ty, values[0])))
        }
    }

    @TestCase
    func nanLiteralsAreInterned(): Unit {
        let _ = Package("nan", AccessLevel.Public)
        let ty = FloatType.getFloat64()
        @Expect(refEq(FloatLiteral.get(ty, Float64.NaN), FloatLiteral.get(ty, Float64.NaN)))
    }

    @TestCase
    func concurrentLookupsShareOneLiteral(): Unit {
        let _ = Package("shared", AccessLevel.Public)
        let ty = IntType.getInt64()
        let workers = ArrayList<Future<Array<IntLiteral>>>()
        for (_ in 0..8) {
            workers.add(spawn { Array<IntLiteral>(2000, { i => IntLiteral.get(ty, UInt64(i % 500)) }) })
        }
        let expected = Array<IntLiteral>(500, { i => IntLiteral.get(ty, UInt64(i)) })
        for (worker in workers) {
            let literals = worker.get()
            for (i in 0..literals.size) {
                @Assert(refEq(literals[i], expected[i % 500]))
            }
        }
    }

    @TestCase
    func concurrentSerializationsKeepTheirOwnBuffers(): Unit {
        let workers = ArrayList<Future<Bool>>()
        for (worker in 0..8) {
            workers.add(spawn {
                var matches = true
                for (round in 0..50) {
                    let name = "p${worker}_${round}"
                    let (data, size) = serializePackage(Package(name, AccessLevel.Public))
                    try {
                        matches = matches && deserializePackage(data, size).name == name
                    } finally {
                        unsafe { freeSerializedMemory() }
                    }
                }
                matches
            })
        }
        for (worker in workers) {
            @Expect(worker.get())
        }
    }
}
