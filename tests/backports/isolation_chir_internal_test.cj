package stdx.chir

import std.sync.Barrier
import std.unittest.*
import std.unittest.testmacro.*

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
