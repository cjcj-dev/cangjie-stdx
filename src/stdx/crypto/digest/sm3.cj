/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.crypto.digest

import std.crypto.digest.Digest
import stdx.crypto.common.CryptoException

public class SM3 <: Digest {
    private var sm3Ctx = CPointer<Unit>()
    private var hasFinished = false

    public init() {
        unsafe {
            sm3Ctx = mdCtxNew()
            if (sm3Ctx.isNull()) {
                throw CryptoException("Failed to create SM3 context.")
            }
            try {
                var ret = digestInitEx(sm3Ctx, sm3())
                if (ret != 1) {
                    throw CryptoException("Failed to initialize SM3 context.")
                }
            } catch (e: Exception) {
                mdCtxFree(sm3Ctx)
                sm3Ctx = CPointer<Unit>()
                throw e
            }
        }
        hasFinished = false
    }
    ~init() {
        if (!sm3Ctx.isNull()) {
            mdCtxFree(sm3Ctx)
        }
    }
    public prop size: Int64 {
        get() {
            return SM3_DIGEST_LENGTH
        }
    }

    public prop blockSize: Int64 {
        get() {
            return SM3_BLOCK_SIZE
        }
    }

    public prop algorithm: String {
        get() {
            return SM3_DIGEST_ALGORITHM_NAME
        }
    }

    public func write(buffer: Array<Byte>): Unit {
        if (hasFinished) {
            throw CryptoException("Digest calculation already completed.")
        }
        sm3Update(sm3Ctx, buffer)
    }

    public func finish(): Array<Byte> {
        var md = Array<Byte>(size, repeat: 0)
        finish(to: md)
        md
    }

    public func finish(to!: Array<Byte>): Unit {
        if (hasFinished) {
            throw CryptoException("Digest calculation already completed.")
        }
        if (to.size != size) {
            throw CryptoException("Output length '${to.size}' does not match digest length '${size}'.")
        }
        sm3Final(sm3Ctx, to)
        hasFinished = true
    }

    public func reset(): Unit {
        unsafe {
            if (sm3Ctx.isNull()) {
                sm3Ctx = mdCtxNew()
                if (sm3Ctx.isNull()) {
                    throw CryptoException("Failed to create SM3 context.")
                }
            }
            let res = digestInitEx(sm3Ctx, sm3())
            if (res != 1) {
                throw CryptoException("Failed to initialize SM3 context.")
            }
        }
        hasFinished = false
    }
}

func sm3Update(c: CPointer<Unit>, data: Array<Byte>): Unit {
    if (data.isEmpty()) {
        return
    }
    unsafe {
        var dynMsg = DynMsg()
        let p: CPointerHandle<Byte> = acquireArrayRawData(data)
        let res = DYN_EVP_DigestUpdate(c, p.pointer, data.size, inout dynMsg)
        releaseArrayRawData(p)
        checkDynMsg(dynMsg)
        if (res != 1) {
            throw CryptoException("SM3 write operation failed.")
        }
    }
}

func sm3Final(c: CPointer<Unit>, md: Array<Byte>): Unit {
    var md_len: UInt32 = 0
    unsafe {
        var dynMsg = DynMsg()
        let p: CPointerHandle<Byte> = acquireArrayRawData(md)
        let res = DYN_EVP_DigestFinal_ex(c, p.pointer, inout md_len, inout dynMsg)
        releaseArrayRawData(p)
        checkDynMsg(dynMsg)
        if (res != 1) {
            throw CryptoException("SM3 finish operation failed.")
        }
    }
}
