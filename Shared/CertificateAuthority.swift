import CryptoKit
import Foundation
import Security

/// Errors from root-CA creation, Keychain access, and leaf issuance. They never
/// carry key material, only a reason.
public enum CertificateAuthorityError: LocalizedError, Equatable {
    case keychain(String)
    case keyCreation
    case signing(String)
    case certificateGeneration(String)
    case missingRootCertificate

    public var errorDescription: String? {
        switch self {
        case .keychain(let reason): return "keychain: \(reason)"
        case .keyCreation: return "could not create the private key"
        case .signing(let reason): return "signature: \(reason)"
        case .certificateGeneration(let reason): return "certificate: \(reason)"
        case .missingRootCertificate: return "root certificate missing"
        }
    }
}

/// Where the root private key lives. Production uses the Keychain
/// (`kSecClassKey`); tests inject an in-memory store so they need no
/// entitlements.
public protocol CAPrivateKeyStore: AnyObject {
    func loadRootKey() throws -> SecKey?
    func saveRootKey(_ key: SecKey) throws
    func deleteRootKey()
}

/// In-memory store for tests and previews.
public final class InMemoryCAPrivateKeyStore: CAPrivateKeyStore {
    private let lock = NSLock()
    private var key: SecKey?

    public init() {}

    public func loadRootKey() throws -> SecKey? {
        lock.lock()
        defer { lock.unlock() }
        return key
    }

    public func saveRootKey(_ key: SecKey) throws {
        lock.lock()
        self.key = key
        lock.unlock()
    }

    public func deleteRootKey() {
        lock.lock()
        key = nil
        lock.unlock()
    }
}

/// The production store: a `kSecClassKey` item in the shared Keychain access
/// group, `AfterFirstUnlockThisDeviceOnly`, never synchronizable. The key is
/// only ever handed back as an opaque `SecKey`; nothing exports it to disk.
public final class KeychainCAPrivateKeyStore: CAPrivateKeyStore {
    private let applicationTag: Data
    private let accessGroup: String?

    public init(
        accessGroup: String? = TestKitConstants.keychainAccessGroup,
        applicationTag: String = "com.pan.testkit.root-ca-key"
    ) {
        self.applicationTag = Data(applicationTag.utf8)
        self.accessGroup = accessGroup
    }

