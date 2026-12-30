/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.crypto.crypto

import std.crypto.cipher.*
import std.io.{InputStream, OutputStream, ByteBuffer}
import std.collection.ArrayList
import stdx.crypto.digest.*
import stdx.crypto.common.CryptoException

const SM4_BLOCK_SIZE: Int64 = 16
const SM4_KEY_SIZE: Int64 = 16
const SM4_IV_SIZE: Int64 = SM4_BLOCK_SIZE
const SM4_BUFFER_SIZE: Int64 = 4096
const SM4_DIRECT_MAX_INPUT: Int64 = 0x3FFF_0000
const SM4_GCM_TAG_SIZE: Int64 = SM4_BLOCK_SIZE
const SM4_GCM_DEFAULT_IV_SIZE: Int64 = 12
const SM4_GCM_TAG_MIN_SIZE: Int64 = 12
const SM4_DIGEST_ALGORITHM_NAME = "SM4"
// EVP_CTRL_AEAD_SET_IVLEN = 0x9 (OpenSSL evp.h)
const AEAD_SET_IVLEN: Int32 = 9

public struct OperationMode <: ToString & Equatable<OperationMode> {
    public static let ECB: OperationMode = OperationMode("ECB")
    public static let CBC: OperationMode = OperationMode("CBC")
    public static let OFB: OperationMode = OperationMode("OFB")
    public static let CFB: OperationMode = OperationMode("CFB")
    public static let CTR: OperationMode = OperationMode("CTR")
    public static let GCM: OperationMode = OperationMode("GCM")
    public let mode: String
    init(mode: String) {
        this.mode = mode
    }
    public override func toString(): String {
        mode
    }
    public override operator func ==(other: OperationMode): Bool {
        mode == other.mode
    }

    public override operator func !=(other: OperationMode): Bool {
        mode != other.mode
    }
}

public struct PaddingMode <: Equatable<PaddingMode> {
    public static let NoPadding: PaddingMode = PaddingMode(0)
    public static let PKCS7Padding: PaddingMode = PaddingMode(1)
    public let paddingType: Int64
    init(paddingType: Int64) {
        this.paddingType = paddingType
    }
    public override operator func ==(other: PaddingMode): Bool {
        paddingType == other.paddingType
    }

    public override operator func !=(other: PaddingMode): Bool {
        paddingType != other.paddingType
    }
}

public class SM4 <: BlockCipher {
    var cipherPtr: CPointer<UInt64>
    let _optMode: OperationMode
    let _key: Array<Byte>
    let _iv: Array<Byte>
    let _paddingMode: PaddingMode
    let _aad: Array<Byte>
    let _tagSize: Int64

    public init(
        optMode: OperationMode,
        key: Array<Byte>,
        iv!: Array<Byte> = Array<Byte>(),
        paddingMode!: PaddingMode = PaddingMode.PKCS7Padding,
        aad!: Array<Byte> = Array<Byte>(),
        tagSize!: Int64 = SM4_GCM_TAG_SIZE
    ) {
        if (key.size != SM4_KEY_SIZE) {
            throw CryptoException("Invalid key size: expected '${SM4_KEY_SIZE}' bytes, got '${key.size}' bytes.")
        }
        match (optMode.mode) {
            case "GCM" =>
                if (iv.size <= 0) {
                    throw CryptoException("Invalid IV size: IV must not be empty for GCM mode.")
                }
                if (tagSize < SM4_GCM_TAG_MIN_SIZE || tagSize > SM4_BLOCK_SIZE) {
                    throw CryptoException("Invalid tag size: must be between '${SM4_GCM_TAG_MIN_SIZE}' and '${SM4_BLOCK_SIZE}', got '${tagSize}'.")
                }
            case "ECB" => ()
            case _ =>
                if (iv.size != SM4_IV_SIZE) {
                    throw CryptoException("Invalid IV size: expected '${SM4_IV_SIZE}' bytes, got '${iv.size}' bytes.")
                }
        }

        unsafe {
            let algorithmOptionStr: CString = LibC.mallocCString("SM4-${optMode}")
            try {
                this.cipherPtr = cipherFetch(CPointer<UInt64>(), algorithmOptionStr, CPointer<Byte>())
            } finally {
                LibC.free(algorithmOptionStr)
            }
            if (this.cipherPtr.isNull()) {
                throw CryptoException("Unsupported algorithm or mode: 'SM4-${optMode}'.")
            }
        }
        this._optMode = optMode
        this._key = key.clone()
        this._iv = iv.clone()
        this._paddingMode = paddingMode
        this._aad = aad.clone()
        this._tagSize = tagSize
    }

