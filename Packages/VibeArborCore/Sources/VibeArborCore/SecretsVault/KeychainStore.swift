import Foundation

#if canImport(Security)
import Security
#endif

#if canImport(LocalAuthentication)
import LocalAuthentication
#endif

/// Storage abstraction for device-local secrets (private SSH keys, OAuth tokens, PATs).
public protocol KeychainStoring: Sendable {
    func setData(_ data: Data, forTag tag: String, requireBiometrics: Bool) throws
    func getData(forTag tag: String) throws -> Data?
    func getDataNonInteractive(forTag tag: String) throws -> Data?
    func deleteData(forTag tag: String) throws
    func listTags(prefix: String) throws -> [String]
}

public extension KeychainStoring {
    func getDataNonInteractive(forTag tag: String) throws -> Data? {
        try getData(forTag: tag)
    }

    func lockBiometricSession() {}
}

public enum KeychainStoreError: Error, LocalizedError, Sendable, Equatable {
    case invalidTag
    case unhandledStatus(Int32)
    case unexpectedItemFormat
    case unavailableOnPlatform
    case biometricAccessControlUnavailable

    public var errorDescription: String? {
        switch self {
        case .invalidTag:
            return "Keychain tag must not be empty."
        case let .unhandledStatus(status):
            return "Keychain operation failed with OSStatus \(status)."
        case .unexpectedItemFormat:
            return "Keychain returned an unexpected item format."
        case .unavailableOnPlatform:
            return "Security Keychain framework is unavailable on this platform."
        case .biometricAccessControlUnavailable:
            return "Biometric access control could not be created for Keychain storage."
        }
    }
}

/// Deterministic thread-safe in-memory keychain implementation for unit tests and unsigned Simulator runs.
public final class InMemoryKeychainStore: KeychainStoring, @unchecked Sendable {
    private struct Entry {
        let data: Data
        let requireBiometrics: Bool
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    public init() {}

    public func setData(_ data: Data, forTag tag: String, requireBiometrics: Bool) throws {
        guard !tag.isEmpty else {
            throw KeychainStoreError.invalidTag
        }
        lock.lock()
        entries[tag] = Entry(data: data, requireBiometrics: requireBiometrics)
        lock.unlock()
    }

    public func getData(forTag tag: String) throws -> Data? {
        guard !tag.isEmpty else {
            throw KeychainStoreError.invalidTag
        }
        lock.lock()
        let entry = entries[tag]
        lock.unlock()
        return entry?.data
    }

    public func getDataNonInteractive(forTag tag: String) throws -> Data? {
        guard !tag.isEmpty else {
            throw KeychainStoreError.invalidTag
        }
        lock.lock()
        let entry = entries[tag]
        lock.unlock()
        if entry?.requireBiometrics == true {
            return nil
        }
        return entry?.data
    }

    public func deleteData(forTag tag: String) throws {
        guard !tag.isEmpty else {
            throw KeychainStoreError.invalidTag
        }
        lock.lock()
        entries.removeValue(forKey: tag)
        lock.unlock()
    }

    public func listTags(prefix: String) throws -> [String] {
        lock.lock()
        let allKeys = Array(entries.keys)
        lock.unlock()
        if prefix.isEmpty {
            return allKeys.sorted()
        }
        return allKeys.filter { $0.hasPrefix(prefix) }.sorted()
    }

    /// Inspection helper for unit tests verifying biometric gating metadata.
    public func requiresBiometrics(forTag tag: String) -> Bool? {
        lock.lock()
        let flag = entries[tag]?.requireBiometrics
        lock.unlock()
        return flag
    }
}

/// Thread-safe, single-flight in-memory foreground session cache for unlocked Keychain items.
/// Zeroes buffered secret bytes on expiration, tag invalidation, and `lockAll()`.
public final class KeychainSessionCache: @unchecked Sendable {
    public let ttl: TimeInterval
    private let nowProvider: @Sendable () -> Date
    private let stateLock = NSLock()

    private var entries: [String: (data: Data, unlockedAt: Date)] = [:]
    private var tagLocks: [String: NSLock] = [:]
    private var generation: UInt64 = 0
    private var tagGenerations: [String: UInt64] = [:]

    public init(
        ttl: TimeInterval = 15 * 60,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.ttl = max(0, ttl)
        self.nowProvider = nowProvider
    }

    public func cachedData(forTag tag: String) -> Data? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cachedDataUnlocked(forTag: tag, now: nowProvider())
    }

    public func getOrLoad(forTag tag: String, loader: () throws -> Data?) throws -> Data? {
        if let cached = cachedData(forTag: tag) {
            return cached
        }

        let perTagLock = tagLock(for: tag)
        perTagLock.lock()
        defer { perTagLock.unlock() }

        if let cached = cachedData(forTag: tag) {
            return cached
        }

        let (startGlobalGen, startTagGen): (UInt64, UInt64) = stateLock.withLock {
            (generation, tagGenerations[tag] ?? 0)
        }

        guard let loaded = try loader() else {
            return nil
        }

        stateLock.lock()
        if generation == startGlobalGen && (tagGenerations[tag] ?? 0) == startTagGen {
            if var previous = entries.removeValue(forKey: tag) {
                zeroAndClear(&previous.data)
            }
            entries[tag] = (data: loaded, unlockedAt: nowProvider())
        }
        stateLock.unlock()

        return loaded
    }

    public func invalidate(tag: String) {
        stateLock.lock()
        tagGenerations[tag, default: 0] &+= 1
        if var entry = entries.removeValue(forKey: tag) {
            zeroAndClear(&entry.data)
        }
        stateLock.unlock()
    }

