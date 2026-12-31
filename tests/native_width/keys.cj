// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package stdx.crypto.x509

import stdx.crypto.keys.*

func check(ok: Bool, what: String): Unit {
    if (!ok) {
        throw Exception(what)
    }
}

// Round trips through every OpenSSL call that takes a long, size_t or size_t* length.
main() {
    let data = "native width".toArray()

    let sm2 = SM2PrivateKey.decodeDer(SM2PrivateKey().encodeToDer())
    let sm2Public = SM2PublicKey.decodeDer(SM2PublicKey(sm2).encodeToDer())
    let signature = sm2.sign(data)
    check(signature.size > 0 && signature.size <= 72, "SM2 signature has ${signature.size} bytes")
    check(sm2Public.verify(data, signature), "SM2 signature was rejected")
    check(!sm2Public.verify("other".toArray(), signature), "SM2 accepted a wrong message")
    check(sm2.decrypt(sm2Public.encrypt(data)) == data, "SM2 decryption changed the data")

    let ecdsa = ECDSAPrivateKey(P256)
    check(getRawPubKey(ECDSAPublicKey(ecdsa)).isNotNull(), "OpenSSL rejected a public key")
    check(getRawPriKey(ecdsa).isNotNull(), "OpenSSL rejected a private key")
    check(getRawName(X509Name(commonName: "native width")).isNotNull(), "OpenSSL rejected a name")
    println("PASS keys")
}
