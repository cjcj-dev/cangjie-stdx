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

public struct HashType <: ToString & Equatable<HashType> {
    private var hashType: String

    init(hashType: String) {
        this.hashType = hashType
    }

    public static prop MD5: HashType {
        get() {
            HashType(MD5_DIGEST_ALGORITHM_NAME)
        }
    }

    public static prop SHA1: HashType {
        get() {
            HashType(SHA1_DIGEST_ALGORITHM_NAME)
        }
    }

    public static prop SHA224: HashType {
        get() {
            HashType(SHA224_DIGEST_ALGORITHM_NAME)
        }
    }

    public static prop SHA256: HashType {
        get() {
            HashType(SHA256_DIGEST_ALGORITHM_NAME)
        }
    }

    public static prop SHA384: HashType {
        get() {
            HashType(SHA384_DIGEST_ALGORITHM_NAME)
        }
    }

    public static prop SHA512: HashType {
        get() {
            HashType(SHA512_DIGEST_ALGORITHM_NAME)
        }
    }
    public static prop SM3: HashType {
        get() {
            HashType(SM3_DIGEST_ALGORITHM_NAME)
        }
    }

    public func toString(): String {
        return hashType
    }

    public override operator func ==(other: HashType): Bool {
        hashType == other.hashType
    }

    public override operator func !=(other: HashType): Bool {
        hashType != other.hashType
    }
}

func getHashName(digest: Digest): String {
    match (digest) {
        case _: SHA1 => SHA1_DIGEST_ALGORITHM_NAME
        case _: SHA224 => SHA224_DIGEST_ALGORITHM_NAME
        case _: SHA256 => SHA256_DIGEST_ALGORITHM_NAME
        case _: SHA384 => SHA384_DIGEST_ALGORITHM_NAME
        case _: SHA512 => SHA512_DIGEST_ALGORITHM_NAME
        case _: MD5 => MD5_DIGEST_ALGORITHM_NAME
        case _: SM3 => SM3_DIGEST_ALGORITHM_NAME
        case _ => throw CryptoException("Unsupported hash type.")
    }
}

class HashMeta <: Digest {
    private let _size: Int64
    private let _blockSize: Int64
    private let _algorithm: String
    let nativeName: Array<Byte>

    init(size: Int64, blockSize: Int64, algorithm: String) {
        this._size = size
        this._blockSize = blockSize
        this._algorithm = algorithm
        nativeName = (algorithm + "\0").toArray()
    }

    public prop size: Int64 {
        get() { _size }
    }

    public prop blockSize: Int64 {
        get() { _blockSize }
    }

    public prop algorithm: String {
        get() { _algorithm }
    }

    public func write(_: Array<Byte>): Unit {
        throw CryptoException("Unsupported operation.")
    }

    public func finish(to!: Array<Byte>): Unit {
        let _ = to
        throw CryptoException("Unsupported operation.")
    }

    public func reset(): Unit {
        throw CryptoException("Unsupported operation.")
    }
}

let HASH_META_MD5 = HashMeta(MD5_DIGEST_LENGTH, MD5_BLOCK_SIZE, MD5_DIGEST_ALGORITHM_NAME)
let HASH_META_SHA1 = HashMeta(SHA1_DIGEST_LENGTH, SHA1_BLOCK_SIZE, SHA1_DIGEST_ALGORITHM_NAME)
let HASH_META_SHA224 = HashMeta(SHA224_DIGEST_LENGTH, SHA224_BLOCK_SIZE, SHA224_DIGEST_ALGORITHM_NAME)
let HASH_META_SHA256 = HashMeta(SHA256_DIGEST_LENGTH, SHA256_BLOCK_SIZE, SHA256_DIGEST_ALGORITHM_NAME)
let HASH_META_SHA384 = HashMeta(SHA384_DIGEST_LENGTH, SHA384_BLOCK_SIZE, SHA384_DIGEST_ALGORITHM_NAME)
let HASH_META_SHA512 = HashMeta(SHA512_DIGEST_LENGTH, SHA512_BLOCK_SIZE, SHA512_DIGEST_ALGORITHM_NAME)
let HASH_META_SM3 = HashMeta(SM3_DIGEST_LENGTH, SM3_BLOCK_SIZE, SM3_DIGEST_ALGORITHM_NAME)

