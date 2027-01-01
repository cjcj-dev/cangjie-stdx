// Licensed under Apache-2.0 with Runtime Library Exception.

package stdx.encoding.base64

import std.unittest.*
import std.unittest.testmacro.*

@Test
func requireCanonicalPadding() {
    for (s in ["A", "=AAA", "A===", "AA=A", "AB==", "AAB=", "AAA=AAAA", "AAAAA===", "AA A"]) {
        @Expect(fromBase64String(s).isNone())
    }
    @Expect(fromBase64String("/w=="), Some([255u8]))
    @Expect(fromBase64String("//8="), Some([255u8, 255u8]))
}