    ~init() {
        _key.fill(0)
        _iv.fill(0)
        _aad.fill(0)
        if (!this.cipherPtr.isNull()) {
            unsafe { cipherFree(this.cipherPtr) }
        }
    }
    public prop blockSize: Int64 {
        get() {
            unsafe {
                return SM4_BLOCK_SIZE
            }
        }
    }
    public prop optMode: OperationMode {
        get() {
            unsafe {
                return _optMode
            }
        }
    }
    public prop keySize: Int64 {
        get() {
            unsafe {
                return SM4_KEY_SIZE
            }
        }
    }
    public prop ivSize: Int64 {
        get() {
            unsafe {
                return _iv.size
            }
        }
    }
    public prop key: Array<Byte> {
        get() {
            unsafe {
                return _key
            }
        }
    }
    public prop iv: Array<Byte> {
        get() {
            unsafe {
                return _iv
            }
        }
    }

    public prop paddingMode: PaddingMode {
        get() {
            unsafe {
                return _paddingMode
            }
        }
    }

    public prop aad: Array<Byte> {
        get() {
            unsafe {
                return _aad
            }
        }
    }

    public prop tagSize: Int64 {
        get() {
            unsafe {
                return _tagSize
            }
        }
    }

    public prop algorithm: String {
        get() {
            unsafe {
                return SM4_DIGEST_ALGORITHM_NAME
            }
        }
    }

    public func encrypt(input: Array<Byte>): Array<Byte> {
        let outCap = encryptOutputCapacity(input.size)
        var outPut: Array<Byte> = Array<Byte>(outCap, repeat: 0)
        var size = encrypt(input, to: outPut)
        if (size == outPut.size) {
            return outPut
        }
        return outPut[0..size]
    }

    public func decrypt(input: Array<Byte>): Array<Byte> {
        let outCap = if (optMode == OperationMode.GCM && input.size >= tagSize) {
            input.size - tagSize
        } else {
            input.size + SM4_BLOCK_SIZE
        }
        var outPut: Array<Byte> = Array<Byte>(outCap, repeat: 0)
        var size = decrypt(input, to: outPut)
        if (size == outPut.size) {
            return outPut
        }
        return outPut[0..size]
    }

    private func encryptOutputCapacity(inSize: Int64): Int64 {
        if (optMode == OperationMode.GCM) {
            return inSize + tagSize
        }
        if (optMode == OperationMode.CTR || optMode == OperationMode.OFB || optMode == OperationMode.CFB) {
            return inSize
        }
        if (paddingMode == PaddingMode.PKCS7Padding) {
            return (inSize / SM4_BLOCK_SIZE + 1) * SM4_BLOCK_SIZE
        }
        if (inSize % SM4_BLOCK_SIZE == 0) {
            return inSize
        }
        return inSize + SM4_BLOCK_SIZE
    }

    public func encrypt(input: Array<Byte>, to!: Array<Byte>): Int64 {
        if (input.size > SM4_DIRECT_MAX_INPUT) {
            var inputStream: ByteBuffer = ByteBuffer()
            var outPutStream: ByteBuffer = ByteBuffer()
            inputStream.write(input)
            encrypt(inputStream, outPutStream)
            return outPutStream.read(to)
        }
        let requiredOut = encryptOutputCapacity(input.size)
        if (requiredOut == 0) {
            // Still validate/run OpenSSL for empty NoPadding/stream input
            return encryptArrayDirect(input, to, true)
        }
        if (to.size >= requiredOut) {
            return encryptArrayDirect(input, to, false)
        }
        let tempOut = Array<Byte>(requiredOut, repeat: 0)
        let produced = encryptArrayDirect(input, tempOut, true)
        let copyLen = if (produced < to.size) { produced } else { to.size }
        if (copyLen > 0) {
            tempOut.copyTo(to, 0, 0, copyLen)
        }
        return copyLen
    }

