/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.crypto.x509



import std.core.StringBuilder
import std.time.DateTime
import std.collection.*
import stdx.encoding.hex.toHexString
import stdx.crypto.common.*

const NULL_BYTE = "\0"

extend<T> CPointer<T> {
    func ifNotNull<R>(block: (CPointer<T>) -> R): ?R {
        if (isNull()) {
            None
        } else {
            block(this)
        }
    }
}

extend<T> Option<T> {
    func exists() {
        match (this) {
            case Some(_) => true
            case None => false
        }
    }

    func missing() {
        !exists()
    }
}

public class X509Exception <: Exception {
    public init() {
        super()
    }

    public init(message: String) {
        super(message)
    }

    protected override func getClassName(): String {
        return "X509Exception"
    }
}

func runOnRawPtr<T, R>(data: Array<T>, action: (CPointer<T>, UIntNative) -> R): R where T <: CType {
    unsafe {
        let handle = acquireArrayRawData(data)
        try {
            return action(handle.pointer, UIntNative(data.size))
        } finally {
            releaseArrayRawData(handle)
        }
    }
}

func getRawPubKey(key: PublicKey): CPointer<Unit> {
    var data = key.encodeToDer().body
    unsafe {
        var keyPtr = CPointer<Unit>()
        let dataHandle: CPointerHandle<Byte> = acquireArrayRawData(data)
        try (pubPtr = malloc<CPointer<Byte>>()) {
            pubPtr.pointer.write(dataHandle.pointer)
            keyPtr = getPubKeyPtr(pubPtr.pointer, data.size)
            if (keyPtr.isNull()) {
                throw X509Exception("Failed to load public key.")
            }
        } finally {
            releaseArrayRawData(dataHandle)
        }
        keyPtr
    }
}

func getRawPriKey(key: PrivateKey): CPointer<Unit> {
    var data = key.encodeToDer().body
    unsafe {
        var keyPtr = CPointer<Unit>()
        let dataHandle: CPointerHandle<Byte> = acquireArrayRawData(data)
        try (priPtr = malloc<CPointer<Byte>>()) {
            priPtr.pointer.write(dataHandle.pointer)
            keyPtr = getPriKeyPtr(priPtr.pointer, data.size)
            if (keyPtr.isNull()) {
                throw X509Exception("Failed to load private key.")
            }
        } finally {
            releaseArrayRawData(dataHandle)
        }
        keyPtr
    }
}

func getRawName(name: X509Name): CPointer<Unit> {
    var data = name.blob.blob.body
    unsafe {
        var namePtr = CPointer<Unit>()
        let dataHandle: CPointerHandle<Byte> = acquireArrayRawData(data)
        try (priPtr = malloc<CPointer<Byte>>()) {
            priPtr.pointer.write(dataHandle.pointer)
            namePtr = getNamePtr(priPtr.pointer, data.size)
            if (namePtr.isNull()) {
                throw X509Exception("Failed to load X509Name.")
            }
        } finally {
            releaseArrayRawData(dataHandle)
        }
        namePtr
    }
}

func getCertBody(cert: CPointer<Unit>): Array<Byte> {
    unsafe {
        var certlen = getCertLen(cert, CPointer<CPointer<Byte>>())
        if (certlen < 0) {
            throw X509Exception("Failed to initialize X509.")
        }
        let expectedLen = certlen
        var certBody = Array<Byte>(Int64(certlen), repeat: 0)
        let data: CPointerHandle<Byte> = acquireArrayRawData(certBody)
        try (certPtr = malloc<CPointer<Byte>>()) {
            certPtr.pointer.write(data.pointer)
            certlen = getCertLen(cert, certPtr.pointer)
            if (certlen < 0) {
                throw X509Exception("Failed to initialize X509.")
            }
            if (certlen != expectedLen) {
                throw X509Exception("Failed to initialize X509: DER length mismatch.")
            }
        } finally {
            releaseArrayRawData(data)
        }
        certBody
    }
}

