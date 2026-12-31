/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/net/tls/*.cj on Linux, and link wave37_tls_native.c instead of ciphers.c.
package stdx.net.tls

import stdx.net.tls.common.TlsException
import std.unittest.*
import std.unittest.testmacro.*

foreign func CJ_Wave37Reset(missing: Int32): Unit
foreign func CJ_Wave37Tracked(): Int32
foreign func CJ_Wave37Live(): Int32

const MISSING_NONE: Int32 = 0
const MISSING_CTX_FREE: Int32 = 1
const MISSING_CIPHER_NAME: Int32 = 2
const MISSING_CTX_FREE_AND_CRYPTO_FREE: Int32 = 3

func wave37LoadError(missing: Int32): String {
    unsafe { CJ_Wave37Reset(missing) }
    try {
        CipherSuite.allSupported
        return "no exception"
    } catch (e: TlsException) {
        return e.message
    }
}

func wave37Missing(name: String): String {
    "Failed to load OpenSSL library or function '${name}'."
}

@Test
class Wave37TlsInternalTest {
    @TestCase
    func supportedSuitesAreFreedOnSuccess(): Unit {
        unsafe { CJ_Wave37Reset(MISSING_NONE) }
        let suites = CipherSuite.allSupported
        @Expect(suites.size > 0, true)
        // The array, and a struct and a name for each suite.
        @Expect(unsafe { CJ_Wave37Tracked() }, Int32(suites.size * 2 + 1))
        @Expect(unsafe { CJ_Wave37Live() }, 0i32)
    }

    @TestCase
    func suitesAreFreedWhenFunctionIsMissing(): Unit {
        @Expect(wave37LoadError(MISSING_CTX_FREE), wave37Missing("SSL_CTX_free"))
        @Expect(unsafe { CJ_Wave37Tracked() } > 1i32, true)
        @Expect(unsafe { CJ_Wave37Live() }, 0i32)
    }

    @TestCase
    func emptyListIsFreedWhenFunctionIsMissing(): Unit {
        @Expect(wave37LoadError(MISSING_CIPHER_NAME), wave37Missing("SSL_CIPHER_get_name"))
        @Expect(unsafe { CJ_Wave37Tracked() } > 0i32, true)
        @Expect(unsafe { CJ_Wave37Live() }, 0i32)
    }

    @TestCase
    func firstErrorIsKeptWhenNamesCannotBeFreed(): Unit {
        @Expect(wave37LoadError(MISSING_CTX_FREE_AND_CRYPTO_FREE), wave37Missing("SSL_CTX_free"))
        // Only the names stay allocated: one for each suite, of the 2n + 1 allocations.
        @Expect(unsafe { CJ_Wave37Live() }, (unsafe { CJ_Wave37Tracked() } - 1i32) / 2i32)
    }
}
