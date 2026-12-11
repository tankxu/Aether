import CryptoKit
import Foundation
import Security

/// Aether 自己的根证书：只在 Aether 的网页证书校验里被信任（不装进系统、不影响其他 App），
/// 用来给插件要改写的网站现场签发证书。不依赖第三方库：证书格式手写 DER，签名用 CryptoKit。
///
/// · 根证书私钥存在钥匙串（仅本机、解锁后可用，不同步到 iCloud）
/// · 所有网站证书共用一把私钥（钥匙串里的永久密钥），证书按主机签发后也放进钥匙串，系统据此组成 TLS 身份
nonisolated final class CertificateAuthority: @unchecked Sendable {
    static let shared = CertificateAuthority()

    private static let caKeyAccount = "mitm.ca.key"
    private static let service = "com.tankxu.aether.mitm"
    private static let leafKeyTag = Data("com.tankxu.aether.mitm.leafkey".utf8)
    private static let labelPrefix = "Aether MITM "
    /// 网站证书有效期：Apple 对 TLS 证书要求不超过 398 天
    private static let leafDays = 365

    private let lock = NSLock()
    private var caKey: P256.Signing.PrivateKey?
    private(set) var caCertificate: SecCertificate?
    private var caDER = Data()
    private var leafKey: SecKey?
    private var identities: [String: SecIdentity] = [:]

    private static var caFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("mitm-ca.der")
    }

    /// 读出（第一次用时生成）根证书和网站证书私钥
    func prepare() throws {
        lock.lock()
        defer { lock.unlock() }
        guard caCertificate == nil else { return }
        if let raw = Self.readPassword(Self.caKeyAccount), let key = try? P256.Signing.PrivateKey(rawRepresentation: raw),
           let der = try? Data(contentsOf: Self.caFile), let cert = SecCertificateCreateWithData(nil, der as CFData) {
            caKey = key
            caDER = der
            caCertificate = cert
        } else {
            let key = P256.Signing.PrivateKey()
            let der = try Self.makeCA(key: key)
            guard let cert = SecCertificateCreateWithData(nil, der as CFData) else { throw CapabilityError("根证书格式不对") }
            try Self.writePassword(Self.caKeyAccount, key.rawRepresentation)
            try der.write(to: Self.caFile, options: .atomic)
            // 换了根证书：旧的网站证书都作废
            Self.deleteLeafCertificates()
            caKey = key
            caDER = der
            caCertificate = cert
        }
        leafKey = try Self.loadOrCreateLeafKey()
    }

    /// 某个网站的 TLS 身份（证书 + 私钥）。每次启动后第一次用到时重新签发（一次签名，几毫秒），之后复用，
    /// 这样不用管过期和换根证书
    func identity(for host: String) throws -> SecIdentity {
        try prepare()
        let host = host.lowercased()
        lock.lock()
        defer { lock.unlock() }
        if let cached = identities[host] { return cached }
        let label = Self.labelPrefix + host
        Self.deleteCertificates(label: label)
        guard let caKey, let leafKey, let publicKey = SecKeyCopyPublicKey(leafKey),
              let point = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else { throw CapabilityError("密钥不可用") }
        let der = try Self.makeLeaf(host: host, publicKeyPoint: point, caKey: caKey, caDER: caDER)
        guard let cert = SecCertificateCreateWithData(nil, der as CFData) else { throw CapabilityError("网站证书格式不对") }
        let status = SecItemAdd([kSecClass as String: kSecClassCertificate, kSecValueRef as String: cert,
                                 kSecAttrLabel as String: label] as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem, let identity = Self.findIdentity(label: label) else {
            throw CapabilityError("钥匙串里组不成身份（\(status)）")
        }
        identities[host] = identity
        return identity
    }

    /// 网页证书校验：这条证书链是不是我们签的（在副本上验，不改原来的判断）
    func signed(_ trust: SecTrust, host: String) -> Bool {
        guard let ca = caCertificate, let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate] else { return false }
        var copy: SecTrust?
        SecTrustCreateWithCertificates(chain as CFArray, SecPolicyCreateSSL(true, host as CFString), &copy)
        guard let copy else { return false }
        SecTrustSetAnchorCertificates(copy, [ca] as CFArray)
        SecTrustSetAnchorCertificatesOnly(copy, true)
        return SecTrustEvaluateWithError(copy, nil)
    }

    // MARK: - 签发

    private static func makeCA(key: P256.Signing.PrivateKey) throws -> Data {
        let point = key.publicKey.x963Representation
        let name = DER.name(commonName: "Aether Local CA", organization: "Aether")
        let now = Date()
        return try sign(DER.tbs(
            serial: DER.randomSerial(), issuer: name, subject: name,
            notBefore: now.addingTimeInterval(-86400), notAfter: now.addingTimeInterval(86400 * 365 * 10),
            spki: key.publicKey.derRepresentation,
            extensions: [
                DER.ext(DER.OID.basicConstraints, critical: true, DER.seq([DER.bool(true)])),
                DER.ext(DER.OID.keyUsage, critical: true, DER.bits([0x06], unused: 1)),     // keyCertSign、cRLSign
                DER.ext(DER.OID.subjectKeyID, critical: false, DER.octets(Data(Insecure.SHA1.hash(data: point)))),
            ]), with: key)
    }

    private static func makeLeaf(host: String, publicKeyPoint: Data, caKey: P256.Signing.PrivateKey, caDER: Data) throws -> Data {
        let spki = try P256.Signing.PublicKey(x963Representation: publicKeyPoint).derRepresentation
        let now = Date()
        return try sign(DER.tbs(
            serial: DER.randomSerial(),
            issuer: DER.name(commonName: "Aether Local CA", organization: "Aether"),
            subject: DER.name(commonName: host, organization: nil),
            notBefore: now.addingTimeInterval(-86400), notAfter: now.addingTimeInterval(86400 * Double(leafDays)),
            spki: spki,
            extensions: [
                DER.ext(DER.OID.basicConstraints, critical: true, DER.seq([])),
                DER.ext(DER.OID.keyUsage, critical: true, DER.bits([0x80], unused: 7)),    // digitalSignature
                DER.ext(DER.OID.extKeyUsage, critical: false, DER.seq([DER.oid(DER.OID.serverAuth)])),
                DER.ext(DER.OID.subjectAltName, critical: false, DER.seq([DER.tagged(0x82, Data(host.utf8))])),
                DER.ext(DER.OID.authorityKeyID, critical: false,
                        DER.seq([DER.tagged(0x80, Data(Insecure.SHA1.hash(data: caKey.publicKey.x963Representation)))])),
            ]), with: caKey)
    }

    private static func sign(_ tbs: Data, with key: P256.Signing.PrivateKey) throws -> Data {
        let signature = try key.signature(for: tbs).derRepresentation
        return DER.seq([tbs, DER.seq([DER.oid(DER.OID.ecdsaWithSHA256)]), DER.bits(signature, unused: 0)])
    }

    // MARK: - 钥匙串

    private static func loadOrCreateLeafKey() throws -> SecKey {
        let query: [String: Any] = [kSecClass as String: kSecClassKey, kSecAttrApplicationTag as String: leafKeyTag,
                                    kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom, kSecReturnRef as String: true]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let item { return item as! SecKey }
        var error: Unmanaged<CFError>?
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [kSecAttrIsPermanent as String: true, kSecAttrApplicationTag as String: leafKeyTag,
                                            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly],
        ]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw error?.takeRetainedValue() as Error? ?? CapabilityError("生成私钥失败")
        }
        return key
    }

    private static func findIdentity(label: String) -> SecIdentity? {
        var item: CFTypeRef?
        let status = SecItemCopyMatching([kSecClass as String: kSecClassIdentity, kSecAttrLabel as String: label,
                                          kSecReturnRef as String: true] as CFDictionary, &item)
        guard status == errSecSuccess, let item else { return nil }
        return (item as! SecIdentity)
    }

    private static func deleteCertificates(label: String) {
        SecItemDelete([kSecClass as String: kSecClassCertificate, kSecAttrLabel as String: label] as CFDictionary)
    }

    private static func deleteLeafCertificates() {
        var items: CFTypeRef?
        let query: [String: Any] = [kSecClass as String: kSecClassCertificate, kSecReturnAttributes as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitAll]
        guard SecItemCopyMatching(query as CFDictionary, &items) == errSecSuccess, let list = items as? [[String: Any]] else { return }
        for attrs in list {
            if let label = attrs[kSecAttrLabel as String] as? String, label.hasPrefix(labelPrefix) { deleteCertificates(label: label) }
        }
    }

    private static func readPassword(_ account: String) -> Data? {
        var item: CFTypeRef?
        let status = SecItemCopyMatching([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                          kSecAttrAccount as String: account, kSecReturnData as String: true] as CFDictionary, &item)
        return status == errSecSuccess ? item as? Data : nil
    }

    private static func writePassword(_ account: String, _ data: Data) throws {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        var attrs = base
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(attrs as CFDictionary, nil)
        guard status == errSecSuccess else { throw CapabilityError("根证书私钥存不进钥匙串（\(status)）") }
    }
}