let KEY_USAGE_STRINGS: Array<(String, String)> = [
    ("EncipherOnly", "Encipher Only"),
    ("CRLSign", "CRL Sign"),
    ("CertSign", "Certificate Sign"),
    ("KeyAgreement", "Key Agreement"),
    ("DataEncipherment", "Data Encipherment"),
    ("KeyEncipherment", "Key Encipherment"),
    ("NonRepudiation", "Non Repudiation"),
    ("DigitalSignature", "Digital Signature"),
    ("DecipherOnly", "Decipher Only")
]
let EXT_KEY_USAGE_STRINGS: Array<(String, String)> = [
    ("AnyKey", "anyExtendedKeyUsage"),
    ("ServerAuth", "TLS Web Server Authentication"),
    ("ClientAuth", "TLS Web Client Authentication"),
    ("EmailProtection", "E-mail Protection"),
    ("CodeSigning", "Code Signing"),
    ("OCSPSigning", "OCSP Signing"),
    ("TimeStamping", "Time Stamping")
]

func setTimeString(strBuilder: StringBuilder, timeString: String) {
    if (timeString.size == 1) {
        strBuilder.append("0")
    }
    strBuilder.append(timeString)
}

func getTimeString(data: DateTime): String {
    let zData = data.inUTC()
    let strBuilder = StringBuilder()
    let year = zData.year
    if (year >= 1950 && year <= 2049) {
        setTimeString(strBuilder, (year % 100).toString())
    } else {
        let yearStr = year.toString()
        for (_ in 0..(4 - yearStr.size)) {
            strBuilder.append("0")
        }
        strBuilder.append(yearStr)
    }
    setTimeString(strBuilder, zData.month.toInteger().toString())
    setTimeString(strBuilder, zData.dayOfMonth.toString())
    setTimeString(strBuilder, zData.hour.toString())
    setTimeString(strBuilder, zData.minute.toString())
    setTimeString(strBuilder, zData.second.toString())
    strBuilder.append("Z")
    strBuilder.toString()
}

func formIpv6(ipAddress: IP) {
    const IPV6_STR_LEN = 8
    var arr = Array<String>(IPV6_STR_LEN, repeat: "")
    const UNIT_SIZE = 2
    for (i in 0..arr.size) {
        arr[i] = toHexString(ipAddress[UNIT_SIZE * i]) + toHexString(ipAddress[UNIT_SIZE * i + 1])
    }
    return arr |> collectString<String>(delimiter: ":")
}

func ipAddressToString(ipAddress: IP): String {
    match (ipAddress.size) {
        // IPv4
        case 4 => return ipAddress |> collectString<Byte>(delimiter: ".")
        // IPv6
        case 16 => return formIpv6(ipAddress)
        case _ => throw X509Exception("Invalid IP address length: expected '4' or '16', got '${ipAddress.size}'.")
    }
}

func getAltNameString(dnsNames: Array<String>, emails: Array<String>, ips: Array<IP>) {
    var strBuilder = StringBuilder()
    let dnsName = "DNS:"
    let emailName = "email:"
    let ipName = "IP:"
    addString(strBuilder, dnsNames, dnsName)
    addString(strBuilder, emails, emailName)
    addString(strBuilder, Array(ips.size, {i => ipAddressToString(ips[i])}), ipName)
    strBuilder.toString()
}

/* OpenSSL reads names as C strings, so it would silently use only the part before a NUL. */
func checkNameHasNoNul(name: String): Unit {
    if (name.contains("\0")) {
        throw X509Exception("Invalid name: it contains a NUL character.")
    }
}

/*
 * OpenSSL parses the joined names as a list: a comma starts another name of any type, and a line break ends the list.
 */
private func checkAltName(name: String): Unit {
    checkNameHasNoNul(name)
    if (name.contains(",") || name.contains("\n") || name.contains("\r")) {
        throw X509Exception("Invalid alternative name: it contains a comma or a line break.")
    }
}

func addString(strBuilder: StringBuilder, extensions: Array<String>, name: String) {
    for (i in 0..extensions.size) {
        if (i == 0 && strBuilder.size != 0) {
            strBuilder.append(", ")
        }
        checkAltName(extensions[i])
        strBuilder.append(name)
        strBuilder.append(extensions[i])
        if (i != extensions.size - 1) {
            strBuilder.append(", ")
        }
    }
}

