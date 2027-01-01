/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.crypto.common

import std.unittest.*
import std.unittest.testmacro.*

@Test
class PemEmptyBodyTest {
    @TestCase
    func absentAndZeroLengthBodiesShareOneEncoding(): Unit {
        let absent = PemEntry(PemEntry.LABEL_CERTIFICATE, [], None)
        let empty = PemEntry(PemEntry.LABEL_CERTIFICATE, DerBlob([]))
        let text = "-----BEGIN CERTIFICATE-----\n-----END CERTIFICATE-----\n"
        @Expect(absent.encode(), text)
        @Expect(empty.encode(), text)
        let decoded = Pem.decode(text)
        @Expect(decoded.size, 1)
        let entry = decoded.iterator().next().getOrThrow()
        @Expect(entry.label, PemEntry.LABEL_CERTIFICATE)
        @Expect(entry.body.isNone(), true)
        @Expect(entry.encode(), text)
    }

    @TestCase
    func absentBodyPreservesHeadersAndNextEntry(): Unit {
        let first = PemEntry("FIRST", [("URI", "https://example.com")], None)
        let next = PemEntry("NEXT", DerBlob([1, 2, 3]))
        let text = Pem([first, next]).encode()
        let decoded = Pem.decode(text.replace("\n", "\r\n"))
        @Expect(decoded.size, 2)
        let entries = decoded.iterator()
        let entry = entries.next().getOrThrow()
        @Expect(entry.header("URI").next(), Some("https://example.com"))
        @Expect(entry.body.isNone(), true)
        @Expect(entries.next().getOrThrow().body, next.body)
        @Expect(decoded.encode(), text)
    }

    @TestCase
    func malformedEntriesStillFail(): Unit {
        for (text in ["", "no markers", "-----BEGIN DATA-----\n-----END OTHER-----\n",
            "-----BEGIN DATA-----\nA===\n-----END DATA-----\n"]) {
            @ExpectThrows[CryptoException](Pem.decode(text))
        }
    }
}