    public func lockAll() {
        stateLock.lock()
        generation &+= 1
        let keys = Array(entries.keys)
        for key in keys {
            if var entry = entries.removeValue(forKey: key) {
                zeroAndClear(&entry.data)
            }
        }
        entries.removeAll()
        stateLock.unlock()
    }

    private func cachedDataUnlocked(forTag tag: String, now: Date) -> Data? {
        guard var entry = entries[tag] else {
            return nil
        }
        if now.timeIntervalSince(entry.unlockedAt) < ttl {
            return entry.data
        }
        entries.removeValue(forKey: tag)
        zeroAndClear(&entry.data)
        return nil
    }

    private func tagLock(for tag: String) -> NSLock {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let existing = tagLocks[tag] {
            return existing
        }
        let created = NSLock()
        tagLocks[tag] = created
        return created
    }

    private func zeroAndClear(_ data: inout Data) {
        if !data.isEmpty {
            data.resetBytes(in: 0..<data.count)
        }
        data = Data()
    }
}

/// Apple Keychain wrapper strictly enforcing device-only storage (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`)
/// and prohibiting iCloud Keychain synchronization (`kSecAttrSynchronizable = kCFBooleanFalse`).
public final class SecurityKeychainStore: KeychainStoring, @unchecked Sendable {
    public static let defaultService = "app.vibearbor.ios.vault"

    public let service: String
    private let sessionCache: KeychainSessionCache

    public init(
        service: String = SecurityKeychainStore.defaultService,
        sessionTTL: TimeInterval = 15 * 60
    ) {
        self.service = service
        self.sessionCache = KeychainSessionCache(ttl: sessionTTL)
    }

    public func lockBiometricSession() {
        sessionCache.lockAll()
    }

    public func setData(_ data: Data, forTag tag: String, requireBiometrics: Bool) throws {
        guard !tag.isEmpty else {
            throw KeychainStoreError.invalidTag
        }

        #if canImport(Security)
        var protectionAttributes: [String: Any] = [:]
        if requireBiometrics {
            guard let accessControl = Self.makeBiometricAccessControl() else {
                throw KeychainStoreError.biometricAccessControlUnavailable
            }
            // When `kSecAttrAccessControl` is attached, its protection flag already enforces
            // `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` (do not set both keys simultaneously).
            protectionAttributes[kSecAttrAccessControl as String] = accessControl
        } else {
            protectionAttributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        }

        sessionCache.invalidate(tag: tag)

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: tag,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]

        let deleteStatus = SecItemDelete(baseQuery as CFDictionary)
        guard deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound else {
            throw KeychainStoreError.unhandledStatus(deleteStatus)
        }

        var addAttributes = baseQuery.merging(protectionAttributes) { _, new in new }
        addAttributes[kSecValueData as String] = data
        let addStatus = SecItemAdd(addAttributes as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainStoreError.unhandledStatus(addStatus)
        }
        #else
        throw KeychainStoreError.unavailableOnPlatform
        #endif
    }

    public func getData(forTag tag: String) throws -> Data? {
        guard !tag.isEmpty else {
            throw KeychainStoreError.invalidTag
        }
        return try sessionCache.getOrLoad(forTag: tag) {
            try copyData(forTag: tag, allowInteraction: true)
        }
    }

    /// Reads an item without prompting for Face ID / Touch ID; returns `nil` when user interaction is required.
    public func getDataNonInteractive(forTag tag: String) throws -> Data? {
        guard !tag.isEmpty else {
            throw KeychainStoreError.invalidTag
        }
        if let cached = sessionCache.cachedData(forTag: tag) {
            return cached
        }
        return try copyData(forTag: tag, allowInteraction: false)
    }

    private func copyData(forTag tag: String, allowInteraction: Bool) throws -> Data? {
        guard !tag.isEmpty else {
            throw KeychainStoreError.invalidTag
        }

        #if canImport(Security)
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: tag,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecReturnData as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        #if canImport(LocalAuthentication)
        if !allowInteraction {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
        }
        #endif

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound || (!allowInteraction && status == errSecInteractionNotAllowed) {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainStoreError.unhandledStatus(status)
        }
        guard let data = result as? Data else {
            throw KeychainStoreError.unexpectedItemFormat
        }
        return data
        #else
        throw KeychainStoreError.unavailableOnPlatform
        #endif
    }

    public func deleteData(forTag tag: String) throws {
        guard !tag.isEmpty else {
            throw KeychainStoreError.invalidTag
        }

        sessionCache.invalidate(tag: tag)

        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: tag,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]

        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainStoreError.unhandledStatus(status)
        }
        #else
        throw KeychainStoreError.unavailableOnPlatform
        #endif
    }

    public func listTags(prefix: String) throws -> [String] {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecReturnAttributes as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return []
        }
        guard status == errSecSuccess else {
            throw KeychainStoreError.unhandledStatus(status)
        }
        guard let items = result as? [[String: Any]] else {
            throw KeychainStoreError.unexpectedItemFormat
        }

        let accounts = items.compactMap { $0[kSecAttrAccount as String] as? String }
        if prefix.isEmpty {
            return accounts.sorted()
        }
        return accounts.filter { $0.hasPrefix(prefix) }.sorted()
        #else
        throw KeychainStoreError.unavailableOnPlatform
        #endif
    }

    #if canImport(Security)
    private static func makeBiometricAccessControl() -> SecAccessControl? {
        var error: Unmanaged<CFError>?
        let control = SecAccessControlCreateWithFlags(
            kCFAllocatorDefault,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            .biometryCurrentSet,
            &error
        )
        _ = error?.takeRetainedValue()
        return control
    }
    #endif
}
