/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

import std.collection.*
import std.io.*
import stdx.crypto.common.*
import stdx.encoding.base64.*
import stdx.encoding.hex.*
import stdx.encoding.json.*
import stdx.encoding.json.stream.*
import stdx.encoding.url.*
import stdx.net.http.*

var totalChecks: Int64 = 0
var failedChecks: Int64 = 0

func expect(cond: Bool, label: String): Unit {
    totalChecks++
    if (!cond) {
        failedChecks++
        println("FAIL: ${label}")
    }
}

func testHexCodec(): Unit {
    expect(toHexString(Array<Byte>()) == "", "hex_encode_empty")
    match (fromHexString("")) {
        case Some(arr) => expect(arr.size == 0, "hex_decode_empty")
        case None => expect(false, "hex_decode_empty_none")
    }
    expect(fromHexString(" \t\r\n ").isNone(), "hex_decode_whitespace_only")
    expect(fromHexString("a").isNone(), "hex_decode_single_nibble")
    expect(fromHexString("41a").isNone(), "hex_decode_odd_nibbles")
    expect(fromHexString(" 4 1 a ").isNone(), "hex_decode_odd_nibbles_ws")
    expect(fromHexString("4g").isNone(), "hex_decode_bad_char")
    expect(fromHexString("41\u{0000}42").isNone(), "hex_decode_nul")

    let wsDecoded = fromHexString(" \t4 1\r\n42\tFf ")
    expect(wsDecoded == Some([0x41u8, 0x42u8, 0xffu8]), "hex_decode_interleaved_ws")

    let all256 = Array<Byte>(256, {i => UInt8(i)})
    let hexLow = toHexString(all256)
    expect(hexLow.size == 512, "hex_all256_len")
    expect(fromHexString(hexLow) == Some(all256), "hex_all256_roundtrip_low")
    expect(fromHexString(hexLow.toAsciiUpper()) == Some(all256), "hex_all256_roundtrip_upper")
}

func testBase64Codec(): Unit {
    expect(toBase64String(Array<Byte>()) == "", "b64_encode_empty")
    match (fromBase64String("")) {
        case Some(arr) => expect(arr.size == 0, "b64_decode_empty")
        case None => expect(false, "b64_decode_empty_none")
    }

    let vectors: Array<(String, String)> = [
        ("f", "Zg=="),
        ("fo", "Zm8="),
        ("foo", "Zm9v"),
        ("foob", "Zm9vYg=="),
        ("fooba", "Zm9vYmE="),
        ("foobar", "Zm9vYmFy")
    ]
    for ((plain, enc) in vectors) {
        let bytes = plain.toArray()
        expect(toBase64String(bytes) == enc, "b64_vec_enc_${plain}")
        expect(fromBase64String(enc) == Some(bytes), "b64_vec_dec_${plain}")
    }

    for (len in 1..=65) {
        let sample = Array<Byte>(len, {i => UInt8((i * 37 + len) & 0xFF)})
        let encoded = toBase64String(sample)
        expect(fromBase64String(encoded) == Some(sample), "b64_roundtrip_${len}")
    }
    let all256 = Array<Byte>(256, {i => UInt8(i)})
    expect(fromBase64String(toBase64String(all256)) == Some(all256), "b64_all256_roundtrip")

    // Reject non-canonical padding bits and malformed inputs
    expect(fromBase64String("Zh==").isNone(), "b64_reject_noncanonical_2pad")
    expect(fromBase64String("Zm9=").isNone(), "b64_reject_noncanonical_1pad")
    expect(fromBase64String("====").isNone(), "b64_reject_all_pad")
    expect(fromBase64String("A===").isNone(), "b64_reject_3pad")
    expect(fromBase64String("AB=C").isNone(), "b64_reject_mid_pad_tail")
    expect(fromBase64String("Zm==Zm9v").isNone(), "b64_reject_mid_pad_body")
    expect(fromBase64String("ABC").isNone(), "b64_reject_len_mod4")
    expect(fromBase64String("Zm9\u{0080}").isNone(), "b64_reject_high_byte")
}