func getHashMeta(algorithm: HashType): HashMeta {
    match (algorithm.toString()) {
        case "SHA1" => HASH_META_SHA1
        case "SHA224" => HASH_META_SHA224
        case "SHA256" => HASH_META_SHA256
        case "SHA384" => HASH_META_SHA384
        case "SHA512" => HASH_META_SHA512
        case "MD5" => HASH_META_MD5
        case "SM3" => HASH_META_SM3
        case _ => throw CryptoException("Unsupported hash type.")
    }
}

/**
 * init、write、finish reset Combined use for digest encryption.
 */
public class HMAC <: Digest {
    private var ctxPtr: CPointer<Unit>
    private let meta: HashMeta
    private var hash: Digest
    private var hasFinished: Bool = false
    private var key: Array<Byte>

    public prop size: Int64 {
        get() {
            return hash.size
        }
    }

    public prop blockSize: Int64 {
        get() {
            return hash.blockSize
        }
    }

    public prop algorithm: String {
        get() {
            return "HMAC-${meta.algorithm}"
        }
    }

    /*
     * Hmac digest calculation initialization
     *
     * @params key - secret key
     * @params digest - func Digest
     *
     * @throw CryptoException
     */
    public init(key: Array<Byte>, digest: () -> Digest) {
        this.hash = digest()
        this.meta = getHashMeta(HashType(getHashName(this.hash)))
        if (key.size <= 0) {
            throw CryptoException("Key is empty.")
        }
        this.key = key.clone()
        var ctxPtr = hmacCtxNew()
        if (ctxPtr.isNull()) {
            throw CryptoException("Failed to allocate HMAC context.")
        }
        this.ctxPtr = ctxPtr
        try {
            hmacInitC(this.ctxPtr, this.key, Int32(this.key.size), this.meta)
        } catch (e: Exception) {
            hmacCtxFree(this.ctxPtr)
            this.ctxPtr = CPointer<Unit>()
            throw e
        }
        this.hasFinished = false
    }

    /*
     * Hmac digest calculation initialization
     *
     * @params key - secret key
     * @params algorithm - HashType Type
     *
     * @throw CryptoException
     */
    public init(key: Array<Byte>, algorithm: HashType) {
        let meta = getHashMeta(algorithm)

        if (key.size <= 0) {
            throw CryptoException("Key is empty.")
        }
        this.meta = meta
        this.key = key.clone()
        this.hash = meta
        var ctxPtr = hmacCtxNew()
        if (ctxPtr.isNull()) {
            throw CryptoException("Failed to allocate HMAC context.")
        }
        this.ctxPtr = ctxPtr
        try {
            hmacInitC(this.ctxPtr, this.key, Int32(this.key.size), this.meta)
        } catch (e: Exception) {
            hmacCtxFree(this.ctxPtr)
            this.ctxPtr = CPointer<Unit>()
            throw e
        }
        this.hasFinished = false
    }

    ~init() {
        if (!this.ctxPtr.isNull()) {
            hmacCtxFree(this.ctxPtr)
            this.ctxPtr = CPointer<Unit>()
        }
        key.fill(0)
    }

    /*
     * Perform summary calculation. This function can be run multiple times to summarize multiple data.
     *
     * @params data - Data requiring HMAC operation
     *
     * @throw CryptoException
     */
    public func write(buffer: Array<Byte>): Unit {
        if (this.hasFinished) {
            throw CryptoException("Digest calculation already completed.")
        }
        if (buffer.isEmpty()) {
            return
        }
        hmacUpdateC(this.ctxPtr, buffer, UIntNative(buffer.size))
    }

    /*
     * Perform summary calculation and use it together with write.
     *
     * @return Array<Byte>
     * @throw CryptoException
     */
    public func finish(): Array<Byte> {
        var md: Array<Byte> = Array<Byte>(size, repeat: 0)
        finish(to: md)
        return md
    }

