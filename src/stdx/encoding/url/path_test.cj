// Licensed under Apache-2.0 with Runtime Library Exception.

package stdx.encoding.url

import std.unittest.*
import std.unittest.testmacro.*

@Test
func validateBeforeRemovingDotSegments() {
    for (path in ["%GG", "%2", "%", "%00", "bad space"]) {
        @ExpectThrows[UrlSyntaxException](URL.parse("http://h/${path}/../a"))
    }
    @ExpectThrows[IllegalArgumentException](URL.parse("http://h/%FF/../a"))
    let url = URL.parse("HTTP://H/a//b/../%2F?#")
    @Expect(url.toString(), "http://h/a//%2F?#")
    @Expect(url.path, "/a///")
    @Expect(URL.parse("https://a/%2e%2e/c").rawPath, "/%2e%2e/c")
}

@Test
func preserveAbsentAndEmptyAuthorities() {
    for (base in ["x:/", "x:///"]) {
        let url = URL.parse(base + "a/b")
        @Expect(url.toString(), base + "a/b")
        @Expect(url.resolveURL(URL.parse("c")).toString(), base + "a/c")
    }
    @Expect(URL.parse("x:/a").replace(hostName: "h").toString(), "x://h/a")
}

@Test
func ipv6AuthoritySyntax() {
    for (host in [":", "%25a", ":%25a", "::1:"]) {
        @ExpectThrows[UrlSyntaxException](URL.parse("http://[${host}]/"))
    }
    let host = "0:0:0:0:0:ffff:192.0.2.128"
    @Expect(URL.parse("http://[${host}]/").hostName, host)
}
