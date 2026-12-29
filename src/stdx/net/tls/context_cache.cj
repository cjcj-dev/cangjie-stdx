/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.tls

import std.io.IOStream
import std.sync.*
import std.time.MonoTime
import stdx.crypto.common.*
import stdx.crypto.digest.SHA256
import stdx.crypto.x509.*
import stdx.net.tls.common.*

// Snapshot the values actually passed to OpenSSL. Config structs can share mutable
// arrays and maps, and PrivateKey implementations may return different DER on each call.
// Never keep the private key bytes or a socket's callbacks in the cache.
private class ContextKey {
    let versions: Array<TlsVersion>
    let alpn: Array<String>
    let suites12: ?Array<String>
    let suites13: ?Array<String>
    let chain: Array<DerBlob>
    let roots: ?Array<DerBlob>
    let trustAll: Bool
    let keyDigest: Array<Byte>

    ContextKey(cfg: TlsConfig, certs: Array<X509Certificate>, key: Array<Byte>,
        let level: Int32, let keylog: Bool, let identity: ?TlsClientIdentificationMode,
        let session: ?TlsServerSession, let dh: ?DerBlob, let signatures: ?Array<SignatureAlgorithm>) {
        versions = cfg.supportedVersions.clone()
        alpn = cfg.supportedAlpnProtocols.clone()
        suites12 = cfg.supportedCipherSuites.get(V1_2)?.clone()
        suites13 = cfg.supportedCipherSuites.get(V1_3)?.clone()
        chain = certs.map({c => DerBlob(c.encodeToDer().body)})
        trustAll = match (cfg.verifyMode) {
            case TrustAll => true
            case _ => false
        }
        roots = match (cfg.verifyMode) {
            case CustomCA(items) => items.map({c =>
                let cert = c as X509Certificate ?? throw TlsException("Invalid argument 'items': expected X509Certificate type.")
                DerBlob(cert.encodeToDer().body)
            })
            case _ => None
        }
        keyDigest = if (key.isEmpty()) {
            Array<Byte>()
        } else {
            let hash = SHA256()
            hash.write(key)
            hash.finish()
        }
    }

    func sameRole(mode: ?TlsClientIdentificationMode): Bool {
        match ((identity, mode)) {
            case (None, None) | (Some(Disabled), Some(Disabled)) |
                (Some(Optional), Some(Optional)) | (Some(Required), Some(Required)) => true
            case _ => false
        }
    }

    func matches(other: ContextKey): Bool {
        // None for identity denotes the client. Equal session names are NOT
        // sufficient to share ticket keys or the stateful session store.
        sameRole(other.identity) && level == other.level && keylog == other.keylog &&
            match ((session, other.session)) {
                case (Some(a), Some(b)) => refEq(a, b)
                case (None, None) => true
                case _ => false
            } &&
            trustAll == other.trustAll && versions == other.versions && alpn == other.alpn &&
            suites12 == other.suites12 && suites13 == other.suites13 && signatures == other.signatures &&
            keyDigest == other.keyDigest &&
            chain == other.chain && roots == other.roots && dh == other.dh
    }

    func configure(ctx: TlsContext, key: Array<Byte>, verify: CertificateVerifyMode, tickets: Bool) {
        if (let Some(items) <- roots) {
            ctx.configureVerifyMode(CustomCA(items.map({d => X509Certificate.decodeFromDer(d)})))
        } else {
            ctx.configureVerifyMode(verify)
        }
        ctx.configureSecurityLevel(level)
        if (let Some(mode) <- identity) {
            ctx.configureClientIdentification(mode)
        }
        if (identity.isSome() || !chain.isEmpty() || !key.isEmpty()) {
            ctx.setCertificateChainAndPrivateKey(chain, key)
        }
        ctx.withContext<Unit> { native, _ =>
            if (identity.isSome()) {
                ctx.setDHParamDer(dh)
                enableSNI(native)
            }
            setProtoVersions(native, versions)
            if (isVersionEnabled(versions, V1_2) && let Some(list) <- suites12) {
                setCipherSuitesV1_2(native, list)
            }
            if (isVersionEnabled(versions, V1_3) && let Some(list) <- suites13) {
                setCipherSuitesV1_3(native, list)
            }
            if (!alpn.isEmpty()) {
                if (identity.isSome()) {
                    setServerAlpnProtos(native, alpn)
                } else {
                    setClientAlpnProtos(native, alpn)
                }
            }
            if (let Some(list) <- signatures) {
                setClientSignatureAlgorithms(native, list)
            }
            if (identity.isSome()) {
                setServerSessionId(native, session?.name ?? "", stateful: session.isSome() && !tickets)
            }
        }
    }
}

