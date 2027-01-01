/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile alongside src/stdx/encoding/json/*.cj to exercise both parser paths.
package stdx.encoding.json

import std.collection.*
import std.convert.*
import std.io.*
import stdx.encoding.json.stream.*

var checks: Int64 = 0
var failures: Int64 = 0

func expect(cond: Bool, label: String): Unit {
    checks++
    if (!cond) {
        failures++
        println("FAIL: ${label}")
    }
}

func rejects(text: String): Bool {
    try {
        JsonValue.fromStr(text)
        return false
    } catch (_: JsonException) {
        return true
    }
}

func tapeRejects(text: String): Bool {
    try {
        JsonTape.parse(text)
        return false
    } catch (_: JsonException) {
        return true
    }
}

// Structural equality between the two representations of one document.
func same(tape: JsonTapeValue, tree: JsonValue): Bool {
    match (tree) {
        case v: JsonInt => tape.asInt() == v.getValue()
        case v: JsonFloat => tape.asFloat().toBits() == v.getValue().toBits()
        case v: JsonString => tape.asString() == v.getValue()
        case v: JsonBool => tape.asBool() == v.getValue()
        case v: JsonArray =>
            var i = 0
            var ok = tape.size == v.size()
            for (item in tape.elements()) {
                ok = ok && same(item, v.getItems()[i])
                i++
            }
            ok && i == v.size()
        case v: JsonObject =>
            var ok = true
            for ((key, value) in v.getFields()) {
                ok = ok && same(tape.get(key).getOrThrow(), value)
            }
            for ((key, _) in tape.members()) {
                ok = ok && v.containsKey(key)
            }
            ok
        case _ => tape.asNullKind()
    }
}

extend JsonTapeValue {
    func asNullKind(): Bool {
        match (kind()) {
            case JsNull => true
            case _ => false
        }
    }
}

func expectBoth(text: String, label: String): Unit {
    expect(same(JsonTape.parse(text).root(), JsonValue.fromStr(text)), label)
}

func testStructure(): Unit {
    for (text in ["{}", "[]", " [ ] ", "null", "true", "false", "\t\r\n {\"k\" : [ 1 , 2.5 , \"x\" , null ] }\n\n",
        "{\"a\":{\"a\":{\"a\":[[],{}]}},\"b\":[{\"a\":1},{\"a\":2}]}", "{\"\":1}"]) {
        expectBoth(text, "structure ${text}")
    }
    for (text in ["", " ", "{", "[", "]", "}", "[1,]", "[,1]", "[1 2]", "{\"a\":1,}", "{\"a\" 1}", "{\"a\":}", "{a:1}",
        "{1:1}", "{,}", "{\"a\":1]", "[1}", "1 2", "[]]", "nul", "truex", "fals", "[1]\u{000B}", "\u{FEFF}[]"]) {
        expect(rejects(text), "malformed ${text}")
        expect(tapeRejects(text), "tape malformed ${text}")
    }
    for (depth in [1, 50, 100]) {
        expectBoth("[" * depth + "]" * depth, "array depth ${depth}")
        expectBoth("{\"a\":" * depth + "1" + "}" * depth, "object depth ${depth}")
    }
    expect(rejects("[" * 101 + "]" * 101), "array depth limit")
    expect(tapeRejects("{\"a\":" * 101 + "1" + "}" * 101), "object depth limit")
}

func testStrings(): Unit {
    for ((text, want) in [("\"\\ud83d\\ude00\"", "😀"), ("\"\\\"\\\\\\/\\b\\f\\n\\r\\t\"", "\"\\/\u{0008}\u{000C}\n\r\t"),
        ("\"\\u4e2d\\u6587\"", "中文"), ("\"中文\"", "中文"), ("\"\\u0000\"", "\u{0000}")]) {
        expect(JsonValue.fromStr(text).asString().getValue() == want, "decode ${text}")
        expectBoth(text, "string ${text}")
    }
    for (text in ["\"", "\"abc", "\"a\\", "\"\\x\"", "\"\\u00zz\"", "\"\\u004\"", "\"a\nb\"", "\"\\ud83d\"",
        "\"\\ude00\"", "\"\\ud83d\\u0041\"", "[\"ok\",\"\\q\"]"]) {
        expect(rejects(text), "bad string ${text}")
        expect(tapeRejects(text), "tape bad string ${text}")
    }
    // Every alignment of the 8-byte string, escape, control and whitespace scanners.
    for (n in 0..40) {
        let plain = "a" * n + "é" + "b" * n
        expect(JsonValue.fromStr("\"${plain}\"").asString().getValue() == plain, "plain ${n}")
        expect(JsonTape.parse("[\"${"a" * n}\\n${"b" * n}\"]").root().size == 1, "escape ${n}")
        expect(rejects("\"" + "a" * n + "\u{001F}" + "b" * n + "\""), "control ${n}")
        expectBoth(" " * n + "[\n" + " " * n + "1" + "\t" * n + ",\r\n2 ]", "blanks ${n}")
    }
}

func testNumbers(): Unit {
    for (text in ["0", "-0", "1", "-1", "12345678", "123456789", "1234567812345678", "9223372036854775807",
        "-9223372036854775808", "0.0", "-0.0", "0.1", "1E5", "1e-5", "1.5e300", "1e308", "5e-324", "1e-400",
        "2.2250738585072014e-308", "1.7976931348623157e308", "9007199254740993.0", "123456789012345678901234567890.5",
        "0.30000000000000004", "3.141592653589793238462643", "0.00000000000000000000012345678901234567890"]) {
        expectBoth(text, "number ${text}")
    }
    expect(JsonValue.fromStr("0.1").asFloat().getValue() == 0.1, "0.1")
    expect(JsonValue.fromStr("-1.25e2").asFloat().getValue() == -125.0, "-1.25e2")
    expect(1.0 / JsonValue.fromStr("-0.0").asFloat().getValue() < 0.0, "negative zero")
    for (n in 1..=18) {
        expect(JsonValue.fromStr("7" * n).asInt().getValue() == Int64.parse("7" * n), "digits ${n}")
    }
    for (text in ["-", "+1", "01", "-01", "00", ".5", "1.", "1.e3", "1e", "1e+", "9223372036854775808",
        "-9223372036854775809", "1e309", "NaN", "Infinity"]) {
        expect(rejects(text), "bad number ${text}")
        expect(tapeRejects(text), "tape bad number ${text}")
    }
    // An existing extension of JsonValue that JsonTape deliberately leaves out.
    expect(JsonValue.fromStr("[0x1F]").asArray().getItems()[0].asInt().getValue() == 31, "hex extension")
    expect(tapeRejects("[0x1F]"), "tape hex")
}

func testObjectShapes(): Unit {
    let homogeneous = StringBuilder("[")
    for (i in 0..5000) {
        if (i > 0) {
            homogeneous.append(",")
        }
        homogeneous.append("{\"id\":${i},\"name\":\"user ${i}\",\"tags\":[\"a\",{\"id\":${-i}}],\"score\":${i}.5}")
    }
    homogeneous.append("]")
    let text = homogeneous.toString()
    expect(tryParseWithTape(text).isSome(), "large object array takes the tape path")
    expectBoth(text, "homogeneous array")
    var at = 0
    for (item in JsonTape.parse(text).root().elements()) {
        expect(item.get("id").getOrThrow().asInt() == at, "id ${at}")
        expect(item.get("score").getOrThrow().asFloat() == Float64(at) + 0.5, "score ${at}")
        expect(item.get("missing").isNone(), "missing ${at}")
        at++
    }
    expect(at == 5000, "element count")

    // Each sibling breaks the predicted layout differently: order, prefix, extension, near-miss names, none.
    expectBoth("[{\"a\":1,\"b\":2},{\"b\":3,\"a\":4},{\"a\":5},{\"a\":6,\"b\":7,\"c\":8},{\"a\":9,\"bb\":1},{\"a\":9,\"\":1},{}," +
        "{\"a\":1,\"b\":2},{\"a\":{\"b\":1,\"a\":2},\"b\":[{\"a\":1}]}]", "heterogeneous array")
    // A name that continues past the predicted one, and one that ends the document inside the prediction.
    expect(JsonTape.parse("[{\"a\":1},{\"a\\\"\":2}]").root().size == 2, "escaped near miss")
    expect(rejects("[{\"abcdef\":1},{\"abc"), "truncated prediction")

    // The last duplicate wins, also when the names are only equal after decoding.
    for (dup in ["{\"a\":1,\"a\":2}", "{\"a\":1,\"\\u0061\":2}", "[{\"a\":1,\"b\":1},{\"a\":1,\"a\":2}]"]) {
        expectBoth(dup, "duplicate ${dup}")
    }
    expect(JsonTape.parse("{\"a\":1,\"\\u0061\":2}").root().get("a").getOrThrow().asInt() == 2, "decoded duplicate")

    let wide = StringBuilder("{")
    for (i in 0..200) {
        if (i > 0) {
            wide.append(",")
        }
        wide.append("\"k${i % 150}\":${i}")
    }
    wide.append("}")
    expectBoth(wide.toString(), "wide object")
}

func testTapeAccess(): Unit {
    let root = JsonTape.parse("{\"s\":\"x\",\"i\":3,\"l\":[1]}").root()
    for (action in [{=> root.asInt(); ()}, {=> root.asString(); ()}, {=> root.asBool(); ()}, {=> root.asFloat(); ()},
        {=> root.get("i").getOrThrow().size; ()}, {=> root.get("l").getOrThrow().get("x"); ()},
        {=> root.elements(); ()}]) {
        var thrown = false
        try {
            action()
        } catch (_: JsonException) {
            thrown = true
        }
        expect(thrown, "kind mismatch")
    }
    expect(root.get("i").getOrThrow().asFloat() == 3.0, "integer as float")
}

// JsonReader predicts names from the preceding objects; the result must match a plain read.
func readerNames(text: String): String {
    let input = ByteBuffer()
    input.write(text.toArray())
    let reader = JsonReader(input)
    let names = StringBuilder()
    reader.startArray()
    while (let Some(BeginObject) <- reader.peek()) {
        reader.startObject()
        while (let Some(Name) <- reader.peek()) {
            names.append("<${reader.readName()}=${reader.readValue<Int64>()}>")
        }
        reader.endObject()
        names.append(";")
    }
    reader.endArray()
    names.toString()
}

func testReaderNames(): Unit {
    expect(readerNames("[{\"a\":1,\"bc\":2},{\"a\" : 3, \"bc\":4},{\"bc\":5,\"a\":6},{\"a\":7,\"b\":8,\"bcd\":9},{\"\":1},{\"\":2}]") ==
        "<a=1><bc=2>;<a=3><bc=4>;<bc=5><a=6>;<a=7><b=8><bcd=9>;<=1>;<=2>;", "reader names")
    expect(readerNames("[{\"a\\\"\":1,\"\\u0061\":2,\"a\":3,\"é\":4},{\"a\\\"\":5,\"\\u0061\":6,\"a\":7,\"é\":8}]") ==
        "<a\"=1><a=2><a=3><é=4>;<a\"=5><a=6><a=7><é=8>;", "reader escaped names")
    // More names than the predictor remembers, spread over many 8 KiB buffer refills.
    let text = StringBuilder("[")
    let want = StringBuilder()
    for (i in 0..600) {
        text.append(if (i > 0) { ",{" } else { "{" })
        for (k in 0..(i % 24)) {
            text.append("${if (k > 0) { "," } else { "" }}\"name_${k}\": ${i}")
            want.append("<name_${k}=${i}>")
        }
        text.append("}")
        want.append(";")
    }
    text.append("]")
    expect(readerNames(text.toString()) == want.toString(), "reader names across refills")
}

main(): Int64 {
    testStructure()
    testStrings()
    testNumbers()
    testObjectShapes()
    testTapeAccess()
    testReaderNames()
    println("JSON_TAPE_TEST checks=${checks} failures=${failures}")
    return if (failures == 0) { 0 } else { 1 }
}
