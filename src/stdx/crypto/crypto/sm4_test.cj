// Licensed under Apache-2.0 with Runtime Library Exception.

package stdx.crypto.crypto

import std.io.{ByteBuffer, InputStream}
import std.unittest.*
import std.unittest.testmacro.*
import stdx.crypto.common.CryptoException

private class ShortReads <: InputStream {
    ShortReads(let input: ByteBuffer, let limit: Int64) {}

    public func read(buffer: Array<Byte>): Int64 {
        input.read(buffer[..min(limit, buffer.size)])
    }
}

@Test
func gcmTagAcrossReadBoundaries() {
    let cipher = SM4(OperationMode.GCM, Array<Byte>(16, repeat: 0x33), iv: Array<Byte>(12, repeat: 0x44),
        aad: "header".toArray())
    let plain = Array<Byte>(100, {i => Byte(i)})
    let encoded = cipher.encrypt(plain)
    for (size in [1, 7, 15, 16, 17]) {
        let output = ByteBuffer()
        cipher.decrypt(ShortReads(ByteBuffer(encoded), size), output)
        @Expect(output.bytes(), plain)
    }
    @ExpectThrows[CryptoException](cipher.decrypt(encoded[..5]))
    encoded[0] = encoded[0] ^ 1u8
    @ExpectThrows[CryptoException](cipher.decrypt(encoded))
}