func testBulkCodecs(): Unit {
    let bytes = Array<Byte>(520, {i => Byte((i * 137) & 255)})
    for (n in [23, 24, 25, 29, 30, 31, 32, 33, 62, 63, 64, 65, 94, 95, 96, 97, 98, 99, 100, 511, 512, 513]) {
        let src = bytes[1..n + 1]
        // Compose an independent reference from scalar groups (no padding
        // before the last group) and exercise nonzero input offsets.
        let hex = StringBuilder()
        let b64 = StringBuilder()
        var i = 0
        while (i < n) {
            let end = if (i + 12 < n) { i + 12 } else { n }
            hex.append(toHexString(src[i..end]))
            b64.append(toBase64String(src[i..end]))
            i = end
        }
        let h = hex.toString()
        let b = b64.toString()
        expect(toHexString(src) == h && fromHexString(("!" + h)[1..]) == Some(src), "hex_offset_${n}")
        expect(toBase64String(src) == b && fromBase64String(("!" + b)[1..]) == Some(src), "base64_offset_${n}")
        for (pos in [0, 1, 2, 3, 61, 62, 63, 64]) {
            if (pos >= b.size - 4) { continue }
            expect(fromHexString(h[..pos] + " \n" + h[pos..]) == Some(src), "hex_space_${n}_${pos}")
            expect(fromHexString(h[..pos] + "z" + h[pos + 1..]).isNone(), "hex_bad_${n}_${pos}")
            expect(fromBase64String(b[..pos] + "=" + b[pos + 1..]).isNone(), "base64_bad_${n}_${pos}")
        }
    }
}

func testPemFormatter(): Unit {
    for (len in [0, 48, 49, 150]) {
        let raw = Array<Byte>(len, {i => UInt8((i * 13 + 7) & 0xFF)})
        let pemText = Pem([PemEntry("DATA", DerBlob(raw))]).encode()
        expect(!pemText.contains("\n\n-----END"), "pem_no_extra_blank_line_${len}")
        if (len > 0) {
            let parsed = Pem.decode(pemText)
            var count = 0
            for (entry in parsed) {
                count++
                expect(entry.label == "DATA", "pem_label_${len}")
                expect((entry.body?.body ?? Array<Byte>()) == raw, "pem_body_${len}")
            }
            expect(count == 1, "pem_entry_count_${len}")
        }
    }
}

func testUrlAndForm(): Unit {
    let plainUrl = "https://example.com:8080/api/v1/items"
    expect(URL.encode(plainUrl) == plainUrl, "url_encode_fast_unchanged")
    expect(URL.decode(plainUrl) == plainUrl, "url_decode_fast_unchanged")

    let comp = "hello world/a?b=1&c=中文"
    let encComp = URL.encodeComponent(comp)
    expect(encComp == "hello%20world%2Fa%3Fb%3D1%26c%3D%E4%B8%AD%E6%96%87", "url_encode_component")
    expect(URL.decodeComponent(encComp) == comp, "url_decode_component")
    // URL.decode preserves percent-encoded component delimiters while decoding UTF-8 bytes
    expect(URL.decode("a%2Fb%3Fc%20%E4%B8%AD") == "a%2Fb%3Fc 中", "url_decode_preserves_delims")

    let parsed = URL.parse("HTTPS://user:p%3Ass@Example.COM:8443/a/b/../c?k=v+1&x=%E5%A5%BD#frag%201")
    expect(parsed.isAbsoluteURL(), "url_is_absolute")
    expect(parsed.scheme == "https", "url_scheme_frozen")
    expect(parsed.hostName == "example.com", "url_hostname_frozen")
    expect(parsed.port == "8443", "url_port_frozen")
    expect(parsed.path == "/a/c", "url_path_frozen")
    expect(parsed.rawPath == "/a/c", "url_rawpath_frozen")
    expect(parsed.userInfo.username() == "user", "url_userinfo_user_frozen")
    expect(parsed.userInfo.password() == Some("p:ss"), "url_userinfo_pass_frozen")
    expect(parsed.fragment == Some("frag 1"), "url_fragment")

    let qf = parsed.queryForm
    expect(!qf.isEmpty(), "form_not_empty")
    expect(qf.get("k") == Some("v 1"), "form_get_plus")
    expect(qf.get("x") == Some("好"), "form_get_utf8")

    let f2 = Form("&&a=1+2&&b=hello%20world&a=second&flag&empty=&eq=x=y&")
    expect(f2.getAll("a").toArray() == ["1 2", "second"], "form_multi_val")
    expect(f2.get("b") == Some("hello world"), "form_pct_space")
    expect(f2.get("flag") == Some(""), "form_bare_key")
    expect(f2.get("empty") == Some(""), "form_empty_val")
    expect(f2.get("eq") == Some("x=y"), "form_split_first_eq")
    let roundtripForm = Form(f2.toEncodeString())
    expect(roundtripForm.getAll("a").toArray() == ["1 2", "second"], "form_encode_roundtrip_a")
    expect(roundtripForm.get("eq") == Some("x=y"), "form_encode_roundtrip_eq")

    // Verify O(1) Form item counter tracks multi-value set() and remove() accurately up to 4096 cap
    let capForm = Form()
    capForm.add("dup", "v1")
    capForm.add("dup", "v2")
    capForm.add("dup", "v3")
    // Replacing 3 values with 1 value must reduce item count from 3 to 1
    capForm.set("dup", "only")
    capForm.add("gone", "x")
    capForm.remove("gone")
    for (i in 1..4096) {
        capForm.add("k${i}", "v")
    }
    var hitCap = false
    try {
        capForm.add("overflow", "1")
    } catch (_: IllegalStateException) {
        hitCap = true
    }
    expect(hitCap, "form_exact_4096_cap_after_set_and_remove")

    // Exception parity checks: UTF-8 error on an earlier escape span precedes later invalid hex escape
    var gotUtf8Err = false
    try {
        let _ = Form("a=%FFx%ZZ")
    } catch (_: IllegalArgumentException) {
        gotUtf8Err = true
    } catch (_: Exception) {
        gotUtf8Err = false
    }
    expect(gotUtf8Err, "form_utf8_err_order_before_bad_hex")

    var gotUrlSyntax = false
    try {
        let _ = URL.decodeComponent("%2")
    } catch (_: UrlSyntaxException) {
        gotUrlSyntax = true
    }
    expect(gotUrlSyntax, "url_truncated_pct_throws")
}