// MARK: - DER（X.509 证书用到的那一小部分）

nonisolated enum DER {
    enum OID {
        static let commonName = "2.5.4.3"
        static let organization = "2.5.4.10"
        static let ecdsaWithSHA256 = "1.2.840.10045.4.3.2"
        static let basicConstraints = "2.5.29.19"
        static let keyUsage = "2.5.29.15"
        static let extKeyUsage = "2.5.29.37"
        static let subjectAltName = "2.5.29.17"
        static let subjectKeyID = "2.5.29.14"
        static let authorityKeyID = "2.5.29.35"
        static let serverAuth = "1.3.6.1.5.5.7.3.1"
    }

    static func tagged(_ tag: UInt8, _ content: Data) -> Data {
        var out = Data([tag])
        let n = content.count
        if n < 0x80 {
            out.append(UInt8(n))
        } else {
            var bytes: [UInt8] = []
            var v = n
            while v > 0 { bytes.insert(UInt8(v & 0xFF), at: 0); v >>= 8 }
            out.append(0x80 | UInt8(bytes.count))
            out.append(contentsOf: bytes)
        }
        return out + content
    }

    static func seq(_ items: [Data]) -> Data { tagged(0x30, items.reduce(Data(), +)) }
    static func set(_ items: [Data]) -> Data { tagged(0x31, items.reduce(Data(), +)) }
    static func bool(_ v: Bool) -> Data { Data([0x01, 0x01, v ? 0xFF : 0x00]) }
    static func octets(_ d: Data) -> Data { tagged(0x04, d) }
    static func bits(_ d: Data, unused: UInt8) -> Data { tagged(0x03, Data([unused]) + d) }
    static func bits(_ bytes: [UInt8], unused: UInt8) -> Data { bits(Data(bytes), unused: unused) }
    static func utf8(_ s: String) -> Data { tagged(0x0C, Data(s.utf8)) }

    /// 正整数：去掉多余的前导 0，最高位是 1 时补一个 0
    static func integer(_ bytes: Data) -> Data {
        var b = [UInt8](bytes.drop { $0 == 0 })
        if b.isEmpty { b = [0] }
        if b[0] & 0x80 != 0 { b.insert(0, at: 0) }
        return tagged(0x02, Data(b))
    }

    static func oid(_ dotted: String) -> Data {
        let parts = dotted.split(separator: ".").compactMap { UInt64($0) }
        var out = Data([UInt8(parts[0] * 40 + parts[1])])
        for var v in parts.dropFirst(2) {
            var chunk: [UInt8] = [UInt8(v & 0x7F)]
            v >>= 7
            while v > 0 { chunk.insert(UInt8(v & 0x7F) | 0x80, at: 0); v >>= 7 }
            out.append(contentsOf: chunk)
        }
        return tagged(0x06, out)
    }

    /// 2050 年以前用 UTCTime，之后用 GeneralizedTime（X.509 的规定）
    static func time(_ date: Date) -> Data {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        let year = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC")!, from: date).year ?? 2000
        f.dateFormat = year < 2050 ? "yyMMddHHmmss'Z'" : "yyyyMMddHHmmss'Z'"
        return tagged(year < 2050 ? 0x17 : 0x18, Data(f.string(from: date).utf8))
    }

    static func name(commonName: String, organization: String?) -> Data {
        var rdns = [set([seq([oid(OID.commonName), utf8(commonName)])])]
        if let organization { rdns.append(set([seq([oid(OID.organization), utf8(organization)])])) }
        return seq(rdns)
    }

    static func ext(_ id: String, critical: Bool, _ value: Data) -> Data {
        seq([oid(id)] + (critical ? [bool(true)] : []) + [octets(value)])
    }

    static func randomSerial() -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        bytes[0] &= 0x7F
        bytes[0] |= 0x01
        return Data(bytes)
    }

    static func tbs(serial: Data, issuer: Data, subject: Data, notBefore: Date, notAfter: Date, spki: Data, extensions: [Data]) -> Data {
        seq([
            tagged(0xA0, integer(Data([2]))),             // v3
            integer(serial),
            seq([oid(OID.ecdsaWithSHA256)]),
            issuer,
            seq([time(notBefore), time(notAfter)]),
            subject,
            spki,
            tagged(0xA3, seq(extensions)),
        ])
    }
}
