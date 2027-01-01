// Licensed under Apache-2.0 with Runtime Library Exception.

package stdx.encoding.json

import std.unittest.*
import std.unittest.testmacro.*

@Test
func treeAndTapeRejectMalformedValues() {
    for (text in ["[1,]", "[1 2]", "{\"a\":}", "[]]", "01", "-", "1e+", "truex", "\"\\ud800\"",
        "[" * 101 + "]" * 101]) {
        @ExpectThrows[JsonException](JsonValue.fromStr(text))
        @ExpectThrows[JsonException](JsonTape.parse(text))
    }
    let duplicate = #"{"a":1,"\u0061":2}"#
    @Expect(JsonTape.parse(duplicate).root().get("a").getOrThrow().asInt(), 2)
    @Expect(JsonValue.fromStr(duplicate).asObject()["a"].asInt().getValue(), 2)
}

@Test
func stringEscapesAcrossWordBoundaries() {
    for (size in 0..40) {
        let prefix = "x" * size
        let text = "\"${prefix}\\n\\ud83d\\ude00\""
        let expected = prefix + "\n\u{1f600}"
        @Expect(JsonValue.fromStr(text).asString().getValue(), expected)
        @Expect(JsonTape.parse(text).root().asString(), expected)
        @ExpectThrows[JsonException](JsonValue.fromStr("\"${prefix}\t\""))
    }
}

@Test
func controlCharacterAfterEscapeHasSourcePosition() {
    let error = @ExpectThrows[JsonException](JsonValue.fromStr("\"first\\t\nsecond\""))
    let message = error.getOrThrow().message
    @Expect(message.contains("[Line]: 1, [Pos]: 9"))
    @Expect(message.contains("Unescaped control character"))
}

@Test
func floatFormattingPreservesFollowingField() {
    let obj = JsonObject()
    obj.put("a", JsonFloat(1.0))
    obj.put("b", JsonInt(2))
    let text = obj.toJsonString(0, bracketInNewLine: false, indent: "")
    @Expect(text.replace("\n", ""), #"{"a": 1,"b": 2}"#)
    for (value in [1e-7, -1e-7, 1e-100, Float64.MinDenormal, 10.0, 1.23456789, 1e300]) {
        obj.put("a", JsonFloat(value))
        @Expect(JsonValue.fromStr(obj.toString()).asObject()["a"].asFloat().getValue().toBits(), value.toBits())
    }
}