    private var baseQuery: [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: applicationTag,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom
        ]
        if let accessGroup, !accessGroup.isEmpty {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    /// The access group needs the `keychain-access-groups` entitlement. An
    /// unsigned development build (Simulator, CODE_SIGNING_ALLOWED=NO) has no
    /// entitlements, so retry without the group instead of failing the app.
    private var queryCandidates: [[String: Any]] {
        var queries = [baseQuery]
        if baseQuery[kSecAttrAccessGroup as String] != nil {
            var withoutGroup = baseQuery
            withoutGroup.removeValue(forKey: kSecAttrAccessGroup as String)
            queries.append(withoutGroup)
        }
        return queries
    }

    public func loadRootKey() throws -> SecKey? {
        var lastStatus = errSecItemNotFound
        for base in queryCandidates {
            var query = base
            query[kSecReturnRef as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne

            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            if status == errSecItemNotFound {
                lastStatus = status
                continue
            }
            if status == errSecMissingEntitlement {
                lastStatus = status
                continue
            }
            guard status == errSecSuccess, let item, CFGetTypeID(item) == SecKeyGetTypeID() else {
                throw CertificateAuthorityError.keychain("load status \(status)")
            }
            return unsafeDowncast(item, to: SecKey.self)
        }
        if lastStatus == errSecItemNotFound { return nil }
        throw CertificateAuthorityError.keychain("load status \(lastStatus)")
    }

    public func saveRootKey(_ key: SecKey) throws {
        deleteRootKey()
        var lastStatus = errSecSuccess
        for base in queryCandidates {
            var add = base
            add[kSecValueRef as String] = key
            add[kSecAttrIsPermanent as String] = true
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            add[kSecAttrSynchronizable as String] = false

            let status = SecItemAdd(add as CFDictionary, nil)
            if status == errSecSuccess { return }
            lastStatus = status
            if status != errSecMissingEntitlement { break }
            deleteRootKey()
        }
        throw CertificateAuthorityError.keychain("add status \(lastStatus)")
    }

    public func deleteRootKey() {
        for base in queryCandidates {
            SecItemDelete(base as CFDictionary)
        }
    }
}

/// A freshly issued leaf: the certificate DER, its private key as PKCS#8 DER
/// (for the TLS stack), and the validity it was issued with.
public struct LeafCertificate {
    public let hostname: String
    public let certificateDER: Data
    public let privateKeyDER: Data
    public let notBefore: Date
    public let notAfter: Date

    public var validityDays: Int {
        Int(notAfter.timeIntervalSince(notBefore) / 86_400)
    }
}

/// Generates the TestKit root CA and per-host leaf certificates.
///
/// The root private key lives only in a `CAPrivateKeyStore` (the Keychain in
/// production). The root certificate is public and written to the App Group as
/// `ca.cer` so the app can share it for installation. Certificates are built
/// with the small DER encoder in `CertificateDER.swift`.
public final class CertificateAuthority {
    /// iOS rejects server certificates valid for more than 398 days.
    public static let maximumLeafValidityDays = 398

    public let rootDER: Data
    private let rootKey: SecKey
    private let rootPublicPoint: [UInt8]
    private let subjectKeyID: [UInt8]
    private let commonName: String

    /// Built from an existing root key and its certificate; internal so tests
    /// can construct one without touching the Keychain.
    init(rootKey: SecKey, rootDER: Data) throws {
        guard let publicKey = SecKeyCopyPublicKey(rootKey),
              let publicData = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?
        else {
            throw CertificateAuthorityError.keyCreation
        }
        self.rootKey = rootKey
        self.rootDER = rootDER
        self.rootPublicPoint = [UInt8](publicData)
        let digest = Insecure.SHA1.hash(data: publicData)
        self.subjectKeyID = Array(digest)
        self.commonName = Self.commonName(for: publicData)
    }

    /// `TestKit Root CA <6 hex>` derived from the key, so it is stable across
    /// restarts without storing extra metadata.
    static func commonName(for publicKeyData: Data) -> String {
        let digest = Insecure.SHA1.hash(data: publicKeyData)
        let hex = digest.prefix(3).map { String(format: "%02X", $0) }.joined()
        return "TestKit Root CA \(hex)"
    }

    public var rootCertificateCommonName: String { commonName }

    // MARK: - Root creation

    public static func makeRootKey() throws -> SecKey {
        try makeKey()
    }

    /// Creates a new root certificate (10 years, CA:true, keyCertSign+cRLSign).
    public static func makeRootCertificate(key: SecKey, now: Date = Date()) throws -> Data {
        guard let publicKey = SecKeyCopyPublicKey(key),
              let publicData = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?
        else { throw CertificateAuthorityError.keyCreation }

        let name = commonName(for: publicData)
        let subjectKeyID = Array(Insecure.SHA1.hash(data: publicData))

        let extensions: [DER.Extension] = [
            DER.Extension(
                oid: DER.OID.basicConstraints,
                critical: true,
                value: DER.sequence(DER.boolean(true))
            ),
            DER.Extension(
                oid: DER.OID.keyUsage,
                critical: true,
                // keyCertSign (5) and cRLSign (6); one unused bit.
                value: DER.bitString([0x06], unusedBits: 1)
            ),
            DER.Extension(
                oid: DER.OID.subjectKeyIdentifier,
                critical: false,
                value: DER.octetString(subjectKeyID)
            )
        ]

        return try makeCertificate(
            subjectCN: name,
            issuerCN: name,
            publicPoint: [UInt8](publicData),
            serial: randomSerial(),
            notBefore: now.addingTimeInterval(-86_400),
            notAfter: now.addingTimeInterval(10 * 365 * 86_400),
            extensions: extensions,
            signingKey: key
        )
    }

    /// Loads the root from the store, creating it on first use and writing
    /// `ca.cer` to the App Group.
    public static func loadOrCreate(
        store: CAPrivateKeyStore = KeychainCAPrivateKeyStore(),
        appGroup: AppGroupStore = AppGroupStore()
    ) throws -> CertificateAuthority {
        if let existing = try load(store: store, appGroup: appGroup) {
            return existing
        }
        let key = try makeRootKey()
        let certificateDER = try makeRootCertificate(key: key)
        try store.saveRootKey(key)
        guard let storedKey = try store.loadRootKey() else {
            throw CertificateAuthorityError.keychain("root key did not persist")
        }
        let authority = try CertificateAuthority(rootKey: storedKey, rootDER: certificateDER)
        try appGroup.writeData(certificateDER, fileName: TestKitConstants.FileName.rootCertificate)
        return authority
    }

    /// Returns nil (without throwing) when no root key or certificate exists.
    public static func load(
        store: CAPrivateKeyStore = KeychainCAPrivateKeyStore(),
        appGroup: AppGroupStore = AppGroupStore()
    ) throws -> CertificateAuthority? {
        guard let certificateDER = appGroup.readData(TestKitConstants.FileName.rootCertificate) else {
            return nil
        }
        guard let key = try store.loadRootKey() else { return nil }
        guard SecCertificateCreateWithData(nil, certificateDER as CFData) != nil else {
            throw CertificateAuthorityError.certificateGeneration("could not parse ca.cer")
        }
        return try CertificateAuthority(rootKey: key, rootDER: certificateDER)
    }

    public static func delete(
        store: CAPrivateKeyStore = KeychainCAPrivateKeyStore(),
        appGroup: AppGroupStore = AppGroupStore()
    ) {
        store.deleteRootKey()
        appGroup.remove(TestKitConstants.FileName.rootCertificate)
    }

    // MARK: - Leaves

    public func issueLeaf(hostname: String, now: Date = Date()) throws -> LeafCertificate {
        let identifier = HostnameNormalizer.normalizeOrNil(hostname) ?? hostname.lowercased()
        guard !identifier.isEmpty else {
            throw CertificateAuthorityError.certificateGeneration("empty hostname")
        }

        let leafKey = try Self.makeKey()
        guard let leafPublic = SecKeyCopyPublicKey(leafKey),
              let leafPoint = SecKeyCopyExternalRepresentation(leafPublic, nil) as Data?,
              let privateData = SecKeyCopyExternalRepresentation(leafKey, nil) as Data?
        else { throw CertificateAuthorityError.keyCreation }

        let generalName: [UInt8]
        if let ipv4 = IPValidator.ipv4Bytes(identifier) {
            generalName = DER.contextPrimitive(7, ipv4)
        } else if let ipv6 = IPValidator.ipv6Bytes(identifier) {
            generalName = DER.contextPrimitive(7, ipv6)
        } else {
            generalName = DER.contextPrimitive(2, Array(identifier.utf8))
        }

        let extensions: [DER.Extension] = [
            DER.Extension(
                oid: DER.OID.keyUsage,
                critical: true,
                // digitalSignature (0); seven unused bits.
                value: DER.bitString([0x80], unusedBits: 7)
            ),
            DER.Extension(
                oid: DER.OID.extendedKeyUsage,
                critical: false,
                value: DER.sequence(DER.oid(DER.OID.serverAuth))
            ),
            DER.Extension(
                oid: DER.OID.subjectAlternativeName,
                critical: false,
                value: DER.sequence(generalName)
            ),
            DER.Extension(
                oid: DER.OID.authorityKeyIdentifier,
                critical: false,
                value: DER.sequence(DER.contextPrimitive(0, subjectKeyID))
            )
        ]

        let notBefore = now.addingTimeInterval(-86_400)
        let notAfter = now.addingTimeInterval(365 * 86_400)

        let certificateDER = try Self.makeCertificate(
            subjectCN: identifier,
            issuerCN: commonName,
            publicPoint: [UInt8](leafPoint),
            serial: Self.randomSerial(),
            notBefore: notBefore,
            notAfter: notAfter,
            extensions: extensions,
            signingKey: rootKey
        )

        return LeafCertificate(
            hostname: identifier,
            certificateDER: certificateDER,
            privateKeyDER: Data(DER.pkcs8PrivateKey(x963: privateData)),
            notBefore: notBefore,
            notAfter: notAfter
        )
    }

    /// The root certificate as `SecCertificate` (public, no key material).
    public func rootSecCertificate() throws -> SecCertificate {
        guard let certificate = SecCertificateCreateWithData(nil, rootDER as CFData) else {
            throw CertificateAuthorityError.certificateGeneration("ca.cer is not a certificate")
        }
        return certificate
    }

    // MARK: - Building blocks

    private static func makeKey() throws -> SecKey {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrIsPermanent as String: false
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw CertificateAuthorityError.keyCreation
        }
        return key
    }

    private static func randomSerial() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        bytes[0] &= 0x7F // keep the integer positive
        while bytes.count > 1, bytes[0] == 0 {
            bytes.removeFirst()
        }
        if bytes.allSatisfy({ $0 == 0 }) { bytes[bytes.count - 1] = 1 }
        return bytes
    }

