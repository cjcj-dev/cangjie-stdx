// Copyright (c) Huawei Technologies Co., Ltd. 2027. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package stdx.net.tls

import stdx.net.tls.common.TlsException
import std.unittest.*
import std.unittest.testmacro.*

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