    private func encryptArrayDirect(input: Array<Byte>, dst: Array<Byte>, knownDisjoint: Bool): Int64 {
        let requiredOut = encryptOutputCapacity(input.size)
        unsafe {
            let inH: CPointerHandle<Byte> = acquireArrayRawData(input)
            let outH: CPointerHandle<Byte> = acquireArrayRawData(dst)
            if (!knownDisjoint && input.size > 0 && dst.size > 0) {
                let inAddr = inH.pointer.toUIntNative()
                let outAddr = outH.pointer.toUIntNative()
                let disjoint = (outAddr + UIntNative(requiredOut) <= inAddr) ||
                    (inAddr + UIntNative(input.size) <= outAddr)
                if (!disjoint) {
                    releaseArrayRawData(outH)
                    releaseArrayRawData(inH)
                    let tempOut = Array<Byte>(requiredOut, repeat: 0)
                    let produced = encryptArrayDirect(input, tempOut, true)
                    let copyLen = if (produced < dst.size) { produced } else { dst.size }
                    if (copyLen > 0) {
                        tempOut.copyTo(dst, 0, 0, copyLen)
                    }
                    return copyLen
                }
            }
            let keyH: CPointerHandle<Byte> = acquireArrayRawData(_key)
            var ivH: ?CPointerHandle<Byte> = None
            let ivPtr = if (!_iv.isEmpty()) {
                let h = acquireArrayRawData(_iv)
                ivH = Some(h)
                h.pointer
            } else {
                CPointer<Byte>()
            }
            let hasAad = optMode == OperationMode.GCM && !_aad.isEmpty()
            var aadH: ?CPointerHandle<Byte> = None
            let aadPtr = if (hasAad) {
                let h = acquireArrayRawData(_aad)
                aadH = Some(h)
                h.pointer
            } else {
                CPointer<Byte>()
            }
            var ctx = CPointer<UInt64>()
            try {
                ctx = cipherCtxNew()
                if (ctx.isNull()) {
                    throw CryptoException("Failed to create cipher context for encryption.")
                }
                encryptInit(ctx, this.cipherPtr, keyH.pointer, ivPtr)
                if (cipherCtxSetPadding(ctx, paddingMode.paddingType) != 1) {
                    throw CryptoException("Failed to set padding mode for encryption.")
                }
                if (hasAad) {
                    let (aadRet, _) = encryptUpdate(ctx, CPointer<Byte>(), aadPtr, _aad.size)
                    if (aadRet != 1) {
                        throw CryptoException("Failed to update AAD for GCM encryption.")
                    }
                }
                var totalOut: Int64 = 0
                if (input.size > 0) {
                    let (updRet, outLen) = encryptUpdate(ctx, outH.pointer, inH.pointer, input.size)
                    if (updRet != 1) {
                        throw CryptoException("Encryption update failed.")
                    }
                    totalOut = Int64(outLen)
                }
                let (finRet, outLen2) = encryptFinalEx(ctx, outH.pointer + totalOut)
                if (finRet != 1) {
                    throw CryptoException("Encryption finalization failed.")
                }
                totalOut += Int64(outLen2)
                if (optMode == OperationMode.GCM) {
                    // 16 = EVP_CTRL_AEAD_GET_TAG (OpenSSL evp.h)
                    if (cipherCtx(ctx, 16, Int32(tagSize), outH.pointer + totalOut) != 1) {
                        throw CryptoException("Failed to get GCM authentication tag.")
                    }
                    totalOut += tagSize
                }
                return totalOut
            } finally {
                releaseArrayRawData(inH)
                releaseArrayRawData(outH)
                releaseArrayRawData(keyH)
                if (let Some(h) <- ivH) {
                    releaseArrayRawData(h)
                }
                if (let Some(h) <- aadH) {
                    releaseArrayRawData(h)
                }
                if (!ctx.isNull()) {
                    cipherCtxFree(ctx)
                }
            }
        }
    }

    public func decrypt(input: Array<Byte>, to!: Array<Byte>): Int64 {
        if (optMode == OperationMode.GCM && input.size < tagSize) {
            throw CryptoException("GCM ciphertext is shorter than the authentication tag.")
        }
        if (input.size > SM4_DIRECT_MAX_INPUT) {
            var inputStream: ByteBuffer = ByteBuffer()
            var outPutStream: ByteBuffer = ByteBuffer()
            inputStream.write(input)
            decrypt(inputStream, outPutStream)
            return outPutStream.read(to)
        }
        let requiredOut = if (optMode == OperationMode.GCM) {
            input.size - tagSize
        } else if (optMode == OperationMode.CTR || optMode == OperationMode.OFB || optMode == OperationMode.CFB) {
            input.size
        } else {
            input.size + SM4_BLOCK_SIZE
        }
        if (to.size >= requiredOut) {
            return decryptArrayDirect(input, to, false)
        }
        let tempOut = Array<Byte>(requiredOut, repeat: 0)
        let produced = decryptArrayDirect(input, tempOut, true)
        let copyLen = if (produced < to.size) { produced } else { to.size }
        if (copyLen > 0) {
            tempOut.copyTo(to, 0, 0, copyLen)
        }
        return copyLen
    }