    /// Assembles and signs a v3 certificate.
    private static func makeCertificate(
        subjectCN: String,
        issuerCN: String,
        publicPoint: [UInt8],
        serial: [UInt8],
        notBefore: Date,
        notAfter: Date,
        extensions: [DER.Extension],
        signingKey: SecKey
    ) throws -> Data {
        let signatureAlgorithm = DER.sequence(DER.oid(DER.OID.ecdsaWithSHA256))
        let extensionList = extensions.map { $0.encoded() }.reduce(into: [UInt8]()) { $0 += $1 }

        let tbs = DER.sequence([
            DER.contextConstructed(0, DER.integer(2)), // version v3
            DER.integer(serial),
            signatureAlgorithm,
            DER.commonName(issuerCN),
            DER.sequence(DER.utcTime(notBefore) + DER.utcTime(notAfter)),
            DER.commonName(subjectCN),
            DER.subjectPublicKeyInfo(point: publicPoint),
            DER.contextConstructed(3, DER.sequence(extensionList))
        ].reduce(into: [UInt8]()) { $0 += $1 })

        let signature = try sign(Data(tbs), key: signingKey)
        let certificate = DER.sequence(
            tbs + signatureAlgorithm + DER.bitString(signature)
        )
        return Data(certificate)
    }