private class CachedContext {
    let created = MonoTime.now()
    CachedContext(let key: ContextKey, let context: TlsContext) {}
}

class ContextCache {
    private static let lock = Mutex()
    private static let entries = Array<?CachedContext>(16, repeat: None)
    private static var next = 0
    // Bound the age of implicit system trust and rotate ticket keys even on hot entries.
    private static let lifetime = Duration.minute
    private static var sweeping = false

    // Also retire inactive contexts when there is no subsequent handshake.
    private static func sweep(): ?Duration {
        synchronized(lock) {
            let now = MonoTime.now()
            var delay = lifetime
            sweeping = false
            for (i in 0..entries.size) {
                if (let Some(entry) <- entries[i]) {
                    let age = now - entry.created
                    if (age >= lifetime) {
                        entries[i] = None
                        entry.context.close()
                    } else {
                        sweeping = true
                        if (lifetime - age < delay) {
                            delay = lifetime - age
                        }
                    }
                }
            }
            if (sweeping) { Some(delay) } else { None }
        }
    }

    static func client(socket: IOStream, cfg: TlsClientConfig): TlsRawSocket {
        let cert = cfg.clientCertificate
        if (let Some((chain, _)) <- cert && chain.isEmpty()) {
            throw IllegalArgumentException("Invalid argument 'chain': is empty.")
        }
        let key = cert?[1].encodeToDer().body ?? Array<Byte>()
        try {
            let snapshot = ContextKey(cfg, cert?[0] ?? [], key, cfg.securityLevel, cfg.keylogCallback.isSome(),
                None, None, None, cfg.signatureAlgorithms?.clone())
            return stream(socket, snapshot, key, cfg.verifyMode)
        } finally {
            key.fill(0)
        }
    }

    static func server(socket: IOStream, cfg: TlsServerConfig, session: ?TlsServerSession): TlsRawSocket {
        let (chain, privateKey) = cfg.serverCertificate
        let key = privateKey.encodeToDer().body
        try {
            let dh = cfg.dhParameters.map({p => DerBlob(p.encodeToDer().body)})
            let snapshot = ContextKey(cfg, chain, key, cfg.securityLevel, cfg.keylogCallback.isSome(),
                cfg.clientIdentityRequired, session, dh, None)
            return stream(socket, snapshot, key, cfg.verifyMode)
        } finally {
            key.fill(0)
        }
    }

    // Hold the cache lock until SSL_new takes its own native reference. No
    // handshake or transport I/O runs under this lock. Eviction drops only
    // the cache's reference, and existing SSL instances remain usable.
    private static func lookup(socket: IOStream, key: ContextKey): ?TlsRawSocket {
        let now = MonoTime.now()
        for (i in 0..entries.size) {
            if (let Some(entry) <- entries[i]) {
                if (now - entry.created < lifetime && entry.key.matches(key)) {
                    return entry.context.createStream(socket)
                }
            }
        }
        None
    }

    private static func stream(socket: IOStream, key: ContextKey, bytes: Array<Byte>,
        verify: CertificateVerifyMode): TlsRawSocket {
        // The custom verifier receives only an SSL_CTX, so it needs an exclusive context.
        let share = match (verify) {
            case CustomVerify(_) => false
            case _ => unsafe { CJ_TLS_HasTrustOverrides() == 0 }
        }
        if (share) {
            synchronized(lock) {
                if (let Some(hit) <- lookup(socket, key)) {
                    return hit
                }
            }
        }
        // Client authentication needs the full peer chain in SessionStore.
        // Mixed-version contexts must also preserve TLS 1.2 session IDs.
        let tickets = share && key.session.isSome() && key.sameRole(Disabled) &&
            key.versions.contains(V1_3) && !key.versions.contains(V1_2)
        let ctx = TlsContext(server: key.identity.isSome(), enableKeylog: key.keylog, tickets: tickets)
        var cached = false
        try {
            key.configure(ctx, bytes, verify, tickets)
            if (!share) {
                return ctx.createStream(socket)
            }
            synchronized(lock) {
                // Another thread may have populated this entry during configuration.
                if (let Some(hit) <- lookup(socket, key)) {
                    return hit
                }
                if (!sweeping) {
                    Timer.after(lifetime, sweep)
                    sweeping = true
                }
                entries[next]?.context.close()
                entries[next] = CachedContext(key, ctx)
                cached = true
                next = (next + 1) % entries.size
                return ctx.createStream(socket)
            }
        } finally {
            if (!cached) {
                ctx.close()
            }
        }
    }
}

foreign func CJ_TLS_HasTrustOverrides(): Int32