    private func decryptArrayDirect(input: Array<Byte>, dst: Array<Byte>, knownDisjoint: Bool): Int64 {
        let isGcm = optMode == OperationMode.GCM
        let cipherLen = if (isGcm) { input.size - tagSize } else { input.size }
        let requiredOut = if (isGcm) {
            cipherLen
        } else if (optMode == OperationMode.CTR || optMode == OperationMode.OFB || optMode == OperationMode.CFB) {
            input.size
        } else {
            input.size + SM4_BLOCK_SIZE
        }
        unsafe {
            let inH: CPointerHandle<Byte> = acquireArrayRawData(input)
            let outH: CPointerHandle<Byte> = acquireArrayRawData(dst)
            if (!knownDisjoint && input.size > 0 && dst.size > 0) {
                let inAddr = inH.pointer.toUIntNative()
                let outAddr = outH.pointer.toUIntNative()
                let disjoint = (outAddr + UIntNative(requiredOut) <= inAddr) ||
                    (inAddr + UIntNative(input.size) <= outAddr)
                if (!disjoint) {
                    releaseArrayRawData(outH)
                    releaseArrayRawData(inH)
                    let tempOut = Array<Byte>(requiredOut, repeat: 0)
                    let produced = decryptArrayDirect(input, tempOut, true)
                    let copyLen = if (produced < dst.size) { produced } else { dst.size }
                    if (copyLen > 0) {
                        tempOut.copyTo(dst, 0, 0, copyLen)
                    }
                    return copyLen
                }
            }
            let keyH: CPointerHandle<Byte> = acquireArrayRawData(_key)
            var ivH: ?CPointerHandle<Byte> = None
            let ivPtr = if (!_iv.isEmpty()) {
                let h = acquireArrayRawData(_iv)
                ivH = Some(h)
                h.pointer
            } else {
                CPointer<Byte>()
            }
            let hasAad = isGcm && !_aad.isEmpty()
            var aadH: ?CPointerHandle<Byte> = None
            let aadPtr = if (hasAad) {
                let h = acquireArrayRawData(_aad)
                aadH = Some(h)
                h.pointer
            } else {
                CPointer<Byte>()
            }
            var ctx = CPointer<UInt64>()
            try {
                ctx = cipherCtxNew()
                if (ctx.isNull()) {
                    throw CryptoException("Failed to create cipher context for decryption.")
                }
                decryptInit(ctx, this.cipherPtr, keyH.pointer, ivPtr)
                if (cipherCtxSetPadding(ctx, paddingMode.paddingType) != 1) {
                    throw CryptoException("Failed to set padding mode for decryption.")
                }
                if (hasAad) {
                    let (aadRet, _) = decryptUpdate(ctx, CPointer<Byte>(), aadPtr, _aad.size)
                    if (aadRet != 1) {
                        throw CryptoException("Failed to update AAD for GCM decryption.")
                    }
                }
                var totalOut: Int64 = 0
                if (cipherLen > 0) {
                    let (updRet, outLen) = decryptUpdate(ctx, outH.pointer, inH.pointer, cipherLen)
                    if (updRet != 1) {
                        throw CryptoException("Decryption update failed.")
                    }
                    totalOut = Int64(outLen)
                }
                if (isGcm) {
                    // 17 = EVP_CTRL_AEAD_SET_TAG (OpenSSL evp.h)
                    if (cipherCtx(ctx, 17, Int32(tagSize), inH.pointer + cipherLen) != 1) {
                        if (totalOut > 0) {
                            dst[0..totalOut].fill(0)
                        }
                        throw CryptoException("Failed to set GCM authentication tag.")
                    }
                    let (finRet, outLen2) = decryptFinalEx(ctx, outH.pointer + totalOut)
                    if (finRet != 1) {
                        if (totalOut > 0) {
                            dst[0..totalOut].fill(0)
                        }
                        throw CryptoException("GCM authentication failed: tag verification error.")
                    }
                    totalOut += Int64(outLen2)
                } else {
                    let (finRet, outLen2) = decryptFinalEx(ctx, outH.pointer + totalOut)
                    if (finRet != 1) {
                        throw CryptoException("Decryption finalization failed.")
                    }
                    totalOut += Int64(outLen2)
                }
                return totalOut
            } finally {
                releaseArrayRawData(inH)
                releaseArrayRawData(outH)
                releaseArrayRawData(keyH)
                if (let Some(h) <- ivH) {
                    releaseArrayRawData(h)
                }
                if (let Some(h) <- aadH) {
                    releaseArrayRawData(h)
                }
                if (!ctx.isNull()) {
                    cipherCtxFree(ctx)
                }
            }
        }
    }

