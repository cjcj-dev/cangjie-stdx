// Licensed under Apache-2.0 with Runtime Library Exception.

package stdx.compress.zlib

import std.io.{ByteBuffer, InputStream}
import std.unittest.*
import std.unittest.testmacro.*

private func readMember(input: InputStream): Array<Byte> {
    let output = ByteBuffer()
    let buffer = Array<Byte>(127, repeat: 0)
    while (true) {
        let n = input.read(buffer)
        if (n == 0) { break }
        output.write(buffer[..n])
    }
    output.bytes()
}

@Test
func writesDoNotRetainCallerBuffer() {
    for (wrap in [DeflateFormat, GzipFormat]) {
        let compressed = ByteBuffer()
        let original = ByteBuffer()
        let writer = CompressOutputStream(compressed, wrap: wrap, bufLen: 31)
        let buffer = Array<Byte>(513, repeat: 0)
        for (size in [1, 31, 513, 17]) {
            buffer.fill(Byte(size % 256))
            original.write(buffer[..size])
            writer.write(buffer[..size])
            if (size == 513) { writer.flush() }
        }
        buffer.fill(0)
        writer.close()
        writer.close()
        let reader = DecompressInputStream(compressed, wrap: wrap, bufLen: 11)
        @Expect(readMember(reader), original.bytes())
        reader.close()
    }
}

@Test
func emptyMemberIsNotAnEmptyStream() {
    for (wrap in [DeflateFormat, GzipFormat]) {
        let input = CompressInputStream(ByteBuffer(), wrap: wrap)
        let encoded = readMember(input)
        input.close()
        @Assert(!encoded.isEmpty())
        let decoded = ByteBuffer()
        let output = DecompressOutputStream(decoded, wrap: wrap)
        output.write(encoded)
        output.close()
        @Expect(decoded.bytes().isEmpty())
        @ExpectThrows[ZlibException](DecompressOutputStream(ByteBuffer(), wrap: wrap).close())
    }
}

@Test
func prematureCloseStillEndsReads() {
    let reader = CompressInputStream(ByteBuffer("abc".toArray()), wrap: GzipFormat)
    let byte = [0u8]
    @Assert(reader.read(byte), 1)
    @ExpectThrows[ZlibException](reader.close())
    @Expect(reader.read(byte), 0)
    reader.close()
}

@Test
func trailingBytesDoNotDiluteCompressionRatio() {
    let encoded = ByteBuffer()
    let writer = CompressOutputStream(encoded, wrap: DeflateFormat)
    let zeros = Array<Byte>(65536, repeat: 0)
    for (_ in 0..130) { writer.write(zeros) }
    writer.close()
    encoded.write(Array<Byte>(16384, repeat: 0x5a))
    let reader = DecompressInputStream(encoded, wrap: DeflateFormat)
    try {
        while (reader.read(zeros) > 0) { continue }
        @Fail("Accepted excessive compression ratio")
    } catch (error: ZlibException) {
        @Expect(error.message.contains("ratio"))
    } finally {
        reader.close()
    }
}
