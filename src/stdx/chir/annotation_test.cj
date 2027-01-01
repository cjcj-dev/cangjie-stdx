/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.chir

import std.unittest.*
import std.unittest.testmacro.*

@Test
class CHIRAnnotationTest {
    private func addFunction(pkg: Package, name: String): Function {
        return pkg.addFunction(FuncType.get(Array<Type>(), UnitType.get()), name, name, pkg.name)
    }

    private func roundTrip(pkg: Package): Package {
        let (pointer, length) = serializePackage(pkg)
        try {
            return deserializePackage(pointer, length)
        } finally {
            unsafe { freeSerializedMemory() }
        }
    }

    @TestCase
    func omitsAbsentWrappedRawMethod(): Unit {
        let pkg = Package("annotations", AccessLevel.Public)
        let wrapper = addFunction(pkg, "wrapper")
        wrapper.setAnno<WrappedRawMethod, Option<Function>>(None)
        wrapper.setAnno<OverrideSrcFuncType, Option<FuncType>>(Some(wrapper.funcType))

        let decoded = roundTrip(pkg).functions[0]
        @Expect(decoded.getAnno<WrappedRawMethod, Option<Function>>().isNone())
        @Expect(decoded.getAnno<OverrideSrcFuncType, Option<FuncType>>().getOrThrow() == decoded.funcType)
    }

    @TestCase
    func omitsAbsentOverrideSrcFuncType(): Unit {
        let pkg = Package("annotations", AccessLevel.Public)
        let wrapper = addFunction(pkg, "wrapper")
        let raw = addFunction(pkg, "raw")
        let body = raw.addBody()
        let entry = body.appendBlock()
        body.setEntryBlock(entry)
        CHIRBuilder(entry).createExit()
        wrapper.setAnno<OverrideSrcFuncType, Option<FuncType>>(None)
        wrapper.setAnno<WrappedRawMethod, Option<Function>>(Some(raw))

        let decoded = roundTrip(pkg).functions
        @Expect(decoded[0].getAnno<OverrideSrcFuncType, Option<FuncType>>().isNone())
        let method = decoded[0].getAnno<WrappedRawMethod, Option<Function>>().getOrThrow()
        @Expect(refEq(method, decoded[1]))
    }

    @TestCase
    func skipsWrappedMethodWithoutBody(): Unit {
        let pkg = Package("annotations", AccessLevel.Public)
        let wrapper = addFunction(pkg, "wrapper")
        wrapper.setAnno<WrappedRawMethod, Option<Function>>(Some(addFunction(pkg, "declaration")))

        let decoded = roundTrip(pkg).functions[0]
        @Expect(decoded.getAnno<WrappedRawMethod, Option<Function>>().isNone())
    }
}
