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

private func render(config: WriteConfig, write: (JsonWriter) -> Unit): String {
    let out = ByteBuffer()
    let writer = JsonWriter(out)
    writer.writeConfig = config
    write(writer)
    writer.flush()
    return String.fromUtf8(readToEnd(out))
}

@Test
class IndentBufferLimitsInternalTest {
    // The writer buffers 4096 bytes and only checks for room before the line break, so sweep the
    // position at which the indentation ends over every offset around the end of the buffer.
    @TestCase
    func literalsAfterIndentStayInsideTheBuffer(): Unit {
        var config = WriteConfig.pretty
        config.newline = "\n"
        config.indent = " " * 700
        let indent = " " * 700
        for (length in 3360..3420) {
            let prefix = "a" * length
            let actual = render(config) { writer =>
                writer.startArray()
                writer.writeValue(prefix)
                writer.writeNullValue()
                writer.writeValue(prefix)
                writer.writeValue(true)
                writer.writeValue(prefix)
                writer.writeValue(false)
                writer.endArray()
            }
            let separator = ",\n${indent}"
            let expected = "[\n${indent}\"${prefix}\"${separator}null${separator}\"${prefix}\"${separator}true" +
                "${separator}\"${prefix}\"${separator}false\n]"
            @Expect(actual == expected)
        }
    }

    // Same literals, but with the first line break of a fresh writer ending near the buffer limit.
    @TestCase
    func literalAfterLongIndent(): Unit {
        for (length in 4085..4100) {
            var config = WriteConfig.pretty
            config.newline = "\n"
            config.indent = " " * length
            let actual = render(config) { writer =>
                writer.startArray()
                writer.writeNullValue()
                writer.endArray()
            }
            @Expect(actual == "[\n${config.indent}null\n]")
        }
    }

    @TestCase
    func separatorAfterNameStaysInsideTheBuffer(): Unit {
        var config = WriteConfig.pretty
        config.newline = "\n"
        config.indent = " "
        for (length in 4060..4110) {
            let name = "n" * length
            let actual = render(config) { writer =>
                writer.startObject()
                writer.writeName(name)
                writer.writeValue(1)
                writer.endObject()
            }
            @Expect(actual == "{\n \"${name}\": 1\n}")
        }
    }
}