    public func encrypt(input: InputStream, output: OutputStream): Unit {
        unsafe {
            let isGcm = optMode == OperationMode.GCM
            var readbuff = Array<Byte>(SM4_BUFFER_SIZE, repeat: 0)
            var writebuff = Array<Byte>(SM4_BUFFER_SIZE + SM4_BLOCK_SIZE, repeat: 0)
            var inBlock: CPointerHandle<Byte> = acquireArrayRawData(readbuff)
            var outBlock: CPointerHandle<Byte> = acquireArrayRawData(writebuff)
            var keyM: CPointerHandle<Byte> = acquireArrayRawData(_key)
            var ivM: ?CPointerHandle<Byte> = None
            let ivPtr = if (!_iv.isEmpty()) {
                let h = acquireArrayRawData(_iv)
                ivM = Some(h)
                h.pointer
            } else {
                CPointer<Byte>()
            }
            let hasAad = isGcm && !_aad.isEmpty()
            var aadM: ?CPointerHandle<Byte> = None
            let aadPtr = if (hasAad) {
                let h = acquireArrayRawData(_aad)
                aadM = Some(h)
                h.pointer
            } else {
                CPointer<Byte>()
            }
            var ctx = CPointer<UInt64>()
            try {
                ctx = cipherCtxNew()
                if (ctx.isNull()) {
                    throw CryptoException("Failed to create cipher context for encryption.")
                }
                encryptInit(ctx, this.cipherPtr, keyM.pointer, ivPtr)
                if (cipherCtxSetPadding(ctx, paddingMode.paddingType) != 1) {
                    throw CryptoException("Failed to set padding mode for encryption.")
                }
                if (hasAad) {
                    let (aadRet, _) = encryptUpdate(ctx, CPointer<Byte>(), aadPtr, _aad.size)
                    if (aadRet != 1) {
                        throw CryptoException("Failed to update AAD for GCM encryption.")
                    }
                }
                var inLen = input.read(readbuff)
                do {
                    let (updRet, outlen) = encryptUpdate(ctx, outBlock.pointer, inBlock.pointer, inLen)
                    if (updRet != 1) {
                        throw CryptoException("Encryption update failed.")
                    }
                    let ptrValue = Int64(outlen)
                    if (ptrValue > 0) {
                        output.write(writebuff[..ptrValue])
                    }
                    inLen = input.read(readbuff)
                } while (inLen > 0)
                let (finRet, outlen2) = encryptFinalEx(ctx, outBlock.pointer)
                if (finRet != 1) {
                    throw CryptoException("Encryption finalization failed.")
                }
                output.write(writebuff[..Int64(outlen2)])

                if (isGcm) {
                    var tag: Array<Byte> = Array<Byte>(tagSize, repeat: 0)
                    let tagM: CPointerHandle<Byte> = acquireArrayRawData(tag)
                    let tagRet = cipherCtx(ctx, 16, Int32(tagSize), tagM.pointer)
                    releaseArrayRawData(tagM)
                    // 16 = EVP_CTRL_AEAD_GET_TAG (OpenSSL evp.h)
                    if (tagRet != 1) {
                        throw CryptoException("Failed to get GCM authentication tag.")
                    }
                    output.write(tag)
                }
            } finally {
                releaseArrayRawData(inBlock)
                releaseArrayRawData(outBlock)
                releaseArrayRawData(keyM)
                if (let Some(h) <- ivM) {
                    releaseArrayRawData(h)
                }
                if (let Some(h) <- aadM) {
                    releaseArrayRawData(h)
                }
                if (!ctx.isNull()) {
                    cipherCtxFree(ctx)
                }
            }
        }
    }

