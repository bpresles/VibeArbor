import Foundation

#if canImport(Security)
import Security
#endif

#if canImport(LocalAuthentication)
import LocalAuthentication
#endif

#if canImport(OSLog)
import OSLog
#endif

/// Storage abstraction for device-local secrets (private SSH keys, OAuth tokens, PATs).
public protocol KeychainStoring: Sendable {
    func setData(_ data: Data, forTag tag: String, requireBiometrics: Bool) throws
    func getData(forTag tag: String) throws -> Data?
    func getDataNonInteractive(forTag tag: String) throws -> Data?
    func deleteData(forTag tag: String) throws
    func listTags(prefix: String) throws -> [String]
    func hasData(forTag tag: String) throws -> Bool
    func unlockBiometricTags(_ tags: [String], reason: String) async -> Int
    func lockBiometricSession()
}

public extension KeychainStoring {
    func getDataNonInteractive(forTag tag: String) throws -> Data? {
        try getData(forTag: tag)
    }

    func hasData(forTag tag: String) throws -> Bool {
        guard !tag.isEmpty else { return false }
        return try listTags(prefix: tag).contains(tag)
    }

    func unlockBiometricTags(_ tags: [String], reason: String) async -> Int {
        0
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

    public func hasData(forTag tag: String) throws -> Bool {
        guard !tag.isEmpty else { return false }
        return lock.withLock { entries[tag] != nil }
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

    public func currentGenerationSnapshot(forTags tags: [String]) -> (global: UInt64, perTag: [String: UInt64]) {
        stateLock.withLock {
            var perTag: [String: UInt64] = [:]
            for tag in tags {
                perTag[tag] = tagGenerations[tag] ?? 0
            }
            return (generation, perTag)
        }
    }

    @discardableResult
    public func storeIfUnchanged(
        _ data: Data,
        forTag tag: String,
        expectedGlobalGeneration: UInt64,
        expectedTagGeneration: UInt64
    ) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard generation == expectedGlobalGeneration,
              (tagGenerations[tag] ?? 0) == expectedTagGeneration
        else {
            var discarded = data
            zeroAndClear(&discarded)
            return false
        }
        if var previous = entries.removeValue(forKey: tag) {
            zeroAndClear(&previous.data)
        }
        entries[tag] = (data: data, unlockedAt: nowProvider())
        return true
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

    #if canImport(OSLog)
    private static let biometricLogger = Logger(subsystem: "app.vibearbor.ios", category: "keychain-biometrics")
    #endif

    private final class SharedSessionCacheRegistry: @unchecked Sendable {
        private let lock = NSLock()
        private var cachesByService: [String: KeychainSessionCache] = [:]

        func cache(for service: String, ttl: TimeInterval) -> KeychainSessionCache {
            lock.withLock {
                if let existing = cachesByService[service] {
                    return existing
                }
                let created = KeychainSessionCache(ttl: ttl)
                cachesByService[service] = created
                return created
            }
        }
    }

    private static let sharedCacheRegistry = SharedSessionCacheRegistry()

    private static func sharedSessionCache(for service: String, ttl: TimeInterval) -> KeychainSessionCache {
        sharedCacheRegistry.cache(for: service, ttl: ttl)
    }

    public let service: String
    private let sessionCache: KeychainSessionCache

    public init(
        service: String = SecurityKeychainStore.defaultService,
        sessionTTL: TimeInterval = 15 * 60,
        sessionCache: KeychainSessionCache? = nil
    ) {
        self.service = service
        self.sessionCache = sessionCache ?? Self.sharedSessionCache(for: service, ttl: sessionTTL)
    }

    internal var sessionCacheForTesting: KeychainSessionCache {
        sessionCache
    }

    public func lockBiometricSession() {
        sessionCache.lockAll()
    }

    static func performBatchBiometricUnlock(
        tags: [String],
        cache: KeychainSessionCache,
        hasTag: @Sendable (String) -> Bool,
        readNonInteractive: @Sendable (String) -> Data?,
        evaluateBiometrics: @Sendable () async -> Bool,
        readAuthenticated: @Sendable (String) -> Data?
    ) async -> Int {
        var seen = Set<String>()
        var lockedTags: [String] = []
        for tag in tags where !tag.isEmpty && seen.insert(tag).inserted {
            if cache.cachedData(forTag: tag) != nil {
                continue
            }
            guard hasTag(tag) else {
                continue
            }
            if readNonInteractive(tag) == nil {
                lockedTags.append(tag)
            }
        }
        guard !lockedTags.isEmpty else {
            return 0
        }

        let genSnap = cache.currentGenerationSnapshot(forTags: lockedTags)
        guard await evaluateBiometrics(), !Task.isCancelled else {
            return 0
        }

        var unlockedCount = 0
        for tag in lockedTags {
            if Task.isCancelled { break }
            guard let data = readAuthenticated(tag) else {
                continue
            }
            if cache.storeIfUnchanged(
                data,
                forTag: tag,
                expectedGlobalGeneration: genSnap.global,
                expectedTagGeneration: genSnap.perTag[tag] ?? 0
            ) {
                unlockedCount += 1
            }
        }
        return unlockedCount
    }

    public func unlockBiometricTags(_ tags: [String], reason: String) async -> Int {
        #if canImport(Security) && canImport(LocalAuthentication)
        guard !tags.isEmpty else { return 0 }
        final class ContextBox: @unchecked Sendable {
            let context = LAContext()
        }
        let contextBox = ContextBox()
        let cache = self.sessionCache
        return await Self.performBatchBiometricUnlock(
            tags: tags,
            cache: cache,
            hasTag: { [weak self] tag in
                guard let self else { return false }
                return (try? self.hasData(forTag: tag)) ?? false
            },
            readNonInteractive: { [weak self] tag in
                guard let self else { return nil }
                return try? self.copyData(forTag: tag, allowInteraction: false)
            },
            evaluateBiometrics: {
                await Task.detached(priority: .userInitiated) {
                    let context = contextBox.context
                    var policyError: NSError?
                    guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &policyError) else {
                        #if canImport(OSLog)
                        let code = policyError?.code ?? -1
                        Self.biometricLogger.error("Biometric policy unavailable (code=\(code, privacy: .public))")
                        #endif
                        return false
                    }
                    context.localizedReason = reason
                    do {
                        let ok = try await context.evaluatePolicy(
                            .deviceOwnerAuthenticationWithBiometrics,
                            localizedReason: reason
                        )
                        if ok {
                            context.interactionNotAllowed = true
                        }
                        return ok
                    } catch {
                        #if canImport(OSLog)
                        let code = (error as NSError).code
                        Self.biometricLogger.error("Biometric evaluation failed (code=\(code, privacy: .public))")
                        #endif
                        return false
                    }
                }.value
            },
            readAuthenticated: { [weak self] tag in
                guard let self else { return nil }
                do {
                    return try self.copyData(
                        forTag: tag,
                        allowInteraction: false,
                        authenticatedContext: contextBox.context
                    )
                } catch KeychainStoreError.unhandledStatus(let status) {
                    #if canImport(OSLog)
                    Self.biometricLogger.error("Authenticated Keychain read failed (OSStatus=\(status, privacy: .public))")
                    #endif
                    return nil
                } catch {
                    return nil
                }
            }
        )
        #else
        return 0
        #endif
    }

    #if canImport(Security)
    internal static func shouldTreatAsExistingNonInteractive(status: OSStatus) -> Bool {
        status == errSecSuccess
            || status == errSecInteractionNotAllowed
            || status == errSecAuthFailed
    }

    internal static func shouldTreatAsNonInteractiveMiss(status: OSStatus) -> Bool {
        status == errSecItemNotFound
            || status == errSecInteractionNotAllowed
            || status == errSecAuthFailed
    }
    #endif

    public func hasData(forTag tag: String) throws -> Bool {
        guard !tag.isEmpty else { return false }
        if sessionCache.cachedData(forTag: tag) != nil {
            return true
        }

        #if canImport(Security)
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: tag,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecReturnAttributes as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        #if canImport(LocalAuthentication)
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        #endif

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if Self.shouldTreatAsExistingNonInteractive(status: status) {
            return true
        }
        if status == errSecItemNotFound {
            return false
        }
        throw KeychainStoreError.unhandledStatus(status)
        #else
        throw KeychainStoreError.unavailableOnPlatform
        #endif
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

    private func copyData(
        forTag tag: String,
        allowInteraction: Bool,
        authenticatedContext: AnyObject? = nil
    ) throws -> Data? {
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
        if let authCtx = authenticatedContext as? LAContext {
            query[kSecUseAuthenticationContext as String] = authCtx
        } else if !allowInteraction {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
        }
        #endif

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if allowInteraction {
            if status == errSecItemNotFound {
                return nil
            }
        } else if Self.shouldTreatAsNonInteractiveMiss(status: status) {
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
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecReturnAttributes as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        #if canImport(LocalAuthentication)
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        #endif

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if Self.shouldTreatAsNonInteractiveMiss(status: status) {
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
