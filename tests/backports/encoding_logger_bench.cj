/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Linux x86-64 microbenchmarks. Compile once against the baseline and
// alternate the two sets of shared libraries using LD_LIBRARY_PATH.
// Each row gives the name, CPU nanoseconds, operations and checksum.
// Compare the median of five batches per process after warmup.
import std.io.*
import stdx.encoding.url.*
import stdx.encoding.base64.*
import stdx.encoding.hex.*
import stdx.encoding.json.*
import stdx.encoding.json.stream.*
import stdx.log.*
import stdx.logger.*

// Linux clock() returns process CPU time in microseconds, including GC.
foreign func clock(): Int64

class Sink <: OutputStream {
    var bytes = 0
    public func write(buf: Array<Byte>): Unit { bytes += buf.size }
    public func flush(): Unit {}
}

func bench(name: String, n: Int64, f: () -> Int64) {
    var sum = 0
    for (_ in 0..(n / 8)) { sum += f() }
    let batch = n / 5
    for (_ in 0..5) {
        let start = unsafe { clock() }
        for (_ in 0..batch) { sum += f() }
        let ns = (unsafe { clock() } - start) * 1000
        println("${name} ${ns} ${batch} ${sum}")
    }
}

func logs(name: String, l: Logger, out: Sink) {
    let attrs: Array<Attr> = [("id", 12345), ("ok", true), ("path", "/api/v1/orders")]
    let msg = "finished request"
    l.level = LogLevel.WARN
    bench(name + "Off", 9000000) { => l.info(msg, attrs); out.bytes }
    l.level = LogLevel.INFO
    bench(name + "On", 30000) { => l.info(msg, attrs); out.bytes }
}

func urls() {
    let q = "user=alice&lang=en&page=42&tag=one&tag=two&q=hello+world&sort=desc&token=a%2Fb%3D&name=%E4%B8%AD&debug=&a=b=c&n=123"
    let url = "https://example.com/api/v1/orders"
    let heavy = url + "?" + q
    bench("simple", 160000) { => URL.parse(url).path.size }
    bench("heavyParse", 100000) { => URL.parse(heavy).rawQuery.getOrThrow().size }
    bench("heavy", 90000) { => URL.parse(heavy).query.getOrThrow().size }
    bench("relative", 240000) { => URL.parse("/api/v1/orders").path.size }

    let form = Form(q)
    bench("form", 24000) { => Form(q).get("tag").getOrThrow().size }
    bench("formEnc", 32000) { => form.toEncodeString().size }
    bench("urlEnc", 200000) { => URL.encodeComponent(q).size }
    bench("urlClean", 500000) { => URL.encode(url).size }
    bench("urlDec", 200000) { => URL.decode(q).size }
}

func codecs() {
    for (size in [64, 1024]) {
        let bytes = Array<Byte>(size, {i => UInt8(i % 256)})
        let b64 = toBase64String(bytes)
        let hex = toHexString(bytes)
        let n = 24000000 / size
        bench("baseEnc${size}", n) { => toBase64String(bytes).size }
        bench("baseDec${size}", n) { => fromBase64String(b64).getOrThrow().size }
        bench("hexEnc${size}", n) { => toHexString(bytes).size }
        bench("hexDec${size}", n) { => fromHexString(hex).getOrThrow().size }
    }
}

func jsonBench() {
    let json = #"{"id":12345,"user":"alice","active":true,"score":3.75,"tags":["fast","blue",null],"nested":{"url":"https://example.com/api/v1/orders?q=hi&lang=en","msg":"hello\\nworld","items":[1,2,3]}}"#
    let obj = JsonValue.fromStr(json)
    bench("jsonSer", 23000) { => obj.toJsonString().size }
    bench("jsonCompact", 23000) { => obj.toString().size }
    bench("jsonParse", 50000) { => JsonValue.fromStr(json).asObject().size() }
    let js = JsonString(json)
    bench("jsonString", 80000) { => js.toJsonString().size }
    let clean = JsonString("https://example.com/api/v1/orders")
    bench("jsonClean", 300000) { => clean.toString().size }
    let floats = JsonValue.fromStr("[1.0,2.5,3.125,-0.25,1.0,2.5,3.125,-0.25]")
    let ints = JsonValue.fromStr("[1,2,3,4,98,76,100,123456789,10000,546,666,777]")
    bench("float", 28000) { => floats.toJsonString().size }
    bench("int", 80000) { => ints.toJsonString().size }
    let ascii = #"{"id":123,"name":"a clean ASCII string with several words","tags":["abc","def"],"ok":true}"#
    bench("ascii", 100000) { => JsonValue.fromStr(ascii).asObject().size() }

    let out = Sink()
    let writer = JsonWriter(out)
    writer.startArray()
    bench("stringStream", 150000) { => writer.writeValue(json); out.bytes }
    bench("cleanStream", 250000) { => writer.writeValue(ascii); out.bytes }
    writer.endArray()
    writer.flush()
}

func loggers() {
    let out = Sink()
    logs("text", TextLogger(out), out)
    logs("json", JsonLogger(out), out)
    logs("simpleLog", SimpleLogger(out), out)
}

main(args: Array<String>) {
    let group = if (args.isEmpty()) { "all" } else { args[0] }
    if (group == "all" || group == "url") { urls() }
    if (group == "all" || group == "codecs") { codecs() }
    if (group == "all" || group == "json") { jsonBench() }
    if (group == "all" || group == "log") { loggers() }
}