    public func decrypt(input: InputStream, output: OutputStream): Unit {
        unsafe {
            let isGcm = optMode == OperationMode.GCM
            var readbuff = Array<Byte>(SM4_BUFFER_SIZE, repeat: 0)
            var writebuff = Array<Byte>(SM4_BUFFER_SIZE + SM4_BLOCK_SIZE, repeat: 0)
            var inBlock: CPointerHandle<Byte> = acquireArrayRawData(readbuff)
            var outBlock: CPointerHandle<Byte> = acquireArrayRawData(writebuff)
            var keyM: CPointerHandle<Byte> = acquireArrayRawData(_key)
            var ivM: ?CPointerHandle<Byte> = None
            let ivPtr = if (!_iv.isEmpty()) {
                let h = acquireArrayRawData(_iv)
                ivM = Some(h)
                h.pointer
            } else {
                CPointer<Byte>()
            }
            let hasAad = isGcm && !_aad.isEmpty()
            var aadM: ?CPointerHandle<Byte> = None
            let aadPtr = if (hasAad) {
                let h = acquireArrayRawData(_aad)
                aadM = Some(h)
                h.pointer
            } else {
                CPointer<Byte>()
            }
            var ctx = CPointer<UInt64>()
            try {
                ctx = cipherCtxNew()
                if (ctx.isNull()) {
                    throw CryptoException("Failed to create cipher context for decryption.")
                }
                decryptInit(ctx, this.cipherPtr, keyM.pointer, ivPtr)
                if (cipherCtxSetPadding(ctx, paddingMode.paddingType) != 1) {
                    throw CryptoException("Failed to set padding mode for decryption.")
                }
                if (hasAad) {
                    let (aadRet, _) = decryptUpdate(ctx, CPointer<Byte>(), aadPtr, _aad.size)
                    if (aadRet != 1) {
                        throw CryptoException("Failed to update AAD for GCM decryption.")
                    }
                }
                if (isGcm) {
                    let tail = Array<Byte>(tagSize, repeat: 0)
                    var tailLen = 0
                    let decryptedData = ArrayList<Byte>()
                    while (true) {
                        let n = input.read(readbuff)
                        if (n <= 0) {
                            break
                        }
                        if (tailLen + n <= tagSize) {
                            readbuff.copyTo(tail, 0, tailLen, n)
                            tailLen += n
                        } else if (n >= tagSize) {
                            if (tailLen > 0) {
                                let tailH: CPointerHandle<Byte> = acquireArrayRawData(tail)
                                let (ret, outlen) = decryptUpdate(ctx, outBlock.pointer, tailH.pointer, tailLen)
                                releaseArrayRawData(tailH)
                                if (ret != 1) {
                                    throw CryptoException("Decryption update failed.")
                                }
                                if (outlen > 0) {
                                    decryptedData.add(all: writebuff[..Int64(outlen)])
                                }
                            }
                            let cipherFromBuf = n - tagSize
                            if (cipherFromBuf > 0) {
                                let (ret, outlen) = decryptUpdate(ctx, outBlock.pointer, inBlock.pointer, cipherFromBuf)
                                if (ret != 1) {
                                    throw CryptoException("Decryption update failed.")
                                }
                                if (outlen > 0) {
                                    decryptedData.add(all: writebuff[..Int64(outlen)])
                                }
                            }
                            readbuff.copyTo(tail, cipherFromBuf, 0, tagSize)
                            tailLen = tagSize
                        } else {
                            let emitFromTail = tailLen + n - tagSize
                            let keepInTail = tailLen - emitFromTail
                            let tailH: CPointerHandle<Byte> = acquireArrayRawData(tail)
                            let (ret, outlen) = decryptUpdate(ctx, outBlock.pointer, tailH.pointer, emitFromTail)
                            releaseArrayRawData(tailH)
                            if (ret != 1) {
                                throw CryptoException("Decryption update failed.")
                            }
                            if (outlen > 0) {
                                decryptedData.add(all: writebuff[..Int64(outlen)])
                            }
                            for (k in 0..keepInTail) {
                                tail[k] = tail[emitFromTail + k]
                            }
                            readbuff.copyTo(tail, 0, keepInTail, n)
                            tailLen = tagSize
                        }
                    }
                    if (tailLen < tagSize) {
                        throw CryptoException("GCM ciphertext is shorter than the authentication tag.")
                    }
                    let tagM: CPointerHandle<Byte> = acquireArrayRawData(tail)
                    let tagRet = cipherCtx(ctx, 17, Int32(tagSize), tagM.pointer)
                    releaseArrayRawData(tagM)
                    // 17 = EVP_CTRL_AEAD_SET_TAG (OpenSSL evp.h)
                    if (tagRet != 1) {
                        throw CryptoException("Failed to set GCM authentication tag.")
                    }
                    let (finRet, outlen2) = decryptFinalEx(ctx, outBlock.pointer)
                    if (finRet != 1) {
                        throw CryptoException("GCM authentication failed: tag verification error.")
                    }
                    if (outlen2 > 0) {
                        decryptedData.add(all: writebuff[..Int64(outlen2)])
                    }
                    output.write(unsafe { decryptedData.getRawArray()[..decryptedData.size] })
                } else {
                    var inLen = input.read(readbuff)
                    do {
                        let (updRet, outlen) = decryptUpdate(ctx, outBlock.pointer, inBlock.pointer, inLen)
                        if (updRet != 1) {
                            throw CryptoException("Decryption update failed.")
                        }
                        if (outlen > 0) {
                            output.write(writebuff[..Int64(outlen)])
                        }
                        inLen = input.read(readbuff)
                    } while (inLen > 0)
                    let (finRet, outlen2) = decryptFinalEx(ctx, outBlock.pointer)
                    if (finRet != 1) {
                        throw CryptoException("Decryption finalization failed.")
                    }
                    if (outlen2 > 0) {
                        output.write(writebuff[..Int64(outlen2)])
                    }
                }
            } finally {
                releaseArrayRawData(inBlock)
                releaseArrayRawData(outBlock)
                releaseArrayRawData(keyM)
                if (let Some(h) <- ivM) {
                    releaseArrayRawData(h)
                }
                if (let Some(h) <- aadM) {
                    releaseArrayRawData(h)
                }
                if (!ctx.isNull()) {
                    cipherCtxFree(ctx)
                }
            }
        }
    }

