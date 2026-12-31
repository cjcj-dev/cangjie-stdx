/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Regression tests for Wave 21 stdx URL and serialization findings:
// 1. Validate raw path syntax/percent-encoding before RFC 3986 dot-segment removal.
// 2. Preserve authority-less URI paths in URL.toString() per RFC 3986 Section 5.3.
// 3. Preserve nested Option<Option<T>> Some(None) across DataModel roundtrips
//    while maintaining DataModelNull / JSON wire compatibility.
import stdx.encoding.json.*
import stdx.encoding.url.*
import stdx.serialization.serialization.*

var passed: Int64 = 0
var failed: Int64 = 0

func expect(cond: Bool, label: String): Unit {
    if (!cond) {
        throw Exception("ASSERT FAILED: ${label}")
    }
}

func runTest(name: String, body: () -> Unit): Unit {
    try {
        body()
        passed++
        println("[PASS] ${name}")
    } catch (e: Exception) {
        failed++
        println("[FAIL] ${name}: ${e}")
    }
}

class NullMarker <: Serializable<NullMarker> {
    public func serialize(): DataModel {
        return DataModelNull()
    }

    public static func deserialize(dm: DataModel): NullMarker {
        match (dm) {
            case _: DataModelNull => return NullMarker()
            case _ => throw DataModelException("Expected DataModelNull.")
        }
    }
}

func testUrlValidateBeforeDotSegments(): Unit {
    runTest("url_reject_malformed_escape_before_dot_segments") {
        let badUrls = [
            "http://h/%GG/../a",
            "http://h/%2/../a",
            "http://h/%/../a",
            "http://h/a/%GG/..",
            "http://h/%00/../a",
            "http://h/bad space/../a",
            "x:/%GG/../a",
            "http://h/a/b/..%GG"
        ]
        for (raw in badUrls) {
            var threw = false
            try {
                let _ = URL.parse(raw)
            } catch (_: UrlSyntaxException) {
                threw = true
            }
            expect(threw, "expected UrlSyntaxException for ${raw}")
        }

        var utf8Threw = false
        try {
            let _ = URL.parse("http://h/%FF/../a")
        } catch (_: IllegalArgumentException) {
            utf8Threw = true
        }
        expect(utf8Threw, "expected IllegalArgumentException for http://h/%FF/../a")
    }

    runTest("url_valid_escapes_and_dot_segments_preserved") {
        let u1 = URL.parse("HTTP://H/a//b/../%2F?#")
        expect(u1.toString() == "http://h/a//%2F?#", "u1 toString got ${u1.toString()}")
        expect(u1.path == "/a///", "u1 path got ${u1.path}")

        let u2 = URL.parse("https://a/%2e%2e/c")
        expect(u2.rawPath == "/%2e%2e/c", "u2 rawPath got ${u2.rawPath}")
        expect(u2.path == "/../c", "u2 path got ${u2.path}")

        let u3 = URL.parse("http://h/a/%20/../b")
        expect(u3.rawPath == "/a/b" && u3.path == "/a/b", "u3 got ${u3.rawPath} / ${u3.path}")

        let u4 = URL.parse("http://h/a/b/..")
        expect(u4.rawPath == "/a/" && u4.path == "/a/", "u4 got ${u4.rawPath} / ${u4.path}")
    }
}

func testUrlAuthorityLessToString(): Unit {
    runTest("url_toString_preserves_authority_less_paths") {
        let cases = [
            "x:/a",
            "x:/",
            "x:/a/b?k=v#frag",
            "file:/etc/hosts",
            "x:",
            "x:opaque/path"
        ]
        for (s in cases) {
            let u = URL.parse(s)
            expect(u.toString() == s, "expected ${s}, got ${u.toString()}")
            expect(u.hostName.isEmpty(), "expected empty hostName for ${s}")
        }
        expect(URL(scheme: "x", hostName: "", path: "/a").toString() == "x:/a", "ctor authority-less")
        expect(URL.parse("x:/a").replace(hostName: "h").toString() == "x://h/a", "replace adds authority")
    }

    runTest("url_toString_preserves_explicit_empty_authority_and_resolve") {
        let cases = [
            "x:///a",
            "x:///",
            "file:///etc/hosts",
            "http://h/a",
            "//h:8080/a"
        ]
        for (s in cases) {
            let u = URL.parse(s)
            expect(u.toString() == s, "expected ${s}, got ${u.toString()}")
        }

        let r1 = URL.parse("x:/a/b").resolveURL(URL.parse("c"))
        expect(r1.toString() == "x:/a/c", "resolve authority-less got ${r1.toString()}")

        let r2 = URL.parse("x:///a/b").resolveURL(URL.parse("c"))
        expect(r2.toString() == "x:///a/c", "resolve empty-authority got ${r2.toString()}")

        let r3 = URL.parse("http://a/b").resolveURL(URL.parse("///g"))
        expect(r3.toString() == "http:///g", "resolve ///g got ${r3.toString()}")
    }
}

