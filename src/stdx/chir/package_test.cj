/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.chir

import std.sync.Barrier
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class LiteralInternAndSerializationTest {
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

@Test
class CHIRIsolationTest {
    @TestCase
    func interleavedSerializationPreservesBothBuffers(): Unit {
        let (a, sizeA) = serializePackage(Package("first", AccessLevel.Public))
        try {
            let original = Array<UInt8>(sizeA, { i => unsafe { a.read(i) } })
            let (b, sizeB) = serializePackage(Package("other", AccessLevel.Public))
            try {
                @Expect(deserializePackage(a, sizeA).name, "first")
                @Expect(deserializePackage(b, sizeB).name, "other")
                @Expect(Array<UInt8>(sizeA, { i => unsafe { a.read(i) } }) == original)
            } finally {
                unsafe { freeSerializedMemory() }
            }
            @Expect(Array<UInt8>(sizeA, { i => unsafe { a.read(i) } }) == original)
        } finally {
            unsafe { freeSerializedMemory() }
        }
    }

    @TestCase
    func packagesIsolateTypesAndLiterals(): Unit {
        let a = Package("same", AccessLevel.Public)
        let first = GenericType.get("T", "First")
        first.upperBounds = [a.addClass("C", "C", true).classType]
        let literal = IntLiteral.get(IntType.getInt64(), 7)
        let unit = UnitLiteral.get()
        let flag = BoolLiteral.get(true)
        a.addExtend("E", BoolType.get())
        literal.identifier = "first"
        @Expect(refEq(first, GenericType.get("T", "First")))
        @Expect(refEq(literal, IntLiteral.get(IntType.getInt64(), 7)))

        let b = Package("same", AccessLevel.Public)
        let second = GenericType.get("T", "Second")
        let other = IntLiteral.get(IntType.getInt64(), 7)
        @Expect(!refEq(first, second))
        @Expect(second.srcCodeName, "Second")
        @Expect(second.upperBounds.isEmpty())
        @Expect(!refEq(literal, other))
        @Expect(other.identifier.isEmpty())
        @Expect(!refEq(flag, BoolLiteral.get(true)))
        @Expect(!refEq(unit, UnitLiteral.get()))
        @Expect(BoolType.get()._extends.isEmpty())
        second.upperBounds = [b.addClass("C", "C", true).classType]
        @Expect(refEq(first.upperBounds[0], a.classDefs[0].classType))
        @Expect(refEq(first.withModal(ModalInfo(local: Mode.Must)).getDataType(), first))
        @Expect(refEq(GenericType.get("T", "Second"), second))
        let result = UnitType.get()
        let fromA = FuncType.get([first], result)
        let fromB = FuncType.get([second], result)
        @Expect(refEq(fromA.paramTypes[0], first))
        @Expect(refEq(fromB.paramTypes[0], second))
    }

    @TestCase
    func parallelFactoriesKeepPackageIdentity(): Unit {
        let shared = IntType.getInt64()
        let barrier = Barrier(4)
        let workers = Array<Future<(GenericType, IntLiteral, IntLiteral)>>(4, { i =>
            spawn {
                let pkg = Package("worker${i}", AccessLevel.Public)
                barrier.wait()
                let common = IntLiteral.get(shared, 42)
                let generic = GenericType.get("T", pkg.name)
                let local = IntLiteral.get(IntType.getInt64(), 42)
                (generic, local, common)
            }
        })
        let results = workers.map({ worker => worker.get() })
        for (i in 0..results.size) {
            let (generic, local, common) = results[i]
            @Expect(generic.srcCodeName, "worker${i}")
            @Expect(refEq(common, IntLiteral.get(shared, 42)))
            for (j in 0..i) {
                @Expect(!refEq(local, results[j][1]))
            }
        }
    }
}

@Test
func varrayOperandCount(): Unit {
    for (count in [2, 3, 4]) {
        let pkg = Package("varray_test", AccessLevel.Public)
        let fn = pkg.addFunction(FuncType.get(Array<Type>(), UnitType.get()), "f", "f", "varray_test")
        let body = fn.addBody()
        let entry = body.appendBlock()
        body.setEntryBlock(entry)
        let builder = CHIRBuilder(entry)
        let item = IntLiteral.get(IntType.getInt64(), UInt64(1))
        let expr = builder.createVArrayBuilder(IntType.getInt64(), item, item, item)
        if (count == 2) { expr._operands.remove(at: 2) }
        if (count == 4) { expr._operands.add(item) }
        builder.createExit()
        let (pointer, length) = serializePackage(pkg)
        try {
            let decoded = deserializePackage(pointer, length)
            @Assert(count, 3)
            @Expect(decoded.functions[0].body.getOrThrow().entryBlock.exprs[0] is VArrayBuilder)
        } catch (e: CHIRException) {
            @Assert(count != 3)
            @Expect(e.message.contains("VArrayBuilder operand count: ${count}"))
        } finally {
            unsafe { freeSerializedMemory() }
        }
    }
}