    func encryptInit(ctx: CPointer<UInt64>, mType: CPointer<UInt64>, key: CPointer<Byte>, iv: CPointer<Byte>) {
        if (optMode == OperationMode.GCM && ivSize != SM4_GCM_DEFAULT_IV_SIZE) {
            if (encryptInitEx(ctx, mType, CPointer<UInt64>(), CPointer<Byte>(), CPointer<Byte>()) != 1) {
                throw CryptoException("Encryption initialization failed.")
            }
            if (cipherCtx(ctx, AEAD_SET_IVLEN, Int32(ivSize), CPointer<Byte>()) != 1) {
                throw CryptoException("Failed to set IV length for GCM encryption.")
            }
            if (encryptInitEx(ctx, CPointer<UInt64>(), CPointer<UInt64>(), key, iv) != 1) {
                throw CryptoException("Encryption initialization failed.")
            }
        } else {
            if (encryptInitEx(ctx, mType, CPointer<UInt64>(), key, iv) != 1) {
                throw CryptoException("Encryption initialization failed.")
            }
        }
    }
    func decryptInit(ctx: CPointer<UInt64>, mType: CPointer<UInt64>, key: CPointer<Byte>, iv: CPointer<Byte>) {
        if (optMode == OperationMode.GCM && ivSize != SM4_GCM_DEFAULT_IV_SIZE) {
            if (decryptInitEx(ctx, mType, CPointer<UInt64>(), CPointer<Byte>(), CPointer<Byte>()) != 1) {
                throw CryptoException("Decryption initialization failed.")
            }
            if (cipherCtx(ctx, AEAD_SET_IVLEN, Int32(ivSize), CPointer<Byte>()) != 1) {
                throw CryptoException("Failed to set IV length for GCM decryption.")
            }
            if (decryptInitEx(ctx, CPointer<UInt64>(), CPointer<UInt64>(), key, iv) != 1) {
                throw CryptoException("Decryption initialization failed.")
            }
        } else {
            if (decryptInitEx(ctx, mType, CPointer<UInt64>(), key, iv) != 1) {
                throw CryptoException("Decryption initialization failed.")
            }
        }
    }
}

foreign func DYN_EVP_CIPHER_CTX_set_padding(ctx: CPointer<UInt64>, padding: Int64, msg: CPointer<DynMsg>): Int32

foreign func DYN_EVP_sm4_cbc(msg: CPointer<DynMsg>): CPointer<UInt64>

foreign func DYN_EVP_sm4_ecb(msg: CPointer<DynMsg>): CPointer<UInt64>

foreign func DYN_EVP_sm4_ctr(msg: CPointer<DynMsg>): CPointer<UInt64>

foreign func DYN_EVP_sm4_ofb(msg: CPointer<DynMsg>): CPointer<UInt64>

foreign func DYN_EVP_sm4_cfb(msg: CPointer<DynMsg>): CPointer<UInt64>

foreign func DYN_EVP_CIPHER_CTX_free(ctx: CPointer<UInt64>, msg: CPointer<DynMsg>): Unit

foreign func DYN_EVP_CIPHER_free(ctx: CPointer<UInt64>, msg: CPointer<DynMsg>): Unit

foreign func DYN_EVP_CIPHER_CTX_new(msg: CPointer<DynMsg>): CPointer<UInt64>

foreign func DYN_EVP_EncryptInit_ex(ctx: CPointer<UInt64>, mType: CPointer<UInt64>, impl: CPointer<UInt64>,
    key: CPointer<Byte>, iv: CPointer<Byte>, msg: CPointer<DynMsg>): Int32

foreign func DYN_EVP_EncryptUpdate(ctx: CPointer<UInt64>, outPut: CPointer<Byte>, outLen: CPointer<Int32>,
    intPut: CPointer<Byte>, intLen: Int64, msg: CPointer<DynMsg>): Int32

foreign func DYN_EVP_EncryptFinal_ex(ctx: CPointer<UInt64>, outPut: CPointer<Byte>, outLen: CPointer<Int32>,
    msg: CPointer<DynMsg>): Int32

foreign func DYN_EVP_DecryptInit_ex(ctx: CPointer<UInt64>, mType: CPointer<UInt64>, impl: CPointer<UInt64>,
    key: CPointer<Byte>, iv: CPointer<Byte>, msg: CPointer<DynMsg>): Int32