func testNestedOptionSerialization(): Unit {
    runTest("option_nested_roundtrip_two_and_three_levels") {
        let a: Option<Option<Int64>> = None
        let b: Option<Option<Int64>> = Some(Option<Int64>.None)
        let c: Option<Option<Int64>> = Some(Some(42))

        let da = Option<Option<Int64>>.deserialize(a.serialize())
        let db = Option<Option<Int64>>.deserialize(b.serialize())
        let dc = Option<Option<Int64>>.deserialize(c.serialize())
        expect(da.isNone(), "None roundtrip")
        expect(db.isSome() && db.getOrThrow().isNone(), "Some(None) roundtrip")
        expect(dc.isSome() && dc.getOrThrow() == Some(42), "Some(Some(42)) roundtrip")

        let t0: Option<Option<Option<String>>> = None
        let t1: Option<Option<Option<String>>> = Some(None)
        let t2: Option<Option<Option<String>>> = Some(Some(None))
        let t3: Option<Option<Option<String>>> = Some(Some(Some("ok")))

        let r0 = Option<Option<Option<String>>>.deserialize(t0.serialize())
        let r1 = Option<Option<Option<String>>>.deserialize(t1.serialize())
        let r2 = Option<Option<Option<String>>>.deserialize(t2.serialize())
        let r3 = Option<Option<Option<String>>>.deserialize(t3.serialize())
        expect(r0.isNone(), "3-level None")
        expect(r1.isSome() && r1.getOrThrow().isNone(), "3-level Some(None)")
        expect(r2.isSome() && r2.getOrThrow().isSome() && r2.getOrThrow().getOrThrow().isNone(), "3-level Some(Some(None))")
        expect(r3.isSome() && r3.getOrThrow().isSome() && r3.getOrThrow().getOrThrow() == Some("ok"), "3-level Some(Some(Some))")
    }

    runTest("option_nested_in_array_struct_and_custom_null") {
        let arr: Array<Option<Option<Int64>>> = [None, Some(None), Some(Some(-7)), Some(None), None]
        let arr2 = Array<Option<Option<Int64>>>.deserialize(arr.serialize())
        expect(arr2.size == 5, "array size")
        expect(arr2[0].isNone(), "arr[0]")
        expect(arr2[1].isSome() && arr2[1].getOrThrow().isNone(), "arr[1]")
        expect(arr2[2].isSome() && arr2[2].getOrThrow() == Some(-7), "arr[2]")
        expect(arr2[3].isSome() && arr2[3].getOrThrow().isNone(), "arr[3]")
        expect(arr2[4].isNone(), "arr[4]")

        let dms = DataModelStruct()
        dms.add(field<Option<Option<Int64>>>("noneField", None))
        dms.add(field<Option<Option<Int64>>>("someNoneField", Some(None)))
        dms.add(field<Option<Option<Int64>>>("valField", Some(Some(99))))
        expect(dms.get("noneField") is DataModelNull, "noneField is DataModelNull")
        expect(dms.get("someNoneField") is DataModelNull, "someNoneField is DataModelNull")
        expect(Option<Option<Int64>>.deserialize(dms.get("missing")).isNone(), "missing -> None")
        expect(Option<Option<Int64>>.deserialize(dms.get("noneField")).isNone(), "noneField -> None")
        let sn = Option<Option<Int64>>.deserialize(dms.get("someNoneField"))
        expect(sn.isSome() && sn.getOrThrow().isNone(), "someNoneField -> Some(None)")
        let vf = Option<Option<Int64>>.deserialize(dms.get("valField"))
        expect(vf.isSome() && vf.getOrThrow() == Some(99), "valField -> Some(Some(99))")

        let mNone: Option<NullMarker> = None
        let mSome: Option<NullMarker> = Some(NullMarker())
        expect(Option<NullMarker>.deserialize(mNone.serialize()).isNone(), "NullMarker None")
        expect(Option<NullMarker>.deserialize(mSome.serialize()).isSome(), "NullMarker Some")
    }

    runTest("option_wire_and_json_compat") {
        let sNone: Option<Int64> = None
        let sVal: Option<Int64> = Some(123)
        expect(sNone.serialize() is DataModelNull, "Option.None -> DataModelNull")
        expect((sVal.serialize() as DataModelInt).getOrThrow().getValue() == 123, "Option.Some(123) -> DataModelInt(123)")
        expect(sNone.serialize().toJson().toString() == "null", "Option.None JSON")
        expect(sVal.serialize().toJson().toString() == "123", "Option.Some(123) JSON")

        let nested: Option<Option<Int64>> = Some(None)
        expect(nested.serialize().toJson().toString() == "null", "Some(None) JSON compat")
        expect(Option<Option<Int64>>.deserialize(DataModelNull()).isNone(), "external DataModelNull -> None")
    }
}

main(): Unit {
    testUrlValidateBeforeDotSegments()
    testUrlAuthorityLessToString()
    testNestedOptionSerialization()
    println("WAVE21_URL_SERIAL_TESTS passed=${passed} failed=${failed}")
    if (failed > 0) {
        throw Exception("${failed} test(s) failed")
    }
}
