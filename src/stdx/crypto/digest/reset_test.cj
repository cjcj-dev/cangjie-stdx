// Licensed under Apache-2.0 with Runtime Library Exception.

package stdx.crypto.digest

import std.unittest.*
import std.unittest.testmacro.*
import stdx.crypto.common.CryptoException
import stdx.encoding.hex.toHexString

@Test
func resetDiscardsPartialBlock() {
    let digest = SHA256()
    digest.write("discard".toArray())
    digest.reset()
    digest.write("a".toArray())
    digest.write("bc".toArray())
    @Expect(toHexString(digest.finish()), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    @ExpectThrows[CryptoException](digest.write([0u8]))
    digest.reset()
    @ExpectThrows[CryptoException](digest.finish(to: [0u8]))
}

@Test
func resetRestoresHmacKey() {
    // RFC 4231, test case 2.
    let mac = HMAC("Jefe".toArray(), HashType.SHA256)
    let data = "what do ya want for nothing?".toArray()
    mac.write(data)
    let expected = mac.finish()
    @Assert(toHexString(expected), "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")
    mac.reset()
    mac.write(data[..10])
    mac.reset()
    mac.write(data[..10])
    mac.write(data[10..])
    let output = Array<Byte>(mac.size, repeat: 0)
    mac.finish(to: output)
    @Expect(HMAC.equal(output, expected))
}
