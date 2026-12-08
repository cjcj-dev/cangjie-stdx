/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.encoding.json.stream

import std.io.{ByteBuffer, readToEnd}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class JsonWriterBoundaryRegressionTest {
    @TestCase
    func trailingEscapeAtExactBufferBoundaryDoesNotOverflow(): Unit {
        // '[' (1B) + '"' (1B) + 2047 x "\n" (4094B) lands curPos at exactly 4096 before the closing quote.
        let outExact = ByteBuffer()
        let wExact = JsonWriter(outExact)
        wExact.startArray()
        wExact.writeValue(String(Array<Rune>(2047, repeat: r'\n')))
        wExact.endArray()
        wExact.flush()
        let exactBytes = readToEnd(outExact)
        @Assert(exactBytes.size, 1 + 1 + 4094 + 1 + 1)

        // Same for 6-byte \u0001 escapes: '[' (1B) + '"' (1B) + "aa" (2B) + 682 x "\u0001" (4092B) = 4096 before closing quote.
        let out6 = ByteBuffer()
        let w6 = JsonWriter(out6)
        w6.startArray()
        w6.writeValue("aa" + String(Array<Rune>(682, repeat: r'\u{0001}')))
        w6.endArray()
        w6.flush()
        let bytes6 = readToEnd(out6)
        @Assert(bytes6.size, 1 + 1 + 2 + 4092 + 1 + 1)
    }

    @TestCase
    func customIndentLandingNear4096DoesNotOverflowNullOrEmptyString(): Unit {
        // Custom long indent landing curPos at 4095 must flush before writing null/empty string/name.
        let out = ByteBuffer()
        let w = JsonWriter(out)
        var cfg = WriteConfig.pretty
        cfg.indent = String(Array<Rune>(4093, repeat: r' '))
        w.writeConfig = cfg
        w.startArray()
        // startArray writes '[' (1B), then writeNullValue's newlineWithIndent writes '\n' (1B) + 4093 spaces = 4095!
        w.writeNullValue()
        w.writeValue("")
        w.startObject()
        w.writeName("k")
        w.writeValue(true)
        w.endObject()
        w.endArray()
        w.flush()
        let text = String.fromUtf8(readToEnd(out))
        @Assert(text.contains("null"))
        @Assert(text.contains("\"\""))
        @Assert(text.contains("\"k\""))
        @Assert(text.contains("true"))

        // Empty indent with long newline (4094B) must also flush before writeNullValue / Bool / Int.
        let outNl = ByteBuffer()
        let wNl = JsonWriter(outNl)
        var cfgNl = WriteConfig.pretty
        cfgNl.indent = ""
        cfgNl.newline = String(Array<Rune>(4094, repeat: r'\n'))
        wNl.writeConfig = cfgNl
        wNl.startArray()
        wNl.writeNullValue()
        wNl.writeValue(12345)
        wNl.endArray()
        wNl.flush()
        let textNl = String.fromUtf8(readToEnd(outNl))
        @Assert(textNl.contains("null"))
        @Assert(textNl.contains("12345"))
    }
}
