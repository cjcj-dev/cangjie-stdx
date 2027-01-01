/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.encoding.json.stream

import std.io.ByteBuffer
import std.unittest.*
import std.unittest.testmacro.*

private func readerFor(text: String): JsonReader {
    let input = ByteBuffer()
    input.write(text.toArray())
    return JsonReader(input)
}

private func expectMissingComma(read: () -> Unit) {
    try {
        read()
        @Fail("Accepted adjacent JSON values without a comma")
    } catch (e: IllegalStateException) {
        @Expect(e.message.contains("Missing comma"))
    }
}

@Test
func testExplicitContainerSeparators() {
    expectMissingComma {
        => let reader = readerFor("[[] []]")
        reader.startArray()
        reader.startArray()
        reader.endArray()
        reader.startArray()
    }
    expectMissingComma {
        => let reader = readerFor(#"{"a":{} "b":1}"#)
        reader.startObject()
        reader.readName()
        reader.startObject()
        reader.endObject()
        reader.readName()
    }
}

@Test
func testSkippedAndRawValueSeparators() {
    expectMissingComma {
        => let reader = readerFor("[{} []]")
        reader.startArray()
        reader.skip()
        reader.startArray()
    }
    expectMissingComma {
        => let reader = readerFor("[[] {}]")
        reader.startArray()
        reader.readValueBytes()
        reader.startObject()
    }
}

@Test
func testNestedValuesConsumeOneSeparator() {
    let reader = readerFor(#"{"a":[[],[1]], "b":{}, "c":true}"#)
    reader.startObject()
    @Expect(reader.readName(), "a")
    @Expect(reader.readValue<Array<Array<Int64>>>(), [[], [1]])
    @Expect(reader.readName(), "b")
    reader.startObject()
    reader.endObject()
    @Expect(reader.readName(), "c")
    @Expect(reader.readValue<Bool>())
    reader.endObject()
    @Expect(reader.peek().isNone())
}

@Test
func testSkippedAndRawValuesKeepSeparators() {
    let reader = readerFor("[{}, [1], [2] , {\"a\":[3]}, 4]")
    reader.startArray()
    reader.skip()
    @Expect(reader.readValueBytes(), "[1]".toArray())
    @Expect(reader.readValue<Array<Int64>>(), [2])
    reader.skip()
    @Expect(reader.readValue<Int64>(), 4)
    reader.endArray()
    // Top-level values may still be concatenated without a separator.
    let stream = readerFor("[] {}")
    stream.skip()
    stream.startObject()
    stream.endObject()
    @Expect(stream.peek().isNone())
}
