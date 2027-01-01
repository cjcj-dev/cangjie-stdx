/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
func testMultipartContentType() {
    @Expect(multipartBoundary("Multipart/Form-Data; boundary=abc"), Some("abc"))
    @Expect(multipartBoundary("multipart/form-data; boundary=\"abc\""), Some("abc"))
    @Expect(multipartBoundary("multipart/form-data \t; name=\"x;boundary=fake\"; BOUNDARY=\"A b=c\"; other=y"),
        Some("A b=c"))
    @Expect(multipartBoundary("multipart/form-data; boundary=\"a\\:b\""), Some("a:b"))
    @Expect(multipartBoundary("multipart/form-data; boundary=" + "a" * 70), Some("a" * 70))
    @Expect(checkBoundary("a b"))
    @Expect(!checkBoundary("a "))
}

@Test
func testUploadRejectsInvalidContentType() {
    let handler = FileHandler(".", handlerType: UpLoad)
    for (value in ["multipart/form-data-extra; boundary=abc", "multipart/form-data", "multipart/form-data; name=abc",
        "multipart/form-data; name=\"x;boundary=fake\"", "multipart/form-data; boundary",
        "multipart/form-data; boundary=\"\"", "multipart/form-data; boundary=\"a \"",
        "multipart/form-data; boundary=\"abc", "multipart/form-data; boundary=\"abc\"x",
        "multipart/form-data; boundary=\"a\tb\"", "multipart/form-data; boundary=" + "a" * 71,
        "multipart/form-data; boundary=a; Boundary=b"]) {
        let req = HttpRequest()
        req._method = "POST"
        req.headers.add("Content-Type", value)
        let ctx = HttpContext(req, HttpResponseBuilder())
        handler.handle(ctx)
        @Expect(ctx.responseBuilder.build().status, 400u16)
    }
}

private func readPart(reader: MultipartReader): (String, Bool) {
    let bytes = ArrayList<Byte>()
    var partEnd = false
    var closing = false
    while (!partEnd) {
        let payload: Array<Byte>
        (payload, partEnd, closing) = reader.readPayload()
        bytes.add(all: payload)
    }
    return (String.fromUtf8(bytes.toArray()), closing)
}

@Test
func testMultipartTransportPaddingAcrossReads() {
    let body = "preamble\r\n--a b \t\r\nfirst\r\n--a b\t \r\nsecond\r\n--a b-- \t\r\nepilogue"
    for (size in 7..=body.size) {
        let reader = MultipartReader(HttpRawBody(body), "a b", size)
        reader.readStartBoundary()
        let (first, mid) = readPart(reader)
        @Assert(first, "first")
        @Assert(!mid)
        let (second, end) = readPart(reader)
        @Assert(second, "second")
        @Assert(end)
    }
    let eof = MultipartReader(HttpRawBody("hello\r\n--abc--\t "), "abc", 12)
    let (last, closing) = readPart(eof)
    @Expect(last, "hello")
    @Expect(closing)
}

@Test
func testMultipartInvalidDelimiterSuffix() {
    for (suffix in [" ", " \tX\r\n", "\t--\r\n", "--junk", "-- \r", "-\r\n", "\n"]) {
        let reader = MultipartReader(HttpRawBody("hello\r\n--abc" + suffix), "abc", 13)
        try {
            readPart(reader)
            @Fail("Accepted malformed delimiter")
        } catch (e: HttpStatusException) {
            @Expect(e.statusCode, 400u16)
        }
    }
}
