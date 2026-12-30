/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

import std.io.*
import std.time.*
import stdx.encoding.base64.*
import stdx.encoding.hex.*
import stdx.encoding.json.*
import stdx.encoding.json.stream.*
import stdx.encoding.url.*
import stdx.log.*
import stdx.logger.*

var checks = 0

func check(condition: Bool, label: String) {
    if (!condition) {
        throw IllegalStateException(label)
    }
    checks++
}

func codecs() {
    for (size in 0..130) {
        let data = Array<Byte>(size, {i => Byte((i * 71 + size) % 256)})
        let base = toBase64String(data)
        let hex = toHexString(data)
        check(fromBase64String(base) == Some(data), "base64 roundtrip")
        check(fromHexString(hex) == Some(data), "hex roundtrip")
        check(base.size == (size + 2) / 3 * 4, "padding length")
    }
    for (s in ["A", "=AAA", "A===", "AA=A", "AB==", "AAB=", "AAA=AAAA", "AAAAA===", "AA A", "AA中"]) {
        check(fromBase64String(s).isNone(), "invalid base64 " + s)
    }
    check(fromBase64String("/w==") == Some([255u8]), "two pad bytes")
    check(fromBase64String("//8=") == Some([255u8, 255u8]), "one pad byte")
    let valid = "0123456789ABCDEFfedcba98"
    for (i in 0..valid.size) {
        check(fromHexString(valid[..i] + " \t\r\n" + valid[i..]) == fromHexString(valid), "hex whitespace")
        check(fromHexString(valid[..i] + "g" + valid[i + 1..]).isNone(), "invalid hex")
        check(fromHexString(valid[..i] + valid[i + 1..]).isNone(), "odd hex")
    }
}

func urls() {
    let base = URL.parse("http://a/b/c/d;p?q")
    for ((ref, path) in [("g", "/b/c/g"), ("./g", "/b/c/g"), ("../g", "/b/g"), ("../../g", "/g"),
        ("/g", "/g"), (".", "/b/c/"), ("..", "/b/"), ("?y", "/b/c/d;p"), ("#s", "/b/c/d;p")]) {
        check(base.resolveURL(URL.parse(ref)).path == path, "resolution " + ref)
    }
    let u = URL.parse("https://[2001:db8::1]:443/a%2Fb?#")
    check(u.host == "[2001:db8::1]:443" && u.path == "/a/b" && u.rawPath == "/a%2Fb", "IPv6 and escaped slash")
    check(u.query == Some("") && u.fragment == Some(""), "present but empty components")
    check(URL.parse("https://a/a//b/../c/.").path == "/a//c/", "absolute path normalization")
    check(URL.parse("https://a/%2e%2e/c").path == "/../c", "normalize before decoding")
    check(URL.parse("/a/../b").path == "/a/../b", "relative path")
    check(URL.parse("//example.com/a").hostName == "example.com", "authority reference")
    check(URL.parse("/a/中文?x=%23#section").rawQuery == Some("x=%23"), "origin query")
    check(URL.parse("/a/b%2Fc").path == "/a/b/c", "escaped origin path")
    for (bad in ["/a b", "/a\\b", "/a%00", "/%ZZ", "/a?b\\c"]) {
        try {
            URL.parse(bad)
            check(false, "invalid origin path " + bad)
        } catch (_: UrlSyntaxException) { checks++ }
    }
    check(URL.decode("%2f%3F%23+%41") == "%2f%3F%23+A", "preserve delimiters")
    check(URL.decodeComponent("%2f%3F%23+%41") == "/?#+A", "decode delimiters")
    for (bad in ["%", "%0", "%gg", "%0z", "%00", "a b", "a\\b", "a%20 b"]) {
        try {
            URL.parse("https://a/" + bad)
            check(false, "invalid path " + bad)
        } catch (_: UrlSyntaxException) { checks++ }
    }
    for (bad in ["%", "%0", "%gg", "%0z"]) {
        try {
            Form("v=1&x=" + bad)
            check(false, "invalid form escape")
        } catch (_: UrlSyntaxException) { checks++ }
    }
    for (bad in ["%FF", "%C0%AF", "%ED%A0%80", "%E4%BA"]) {
        try {
            URL.decodeComponent(bad)
            check(false, "invalid UTF-8")
        } catch (_: IllegalArgumentException) { checks++ }
    }
    let empty = Form("&&")
    empty.remove("absent")
    empty.getAll("absent").add("ignored")
    let copy = empty.clone()
    copy.set("a", "one")
    check(empty.isEmpty() && empty.get("a").isNone() && empty.getAll("absent").isEmpty(), "empty form")
    check(empty.toEncodeString() == "" && copy.get("a") == "one", "empty form clone")
    empty.add("a", "two")
    check(copy.get("a") == "one" && empty.get("a") == "two" && Form().isEmpty(), "form isolation")
    let f = Form("&&=x&+%2B=%26%3D&a=b=c&a=two+words&flag&&中文=😀")
    let g = Form(f.toEncodeString())
    check(g.get("") == Some("x") && g.get(" +") == Some("&="), "key escapes")
    check(g.getAll("a").toArray() == ["b=c", "two words"], "duplicate keys")
    check(g.get("flag") == Some("") && g.get("中文") == Some("😀"), "flag and Unicode")
}

func stream(s: String, html: Bool): String {
    let buf = ByteBuffer()
    let w = JsonWriter(buf)
    w.writeConfig.htmlSafe = html
    w.writeValue(s)
    w.flush()
    return String.fromUtf8(buf.bytes())
}

