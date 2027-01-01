/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.tls

import stdx.net.tls.common.{TlsException, TlsVersion}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class VerificationProtocolBoundsTest {
    @TestCase
    func customVerifyCallbackFailsClosedWhenBridgeMissing(): Unit {
        let rc = unsafe { customVerifyCallback(CPointer<Ctx>(), CPointer<CertChainItem>(), 0i32) }
        @Expect(rc, 0i32)
    }

    @TestCase
    func setProtoVersionsFailsClosedOnUnsupportedOnlyList(): Unit {
        var threw = false
        try {
            setProtoVersions(CPointer<Ctx>(), [TlsVersion.TLCP])
        } catch (_: TlsException) {
            threw = true
        }
        @Expect(threw, true)
    }

    @TestCase
    func hostnameForVerifyStripsIpv6BracketsAndZone(): Unit {
        @Expect(hostnameForVerify("[::1]"), "::1")
        @Expect(hostnameForVerify("[fe80::1%eth0]"), "fe80::1")
        @Expect(hostnameForVerify("fe80::1%eth0"), "fe80::1")
        @Expect(hostnameForVerify("127.0.0.1"), "127.0.0.1")
        @Expect(hostnameForVerify("example.com."), "example.com")
        @Expect(hostnameForVerify("..."), "...")
    }
}

@Test
func lazyUsesPublishedValueAfterLostCompareAndSwap(): Unit {
    let state = Lazy<Int64>()
    @ExpectThrows[TlsException](state.value)
    state.configure({ =>
        // Publish between the producer's load and its attempt to install the result.
        state.set(42)
        17
    })
    @Expect(state.value, 42)
    @Expect(state.value, 42)
    @ExpectThrows[TlsException](state.configure({ => 23 }))
}

@Test
func lazyCachesSuccessfulProducer(): Unit {
    let calls = [0]
    let state = Lazy<Int64>({ =>
        calls[0]++
        calls[0]
    })
    @Expect(state.value, 1)
    @Expect(state.value, 1)
    @Expect(calls[0], 1)
}