func testJsonAndStream(): Unit {
    let numbers = JsonArray()
    for (v in [Int64.Min, -100, -99, 0, 10, 99, 100, Int64.Max]) { numbers.add(JsonInt(v)) }
    for (v in [-0.0, 0.0, -999999999999999.0, 999999999999999.0, 1e15, 0.125]) { numbers.add(JsonFloat(v)) }
    let expected = "[-9223372036854775808,-100,-99,0,10,99,100,9223372036854775807,-0,0,-999999999999999,999999999999999,1e+15,0.125]"
    expect(numbers.toString() == expected, "json_integer_float_boundaries")
    let pretty = "[\n  " + expected[1..expected.size - 1].replace(",", ",\n  ") + "\n]"
    expect(numbers.toJsonString() == pretty, "json_pretty_number_boundaries")
    let input = "{\"id\":42,\"ok\":true,\"pi\":3.5,\"nil\":null,\"msg\":\"hello & \\\"world\\\"\\n\\u0001\\u007f\\uD83D\\uDE00\",\"arr\":[1,2,{},[]]}"
    let root = JsonValue.fromStr(input).asObject()
    expect(root.size() == 6, "json_obj_size_frozen")
    expect(root.containsKey("msg"), "json_obj_contains_frozen")
    expect((root.get("id")?.asInt().getValue() ?? 0) == 42, "json_int_get_frozen")
    expect(root["ok"].asBool().getValue() == true, "json_bool_get_frozen")
    expect(root["pi"].asFloat().getValue() == 3.5, "json_float_get_frozen")
    expect(root["arr"].asArray().size() == 4, "json_arr_size_frozen")
    expect((root["arr"].asArray().get(1)?.asInt().getValue() ?? 0) == 2, "json_arr_get_frozen")

    let compactSafe = root.toString()
    expect(compactSafe.contains("\\u0026"), "json_htmlsafe_amp_escaped")
    expect(compactSafe.contains("\\u007f"), "json_del_escaped")
    expect(compactSafe.contains("{}"), "json_empty_obj_compact")
    expect(compactSafe.contains("[]"), "json_empty_arr_compact")

    let compactRaw = root.toStringWithoutEscaping()
    expect(compactRaw.contains("hello & \\\"world\\\""), "json_unescaped_amp")
    let reparsed = JsonValue.fromStr(compactSafe).asObject()
    expect(reparsed["msg"].asString().getValue() == root["msg"].asString().getValue(), "json_roundtrip_msg")

    // Exact capacity calculation check across ASCII, \n (+1), DEL 0x7F (+5), & (+5), control 0x01 (+5)
    let jsSpecial = JsonString("a\n&\u{0001}\u{007f}")
    // raw length = 5; quotes = +2; \n -> +1; & -> +5; 0x01 -> +5; 0x7f -> +5 => total 23
    expect(jsSpecial.estimateCapacity() == 23, "json_string_exact_escape_capacity")
    expect(jsSpecial.toString().size == 23, "json_string_serialized_size_matches_capacity")

    // JsonWriter.writeValue (@Frozen) <-> JsonReader.readValue (@Frozen) roundtrip
    let streamBuf = ByteBuffer()
    let writer = JsonWriter(streamBuf)
    writer.startObject()
    writer.writeName("items")
    writer.writeValue(ArrayList<String>(["alpha", "a&b", "line\n2"]))
    writer.writeName("count")
    writer.writeValue(3i64)
    writer.endObject()
    writer.flush()

    let reader = JsonReader(streamBuf)
    reader.startObject()
    expect(reader.readName() == "items", "json_stream_name_1")
    let items = reader.readValue<ArrayList<String>>()
    expect(items.toArray() == ["alpha", "a&b", "line\n2"], "json_stream_items")
    expect(reader.readName() == "count", "json_stream_name_2")
    expect(reader.readValue<Int64>() == 3, "json_stream_count")
    reader.endObject()
}

