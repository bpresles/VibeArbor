import Foundation
#if canImport(Security)
import Security
#endif
import Testing
@testable import VibeArborCore

@Suite("M12 Biometric Session Cache & Non-Interactive WebSearch Keychain Checks")
struct M12BiometricSessionTests {
    private enum TestError: Error, Equatable {
        case simulatedFailure
    }

    private final class MutableClock: @unchecked Sendable {
        private let lock = NSLock()
        private var currentDate: Date

        init(_ initial: Date = Date(timeIntervalSince1970: 1_000_000)) {
            self.currentDate = initial
        }

        func now() -> Date {
            lock.withLock { currentDate }
        }

        func advance(by seconds: TimeInterval) {
            lock.withLock {
                currentDate = currentDate.addingTimeInterval(seconds)
            }
        }
    }

    private actor AsyncSignal {
        private var signaled = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func signal() {
            signaled = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending {
                waiter.resume()
            }
        }

        func wait() async {
            if signaled { return }
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }
    }

    private final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int = 0

        @discardableResult
        func increment() -> Int {
            lock.withLock {
                value += 1
                return value
            }
        }

        func get() -> Int {
            lock.withLock { value }
        }
    }

    private final class SpyKeychainStore: KeychainStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String: Data] = [:]
        private var _getDataCount = 0
        private var _getDataNonInteractiveCount = 0
        private var _listTagsCount = 0

        var getDataCount: Int { lock.withLock { _getDataCount } }
        var getDataNonInteractiveCount: Int { lock.withLock { _getDataNonInteractiveCount } }
        var listTagsCount: Int { lock.withLock { _listTagsCount } }

        func setData(_ data: Data, forTag tag: String, requireBiometrics: Bool) throws {
            lock.withLock {
                storage[tag] = data
            }
        }

        func getData(forTag tag: String) throws -> Data? {
            lock.withLock {
                _getDataCount += 1
                return storage[tag]
            }
        }

        func getDataNonInteractive(forTag tag: String) throws -> Data? {
            lock.withLock {
                _getDataNonInteractiveCount += 1
                return storage[tag]
            }
        }

        func deleteData(forTag tag: String) throws {
            lock.withLock {
                _ = storage.removeValue(forKey: tag)
            }
        }

        func listTags(prefix: String) throws -> [String] {
            lock.withLock {
                _listTagsCount += 1
                let keys = Array(storage.keys)
                if prefix.isEmpty { return keys.sorted() }
                return keys.filter { $0.hasPrefix(prefix) }.sorted()
            }
        }
    }

    @Test("KeychainSessionCache hits within TTL, invalidates single tag, expires on TTL, and clears on lockAll")
    func sessionCacheLifecycle() throws {
        let clock = MutableClock()
        let cache = KeychainSessionCache(ttl: 900, nowProvider: { clock.now() })
        let loadsA = AtomicCounter()
        let loadsB = AtomicCounter()

        let firstA = try cache.getOrLoad(forTag: "tag.a") {
            loadsA.increment()
            return Data("secret-a".utf8)
        }
        let secondA = try cache.getOrLoad(forTag: "tag.a") {
            loadsA.increment()
            return Data("secret-a-2".utf8)
        }
        #expect(firstA == Data("secret-a".utf8))
        #expect(secondA == Data("secret-a".utf8))
        #expect(loadsA.get() == 1)

        _ = try cache.getOrLoad(forTag: "tag.b") {
            loadsB.increment()
            return Data("secret-b".utf8)
        }
        #expect(loadsB.get() == 1)

        // Invalidate only tag.a -> tag.b remains cached
        cache.invalidate(tag: "tag.a")
        #expect(cache.cachedData(forTag: "tag.a") == nil)
        #expect(cache.cachedData(forTag: "tag.b") == Data("secret-b".utf8))

        _ = try cache.getOrLoad(forTag: "tag.a") {
            loadsA.increment()
            return Data("secret-a-reloaded".utf8)
        }
        #expect(loadsA.get() == 2)

        // Advance just before TTL -> still cached; past TTL -> reloads
        clock.advance(by: 899)
        #expect(cache.cachedData(forTag: "tag.a") == Data("secret-a-reloaded".utf8))
        clock.advance(by: 2)
        #expect(cache.cachedData(forTag: "tag.a") == nil)

        _ = try cache.getOrLoad(forTag: "tag.a") {
            loadsA.increment()
            return Data("secret-a-post-ttl".utf8)
        }
        #expect(loadsA.get() == 3)

        // lockAll() forces next call to reload
        cache.lockAll()
        #expect(cache.cachedData(forTag: "tag.a") == nil)
        #expect(cache.cachedData(forTag: "tag.b") == nil)
        let afterLock = try cache.getOrLoad(forTag: "tag.a") {
            loadsA.increment()
            return Data("secret-a-after-lock".utf8)
        }
        #expect(afterLock == Data("secret-a-after-lock".utf8))
        #expect(loadsA.get() == 4)
    }

    @Test("KeychainSessionCache does not cache nil results or thrown errors")
    func sessionCacheSkipsNilAndErrors() throws {
        let cache = KeychainSessionCache(ttl: 900)
        let nilLoads = AtomicCounter()
        let errLoads = AtomicCounter()

        #expect(try cache.getOrLoad(forTag: "missing") {
            nilLoads.increment()
            return nil
        } == nil)
        #expect(try cache.getOrLoad(forTag: "missing") {
            nilLoads.increment()
            return Data("now-present".utf8)
        } == Data("now-present".utf8))
        #expect(nilLoads.get() == 2)

        #expect(throws: TestError.simulatedFailure) {
            _ = try cache.getOrLoad(forTag: "err") {
                errLoads.increment()
                throw TestError.simulatedFailure
            }
        }
        let recovered = try cache.getOrLoad(forTag: "err") {
            errLoads.increment()
            return Data("recovered".utf8)
        }
        #expect(recovered == Data("recovered".utf8))
        #expect(errLoads.get() == 2)
    }

    @Test("KeychainSessionCache coalesces concurrent getOrLoad calls into a single loader invocation")
    func sessionCacheSingleFlightCoalescing() async throws {
        let cache = KeychainSessionCache(ttl: 900)
        let loaderCount = AtomicCounter()
        let enteredLoader = AsyncSignal()
        let releaseLoader = DispatchSemaphore(value: 0)

        let collectTask = Task {
            await withTaskGroup(of: Data?.self, returning: [Data?].self) { group in
                for _ in 0..<8 {
                    group.addTask {
                        await withCheckedContinuation { continuation in
                            DispatchQueue.global().async {
                                let loaded = try? cache.getOrLoad(forTag: "shared.biometric.tag") {
                                    let count = loaderCount.increment()
                                    if count == 1 {
                                        Task { await enteredLoader.signal() }
                                        releaseLoader.wait()
                                    }
                                    return Data("coalesced-secret".utf8)
                                }
                                continuation.resume(returning: loaded)
                            }
                        }
                    }
                }
                var collected: [Data?] = []
                for await item in group {
                    collected.append(item)
                }
                return collected
            }
        }

        await enteredLoader.wait()
        try? await Task.sleep(for: .milliseconds(30))
        releaseLoader.signal()

        let values = await collectTask.value
        #expect(values.count == 8)
        for value in values {
            #expect(value == Data("coalesced-secret".utf8))
        }
        #expect(loaderCount.get() == 1)
    }

    @Test("KeychainSessionCache discards stale in-flight loader results if invalidate or lockAll runs mid-load")
    func sessionCacheDiscardsStaleInFlightResults() async throws {
        let cache = KeychainSessionCache(ttl: 900)
        let entered1 = AsyncSignal()
        let release1 = DispatchSemaphore(value: 0)

        let task1 = Task {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    let loaded = try? cache.getOrLoad(forTag: "tag.race") {
                        Task { await entered1.signal() }
                        release1.wait()
                        return Data("stale-before-invalidate".utf8)
                    }
                    continuation.resume(returning: loaded)
                }
            }
        }

        await entered1.wait()
        cache.invalidate(tag: "tag.race")
        release1.signal()

        let returned1 = await task1.value
        #expect(returned1 == Data("stale-before-invalidate".utf8))
        #expect(cache.cachedData(forTag: "tag.race") == nil)

        // Repeat with lockAll() mid-load
        let entered2 = AsyncSignal()
        let release2 = DispatchSemaphore(value: 0)
        let task2 = Task {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    let loaded = try? cache.getOrLoad(forTag: "tag.race") {
                        Task { await entered2.signal() }
                        release2.wait()
                        return Data("stale-before-lockall".utf8)
                    }
                    continuation.resume(returning: loaded)
                }
            }
        }

        await entered2.wait()
        cache.lockAll()
        release2.signal()

        let returned2 = await task2.value
        #expect(returned2 == Data("stale-before-lockall".utf8))
        #expect(cache.cachedData(forTag: "tag.race") == nil)
    }

    @Test("WebSearchConfigStore.hasConfiguredKey and activeProviderKind never trigger interactive getData")
    func webSearchNonInteractiveMetadataChecks() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("m12-websearch-spy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let spy = SpyKeychainStore()
        let metadataURL = tempDir.appendingPathComponent("web-search-providers.json", isDirectory: false)
        let store = WebSearchConfigStore(keychain: spy, metadataFileURL: metadataURL)

        try store.saveAPIKey("tvly-test-key", for: .tavily, enabled: true, requireBiometrics: true)
        try store.saveAPIKey("brv-test-key", for: .brave, enabled: true, requireBiometrics: true)
        try store.setPreferredProvider(.brave)

        #expect(spy.getDataCount == 0)
        #expect(store.hasConfiguredKey(for: .tavily) == true)
        #expect(store.hasConfiguredKey(for: .brave) == true)
        #expect(store.hasConfiguredKey(for: .exa) == false)
        #expect(store.activeProviderKind(requested: nil) == .brave)
        #expect(store.activeProviderKind(requested: .exa) == .exa)
        #expect(spy.getDataCount == 0)
        #expect(spy.getDataNonInteractiveCount == 0)
        #expect(spy.listTagsCount > 0)
    }

    @Test("InMemoryKeychainStore.hasData reflects biometric and non-biometric items without getData")
    func inMemoryHasDataBehavior() throws {
        let store = InMemoryKeychainStore()
        #expect(try store.hasData(forTag: "") == false)
        #expect(try store.hasData(forTag: "missing") == false)

        try store.setData(Data("plain".utf8), forTag: "plain.tag", requireBiometrics: false)
        try store.setData(Data("bio".utf8), forTag: "bio.tag", requireBiometrics: true)

        #expect(try store.hasData(forTag: "plain.tag") == true)
        #expect(try store.hasData(forTag: "bio.tag") == true)

        try store.deleteData(forTag: "bio.tag")
        #expect(try store.hasData(forTag: "bio.tag") == false)
    }

    @Test("SecurityKeychainStore shares KeychainSessionCache per service and isolates distinct services")
    func securityKeychainSharedSessionCachePerService() throws {
        let serviceA = "app.vibearbor.tests.shared.\(UUID().uuidString)"
        let serviceB = "app.vibearbor.tests.isolated.\(UUID().uuidString)"

        let storeA1 = SecurityKeychainStore(service: serviceA)
        let storeA2 = SecurityKeychainStore(service: serviceA)
        let storeB = SecurityKeychainStore(service: serviceB)

        #expect(storeA1.sessionCacheForTesting === storeA2.sessionCacheForTesting)
        #expect(storeA1.sessionCacheForTesting !== storeB.sessionCacheForTesting)

        _ = try storeA1.sessionCacheForTesting.getOrLoad(forTag: "api.key") {
            Data("secret-a".utf8)
        }
        _ = try storeB.sessionCacheForTesting.getOrLoad(forTag: "api.key") {
            Data("secret-b".utf8)
        }

        #expect(storeA2.sessionCacheForTesting.cachedData(forTag: "api.key") == Data("secret-a".utf8))
        let existentialA1: any KeychainStoring = storeA1
        existentialA1.lockBiometricSession()
        #expect(storeA2.sessionCacheForTesting.cachedData(forTag: "api.key") == nil)
        #expect(storeB.sessionCacheForTesting.cachedData(forTag: "api.key") == Data("secret-b".utf8))
    }

    @Test("KeychainStoring existential dynamically dispatches unlockBiometricTags and lockBiometricSession")
    func existentialDynamicDispatchForBiometricMethods() async {
        final class BiometricDispatchSpy: KeychainStoring, @unchecked Sendable {
            private let lock = NSLock()
            private var _unlockCalls = 0
            private var _lockCalls = 0
            private var _lastTags: [String] = []
            private var _lastReason: String = ""

            var unlockCalls: Int { lock.withLock { _unlockCalls } }
            var lockCalls: Int { lock.withLock { _lockCalls } }
            var lastTags: [String] { lock.withLock { _lastTags } }
            var lastReason: String { lock.withLock { _lastReason } }

            func setData(_ data: Data, forTag tag: String, requireBiometrics: Bool) throws {}
            func getData(forTag tag: String) throws -> Data? { nil }
            func getDataNonInteractive(forTag tag: String) throws -> Data? { nil }
            func deleteData(forTag tag: String) throws {}
            func listTags(prefix: String) throws -> [String] { [] }
            func hasData(forTag tag: String) throws -> Bool { false }

            func unlockBiometricTags(_ tags: [String], reason: String) async -> Int {
                lock.withLock {
                    _unlockCalls += 1
                    _lastTags = tags
                    _lastReason = reason
                }
                return tags.count
            }

            func lockBiometricSession() {
                lock.withLock {
                    _lockCalls += 1
                }
            }
        }

        let spy = BiometricDispatchSpy()
        let existential: any KeychainStoring = spy
        let unlocked = await existential.unlockBiometricTags(["tag.1", "tag.2"], reason: "Unlock keys")
        existential.lockBiometricSession()

        #expect(unlocked == 2)
        #expect(spy.unlockCalls == 1)
        #expect(spy.lastTags == ["tag.1", "tag.2"])
        #expect(spy.lastReason == "Unlock keys")
        #expect(spy.lockCalls == 1)
    }

    #if canImport(Security)
    @Test("SecurityKeychainStore non-interactive status classification handles interaction and auth failures")
    func securityKeychainNonInteractiveStatusClassification() {
        #expect(SecurityKeychainStore.shouldTreatAsExistingNonInteractive(status: errSecSuccess) == true)
        #expect(SecurityKeychainStore.shouldTreatAsExistingNonInteractive(status: errSecInteractionNotAllowed) == true)
        #expect(SecurityKeychainStore.shouldTreatAsExistingNonInteractive(status: errSecAuthFailed) == true)
        #expect(SecurityKeychainStore.shouldTreatAsExistingNonInteractive(status: errSecItemNotFound) == false)
        #expect(SecurityKeychainStore.shouldTreatAsExistingNonInteractive(status: errSecParam) == false)

        #expect(SecurityKeychainStore.shouldTreatAsNonInteractiveMiss(status: errSecItemNotFound) == true)
        #expect(SecurityKeychainStore.shouldTreatAsNonInteractiveMiss(status: errSecInteractionNotAllowed) == true)
        #expect(SecurityKeychainStore.shouldTreatAsNonInteractiveMiss(status: errSecAuthFailed) == true)
        #expect(SecurityKeychainStore.shouldTreatAsNonInteractiveMiss(status: errSecSuccess) == false)
        #expect(SecurityKeychainStore.shouldTreatAsNonInteractiveMiss(status: errSecParam) == false)
    }
    #endif

    @Test("performBatchBiometricUnlock skips prompts when unlocked, uses 1 prompt for N locked tags, and respects lockAll/cancel")
    func batchBiometricUnlockBehavior() async {
        // 1. Zero locked tags -> zero biometric prompts
        do {
            let cache = KeychainSessionCache(ttl: 900)
            let evalCount = AtomicCounter()
            _ = try? cache.getOrLoad(forTag: "cached.tag") { Data("cached".utf8) }
            let count = await SecurityKeychainStore.performBatchBiometricUnlock(
                tags: ["cached.tag", "plain.tag", "missing.tag", ""],
                cache: cache,
                hasTag: { $0 != "missing.tag" },
                readNonInteractive: { $0 == "plain.tag" ? Data("plain".utf8) : nil },
                evaluateBiometrics: {
                    evalCount.increment()
                    return true
                },
                readAuthenticated: { _ in nil }
            )
            #expect(count == 0)
            #expect(evalCount.get() == 0)
        }

        // 2. Three locked tags (+ duplicates, non-bio, cached) -> exactly 1 evaluation unlocks all 3
        do {
            let cache = KeychainSessionCache(ttl: 900)
            let evalCount = AtomicCounter()
            _ = try? cache.getOrLoad(forTag: "already.cached") { Data("ok".utf8) }
            let locked = Set(["bio.1", "bio.2", "bio.3"])
            let count = await SecurityKeychainStore.performBatchBiometricUnlock(
                tags: ["bio.1", "bio.2", "bio.1", "plain.tag", "already.cached", "bio.3"],
                cache: cache,
                hasTag: { _ in true },
                readNonInteractive: { $0 == "plain.tag" ? Data("plain".utf8) : nil },
                evaluateBiometrics: {
                    evalCount.increment()
                    return true
                },
                readAuthenticated: { tag in
                    locked.contains(tag) ? Data("secret-\(tag)".utf8) : nil
                }
            )
            #expect(count == 3)
            #expect(evalCount.get() == 1)
            #expect(cache.cachedData(forTag: "bio.1") == Data("secret-bio.1".utf8))
            #expect(cache.cachedData(forTag: "bio.2") == Data("secret-bio.2".utf8))
            #expect(cache.cachedData(forTag: "bio.3") == Data("secret-bio.3".utf8))
        }

        // 3. Cancelled biometric prompt -> 0 tags cached
        do {
            let cache = KeychainSessionCache(ttl: 900)
            let readAuthCount = AtomicCounter()
            let count = await SecurityKeychainStore.performBatchBiometricUnlock(
                tags: ["bio.1", "bio.2"],
                cache: cache,
                hasTag: { _ in true },
                readNonInteractive: { _ in nil },
                evaluateBiometrics: { false },
                readAuthenticated: { _ in
                    readAuthCount.increment()
                    return Data("secret".utf8)
                }
            )
            #expect(count == 0)
            #expect(readAuthCount.get() == 0)
            #expect(cache.cachedData(forTag: "bio.1") == nil)
        }

        // 4. lockAll() called while biometric prompt is in-flight -> 0 stale secrets cached
        do {
            let cache = KeychainSessionCache(ttl: 900)
            let count = await SecurityKeychainStore.performBatchBiometricUnlock(
                tags: ["bio.1", "bio.2"],
                cache: cache,
                hasTag: { _ in true },
                readNonInteractive: { _ in nil },
                evaluateBiometrics: {
                    cache.lockAll()
                    return true
                },
                readAuthenticated: { tag in Data("stale-\(tag)".utf8) }
            )
            #expect(count == 0)
            #expect(cache.cachedData(forTag: "bio.1") == nil)
            #expect(cache.cachedData(forTag: "bio.2") == nil)
        }
    }
}
