/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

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
func testPaddedDataFrameSliceAndLength() {
    // padLen=3, appData="abc", padding=[0,0,0] -> total wire payloadLen=7
    let raw: Array<Byte> = [3u8, b'a', b'b', b'c', 0u8, 0u8, 0u8]
    let df = DataFrame(1u32, PADDED | STREAM_END, ArrayWrapper(raw), raw.size)
    @Assert(df.payloadLen, 7u32)
    @Assert(df.size, 3)
    @Assert(df.data.size, 3)
    @Assert(String.fromUtf8(df.data), "abc")

    // Padding-only DataFrame: padLen=4, appData="", padding=[0,0,0,0] -> wire payloadLen=5
    let padOnly: Array<Byte> = [4u8, 0u8, 0u8, 0u8, 0u8]
    let dfEmpty = DataFrame(1u32, PADDED, ArrayWrapper(padOnly), padOnly.size)
    @Assert(dfEmpty.payloadLen, 5u32)
    @Assert(dfEmpty.size, 0)
    @Assert(dfEmpty.data.size, 0)
}