    public func finish(to!: Array<Byte>): Unit {
        if (this.hasFinished) {
            throw CryptoException("Digest calculation already completed.")
        }
        if (to.size != size) {
            throw CryptoException("Output length '${to.size}' does not match digest length '${size}'.")
        }
        hmacFinalC(this.ctxPtr, to)
        this.hasFinished = true
    }

    /*
     * Reset Hmac status to recalculate summary.
     *
     * @throw CryptoException
     */
    public func reset(): Unit {
        if (this.ctxPtr.isNull()) {
            let newCtx = hmacCtxNew()
            if (newCtx.isNull()) {
                throw CryptoException("Failed to allocate HMAC context.")
            }
            this.ctxPtr = newCtx
            try {
                hmacInitC(this.ctxPtr, this.key, Int32(this.key.size), this.meta)
            } catch (e: Exception) {
                hmacCtxFree(this.ctxPtr)
                this.ctxPtr = CPointer<Unit>()
                throw e
            }
        } else {
            hmacResetC(this.ctxPtr)
        }
        this.hasFinished = false
    }

    /*
     * Hmac digest compare without leaking timing information.
     *
     * @params mac1
     * @params mac1
     *
     * @return Bool
     */
    @OverflowWrapping
    public static func equal(mac1: Array<Byte>, mac2: Array<Byte>): Bool {
        if (mac1.size != mac2.size) {
            return false
        }
        if (mac1.isEmpty()) {
            return true
        }
        let ptr1 = unsafe { acquireArrayRawData(mac1) }
        let ptr2 = unsafe { acquireArrayRawData(mac2) }
        let res = try {
            cryptoMemcmp(ptr1.pointer, ptr2.pointer, UIntNative(mac1.size)) == 0
        } finally {
            unsafe {
                releaseArrayRawData(ptr1)
                releaseArrayRawData(ptr2)
            }
        }
        return res
    }
}

func hmacInitC(ctx: CPointer<Unit>, key: Array<Byte>, len: Int32, meta: HashMeta): Unit {
    unsafe {
        // Only the NUL-terminated algorithm name is shared, never keys or contexts.
        let name = acquireArrayRawData(meta.nativeName)
        let md = try {
            getDigestbyname(CString(name.pointer))
        } finally {
            releaseArrayRawData(name)
        }
        var dynMsg = DynMsg()
        let keyptr: CPointerHandle<UInt8> = acquireArrayRawData(key)
        let res = DYN_HMAC_Init_ex(ctx, keyptr.pointer, len, md, CPointer<Unit>(), inout dynMsg)
        releaseArrayRawData(keyptr)
        checkDynMsg(dynMsg)
        if (res != 1) {
            throw CryptoException("Failed to initialize HMAC.")
        }
    }
}

func hmacResetC(ctx: CPointer<Unit>): Unit {
    unsafe {
        var dynMsg = DynMsg()
        let res = DYN_HMAC_Init_ex(ctx, CPointer<UInt8>(), 0, CPointer<Unit>(), CPointer<Unit>(), inout dynMsg)
        checkDynMsg(dynMsg)
        if (res != 1) {
            throw CryptoException("Failed to initialize HMAC.")
        }
    }
}

func hmacUpdateC(ctx: CPointer<Unit>, data: Array<Byte>, len: UIntNative): Unit {
    unsafe {
        var dynMsg = DynMsg()
        let dataptr: CPointerHandle<UInt8> = acquireArrayRawData(data)
        let res = DYN_HMAC_Update(ctx, dataptr.pointer, len, inout dynMsg)
        releaseArrayRawData(dataptr)
        checkDynMsg(dynMsg)
        if (res != 1) {
            throw CryptoException("HMAC write operation failed.")
        }
    }
}

func hmacFinalC(ctx: CPointer<Unit>, md: Array<Byte>): Unit {
    unsafe {
        var len: UInt32 = 0
        var dynMsg = DynMsg()
        let mdptr: CPointerHandle<UInt8> = acquireArrayRawData(md)
        let res = DYN_HMAC_Final(ctx, mdptr.pointer, inout len, inout dynMsg)
        releaseArrayRawData(mdptr)
        checkDynMsg(dynMsg)
        if (res != 1) {
            throw CryptoException("HMAC finish operation failed.")
        }
    }
}
