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

func parseType(body: Array<Byte>): DerType {
    var parser = DerParser(body)
    parser.parseDerType()
}

func parseObjId(body: Array<Byte>): String {
    var parser = DerParser(body)
    parser.parseDerObjId().toString()
}

@Test
class DerEncodingTest {
    @TestCase
    func highTagFormIsRejectedForShortTags(): Unit {
        for (tag in 0u8..31u8) {
            @ExpectThrows[X509Exception](parseType([0x5f, tag]))
        }
        @Expect(parseType([0x45]), DerType(Application, 5, primitive: true))
        @Expect(parseType([0x5f, 0x1f]), DerType(Application, 31, primitive: true))
        @Expect(parseType([0x5f, 0x81, 0x00]), DerType(Application, 128, primitive: true))
    }

    @TestCase
    func paddedTagNumberIsRejected(): Unit {
        // Tag number 31, so only the padding is wrong.
        @ExpectThrows[X509Exception](parseType([0x5f, 0x80, 0x1f]))
    }

    @TestCase
    func paddedObjectIdentifierIsRejected(): Unit {
        @ExpectThrows[X509Exception](parseObjId([0x2a, 0x80, 0x01]))
        @ExpectThrows[X509Exception](parseObjId([0x80, 0x2a, 0x01]))
        @Expect(parseObjId([0x2a, 0x01]), "1.2.1")
        // 0x80 is valid after the first octet.
        @Expect(parseObjId([0x2a, 0x81, 0x80, 0x00]), "1.2.16384")
    }
}
