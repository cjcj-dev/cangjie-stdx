// Licensed under Apache-2.0 with Runtime Library Exception.

package stdx.encoding.hex

import std.unittest.*
import std.unittest.testmacro.*

@Test
func whitespaceDoesNotChangeNibblePairs() {
    let text = "0123456789ABCDEFfedcba98"
    let bytes = fromHexString(text).getOrThrow()
    for (i in 0..text.size) {
        @Expect(fromHexString(text[..i] + " \t\r\n" + text[i..]), Some(bytes))
        @Expect(fromHexString(text[..i] + "g" + text[i + 1..]).isNone())
        @Expect(fromHexString(text[..i] + text[i + 1..]).isNone())
    }
}