func getKeyUsageString(usages: ?KeyUsage) {
    var res: String
    match (usages) {
        case None => res = ""
        case Some(usage) => res = usage.toString()
    }
    for (stringTuple in KEY_USAGE_STRINGS) {
        res = res.replace(stringTuple[0], stringTuple[1])
    }
    res
}

func getExtKeyUsageString(usages: ?ExtKeyUsage) {
    var res: String
    match (usages) {
        case None => res = ""
        case Some(usage) => res = usage.toString()
    }
    for (stringTuple in EXT_KEY_USAGE_STRINGS) {
        res = res.replace(stringTuple[0], stringTuple[1])
    }
    res
}

func getDigest(signatureAlgorithm: ?SignatureAlgorithm) {
    match (signatureAlgorithm) {
        case None => unsafe { sha256() }
        case Some(signatureAlgorithm) => signatureAlgorithm.getDigest()
    }
}

func getKeyType(signatureAlgorithm: ?SignatureAlgorithm) {
    match (signatureAlgorithm) {
        case None => Int32(0)
        case Some(signatureAlgorithm) => signatureAlgorithm.getKeyType()
    }
}

func x509MallocOrThrow<T>(count!: Int64 = 1): CPointer<T> where T <: CType {
    let result: CPointer<T> = LibC.malloc<T>(count: count)
    if (result.isNull()) {
        throw X509Exception("Failed to allocate memory.")
    }
    unsafe {
        for (i in 0..count) {
            result.write(i, zeroValue<T>())
        }
    }
    result
}

@When[os == "Windows"]
foreign func DYN_CJ_SystemRootCerts(msg: CPointer<DynMsg>): CString

