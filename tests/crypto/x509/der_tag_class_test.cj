/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.crypto.x509

import std.unittest.*
import std.unittest.testmacro.*

@Test
class DerTagClassTest {
    @TestCase
    func versionUsesConstructedContextSpecificTag(): Unit {
        let version = DerField(DerType.VERSION_TYPE, 3, [0x02, 0x01, 0x02], 0)
        let expected: Array<Byte> = [0xa0, 0x03, 0x02, 0x01, 0x02]
        @Expect(version.blob.body, expected)
    }

    @TestCase
    func tagClassesRoundTripAcrossShortAndLongForms(): Unit {
        let classes: Array<DerClass> = [Universal, Application, ContextSpecific, Private]
        for (derClass in classes) {
            for (primitive in [true, false]) {
                // Cover every short tag and the first two-octet base-128 identifier.
                for (tag in 0..=128) {
                    let ty = DerType(derClass, UInt64(tag), primitive: primitive)
                    var parser = DerParser(DerField(ty, 0, [], 0).blob.body)
                    @Expect(parser.parseNextDerField(0).fieldType, ty)
                    @Expect(parser.hasRemaining, false)
                }
            }
        }
    }
}