foreign func DYN_EVP_DecryptUpdate(ctx: CPointer<UInt64>, outPut: CPointer<Byte>, outLen: CPointer<Int32>,
    intPut: CPointer<Byte>, intLen: Int64, msg: CPointer<DynMsg>): Int32

foreign func DYN_EVP_DecryptFinal_ex(ctx: CPointer<UInt64>, outPut: CPointer<Byte>, outLen: CPointer<Int32>,
    msg: CPointer<DynMsg>): Int32

foreign func DYN_EVP_CIPHER_fetch(ctx: CPointer<UInt64>, algorithm: CString, properties: CPointer<Byte>,
    msg: CPointer<DynMsg>): CPointer<UInt64>

foreign func DYN_EVP_CIPHER_CTX_ctrl(ctx: CPointer<UInt64>, paramsType: Int32, arg: Int32, ptr: CPointer<Byte>,
    msg: CPointer<DynMsg>): Int32

func cipherCtx(ctx: CPointer<UInt64>, paramsType: Int32, arg: Int32, ptr: CPointer<Byte>): Int32 {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_EVP_CIPHER_CTX_ctrl(ctx, paramsType, arg, ptr, inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func cipherFetch(ctx: CPointer<UInt64>, algorithm: CString, properties: CPointer<Byte>): CPointer<UInt64> {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_EVP_CIPHER_fetch(ctx, algorithm, properties, inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func cipherCtxSetPadding(ctx: CPointer<UInt64>, padding: Int64): Int32 {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_EVP_CIPHER_CTX_set_padding(ctx, padding, inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func cipherCtxFree(ctx: CPointer<UInt64>): Unit {
    var dynMsg = DynMsg()
    unsafe { DYN_EVP_CIPHER_CTX_free(ctx, inout dynMsg) }
    checkDynMsg(dynMsg)
}

func cipherFree(ctx: CPointer<UInt64>): Unit {
    var dynMsg = DynMsg()
    unsafe { DYN_EVP_CIPHER_free(ctx, inout dynMsg) }
    checkDynMsg(dynMsg)
}

func cipherCtxNew(): CPointer<UInt64> {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_EVP_CIPHER_CTX_new(inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func encryptInitEx(ctx: CPointer<UInt64>, mType: CPointer<UInt64>, impl: CPointer<UInt64>, key: CPointer<Byte>,
    iv: CPointer<Byte>): Int32 {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_EVP_EncryptInit_ex(ctx, mType, impl, key, iv, inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func encryptUpdate(ctx: CPointer<UInt64>, outPut: CPointer<Byte>, intPut: CPointer<Byte>,
    intLen: Int64): (Int32, Int32) {
    var dynMsg = DynMsg()
    var outLen: Int32 = 0
    let res = unsafe { DYN_EVP_EncryptUpdate(ctx, outPut, inout outLen, intPut, intLen, inout dynMsg) }
    checkDynMsg(dynMsg)
    return (res, outLen)
}

func encryptFinalEx(ctx: CPointer<UInt64>, outPut: CPointer<Byte>): (Int32, Int32) {
    var dynMsg = DynMsg()
    var outLen: Int32 = 0
    let res = unsafe { DYN_EVP_EncryptFinal_ex(ctx, outPut, inout outLen, inout dynMsg) }
    checkDynMsg(dynMsg)
    return (res, outLen)
}

func decryptInitEx(ctx: CPointer<UInt64>, mType: CPointer<UInt64>, impl: CPointer<UInt64>, key: CPointer<Byte>,
    iv: CPointer<Byte>): Int32 {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_EVP_DecryptInit_ex(ctx, mType, impl, key, iv, inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func decryptUpdate(ctx: CPointer<UInt64>, outPut: CPointer<Byte>, intPut: CPointer<Byte>,
    intLen: Int64): (Int32, Int32) {
    var dynMsg = DynMsg()
    var outLen: Int32 = 0
    let res = unsafe { DYN_EVP_DecryptUpdate(ctx, outPut, inout outLen, intPut, intLen, inout dynMsg) }
    checkDynMsg(dynMsg)
    return (res, outLen)
}

func decryptFinalEx(ctx: CPointer<UInt64>, outPut: CPointer<Byte>): (Int32, Int32) {
    var dynMsg = DynMsg()
    var outLen: Int32 = 0
    let res = unsafe { DYN_EVP_DecryptFinal_ex(ctx, outPut, inout outLen, inout dynMsg) }
    checkDynMsg(dynMsg)
    return (res, outLen)
}

func checkDynMsg(dynMsg: DynMsg): Unit {
    if (!dynMsg.found) {
        let funcName = unsafe { CString(dynMsg.funcName).toString() }
        throw CryptoException("Cannot load OpenSSL library or function '${funcName}'.")
    }
}
