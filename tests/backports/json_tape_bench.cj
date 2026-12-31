/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// JSON parse microbenchmark: median throughput of 7 batches in process CPU time, which includes GC,
// and heap bytes per parse. Run with a heap large enough to avoid a collection inside the
// allocation window, for example cjHeapSize=8GB; an interrupted window is reported as n/a.
import std.collection.*
import std.convert.*
import std.io.*
import std.runtime.*
import std.sort.*
import stdx.encoding.json.*
import stdx.encoding.json.stream.*

// Process CPU time in microseconds, matching encoding_logger_bench.cj.
foreign func clock(): Int64

func users(count: Int64, pretty: Bool): String {
    let sb = StringBuilder("[")
    let (nl, sp) = if (pretty) { ("\n        ", " ") } else { ("", "") }
    for (i in 0..count) {
        if (i > 0) {
            sb.append(",")
        }
        sb.append("{${nl}\"id\":${sp}${100000 + i},${nl}\"name\":${sp}\"User Number ${i}\",${nl}")
        sb.append("\"email\":${sp}\"user${i}@example.com\",${nl}\"active\":${sp}${i % 2 == 0},${nl}")
        sb.append("\"score\":${sp}${i}.25,${nl}\"manager\":${sp}null,${nl}\"roles\":${sp}[\"admin\",${sp}\"dev\"]${nl}}")
    }
    sb.append("]")
    sb.toString()
}

func numbers(count: Int64): String {
    let sb = StringBuilder("[")
    for (i in 0..count) {
        if (i > 0) {
            sb.append(",")
        }
        sb.append(if (i % 2 == 0) { "${i * 7919}" } else { "${i % 180}.${100000 + i % 899999}" })
    }
    sb.append("]")
    sb.toString()
}

func texts(count: Int64): String {
    let sb = StringBuilder("[")
    for (i in 0..count) {
        if (i > 0) {
            sb.append(",")
        }
        sb.append("\"entry ${i}: a sentence that is long enough to need the wide scanner")
        sb.append(if (i % 8 == 0) { "\\n\"" } else { "\"" })
    }
    sb.append("]")
    sb.toString()
}

func bench(name: String, text: String, parse: (String) -> Int64): Unit {
    let iterations = max(16_000_000 / text.size, 1)
    var sink = 0
    for (_ in 0..iterations) {
        sink += parse(text)
    }
    let samples = ArrayList<Int64>()
    for (_ in 0..7) {
        let start = unsafe { clock() }
        for (_ in 0..iterations) {
            sink += parse(text)
        }
        samples.add(max(unsafe { clock() } - start, 1))
    }
    sort(samples)
    let mbps = Float64(text.size * iterations) / Float64(samples[3])
    gc(heavy: true)
    let collections = getGCCount()
    let window = max(iterations / 8, 1)
    let before = getAllocatedHeapSize()
    for (_ in 0..window) {
        sink += parse(text)
    }
    let used = getAllocatedHeapSize() - before
    let bytes = if (getGCCount() == collections) { "${used / window}" } else { "n/a" }
    println("${name} doc_bytes=${text.size} mb_per_s=${mbps.format(".1")} heap_bytes_per_parse=${bytes} sink=${sink % 10}")
}

func max(a: Int64, b: Int64): Int64 {
    if (a > b) { a } else { b }
}

func fromStr(text: String): Int64 {
    match (JsonValue.fromStr(text)) {
        case a: JsonArray => a.size()
        case _ => 0
    }
}

func readNames(text: String): Int64 {
    let input = ByteBuffer()
    input.write(unsafe { text.rawData() })
    let reader = JsonReader(input)
    var total = 0
    reader.startArray()
    while (let Some(token) <- reader.peek()) {
        match (token) {
            case BeginObject =>
                reader.startObject()
                while (true) {
                    match (reader.peek()) {
                        case Some(Name) => total += reader.readName().size
                        case _ => break
                    }
                    reader.skip()
                }
                reader.endObject()
            case _ => break
        }
    }
    reader.endArray()
    total
}

// JSON_TAPE_BEGIN
func tapeScan(text: String): Int64 {
    JsonTape.parse(text).root().size
}

func tapeFields(text: String): Int64 {
    var total = 0
    for (user in JsonTape.parse(text).root().elements()) {
        total += user.get("id").getOrThrow().asInt() + user.get("email").getOrThrow().asString().size
    }
    total
}
// JSON_TAPE_END

func treeFields(text: String): Int64 {
    var total = 0
    for (user in JsonValue.fromStr(text).asArray().getItems()) {
        let fields = user.asObject()
        total += fields["id"].asInt().getValue() + fields["email"].asString().getValue().size
    }
    total
}

main() {
    let small = users(1, false)
    let api = users(1000, false)
    let pretty = users(1000, true)
    bench("fromStr/users_1", small, fromStr)
    bench("fromStr/users_1000", api, fromStr)
    bench("fromStr/users_1000_pretty", pretty, fromStr)
    bench("fromStr/numbers", numbers(20000), fromStr)
    bench("fromStr/strings", texts(5000), fromStr)
    bench("fromStr+2fields/users_1000", api, treeFields)
    bench("JsonReader/users_1000", api, readNames)
    // JSON_TAPE_BEGIN
    bench("JsonTape/users_1000", api, tapeScan)
    bench("JsonTape/users_1000_pretty", pretty, tapeScan)
    bench("JsonTape+2fields/users_1000", api, tapeFields)
    // JSON_TAPE_END
}
