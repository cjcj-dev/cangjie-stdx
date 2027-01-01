/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/net/http/*.cj.
package stdx.net.http

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private func decodeFrame(kind: Byte, flags: Byte, id: Byte, payload: Array<Byte>): ?Frame {
    let header: Array<Byte> = [0, 0, Byte(payload.size), kind, flags, 0, 0, 0, id]
    return Frame.decode(header, ArrayWrapper(payload), payload.size)
}

@Test
func testPaddedHeadersDependencyAndWeight() {
    let frame = decodeFrame(1, PADDED | HAS_PRIORITY, 1, [0, 0, 0, 1, 0, 42, 0x82]).getOrThrow()
    let headers = (frame as HeadersFrame).getOrThrow()
    @Expect(headers.streamDependency, Some(256u32))
    @Expect(headers.weight, Some(42u8))
    @Expect(headers.fieldBlock, [0x82u8])

    let exclusive = decodeFrame(1, PADDED | HAS_PRIORITY, 1, [2, 0x80, 0, 1, 3, 7, 0x87, 0, 0]).getOrThrow()
    let padded = (exclusive as HeadersFrame).getOrThrow()
    @Expect(padded.streamDependency, Some(259u32))
    @Expect(padded.weight, Some(7u8))
    @Expect(padded.fieldBlock, [0x87u8])
}

@Test
func testPaddedPushPromiseIdentifier() {
    let frame = decodeFrame(5, PADDED, 1, [0, 0, 0, 0, 2]).getOrThrow()
    let push = (frame as PushFrame).getOrThrow()
    @Expect(push.promisedId, 2u32)
    @Expect(push.fieldBlock.isEmpty())

    let reserved = decodeFrame(5, PADDED, 1, [1, 0x80, 0, 0, 4, 0x82, 0]).getOrThrow()
    let padded = (reserved as PushFrame).getOrThrow()
    @Expect(padded.promisedId, 4u32)
    @Expect(padded.fieldBlock, [0x82u8])
}

@Test
func testPriorityUpdateWireType() {
    @Expect(FrameTypes.PriorityUpdate.value(), 0x10u8)
    let update = decodeFrame(0x10, 0, 0, [0, 0, 0, 1]).getOrThrow()
    @Expect((update as PriorityUpdateFrame).getOrThrow().prioritizedId, 1u32)
    @Expect(decodeFrame(0x0a, 0, 0, []).isNone())
}

private func expectFrameSizeError(kind: Byte, flags: Byte, id: Byte, payload: Array<Byte>) {
    try {
        decodeFrame(kind, flags, id, payload)
        @Fail("Accepted undersized frame")
    } catch (e: HttpConnectionException) {
        @Expect(e.h2Error.code, H2Error.FrameSizeError.code)
    }
}

@Test
func testMandatoryFrameDataExcludesPadding() {
    expectFrameSizeError(1, HAS_PRIORITY, 1, [0, 0, 1, 0])
    expectFrameSizeError(1, PADDED | HAS_PRIORITY, 1, [0, 0, 0, 1, 0])
    expectFrameSizeError(1, PADDED | HAS_PRIORITY, 1, [1, 0, 0, 1, 0, 0])
    expectFrameSizeError(5, 0, 1, [0, 0, 2])
    expectFrameSizeError(5, PADDED, 1, [0, 0, 0, 2])
    expectFrameSizeError(5, PADDED, 1, [1, 0, 0, 2, 0])
    expectFrameSizeError(3, 0, 1, [0, 0, 0])
    expectFrameSizeError(6, 0, 0, [])
    expectFrameSizeError(7, 0, 0, [])
    expectFrameSizeError(0x10, 0, 0, [0, 0, 0])
}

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
