/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/net/tls/*.cj on Linux (linked with -lssl).
// Covers Wave-3 #5: TlsClientSession equality and hashCode when id is empty (TLS 1.3 tickets).
package stdx.net.tls

import std.unittest.*
import std.unittest.testmacro.*

foreign func SSL_SESSION_new(): CPointer<NativeSession>
foreign func SSL_SESSION_free(s: CPointer<NativeSession>): Unit

@Test
func testW3Tls13EmptyIdClientSessionsDistinct() {
    let raw1 = unsafe { SSL_SESSION_new() }
    let raw2 = unsafe { SSL_SESSION_new() }
    @Assert(!raw1.isNull(), true)
    @Assert(!raw2.isNull(), true)

    let s1 = TlsClientSession(raw1)
    let s2 = TlsClientSession(raw2)
    unsafe {
        SSL_SESSION_free(raw1)
        SSL_SESSION_free(raw2)
    }

    // Both sessions have empty OpenSSL session IDs (as in TLS 1.3 NewSessionTicket sessions)
    @Assert(s1.id.isEmpty(), true)
    @Assert(s2.id.isEmpty(), true)

    // Reflexive equality holds
    @Assert(s1 == s1, true)
    @Assert(s1 != s1, false)

    // Distinct empty-id sessions MUST NOT compare equal
    @Assert(s1 == s2, false)
    @Assert(s1 != s2, true)
    @Assert(s1.hashCode() != s2.hashCode(), true)
}