func json() {
    for (i in 0..128) {
        let s = "中" + String.fromUtf8([Byte(i)]) + "😀"
        let value = JsonString(s)
        let quoted = value.toString()
        check(value.estimateCapacity() == quoted.size && quoted == value.toJsonString(), "quoted size")
        check(JsonValue.fromStr(quoted).asString().getValue() == s, "control roundtrip")
        check(stream(s, false) == value.toStringWithoutEscaping(), "stream escaping")
        check(JsonValue.fromStr(stream(s, true)).asString().getValue() == s, "HTML-safe stream")
    }
    check(stream("<>&='", true) == "\"\\u003c\\u003e\\u0026\\u003d\\u0027\"", "HTML-safe characters")
    for (n in [0, 1, 3498, 3499, 3500, 4094, 4095, 4096, 8192]) {
        let run = String(Array<Rune>(n, repeat: r'x'))
        let s = run + "\u{0000}\n\"\\" + run + "中文"
        check(stream(s, false) == JsonString(s).toString(), "clean run boundaries")
    }
    let many = String(Array<Rune>(2047, repeat: r'\n')) + "x"
    check(stream(many, false) == JsonString(many).toString(), "dense escapes")
    let numbers = JsonValue.fromStr("[-9223372036854775808,9223372036854775807,0,-0.0,1.23456789]")
    check(numbers.toString() == "[-9223372036854775808,9223372036854775807,0,-0,1.23456789]", "number formats")
    for (bad in ["00", "-01", "-", "9223372036854775808", "-9223372036854775809", "18446744073709551616"]) {
        try {
            JsonValue.fromStr("[" + bad + "]")
            check(false, "invalid number " + bad)
        } catch (_: JsonException) { checks++ }
    }
    let huge = JsonValue.fromStr("[1e300,2]").toString()
    check(JsonValue.fromStr(huge).asArray()[0].asFloat().getValue() == 1e300 && huge.endsWith(",2]"), "float buffer growth")
    let doc = JsonValue.fromStr(#"{"nested":[{"name":"\ud83d\ude00"},true,null,["\t","\\"]]} "#)
    check(JsonValue.fromStr(doc.toJsonString()).toString() == doc.toString(), "nested pretty roundtrip")
    let deep = String(Array<Rune>(101, repeat: r'[')) + String(Array<Rune>(101, repeat: r']'))
    try {
        JsonValue.fromStr(deep)
        check(false, "parse depth limit")
    } catch (_: JsonException) { checks++ }
    let cycle = JsonObject()
    cycle.put("self", cycle)
    try {
        cycle.toJsonString()
        check(false, "write depth limit")
    } catch (_: JsonException) { checks++ }
}

func logs() {
    let out = ByteBuffer()
    let loggers: Array<Logger> = [TextLogger(out), SimpleLogger(out), JsonLogger(out)]
    let attrs: Array<Attr> = [("id", 12), ("a b", "a\n中"), ("x", [1, 2, 3])]
    for (l in loggers) {
        let called = [false]
        l.level = LogLevel.OFF
        l.fatal({ => called[0] = true; "disabled" }, attrs)
        l.info("disabled", attrs)
        check(!called[0] && out.bytes().isEmpty(), "disabled level")
        l.level = LogLevel.WARN
        check(l.enabled(LogLevel.WARN) && !l.enabled(LogLevel.INFO), "inclusive level")
        let copy = l.withAttrs([])
        copy.level = LogLevel.ERROR
        check(l.level == LogLevel.WARN && copy.level == LogLevel.ERROR, "empty attrs copy")
        let child = l.withAttrs([("app", "a")])
        for (iso in ["1969-12-31T23:59:59.1Z", "1970-01-01T00:00:00Z", "2025-01-02T03:04:05.123456789+08:00",
            "2025-01-02T03:04:05.000000001+08:00", "2025-01-02T03:04:05+08:00",
            "2025-01-01T19:04:05Z", "2025-01-01T19:04:06Z"]) {
            let t = DateTime.parse(iso)
            let r = LogRecord(t, LogLevel.INFO, "hi", attrs)
            // Direct record submission bypasses the convenience methods' level filter.
            child.log(r)
            let line = String.fromUtf8(out.bytes())
            out.clear()
            let tail = "app=\"a\" id=12 \"a b\"=\"a\\n中\" x=[1,2,3]\n"
            if (l is TextLogger) {
                check(line == "time=" + t.toString() + " level=\"INFO\" msg=\"hi\" " + tail, "text " + line)
            } else if (l is SimpleLogger) {
                check(line == t.toString() + " INFO hi " + tail, "simple " + line)
            } else {
                let suffix = #","level":"INFO","msg":"hi","app":"a","id":12,"a b":"a\n中","x":[1,2,3]}"#
                check(line == "{\"time\":\"" + t.format(DateTimeFormat.RFC3339) + "\"" + suffix + "\n", "JSON " + line)
            }
            check(r.attrs.size == 3 && r.message == "hi", "unmodified record")
        }
        let large = String(Array<Rune>(4200, repeat: r'x')) + "中文"
        l.error(large, [("more", large)])
        check(String.fromUtf8(out.bytes()).contains(large), "log buffer boundary")
        out.clear()
        l.warn({ => called[0] = true; "enabled" }, [])
        check(called[0] && !out.bytes().isEmpty(), "enabled level")
        out.clear()
        l.close()
        check(l.isClosed() && copy.isClosed() && child.isClosed(), "shared closed state")
    }
}

main() {
    codecs()
    urls()
    json()
    logs()
    println("Encoding and logger checks passed: " + checks.toString())
}