func isReferenceTchar(b: Byte): Bool {
    if ((b >= b'0' && b <= b'9') || (b >= b'A' && b <= b'Z') || (b >= b'a' && b <= b'z')) {
        return true
    }
    match (b) {
        case b'!' | b'#' | b'$' | b'%' | b'&' | b'\'' | b'*' | b'+' | b'-' | b'.' | b'^' | b'_' | b'`' | b'|' | b'~' =>
            true
        case _ => false
    }
}

func testHttpHeadersAndTokenMask(): Unit {
    // Exhaustively test all 256 byte values against RFC 9110 tchar specification
    for (code in 0..256) {
        let b = UInt8(code)
        let name = unsafe { String.fromUtf8Unchecked([b]) }
        let hdrs = HttpHeaders()
        var accepted = true
        try {
            hdrs.add(name, "v")
        } catch (_: HttpException) {
            accepted = false
        }
        expect(accepted == isReferenceTchar(b), "http_tchar_byte_${code}")
    }

    // Header value validation: 0x09 (HTAB), 0x20..0x7E, 0x80..0xFF allowed; other CTLs and 0x7F rejected
    for (code in [0, 1, 8, 9, 10, 13, 31, 32, 126, 127, 128, 255]) {
        let b = UInt8(code)
        // Wrap with 'x' on both sides so trimAscii() does not strip whitespace bytes under test
        let val = unsafe { String.fromUtf8Unchecked([b'x', b, b'x']) }
        let hdrs = HttpHeaders()
        var accepted = true
        try {
            hdrs.add("x-test", val)
        } catch (_: HttpException) {
            accepted = false
        }
        let expected = (b >= 0x20u8 || b == 0x09u8) && b != 0x7fu8
        expect(accepted == expected, "http_val_byte_${code}")
    }

    let h = HttpHeaders()
    expect(h.isEmpty(), "http_headers_empty_frozen")
    let longVal = String(Array<Rune>(140, repeat: r'a'))
    h.add("X-Long-Header", "  " + longVal + "  ")
    h.add("Set-Cookie", "a=1")
    h.add("set-cookie", "b=2")
    expect(!h.isEmpty(), "http_headers_nonempty_frozen")
    expect(h.getFirst("x-long-header") == Some(longVal), "http_headers_getfirst_frozen")
    var cookieCount = 0
    for (c in h.get("SET-COOKIE")) {
        cookieCount++
        expect(c == "a=1" || c == "b=2", "http_headers_cookie_val")
    }
    expect(cookieCount == 2, "http_headers_cookie_count")
}

func testHeaderSlots(): Unit {
    let names = ["Host", "Connection", "Content-Length", "Transfer-Encoding", "Content-Type",
        "Accept", "Date", "User-Agent", "Expect", "Trailer", "Upgrade", "Keep-Alive", "Cookie",
        "Authorization", "Proxy-Connection", "TE", "X-Mixed", "Set-Cookie"]
    let fields = HttpHeaders()
    for (name in names) {
        fields.add(name, "  ${name}  ")
        let values = fields.get(name)
        fields.add(name.toAsciiLower(), "second")
        expect(values.size == 2, "live_values_${name}")
        expect(fields.getFirst(name.toAsciiUpper()) == Some(name), "first_${name}")
    }
    var count = 0
    for ((key, values) in fields) {
        expect(key.toAsciiLower() == key && values.size == 2, "iterator_${key}")
        count++
    }
    expect(count == names.size, "iterator_count")
    let copied = HttpResponseBuilder().addHeaders(fields).build().headers
    for (name in names) {
        fields.set(name.toAsciiUpper(), "replaced")
        expect(fields.get(name).size == 1 && fields.getFirst(name) == "replaced", "set_${name}")
        fields.del(name.toAsciiLower())
        expect(fields.getFirst(name).isNone() && fields.get(name).isEmpty(), "delete_${name}")
        expect(copied.getFirst(name) == Some(name) && copied.get(name).size == 2, "copy_${name}")
    }
    expect(fields.isEmpty(), "slots_and_overflow_empty")
    fields.add("Connection", "Upgrade")
    fields.add("connection", "keep-alive, CLOSE")
    expect(!HttpResponseBuilder().setHeaders(fields).build().isPersistent, "multiple_connection_close")
}

main(): Int64 {
    testHexCodec()
    testBase64Codec()
    testBulkCodecs()
    testPemFormatter()
    testUrlAndForm()
    testJsonAndStream()
    testHttpHeadersAndTokenMask()
    testHeaderSlots()
    println("STDX_HOTPATH_PERF_TEST total=${totalChecks} failed=${failedChecks}")
    return if (failedChecks == 0 && totalChecks > 350) { 0 } else { 1 }
}