@When[os == "Windows"]
func CJ_SystemRootCerts(): CString {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_CJ_SystemRootCerts(inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

foreign {
    func DYN_EVP_md5(msg: CPointer<DynMsg>): CPointer<Unit>

    func DYN_EVP_sha1(msg: CPointer<DynMsg>): CPointer<Unit>

    func DYN_EVP_sha256(msg: CPointer<DynMsg>): CPointer<Unit>

    func DYN_EVP_sha384(msg: CPointer<DynMsg>): CPointer<Unit>

    func DYN_EVP_sha512(msg: CPointer<DynMsg>): CPointer<Unit>

    func DYN_i2d_X509(name: CPointer<Byte>, c: CPointer<CPointer<Byte>>, msg: CPointer<DynMsg>): Int32

    func DYN_CJCreateCert(
        pubKey: CPointer<Unit>,
        priKey: CPointer<Unit>,
        issuer: CPointer<Unit>,
        subject: CPointer<Unit>,
        digest: CPointer<Unit>,
        certInfo: CPointer<X509CertInfo>,
        msg: CPointer<DynMsg>
    ): CPointer<Unit>

    func DYN_CJGetCertLen(cert: CPointer<Unit>, out: CPointer<CPointer<Byte>>, msg: CPointer<DynMsg>): Int32

    func DYN_CJCertFree(cert: CPointer<Unit>, msg: CPointer<DynMsg>): Unit

    func DYN_CJKeyFree(key: CPointer<Unit>, msg: CPointer<DynMsg>): Unit

    func DYN_CJGetPubKeyPtr(pubKey: CPointer<CPointer<Byte>>, length: IntNative, msg: CPointer<DynMsg>): CPointer<Unit>

    func DYN_CJGetPriKeyPtr(priKey: CPointer<CPointer<Byte>>, length: IntNative, msg: CPointer<DynMsg>): CPointer<Unit>

    func DYN_CJGetNamePtr(nameKey: CPointer<CPointer<Byte>>, lenght: IntNative, msg: CPointer<DynMsg>): CPointer<Unit>

    func DYN_CJCheckKeyType(key: CPointer<Unit>, keyType: Int32, msg: CPointer<DynMsg>): Bool

    func DYN_CJGetX509DnsNames(
        derBlob: CPointer<Byte>,
        length: UIntNative,
        result: CPointer<ByteArrayResult>,
        msg: CPointer<DynMsg>
    ): Unit

    func DYN_CJGetX509EmailAddresses(
        derBlob: CPointer<Byte>,
        length: UIntNative,
        result: CPointer<ByteArrayResult>,
        msg: CPointer<DynMsg>
    ): Unit

    func DYN_CJGetX509IpAddresses(
        derBlob: CPointer<Byte>,
        length: UIntNative,
        result: CPointer<ByteArrayResult>,
        msg: CPointer<DynMsg>
    ): Unit

    func DYN_CJGetX509KeyUsage(derBlob: CPointer<Byte>, length: UIntNative, msg: CPointer<DynMsg>): UInt16

    func DYN_CJGetX509ExtKeyUsage(
        derBlob: CPointer<Byte>,
        length: UIntNative,
        result: CPointer<UInt16Result>,
        msg: CPointer<DynMsg>
    ): Int32

    func DYN_CJX509ReqNew(msg: CPointer<DynMsg>): CPointer<Unit>

    func DYN_CJX509ReqFree(req: CPointer<Unit>, msg: CPointer<DynMsg>): Unit

    func DYN_CJGetX509ReqDer(req: CPointer<Unit>, c: CPointer<CPointer<Byte>>, msg: CPointer<DynMsg>): Int32

    func DYN_OPENSSL_sk_num(nameStack: CPointer<Unit>, msg: CPointer<DynMsg>): Int32

    func DYN_CJLoadPrivateKey(c: CPointer<CPointer<Byte>>, length: Int64, msg: CPointer<DynMsg>): CPointer<Unit>

    func DYN_CJX509ReqSetSubject(req: CPointer<Unit>, name: CPointer<Unit>, msg: CPointer<DynMsg>): Int32

    func DYN_CJX509ReqSetPubkey(req: CPointer<Unit>, pkey: CPointer<Unit>, msg: CPointer<DynMsg>): Int32

    func DYN_CJX509ReqSign(req: CPointer<Unit>, pkey: CPointer<Unit>, md: CPointer<Unit>, msg: CPointer<DynMsg>): Int32

    func DYN_CJNameStackNew(msg: CPointer<DynMsg>): CPointer<Unit>

    func DYN_CJNameStackFree(nameStack: CPointer<Unit>, msg: CPointer<DynMsg>): Unit

    func DYN_CJAddName(nameStack: CPointer<Unit>, nid: Int32, value: CString, msg: CPointer<DynMsg>): Int32

    func DYN_CJReqAddExtension(req: CPointer<Unit>, nameStack: CPointer<Unit>, msg: CPointer<DynMsg>): Int32

    func DYN_CJVerifyX509Cert(
        cert: CPointer<RawX509Cert>,
        roots: CPointer<RawX509CertArray>,
        intermediates: CPointer<RawX509CertArray>,
        verifyTime: Int64,
        msg: CPointer<DynMsg>
    ): Int32

    func DYN_CJGetX509CsrDnsNames(
        derBlob: CPointer<Byte>,
        length: UIntNative,
        result: CPointer<ByteArrayResult>,
        msg: CPointer<DynMsg>
    ): Unit

    func DYN_CJGetX509CsrEmailAddresses(
        derBlob: CPointer<Byte>,
        length: UIntNative,
        result: CPointer<ByteArrayResult>,
        msg: CPointer<DynMsg>
    ): Unit

    func DYN_CJGetX509CsrIpAddresses(
        derBlob: CPointer<Byte>,
        length: UIntNative,
        result: CPointer<ByteArrayResult>,
        msg: CPointer<DynMsg>
    ): Unit

    // return type CPointer<Unit> map to C type (X509_NAME *)
    func DYN_CJNameNew(msg: CPointer<DynMsg>): CPointer<Unit>

    // name type CPointer<Unit> map to C type (X509_NAME *)
    func DYN_CJNameFree(name: CPointer<Unit>, msg: CPointer<DynMsg>): Unit

    // name type CPointer<Unit> map to C type (X509_NAME *)
    func DYN_CJX509NameAddEntry(
        name: CPointer<Unit>,
        field: CString,
        nameType: Int32,
        bytes: CString,
        msg: CPointer<DynMsg>
    ): Int32

    // name type CPointer<Unit> map to C type (X509_NAME *)
    func DYN_CJGetNameDer(name: CPointer<Unit>, c: CPointer<CPointer<Byte>>, msg: CPointer<DynMsg>): Int32
}

func md5(): CPointer<Unit> {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_EVP_md5(inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func sha1(): CPointer<Unit> {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_EVP_sha1(inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func sha256(): CPointer<Unit> {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_EVP_sha256(inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func sha384(): CPointer<Unit> {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_EVP_sha384(inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func sha512(): CPointer<Unit> {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_EVP_sha512(inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func checkKeyType(key: CPointer<Unit>, keyType: Int32): Bool {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_CJCheckKeyType(key, keyType, inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func getNameDer(name: CPointer<Unit>, c: CPointer<CPointer<Byte>>): Int32 {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_CJGetNameDer(name, c, inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func getNamePtr(nameKey: CPointer<CPointer<Byte>>, lenght: Int64): CPointer<Unit> {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_CJGetNamePtr(nameKey, IntNative(lenght), inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func x509ReqSign(req: CPointer<Unit>, pkey: CPointer<Unit>, md: CPointer<Unit>): Int32 {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_CJX509ReqSign(req, pkey, md, inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func x509ReqSetPubkey(req: CPointer<Unit>, pkey: CPointer<Unit>): Int32 {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_CJX509ReqSetPubkey(req, pkey, inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func x509ReqSetSubject(req: CPointer<Unit>, name: CPointer<Unit>): Int32 {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_CJX509ReqSetSubject(req, name, inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func getX509ReqDer(req: CPointer<Unit>, c: CPointer<CPointer<Byte>>): Int32 {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_CJGetX509ReqDer(req, c, inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func x509ReqFree(req: CPointer<Unit>): Unit {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_CJX509ReqFree(req, inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func x509ReqNew(): CPointer<Unit> {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_CJX509ReqNew(inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func x509NameAddEntry(
    name: CPointer<Unit>,
    field: CString,
    nameType: Int32,
    bytes: CString
): Int32 {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_CJX509NameAddEntry(name, field, nameType, bytes, inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func nameFree(name: CPointer<Unit>): Unit {
    var dynMsg = DynMsg()
    unsafe { DYN_CJNameFree(name, inout dynMsg) }
    checkDynMsg(dynMsg)
}

func nameNew(): CPointer<Unit> {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_CJNameNew(inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func reqAddExtension(req: CPointer<Unit>, nameStack: CPointer<Unit>): Int32 {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_CJReqAddExtension(req, nameStack, inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func addName(nameStack: CPointer<Unit>, nid: Int32, value: CString): Int32 {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_CJAddName(nameStack, nid, value, inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func nameStackNew(): CPointer<Unit> {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_CJNameStackNew(inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func nameStackFree(nameStack: CPointer<Unit>): Unit {
    var dynMsg = DynMsg()
    unsafe { DYN_CJNameStackFree(nameStack, inout dynMsg) }
    checkDynMsg(dynMsg)
}

func getX509CsrDnsNames(derBlob: CPointer<Byte>, length: UIntNative, result: CPointer<ByteArrayResult>): Unit {
    var dynMsg = DynMsg()
    unsafe { DYN_CJGetX509CsrDnsNames(derBlob, length, result, inout dynMsg) }
    checkDynMsg(dynMsg)
}

func getX509CsrEmailAddresses(derBlob: CPointer<Byte>, length: UIntNative, result: CPointer<ByteArrayResult>): Unit {
    var dynMsg = DynMsg()
    unsafe { DYN_CJGetX509CsrEmailAddresses(derBlob, length, result, inout dynMsg) }
    checkDynMsg(dynMsg)
}

func getX509CsrIpAddresses(derBlob: CPointer<Byte>, length: UIntNative, result: CPointer<ByteArrayResult>): Unit {
    var dynMsg = DynMsg()
    unsafe { DYN_CJGetX509CsrIpAddresses(derBlob, length, result, inout dynMsg) }
    checkDynMsg(dynMsg)
}

func verifyX509Cert(
    cert: CPointer<RawX509Cert>,
    roots: CPointer<RawX509CertArray>,
    intermediates: CPointer<RawX509CertArray>,
    verifyTime: Int64
): Int32 {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_CJVerifyX509Cert(cert, roots, intermediates, verifyTime, inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func getX509ExtKeyUsage(derBlob: CPointer<Byte>, length: UIntNative, result: CPointer<UInt16Result>): Unit {
    var dynMsg = DynMsg()
    let ret = unsafe { DYN_CJGetX509ExtKeyUsage(derBlob, length, result, inout dynMsg) }
    checkDynMsg(dynMsg)
    if (ret != 1) {
        throw X509Exception("Failed to get the extended key usage of the X509 certificate.")
    }
}

func stackNameNum(nameStack: CPointer<Unit>): Int32 {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_OPENSSL_sk_num(nameStack, inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func getX509KeyUsage(derBlob: CPointer<Byte>, length: UIntNative): UInt16 {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_CJGetX509KeyUsage(derBlob, length, inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func createCert(
    pubKey: CPointer<Unit>,
    priKey: CPointer<Unit>,
    issuer: CPointer<Unit>,
    subject: CPointer<Unit>,
    digest: CPointer<Unit>,
    certInfo: CPointer<X509CertInfo>
): CPointer<Unit> {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_CJCreateCert(pubKey, priKey, issuer, subject, digest, certInfo, inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func getX509IpAddresses(derBlob: CPointer<Byte>, length: UIntNative, result: CPointer<ByteArrayResult>): Unit {
    var dynMsg = DynMsg()
    unsafe { DYN_CJGetX509IpAddresses(derBlob, length, result, inout dynMsg) }
    checkDynMsg(dynMsg)
}

func getX509EmailAddresses(derBlob: CPointer<Byte>, length: UIntNative, result: CPointer<ByteArrayResult>): Unit {
    var dynMsg = DynMsg()
    unsafe { DYN_CJGetX509EmailAddresses(derBlob, length, result, inout dynMsg) }
    checkDynMsg(dynMsg)
}

func getX509DnsNames(derBlob: CPointer<Byte>, length: UIntNative, result: CPointer<ByteArrayResult>): Unit {
    var dynMsg = DynMsg()
    unsafe { DYN_CJGetX509DnsNames(derBlob, length, result, inout dynMsg) }
    checkDynMsg(dynMsg)
}

func getPriKeyPtr(priKey: CPointer<CPointer<Byte>>, length: Int64) {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_CJGetPriKeyPtr(priKey, IntNative(length), inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func getCertLen(cert: CPointer<Unit>, out: CPointer<CPointer<Byte>>): Int32 {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_CJGetCertLen(cert, out, inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func certFree(cert: CPointer<Unit>): Unit {
    var dynMsg = DynMsg()
    unsafe { DYN_CJCertFree(cert, inout dynMsg) }
    checkDynMsg(dynMsg)
}

func keyFree(cert: CPointer<Unit>): Unit {
    var dynMsg = DynMsg()
    unsafe { DYN_CJKeyFree(cert, inout dynMsg) }
    checkDynMsg(dynMsg)
}

func getPubKeyPtr(pubKey: CPointer<CPointer<Byte>>, length: Int64): CPointer<Unit> {
    var dynMsg = DynMsg()
    let res = unsafe { DYN_CJGetPubKeyPtr(pubKey, IntNative(length), inout dynMsg) }
    checkDynMsg(dynMsg)
    return res
}

func checkDynMsg(dynMsg: DynMsg): Unit {
    if (!dynMsg.found) {
        let funcName = unsafe { CString(dynMsg.funcName).toString() }
        throw X509Exception("Cannot load OpenSSL library or function '${funcName}'.")
    }
}

@C
struct DynMsg {
    var found = true
    var funcName = CPointer<UInt8>()
}
