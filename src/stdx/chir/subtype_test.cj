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
class CHIRSubtypeTest {
    @TestCase
    func requiredClassTypeRejectsStruct() {
        let pkg = Package("wrong_type", AccessLevel.Public)
        let def = ClassLikeDef("C", "C", pkg.name, true)
        def._type = pkg.addStruct("S", "S").structType
        try {
            let _ = def.classType
            @Fail("Expected a class type")
        } catch (e: NoneValueException) {
            @Expect(e.message, NoneValueException().message)
        }
    }

    @TestCase
    func compoundTypesKeepShapeAcrossModalChanges() {
        let pkg = Package("modal_shapes", AccessLevel.Public)
        let item = IntType.getInt64()
        let types: Array<Type> = [CPointerType.get(item), TupleType.get([item, item]),
            FuncType.get([item], item, varArg: true, cFunc: true), RawArrayType.get(item, 2),
            VArrayType.get(item, 7), GenericType.get("modal_shapes.T", "T"),
            pkg.addClass("C", "C", true).classType, pkg.addStruct("S", "S").structType,
            pkg.addEnum("E", "E", true).enumType]
        let modal = ModalInfo(local: Mode.Must)
        for (ty in types) {
            let qualified = ty.withModal(modal)
            @Expect(qualified.modalInfo == modal)
            @Expect(qualified.getDataType() == ty)
        }
    }

    @TestCase
    func repeatedTupleElementsAreCheckedIndependently(): Unit {
        let bottom = NothingType.get()
        let int64 = IntType.getInt64()
        let sub = TupleType.get([bottom, bottom])
        let parent = TupleType.get([int64, int64])

        @Expect(sub.isEqualOrSubTypeOf(parent))
    }

    @TestCase
    func recursiveUpperBoundIsRejectedAndUnwound(): Unit {
        let generic = GenericType.get("CHIRSubtypeTest.T", "T")
        let visited = ArrayList<(Type, Type)>()
        let originalBounds = generic.upperBounds
        try {
            generic.upperBounds = [generic]
            @Expect(!generic.isEqualOrSubTypeOf(IntType.getInt64(), visited: visited))
            @Expect(visited.isEmpty())
        } finally {
            generic.upperBounds = originalBounds
        }
    }
}
