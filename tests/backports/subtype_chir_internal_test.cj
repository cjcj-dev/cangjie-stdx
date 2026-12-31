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