    private static func sign(_ data: Data, key: SecKey) throws -> [UInt8] {
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            key,
            .ecdsaSignatureMessageX962SHA256,
            data as CFData,
            &error
        ) as Data? else {
            throw CertificateAuthorityError.signing("signing failed")
        }
        return [UInt8](signature)
    }
}

/// Checks whether the system currently trusts a certificate issued by the CA,
/// which is how the onboarding screen knows the user finished the trust steps.
public enum CertificateTrustChecker {
    /// Issues a throwaway leaf and evaluates it with the system SSL policy
    /// **without** supplying anchors, so only a trusted root passes. Returns
    /// false on the Simulator (nothing is trusted there) without crashing.
    public static func isRootTrusted(
        authority: CertificateAuthority,
        hostname: String = "trust-check.testkit.invalid"
    ) -> Bool {
        guard let leaf = try? authority.issueLeaf(hostname: hostname),
              let certificate = SecCertificateCreateWithData(nil, leaf.certificateDER as CFData)
        else { return false }

        let policy = SecPolicyCreateSSL(true, hostname as CFString)
        var trust: SecTrust?
        let createStatus = SecTrustCreateWithCertificates(
            [certificate] as CFArray,
            policy,
            &trust
        )
        guard createStatus == errSecSuccess, let trust else { return false }

        var error: CFError?
        return SecTrustEvaluateWithError(trust, &error)
    }
}
