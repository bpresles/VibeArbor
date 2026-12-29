import CryptoKit
import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("NpmInstaller & BunShimResolver M8.1", .serialized)
struct NpmInstallerTests {

    // MARK: - BunShimResolver M8 Helpers

    @Test("BunShimResolver identifies incompatible platform optional native packages and preserves WASM")
    func platformOptionalNativePackageFiltering() {
        #expect(BunShimResolver.isPlatformOptionalNativePackage("@tailwindcss/oxide-darwin-arm64") == true)
        #expect(BunShimResolver.isPlatformOptionalNativePackage("@rolldown/binding-linux-x64-gnu") == true)
        #expect(BunShimResolver.isPlatformOptionalNativePackage("@esbuild/darwin-arm64") == true)
        #expect(BunShimResolver.isPlatformOptionalNativePackage("lightningcss-darwin-arm64") == true)
        #expect(BunShimResolver.isPlatformOptionalNativePackage("fsevents") == true)
        #expect(BunShimResolver.isPlatformOptionalNativePackage("@rollup/rollup-darwin-arm64") == true)
        #expect(BunShimResolver.isPlatformOptionalNativePackage("@remotion/compositor-darwin-arm64") == true)

        // WASM alternatives must NOT be filtered
        #expect(BunShimResolver.isPlatformOptionalNativePackage("lightningcss-wasm") == false)
        #expect(BunShimResolver.isPlatformOptionalNativePackage("esbuild-wasm") == false)
        #expect(BunShimResolver.isPlatformOptionalNativePackage("@rollup/wasm-node") == false)

        // OS/CPU/libc metadata checks
        #expect(BunShimResolver.isPlatformOptionalNativePackage("custom-bin", os: ["darwin"], cpu: ["arm64"], libc: nil) == true)
        #expect(BunShimResolver.isPlatformOptionalNativePackage("custom-bin", os: ["ios"], cpu: ["x64"], libc: nil) == true)
        #expect(BunShimResolver.isPlatformOptionalNativePackage("custom-bin", os: ["ios"], cpu: ["arm64"], libc: ["glibc"]) == true)
        #expect(BunShimResolver.isPlatformOptionalNativePackage("pure-js-pkg", os: ["!win32"], cpu: nil, libc: nil) == false)
        #expect(BunShimResolver.isPlatformOptionalNativePackage("ios-pkg", os: ["ios"], cpu: ["arm64"], libc: nil) == false)
    }

    @Test("BunShimResolver classifies build-time shimmed and skipped packages")
    func buildTimeShimmedAndSkippedClassification() {
        for shimmed in ["esbuild", "rolldown", "rollup", "lightningcss", "@swc/core", "@biomejs/biome"] {
            let info = BunShimResolver.isBuildTimeShimmedOrSkippedPackage(shimmed)
            #expect(info != nil, "Expected \(shimmed) to be classified")
            #expect(info?.skipped == false)
        }

        for skipped in ["@tailwindcss/oxide", "fsevents", "@playwright/test", "puppeteer", "chromium", "sharp", "ffmpeg-static", "@remotion/compositor-darwin-arm64"] {
            let info = BunShimResolver.isBuildTimeShimmedOrSkippedPackage(skipped)
            #expect(info != nil, "Expected \(skipped) to be classified")
            #expect(info?.skipped == true)
        }

        #expect(BunShimResolver.isBuildTimeShimmedOrSkippedPackage("zod") == nil)
    }

    // MARK: - Full Install, SRI, Cache Reuse & Bins

    @Test("NpmInstaller resolves, verifies SHA-512 SRI, extracts, reuses cache via clonefile, and writes bins & lockfile v2")
    func fullInstallVerificationCacheAndBins() async throws {
        let root = makeTempDirectory(prefix: "npm-full")
        let project1 = root.appendingPathComponent("proj1", isDirectory: true)
        let project2 = root.appendingPathComponent("proj2", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: project1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: project2, withIntermediateDirectories: true)

        let zodTarball = Data("tarball-zod-3.23.8".utf8)
        let zodSRI = sha512SRI(of: zodTarball)
        let cliTarball = Data("tarball-mycli-1.0.0".utf8)
        let cliSRI = sha512SRI(of: cliTarball)

        let pkgJSON = """
        {
          "name": "app-one",
          "dependencies": {
            "zod": "^3.23.0",
            "my-cli": "^1.0.0"
          }
        }
        """
        try pkgJSON.write(to: project1.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try pkgJSON.write(to: project2.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let downloadCount = LockedCounter()
        let session = makeMockSession { request in
            let url = try #require(request.url)
            switch url.absoluteString {
            case "https://registry.npmjs.org/zod":
                #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.npm.install-v1+json")
                return Self.jsonResponse(url: url, statusCode: 200, headers: ["ETag": "\"zod-v1\""], json: [
                    "name": "zod",
                    "dist-tags": ["latest": "3.23.8"],
                    "versions": [
                        "3.23.0": [
                            "version": "3.23.0",
                            "dist": ["tarball": "https://registry.npmjs.org/zod/-/zod-3.23.0.tgz", "integrity": zodSRI],
                        ],
                        "3.23.8": [
                            "version": "3.23.8",
                            "dist": ["tarball": "https://registry.npmjs.org/zod/-/zod-3.23.8.tgz", "integrity": zodSRI],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/my-cli":
                return Self.jsonResponse(url: url, statusCode: 200, headers: ["ETag": "\"cli-v1\""], json: [
                    "name": "my-cli",
                    "dist-tags": ["latest": "1.0.0"],
                    "versions": [
                        "1.0.0": [
                            "version": "1.0.0",
                            "bin": ["mycli": "./bin/cli.js"],
                            "dependencies": ["zod": "^3.23.0"],
                            "dist": ["tarball": "https://registry.npmjs.org/my-cli/-/my-cli-1.0.0.tgz", "integrity": cliSRI],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/zod/-/zod-3.23.8.tgz":
                downloadCount.increment()
                return Self.dataResponse(url: url, data: zodTarball)
            case "https://registry.npmjs.org/my-cli/-/my-cli-1.0.0.tgz":
                downloadCount.increment()
                return Self.dataResponse(url: url, data: cliTarball)
            default:
                Issue.record("Unexpected URL: \(url.absoluteString)")
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            }
        }

        let seenOptionalFlags = LockedBox<[Bool]>([])
        let extractor = MockArchiveExtractor { tgzPath, destDir, isOptional in
            seenOptionalFlags.mutate { $0.append(isOptional) }
            let data = try? Data(contentsOf: URL(fileURLWithPath: tgzPath))
            let name = (data == zodTarball) ? "zod" : "my-cli"
            let version = (data == zodTarball) ? "3.23.8" : "1.0.0"
            let dest = URL(fileURLWithPath: destDir, isDirectory: true)
            try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            try? #"{"name":"\#(name)","version":"\#(version)"}"#.write(
                to: dest.appendingPathComponent("package.json"),
                atomically: true,
                encoding: .utf8
            )
            try? "module.exports = '\(name)@\(version)';\n".write(
                to: dest.appendingPathComponent("index.js"),
                atomically: true,
                encoding: .utf8
            )
            if name == "my-cli" {
                let binDir = dest.appendingPathComponent("bin", isDirectory: true)
                try? FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
                try? "console.log('hi');\n".write(to: binDir.appendingPathComponent("cli.js"), atomically: true, encoding: .utf8)
            }
            return ArchiveExtractResult(status: "ok", extractedFileCount: 2, extractedBytes: 128)
        }

        let installer = NpmInstaller(urlSession: session, archiveExtractor: extractor, cacheRoot: cacheDir.path)

        // First install downloads both packages
        let summary1 = try await installer.install(projectDir: project1.path)
        #expect(summary1.installedCount == 2)
        #expect(summary1.reusedFromCacheCount == 0)
        #expect(downloadCount.value == 2)
        #expect(FileManager.default.fileExists(atPath: project1.appendingPathComponent("node_modules/zod/index.js").path))
        #expect(FileManager.default.fileExists(atPath: project1.appendingPathComponent("node_modules/my-cli/bin/cli.js").path))

        // Verify .vibearbor-bins.json and NO .bin directory
        let binsURL = project1.appendingPathComponent("node_modules/.vibearbor-bins.json")
        #expect(FileManager.default.fileExists(atPath: binsURL.path))
        #expect(FileManager.default.fileExists(atPath: project1.appendingPathComponent("node_modules/.bin").path) == false)
        let binsMap = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: binsURL))
        #expect(binsMap["mycli"] == "node_modules/my-cli/bin/cli.js")

        // Verify lockfile v2 schema
        let lockData = try Data(contentsOf: URL(fileURLWithPath: summary1.lockfilePath))
        let lock = try JSONDecoder().decode(VibeArborLockfileV2.self, from: lockData)
        #expect(lock.lockfileVersion == 2)
        #expect(lock.packages["node_modules/zod"]?.version == "3.23.8")
        #expect(lock.packages["node_modules/zod"]?.integrity == zodSRI)
        #expect(lock.bins["mycli"] == "node_modules/my-cli/bin/cli.js")

        // Second install in project2 reuses cache without downloading tarballs again (and uses ETag 304 if needed)
        let summary2 = try await installer.install(projectDir: project2.path)
        #expect(summary2.installedCount == 2)
        #expect(summary2.reusedFromCacheCount == 2)
        #expect(downloadCount.value == 2)
        #expect(FileManager.default.fileExists(atPath: project2.appendingPathComponent("node_modules/zod/index.js").path))
        #expect(FileManager.default.fileExists(atPath: project2.appendingPathComponent("node_modules/my-cli/bin/cli.js").path))
    }

    // MARK: - SHA-512 SRI Mismatch Rejection

    @Test("NpmInstaller aborts immediately on SHA-512 SRI integrity mismatch")
    func sha512IntegrityMismatchRejection() async throws {
        let root = makeTempDirectory(prefix: "npm-sri-fail")
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        try #"{"name":"sri-fail","dependencies":{"evil":"1.0.0"}}"#.write(
            to: root.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )

        let expectedSRI = sha512SRI(of: Data("legit-bytes".utf8))
        let tamperedBytes = Data("tampered-bytes".utf8)

        let session = makeMockSession { request in
            let url = try #require(request.url)
            if url.absoluteString == "https://registry.npmjs.org/evil" {
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "evil",
                    "versions": [
                        "1.0.0": [
                            "version": "1.0.0",
                            "dist": ["tarball": "https://registry.npmjs.org/evil/-/evil-1.0.0.tgz", "integrity": expectedSRI],
                        ],
                    ],
                ])
            }
            return Self.dataResponse(url: url, data: tamperedBytes)
        }

        let extractorCalled = LockedCounter()
        let extractor = MockArchiveExtractor { _, _, _ in
            extractorCalled.increment()
            return ArchiveExtractResult(status: "ok")
        }

        let installer = NpmInstaller(urlSession: session, archiveExtractor: extractor, cacheRoot: cacheDir.path)
        do {
            _ = try await installer.install(projectDir: root.path)
            Issue.record("Expected NpmInstallerError.integrityMismatch")
        } catch let error as NpmInstallerError {
            if case let .integrityMismatch(package, _, _) = error {
                #expect(package == "evil")
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
        #expect(extractorCalled.value == 0)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("node_modules/evil").path) == false)
    }

    // MARK: - Disk ETag Cache (304 Not Modified)

    @Test("NpmInstaller caches metadata with ETag and reuses disk body on HTTP 304")
    func etagDiskCacheReusesOn304() async throws {
        let root = makeTempDirectory(prefix: "npm-etag")
        let proj = root.appendingPathComponent("proj", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
        try #"{"name":"etag-app","dependencies":{"tiny":"1.0.0"}}"#.write(
            to: proj.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )

        let tarball = Data("tiny-1.0.0".utf8)
        let sri = sha512SRI(of: tarball)
        let requestCount = LockedCounter()
        let seenIfNoneMatch = LockedBox<String?>(nil)

        let session = makeMockSession { request in
            let url = try #require(request.url)
            if url.absoluteString == "https://registry.npmjs.org/tiny" {
                let n = requestCount.incrementAndGet()
                if n == 1 {
                    return Self.jsonResponse(url: url, statusCode: 200, headers: ["ETag": "\"etag-tiny-1\""], json: [
                        "name": "tiny",
                        "versions": [
                            "1.0.0": [
                                "version": "1.0.0",
                                "dist": ["tarball": "https://registry.npmjs.org/tiny/-/tiny-1.0.0.tgz", "integrity": sri],
                            ],
                        ],
                    ])
                } else {
                    seenIfNoneMatch.set(request.value(forHTTPHeaderField: "If-None-Match"))
                    return Self.dataResponse(url: url, statusCode: 304, data: Data())
                }
            }
            return Self.dataResponse(url: url, data: tarball)
        }

        let extractor = Self.simpleExtractor()
        let installer = NpmInstaller(urlSession: session, archiveExtractor: extractor, cacheRoot: cacheDir.path)

        let first = try await installer.install(projectDir: proj.path)
        #expect(first.installedCount == 1)

        let second = try await installer.install(projectDir: proj.path)
        #expect(second.installedCount == 1)
        #expect(seenIfNoneMatch.get() == "\"etag-tiny-1\"")
    }

    // MARK: - JSONC bun.lock Pinning & bun.lockb Warning

    @Test("NpmInstaller reads JSONC bun.lock pins without mutating bun.lock, and warns on bun.lockb")
    func jsoncBunLockPinningAndBinaryLockWarning() async throws {
        let root = makeTempDirectory(prefix: "npm-bunlock")
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        try #"{"name":"bunlock-app","dependencies":{"pinpkg":"^1.0.0"}}"#.write(
            to: root.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )

        let bunLockOriginal = """
        {
          // Bun JSONC lockfile comment
          "lockfileVersion": 1,
          "workspaces": {
            "": {
              "name": "bunlock-app",
              "dependencies": {
                "pinpkg": "^1.0.0",
              },
            },
          },
          /* block comment with trailing commas */
          "packages": {
            "pinpkg": ["pinpkg@1.2.0", "", {}, "sha512-dummy"],
          },
        }
        """
        let bunLockURL = root.appendingPathComponent("bun.lock")
        try bunLockOriginal.write(to: bunLockURL, atomically: true, encoding: .utf8)

        let tar120 = Data("pinpkg-1.2.0".utf8)
        let sri120 = sha512SRI(of: tar120)
        let tar150 = Data("pinpkg-1.5.0".utf8)
        let sri150 = sha512SRI(of: tar150)

        let session = makeMockSession { request in
            let url = try #require(request.url)
            switch url.absoluteString {
            case "https://registry.npmjs.org/pinpkg":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "pinpkg",
                    "dist-tags": ["latest": "1.5.0"],
                    "versions": [
                        "1.2.0": ["version": "1.2.0", "dist": ["tarball": "https://registry.npmjs.org/pinpkg/-/pinpkg-1.2.0.tgz", "integrity": sri120]],
                        "1.5.0": ["version": "1.5.0", "dist": ["tarball": "https://registry.npmjs.org/pinpkg/-/pinpkg-1.5.0.tgz", "integrity": sri150]],
                    ],
                ])
            case "https://registry.npmjs.org/pinpkg/-/pinpkg-1.2.0.tgz":
                return Self.dataResponse(url: url, data: tar120)
            default:
                Issue.record("Expected pinned 1.2.0 tarball, got \(url.absoluteString)")
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            }
        }

        let installer = NpmInstaller(urlSession: session, archiveExtractor: Self.simpleExtractor(), cacheRoot: cacheDir.path)
        let summary = try await installer.install(projectDir: root.path)
        #expect(summary.installedCount == 1)

        // bun.lock must NOT be mutated
        #expect(try String(contentsOf: bunLockURL, encoding: .utf8) == bunLockOriginal)

        let lock = try JSONDecoder().decode(VibeArborLockfileV2.self, from: Data(contentsOf: URL(fileURLWithPath: summary.lockfilePath)))
        #expect(lock.packages["node_modules/pinpkg"]?.version == "1.2.0")

        // Also test binary bun.lockb warning
        let lockbDir = makeTempDirectory(prefix: "npm-lockb")
        try #"{"name":"lockb-app","dependencies":{}}"#.write(to: lockbDir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try Data([0x00, 0x01, 0x02]).write(to: lockbDir.appendingPathComponent("bun.lockb"))
        let lockbSummary = try await installer.install(projectDir: lockbDir.path)
        #expect(lockbSummary.warnings.contains { $0.contains("bun.lockb") })
    }

    // MARK: - Monorepo Workspaces Hoisting & Nesting

    @Test("NpmInstaller handles monorepo workspaces, workspace:*, hoisting, nesting, and workspaceMap")
    func monorepoWorkspacesHoistingAndNesting() async throws {
        let root = makeTempDirectory(prefix: "npm-workspaces")
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        let sharedDir = root.appendingPathComponent("packages/shared", isDirectory: true)
        let frontendDir = root.appendingPathComponent("frontend", isDirectory: true)
        let backendDir = root.appendingPathComponent("backend", isDirectory: true)
        for d in [sharedDir, frontendDir, backendDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        try """
        {
          "name": "monorepo",
          "private": true,
          "workspaces": ["packages/*", "frontend", "backend"]
        }
        """.write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        try """
        {
          "name": "@acme/shared",
          "version": "1.0.0",
          "dependencies": {
            "ms": "^2.1.0"
          }
        }
        """.write(to: sharedDir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        try """
        {
          "name": "frontend",
          "version": "1.0.0",
          "dependencies": {
            "@acme/shared": "workspace:*",
            "ms": "^2.1.0"
          }
        }
        """.write(to: frontendDir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        try """
        {
          "name": "backend",
          "version": "1.0.0",
          "dependencies": {
            "ms": "^1.0.0"
          }
        }
        """.write(to: backendDir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let tarMs1 = Data("ms-1.0.0".utf8)
        let sriMs1 = sha512SRI(of: tarMs1)
        let tarMs2 = Data("ms-2.1.3".utf8)
        let sriMs2 = sha512SRI(of: tarMs2)

        let session = makeMockSession { request in
            let url = try #require(request.url)
            switch url.absoluteString {
            case "https://registry.npmjs.org/ms":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "ms",
                    "versions": [
                        "1.0.0": ["version": "1.0.0", "dist": ["tarball": "https://registry.npmjs.org/ms/-/ms-1.0.0.tgz", "integrity": sriMs1]],
                        "2.1.3": ["version": "2.1.3", "dist": ["tarball": "https://registry.npmjs.org/ms/-/ms-2.1.3.tgz", "integrity": sriMs2]],
                    ],
                ])
            case "https://registry.npmjs.org/ms/-/ms-2.1.3.tgz":
                return Self.dataResponse(url: url, data: tarMs2)
            case "https://registry.npmjs.org/ms/-/ms-1.0.0.tgz":
                return Self.dataResponse(url: url, data: tarMs1)
            default:
                Issue.record("Unexpected URL: \(url.absoluteString)")
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            }
        }

        let installer = NpmInstaller(urlSession: session, archiveExtractor: Self.simpleExtractor(), cacheRoot: cacheDir.path)
        let summary = try await installer.install(projectDir: root.path)
        #expect(summary.installedCount == 2)

        let lock = try JSONDecoder().decode(VibeArborLockfileV2.self, from: Data(contentsOf: URL(fileURLWithPath: summary.lockfilePath)))
        #expect(lock.workspaceMap["@acme/shared"] == "packages/shared")
        #expect(lock.workspaceMap["frontend"] == "frontend")
        #expect(lock.workspaceMap["backend"] == "backend")

        // Compatible 2.1.3 hoisted at root (alphabetically backend < frontend < packages/shared; Wait: backend is enqueued BEFORE frontend/packages/shared! So 1.0.0 hoists at root and 2.1.3 nests in packages/shared, OR vice versa — both versions must exist in separate node_modules!)
        let rootMs = lock.packages["node_modules/ms"]?.version
        let nestedInShared = lock.packages["packages/shared/node_modules/ms"]?.version
        let nestedInBackend = lock.packages["backend/node_modules/ms"]?.version
        #expect(rootMs != nil)
        #expect((rootMs == "1.0.0" && nestedInShared == "2.1.3") || (rootMs == "2.1.3" && nestedInBackend == "1.0.0"))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("node_modules/@acme/shared/package.json").path))
    }

    // MARK: - Optional Native Skip, Required Native Block & Lifecycle Scripts

    @Test("NpmInstaller skips optional native binaries, blocks required native binaries, and counts lifecycle scripts")
    func optionalSkipRequiredBlockAndLifecycleScripts() async throws {
        let root = makeTempDirectory(prefix: "npm-native-lifecycle")
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)

        try """
        {
          "name": "native-test",
          "dependencies": {
            "pure-with-scripts": "1.0.0"
          },
          "optionalDependencies": {
            "@tailwindcss/oxide-darwin-arm64": "4.0.0",
            "optional-extract-skip": "1.0.0"
          }
        }
        """.write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let pureTar = Data("pure-tar".utf8)
        let pureSRI = sha512SRI(of: pureTar)
        let optTar = Data("opt-tar".utf8)
        let optSRI = sha512SRI(of: optTar)

        let oxideFetched = LockedCounter()
        let session = makeMockSession { request in
            let url = try #require(request.url)
            switch url.absoluteString {
            case "https://registry.npmjs.org/@tailwindcss%2Foxide-darwin-arm64":
                oxideFetched.increment()
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            case "https://registry.npmjs.org/pure-with-scripts":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "pure-with-scripts",
                    "versions": [
                        "1.0.0": [
                            "version": "1.0.0",
                            "scripts": [
                                "preinstall": "echo bad1",
                                "postinstall": "node install.js",
                                "test": "bun test",
                            ],
                            "dist": ["tarball": "https://registry.npmjs.org/pure-with-scripts/-/1.0.0.tgz", "integrity": pureSRI],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/optional-extract-skip":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "optional-extract-skip",
                    "versions": [
                        "1.0.0": [
                            "version": "1.0.0",
                            "dist": ["tarball": "https://registry.npmjs.org/optional-extract-skip/-/1.0.0.tgz", "integrity": optSRI],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/pure-with-scripts/-/1.0.0.tgz":
                return Self.dataResponse(url: url, data: pureTar)
            case "https://registry.npmjs.org/optional-extract-skip/-/1.0.0.tgz":
                return Self.dataResponse(url: url, data: optTar)
            default:
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            }
        }

        let seenOptionalFlags = LockedBox<[Bool]>([])
        let extractor = MockArchiveExtractor { tgzPath, destDir, isOptional in
            seenOptionalFlags.mutate { $0.append(isOptional) }
            let data = try? Data(contentsOf: URL(fileURLWithPath: tgzPath))
            if data == optTar {
                return ArchiveExtractResult(status: "skipped_optional", reason: "Contains optional native addon")
            }
            let dest = URL(fileURLWithPath: destDir, isDirectory: true)
            try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            try? #"{"name":"pure-with-scripts","version":"1.0.0"}"#.write(to: dest.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            return ArchiveExtractResult(status: "ok", extractedFileCount: 1, extractedBytes: 32)
        }

        let installer = NpmInstaller(urlSession: session, archiveExtractor: extractor, cacheRoot: cacheDir.path)
        let summary = try await installer.install(projectDir: root.path)

        #expect(oxideFetched.value == 0)
        #expect(seenOptionalFlags.get().contains(false))
        #expect(seenOptionalFlags.get().contains(true))
        #expect(summary.skippedOptionalPackages.contains("@tailwindcss/oxide-darwin-arm64"))
        #expect(summary.skippedOptionalPackages.contains("optional-extract-skip"))
        #expect(summary.skippedLifecycleScriptCount == 2)
        #expect(summary.warnings.contains { $0.contains("Skipped 2 lifecycle script(s)") && $0.contains("2.5.2") })

        // Now test required native binary block from ArchiveExtractResult
        let blockedDir = makeTempDirectory(prefix: "npm-req-blocked")
        try #"{"name":"blocked-req","dependencies":{"native-dep":"1.0.0"}}"#.write(
            to: blockedDir.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )
        let blockedTar = Data("blocked-tar".utf8)
        let blockedSRI = sha512SRI(of: blockedTar)
        let blockedSession = makeMockSession { request in
            let url = try #require(request.url)
            if url.absoluteString == "https://registry.npmjs.org/native-dep" {
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "native-dep",
                    "versions": [
                        "1.0.0": ["version": "1.0.0", "dist": ["tarball": "https://registry.npmjs.org/native-dep/-/1.0.0.tgz", "integrity": blockedSRI]],
                    ],
                ])
            }
            return Self.dataResponse(url: url, data: blockedTar)
        }
        let blockingExtractor = MockArchiveExtractor { _, _, _ in
            ArchiveExtractResult(status: "blocked", reason: "Mach-O binary", blockedFiles: ["build/Release/addon.node"])
        }
        let blockedInstaller = NpmInstaller(urlSession: blockedSession, archiveExtractor: blockingExtractor, cacheRoot: cacheDir.path)
        do {
            _ = try await blockedInstaller.install(projectDir: blockedDir.path)
            Issue.record("Expected NpmInstallerError.blockedNativeBinary")
        } catch let error as NpmInstallerError {
            if case let .blockedNativeBinary(package, files, _) = error {
                #expect(package == "native-dep")
                #expect(files == ["build/Release/addon.node"])
                #expect(error.localizedDescription.contains("2.5.2"))
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
    }

    // MARK: - add & remove

    @Test("NpmInstaller add (-d/-E) and remove update package.json, node_modules, and lockfile")
    func addAndRemovePackages() async throws {
        let root = makeTempDirectory(prefix: "npm-add-remove")
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        try #"{"name":"add-rm-app","dependencies":{}}"#.write(
            to: root.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )

        let tarA = Data("pkg-a-1.4.2".utf8)
        let sriA = sha512SRI(of: tarA)
        let tarB = Data("pkg-b-2.0.0".utf8)
        let sriB = sha512SRI(of: tarB)

        let session = makeMockSession { request in
            let url = try #require(request.url)
            switch url.absoluteString {
            case "https://registry.npmjs.org/pkg-a":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "pkg-a",
                    "dist-tags": ["latest": "1.4.2"],
                    "versions": [
                        "1.4.2": ["version": "1.4.2", "dist": ["tarball": "https://registry.npmjs.org/pkg-a/-/1.4.2.tgz", "integrity": sriA]],
                    ],
                ])
            case "https://registry.npmjs.org/pkg-b":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "pkg-b",
                    "dist-tags": ["latest": "2.0.0"],
                    "versions": [
                        "2.0.0": ["version": "2.0.0", "dist": ["tarball": "https://registry.npmjs.org/pkg-b/-/2.0.0.tgz", "integrity": sriB]],
                    ],
                ])
            case "https://registry.npmjs.org/pkg-a/-/1.4.2.tgz":
                return Self.dataResponse(url: url, data: tarA)
            case "https://registry.npmjs.org/pkg-b/-/2.0.0.tgz":
                return Self.dataResponse(url: url, data: tarB)
            default:
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            }
        }

        let installer = NpmInstaller(urlSession: session, archiveExtractor: Self.simpleExtractor(), cacheRoot: cacheDir.path)

        let s1 = try await installer.add(packages: ["pkg-a"], projectDir: root.path, dev: false, exact: false)
        #expect(s1.installedCount == 1)

        let s2 = try await installer.add(packages: ["pkg-b"], projectDir: root.path, dev: true, exact: true)
        #expect(s2.installedCount == 2)

        let pkgData = try Data(contentsOf: root.appendingPathComponent("package.json"))
        let pkgObj = try #require(try JSONSerialization.jsonObject(with: pkgData) as? [String: Any])
        #expect((pkgObj["dependencies"] as? [String: String])?["pkg-a"] == "^1.4.2")
        #expect((pkgObj["devDependencies"] as? [String: String])?["pkg-b"] == "2.0.0")
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("node_modules/pkg-a/package.json").path))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("node_modules/pkg-b/package.json").path))

        let s3 = try await installer.remove(packages: ["pkg-a"], projectDir: root.path)
        #expect(s3.installedCount == 1)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("node_modules/pkg-a").path) == false)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("node_modules/pkg-b/package.json").path) == true)
    }

    // MARK: - HTTPS-Only, Private-IP Rejection & Scoped .npmrc

    @Test("NpmInstaller enforces HTTPS-only public URLs, supports scoped .npmrc, and never logs auth tokens")
    func httpsOnlyPrivateIPRejectionAndScopedNpmrc() async throws {
        // Reject non-HTTPS or private IP tarball/registry URLs
        #expect(throws: NpmInstallerError.self) {
            _ = try NpmInstaller.validatePublicHTTPSURL("http://registry.npmjs.org/zod", isTarball: false)
        }
        #expect(throws: NpmInstallerError.self) {
            _ = try NpmInstaller.validatePublicHTTPSURL("https://127.0.0.1/pkg.tgz", isTarball: true)
        }
        #expect(throws: NpmInstallerError.self) {
            _ = try NpmInstaller.validatePublicHTTPSURL("https://192.168.1.10/pkg.tgz", isTarball: true)
        }
        #expect(throws: NpmInstallerError.self) {
            _ = try NpmInstaller.validatePublicHTTPSURL("https://10.0.0.5/pkg.tgz", isTarball: true)
        }
        #expect(throws: NpmInstallerError.self) {
            _ = try NpmInstaller.validatePublicHTTPSURL("https://localhost/pkg.tgz", isTarball: true)
        }
        // Trailing FQDN dots on localhost / .local must still be rejected (Minor #2)
        #expect(throws: NpmInstallerError.self) {
            _ = try NpmInstaller.validatePublicHTTPSURL("https://localhost./pkg.tgz", isTarball: true)
        }
        #expect(throws: NpmInstallerError.self) {
            _ = try NpmInstaller.validatePublicHTTPSURL("https://printer.local./pkg.tgz", isTarball: true)
        }

        let root = makeTempDirectory(prefix: "npm-scoped-npmrc")
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        try """
        @private:registry=https://npm.pkg.github.com
        //npm.pkg.github.com/:_authToken=ghp_super_secret_token_do_not_log
        @customport:registry=https://npm.example.com:8443
        //npm.example.com:8443/:_authToken=port_8443_secret_token
        """.write(to: root.appendingPathComponent(".npmrc"), atomically: true, encoding: .utf8)

        try #"{"name":"scoped-app","dependencies":{"@private/lib":"1.0.0","@customport/tool":"1.0.0"}}"#.write(
            to: root.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )

        let seenAuth = LockedBox<String?>(nil)
        let seenPortAuth = LockedBox<String?>(nil)
        let tarball = Data("private-lib".utf8)
        let sri = sha512SRI(of: tarball)
        let portTarball = Data("custom-port-tool".utf8)
        let portSRI = sha512SRI(of: portTarball)
        let session = makeMockSession { request in
            let url = try #require(request.url)
            switch url.absoluteString {
            case "https://npm.pkg.github.com/@private%2Flib":
                seenAuth.set(request.value(forHTTPHeaderField: "Authorization"))
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "@private/lib",
                    "versions": [
                        "1.0.0": ["version": "1.0.0", "dist": ["tarball": "https://npm.pkg.github.com/@private/lib/-/lib-1.0.0.tgz", "integrity": sri]],
                    ],
                ])
            case "https://npm.pkg.github.com/@private/lib/-/lib-1.0.0.tgz":
                return Self.dataResponse(url: url, data: tarball)
            case "https://npm.example.com:8443/@customport%2Ftool":
                seenPortAuth.set(request.value(forHTTPHeaderField: "Authorization"))
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "@customport/tool",
                    "versions": [
                        "1.0.0": ["version": "1.0.0", "dist": ["tarball": "https://npm.example.com:8443/@customport/tool/-/tool-1.0.0.tgz", "integrity": portSRI]],
                    ],
                ])
            case "https://npm.example.com:8443/@customport/tool/-/tool-1.0.0.tgz":
                return Self.dataResponse(url: url, data: portTarball)
            default:
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            }
        }

        let runtime = VibeArborJSRuntime(
            moduleCompiler: NoOpJSModuleCompiler(),
            archiveExtractor: Self.simpleExtractor(),
            urlSession: session
        )
        let result = await runtime.executeAsync(
            argv: ["bun", "install"],
            cwd: root.path,
            env: [
                "VIBEARBOR_SANDBOX_ROOT": root.path,
                "VIBEARBOR_NPM_CACHE_DIR": cacheDir.path,
            ]
        )
        #expect(result.exitCode == 0, "stderr: \(result.stderr)")
        #expect(seenAuth.get() == "Bearer ghp_super_secret_token_do_not_log")
        #expect(seenPortAuth.get() == "Bearer port_8443_secret_token")
        #expect(!result.stdout.contains("ghp_super_secret_token_do_not_log"))
        #expect(!result.stderr.contains("ghp_super_secret_token_do_not_log"))

        let lockText = try String(contentsOf: root.appendingPathComponent("vibearbor.lock.json"), encoding: .utf8)
        #expect(!lockText.contains("ghp_super_secret_token_do_not_log"))
    }

    // MARK: - Redirect SSRF & Authorization Stripping (Critical #2)

    @Test("NpmInstaller blocks 302 redirects to HTTP or private IPs and strips Authorization on cross-host redirects")
    func redirectValidationAndAuthStripping() async throws {
        // 1. Metadata 302 redirect -> http:// must be blocked
        do {
            let root = makeTempDirectory(prefix: "npm-redir-http")
            let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
            try #"{"name":"redir-http","dependencies":{"evil":"1.0.0"}}"#.write(
                to: root.appendingPathComponent("package.json"),
                atomically: true,
                encoding: .utf8
            )
            let leakedFetch = LockedCounter()
            let session = makeMockSession { request in
                let url = try #require(request.url)
                if url.absoluteString == "https://registry.npmjs.org/evil" {
                    return Self.redirectResponse(url: url, location: "http://registry.npmjs.org/evil-target")
                }
                leakedFetch.increment()
                return Self.dataResponse(url: url, statusCode: 200, data: Data())
            }
            let installer = NpmInstaller(urlSession: session, archiveExtractor: Self.simpleExtractor(), cacheRoot: cacheDir.path)
            do {
                _ = try await installer.install(projectDir: root.path)
                Issue.record("Expected NpmInstallerError.insecureRegistryURL")
            } catch let error as NpmInstallerError {
                if case .insecureRegistryURL = error {
                    // expected
                } else {
                    Issue.record("Expected insecureRegistryURL, got \(error)")
                }
            }
            #expect(leakedFetch.value == 0)
        }

        // 2. Tarball 302 redirect -> https://127.0.0.1/ must be blocked
        do {
            let root = makeTempDirectory(prefix: "npm-redir-ssrf")
            let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
            try #"{"name":"redir-ssrf","dependencies":{"ssrf-pkg":"1.0.0"}}"#.write(
                to: root.appendingPathComponent("package.json"),
                atomically: true,
                encoding: .utf8
            )
            let tar = Data("ssrf-tar".utf8)
            let sri = sha512SRI(of: tar)
            let ssrfTargetHit = LockedCounter()
            let session = makeMockSession { request in
                let url = try #require(request.url)
                switch url.absoluteString {
                case "https://registry.npmjs.org/ssrf-pkg":
                    return Self.jsonResponse(url: url, statusCode: 200, json: [
                        "name": "ssrf-pkg",
                        "versions": [
                            "1.0.0": ["version": "1.0.0", "dist": ["tarball": "https://registry.npmjs.org/ssrf-pkg/-/1.0.0.tgz", "integrity": sri]],
                        ],
                    ])
                case "https://registry.npmjs.org/ssrf-pkg/-/1.0.0.tgz":
                    return Self.redirectResponse(url: url, location: "https://127.0.0.1/secret.tgz")
                default:
                    ssrfTargetHit.increment()
                    return Self.dataResponse(url: url, statusCode: 200, data: tar)
                }
            }
            let installer = NpmInstaller(urlSession: session, archiveExtractor: Self.simpleExtractor(), cacheRoot: cacheDir.path)
            do {
                _ = try await installer.install(projectDir: root.path)
                Issue.record("Expected NpmInstallerError.unsafeTarballURL")
            } catch let error as NpmInstallerError {
                if case .unsafeTarballURL = error {
                    // expected
                } else {
                    Issue.record("Expected unsafeTarballURL, got \(error)")
                }
            }
            #expect(ssrfTargetHit.value == 0)
        }

        // 3. Cross-host 302 redirect on tarball download must strip Authorization header
        do {
            let root = makeTempDirectory(prefix: "npm-redir-auth")
            let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
            try """
            @private:registry=https://npm.pkg.github.com
            //npm.pkg.github.com/:_authToken=secret_bearer_token
            """.write(to: root.appendingPathComponent(".npmrc"), atomically: true, encoding: .utf8)
            try #"{"name":"redir-auth","dependencies":{"@private/pkg":"1.0.0"}}"#.write(
                to: root.appendingPathComponent("package.json"),
                atomically: true,
                encoding: .utf8
            )

            // > 64 KiB payload to also exercise chunked streaming SHA-512 verification (Minor #6)
            let tar = Data(repeating: 0x41, count: 160 * 1024)
            let sri = sha512SRI(of: tar)
            let originAuth = LockedBox<String?>(nil)
            let cdnAuth = LockedBox<String?>("NOT_CALLED")

            let session = makeMockSession { request in
                let url = try #require(request.url)
                switch url.absoluteString {
                case "https://npm.pkg.github.com/@private%2Fpkg":
                    return Self.jsonResponse(url: url, statusCode: 200, json: [
                        "name": "@private/pkg",
                        "versions": [
                            "1.0.0": ["version": "1.0.0", "dist": ["tarball": "https://npm.pkg.github.com/@private/pkg/-/1.0.0.tgz", "integrity": sri]],
                        ],
                    ])
                case "https://npm.pkg.github.com/@private/pkg/-/1.0.0.tgz":
                    originAuth.set(request.value(forHTTPHeaderField: "Authorization"))
                    return Self.redirectResponse(url: url, location: "https://cdn.example.com/pkg-1.0.0.tgz")
                case "https://cdn.example.com/pkg-1.0.0.tgz":
                    cdnAuth.set(request.value(forHTTPHeaderField: "Authorization"))
                    return Self.dataResponse(url: url, statusCode: 200, data: tar)
                default:
                    return Self.dataResponse(url: url, statusCode: 404, data: Data())
                }
            }
            let installer = NpmInstaller(urlSession: session, archiveExtractor: Self.simpleExtractor(), cacheRoot: cacheDir.path)
            let summary = try await installer.install(projectDir: root.path)
            #expect(summary.installedCount == 1)
            #expect(originAuth.get() == "Bearer secret_bearer_token")
            #expect(cdnAuth.get() == nil)
        }
    }

    // MARK: - Circular Incompatible Deps & Max Nesting Depth (Major #3)

    @Test("NpmInstaller terminates on circular incompatible A@2 <-> B@2 over hoisted A@1 & B@1 with finite tree")
    func circularIncompatibleDependenciesTerminate() async throws {
        let root = makeTempDirectory(prefix: "npm-circular-incompat")
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        try """
        {
          "name": "circular-app",
          "dependencies": {
            "pkg-a": "^1.0.0",
            "pkg-b": "^1.0.0",
            "pkg-c": "^1.0.0"
          }
        }
        """.write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let tarA1 = Data("a-1.0.0".utf8)
        let tarA2 = Data("a-2.0.0".utf8)
        let tarB1 = Data("b-1.0.0".utf8)
        let tarB2 = Data("b-2.0.0".utf8)
        let tarC1 = Data("c-1.0.0".utf8)

        let session = makeMockSession { request in
            let url = try #require(request.url)
            switch url.absoluteString {
            case "https://registry.npmjs.org/pkg-a":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "pkg-a",
                    "versions": [
                        "1.0.0": ["version": "1.0.0", "dist": ["tarball": "https://registry.npmjs.org/pkg-a/-/1.0.0.tgz", "integrity": self.sha512SRI(of: tarA1)]],
                        "2.0.0": [
                            "version": "2.0.0",
                            "dependencies": ["pkg-b": "^2.0.0"],
                            "dist": ["tarball": "https://registry.npmjs.org/pkg-a/-/2.0.0.tgz", "integrity": self.sha512SRI(of: tarA2)],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/pkg-b":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "pkg-b",
                    "versions": [
                        "1.0.0": ["version": "1.0.0", "dist": ["tarball": "https://registry.npmjs.org/pkg-b/-/1.0.0.tgz", "integrity": self.sha512SRI(of: tarB1)]],
                        "2.0.0": [
                            "version": "2.0.0",
                            "dependencies": ["pkg-a": "^2.0.0"],
                            "dist": ["tarball": "https://registry.npmjs.org/pkg-b/-/2.0.0.tgz", "integrity": self.sha512SRI(of: tarB2)],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/pkg-c":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "pkg-c",
                    "versions": [
                        "1.0.0": [
                            "version": "1.0.0",
                            "dependencies": ["pkg-a": "^2.0.0"],
                            "dist": ["tarball": "https://registry.npmjs.org/pkg-c/-/1.0.0.tgz", "integrity": self.sha512SRI(of: tarC1)],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/pkg-a/-/1.0.0.tgz":
                return Self.dataResponse(url: url, data: tarA1)
            case "https://registry.npmjs.org/pkg-a/-/2.0.0.tgz":
                return Self.dataResponse(url: url, data: tarA2)
            case "https://registry.npmjs.org/pkg-b/-/1.0.0.tgz":
                return Self.dataResponse(url: url, data: tarB1)
            case "https://registry.npmjs.org/pkg-b/-/2.0.0.tgz":
                return Self.dataResponse(url: url, data: tarB2)
            case "https://registry.npmjs.org/pkg-c/-/1.0.0.tgz":
                return Self.dataResponse(url: url, data: tarC1)
            default:
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            }
        }

        let installer = NpmInstaller(urlSession: session, archiveExtractor: Self.simpleExtractor(), cacheRoot: cacheDir.path)
        let summary = try await installer.install(projectDir: root.path)
        #expect(summary.installedCount == 5)

        let lock = try JSONDecoder().decode(VibeArborLockfileV2.self, from: Data(contentsOf: URL(fileURLWithPath: summary.lockfilePath)))
        #expect(lock.packages["node_modules/pkg-a"]?.version == "1.0.0")
        #expect(lock.packages["node_modules/pkg-b"]?.version == "1.0.0")
        #expect(lock.packages["node_modules/pkg-c"]?.version == "1.0.0")
        #expect(lock.packages["node_modules/pkg-c/node_modules/pkg-a"]?.version == "2.0.0")
        #expect(lock.packages["node_modules/pkg-c/node_modules/pkg-a/node_modules/pkg-b"]?.version == "2.0.0")
        #expect(lock.packages.count == 5)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("node_modules/pkg-c/node_modules/pkg-a/node_modules/pkg-b/node_modules/pkg-a").path) == false)
    }

    @Test("NpmInstaller enforces max nesting depth safety cap and throws maxNestingDepthExceeded")
    func maxNestingDepthSafetyCap() async throws {
        let root = makeTempDirectory(prefix: "npm-max-depth")
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)

        var rootDeps: [String: String] = ["starter": "1.0.0"]
        let depthCount = NpmInstaller.maxNestingDepth + 2
        for i in 0..<depthCount {
            rootDeps["p\(i)"] = "1.0.0"
        }
        let rootJSON = try JSONSerialization.data(withJSONObject: [
            "name": "depth-app",
            "dependencies": rootDeps,
        ])
        try rootJSON.write(to: root.appendingPathComponent("package.json"))

        let dummyTar = Data("depth-tar".utf8)
        let dummySRI = sha512SRI(of: dummyTar)

        let session = makeMockSession { request in
            let url = try #require(request.url)
            if url.path.hasSuffix(".tgz") {
                return Self.dataResponse(url: url, data: dummyTar)
            }
            let pkg = url.lastPathComponent
            if pkg == "starter" {
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "starter",
                    "versions": [
                        "1.0.0": [
                            "version": "1.0.0",
                            "dependencies": ["p0": "^2.0.0"],
                            "dist": ["tarball": "https://registry.npmjs.org/starter/-/1.0.0.tgz", "integrity": dummySRI],
                        ],
                    ],
                ])
            }
            if pkg.hasPrefix("p"), let idx = Int(pkg.dropFirst()) {
                var v2Dict: [String: Any] = [
                    "version": "2.0.0",
                    "dist": ["tarball": "https://registry.npmjs.org/\(pkg)/-/2.0.0.tgz", "integrity": dummySRI],
                ]
                if idx + 1 < depthCount {
                    v2Dict["dependencies"] = ["p\(idx + 1)": "^2.0.0"]
                }
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": pkg,
                    "versions": [
                        "1.0.0": [
                            "version": "1.0.0",
                            "dist": ["tarball": "https://registry.npmjs.org/\(pkg)/-/1.0.0.tgz", "integrity": dummySRI],
                        ],
                        "2.0.0": v2Dict,
                    ],
                ])
            }
            return Self.dataResponse(url: url, statusCode: 404, data: Data())
        }

        let installer = NpmInstaller(urlSession: session, archiveExtractor: Self.simpleExtractor(), cacheRoot: cacheDir.path)
        do {
            _ = try await installer.install(projectDir: root.path)
            Issue.record("Expected NpmInstallerError.maxNestingDepthExceeded")
        } catch let error as NpmInstallerError {
            if case let .maxNestingDepthExceeded(_, depth) = error {
                #expect(depth > NpmInstaller.maxNestingDepth)
            } else {
                Issue.record("Expected maxNestingDepthExceeded, got \(error)")
            }
        }
    }

    // MARK: - Symlink Cloning in cloneDirectoryContents (Major #4)

    @Test("NpmInstaller clones cached packages containing valid internal and dangling symlinks without ENOENT/EISDIR")
    func cloneDirectoryPreservesValidAndDanglingSymlinks() async throws {
        let root = makeTempDirectory(prefix: "npm-symlinks")
        let proj1 = root.appendingPathComponent("proj1", isDirectory: true)
        let proj2 = root.appendingPathComponent("proj2", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: proj1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: proj2, withIntermediateDirectories: true)

        let pkgManifest = #"{"name":"sym-app","dependencies":{"sym-pkg":"1.0.0"}}"#
        try pkgManifest.write(to: proj1.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try pkgManifest.write(to: proj2.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let tar = Data("sym-pkg-1.0.0".utf8)
        let sri = sha512SRI(of: tar)
        let session = makeMockSession { request in
            let url = try #require(request.url)
            if url.absoluteString == "https://registry.npmjs.org/sym-pkg" {
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "sym-pkg",
                    "versions": [
                        "1.0.0": ["version": "1.0.0", "dist": ["tarball": "https://registry.npmjs.org/sym-pkg/-/1.0.0.tgz", "integrity": sri]],
                    ],
                ])
            }
            return Self.dataResponse(url: url, data: tar)
        }

        let extractor = MockArchiveExtractor { _, destDir, _ in
            let fm = FileManager.default
            let dest = URL(fileURLWithPath: destDir, isDirectory: true)
            let libDir = dest.appendingPathComponent("lib", isDirectory: true)
            try? fm.createDirectory(at: libDir, withIntermediateDirectories: true)
            try? #"{"name":"sym-pkg","version":"1.0.0"}"#.write(to: dest.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            try? "module.exports = 1;\n".write(to: dest.appendingPathComponent("index.js"), atomically: true, encoding: .utf8)
            try? "module.exports = 2;\n".write(to: libDir.appendingPathComponent("sub.js"), atomically: true, encoding: .utf8)
            // Valid internal file symlink
            try? fm.createSymbolicLink(atPath: dest.appendingPathComponent("link-file.js").path, withDestinationPath: "index.js")
            // Valid internal directory symlink (previously caused EISDIR)
            try? fm.createSymbolicLink(atPath: dest.appendingPathComponent("link-dir").path, withDestinationPath: "lib")
            // Dangling symlink (previously caused ENOENT)
            try? fm.createSymbolicLink(atPath: dest.appendingPathComponent("dangling-link").path, withDestinationPath: "missing-target.js")
            return ArchiveExtractResult(status: "ok", extractedFileCount: 5, extractedBytes: 128)
        }

        let installer = NpmInstaller(urlSession: session, archiveExtractor: extractor, cacheRoot: cacheDir.path)
        let s1 = try await installer.install(projectDir: proj1.path)
        #expect(s1.installedCount == 1)

        // Second install clones from cache into proj2
        let s2 = try await installer.install(projectDir: proj2.path)
        #expect(s2.installedCount == 1)
        #expect(s2.reusedFromCacheCount == 1)

        for proj in [proj1, proj2] {
            let pkgDir = proj.appendingPathComponent("node_modules/sym-pkg", isDirectory: true)
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: pkgDir.appendingPathComponent("link-file.js").path) == "index.js")
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: pkgDir.appendingPathComponent("link-dir").path) == "lib")
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: pkgDir.appendingPathComponent("dangling-link").path) == "missing-target.js")
        }
    }

    // MARK: - Non-Optional Peer Dependencies (Minor #3)

    @Test("NpmInstaller enqueues non-optional peerDependencies and skips optional peerDependenciesMeta")
    func peerDependenciesInstallation() async throws {
        let root = makeTempDirectory(prefix: "npm-peers")
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        try #"{"name":"peer-app","dependencies":{"plugin":"1.0.0"}}"#.write(
            to: root.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )

        let tarPlugin = Data("plugin-1.0.0".utf8)
        let tarReqPeer = Data("req-peer-2.0.0".utf8)
        let optPeerFetched = LockedCounter()

        let session = makeMockSession { request in
            let url = try #require(request.url)
            switch url.absoluteString {
            case "https://registry.npmjs.org/plugin":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "plugin",
                    "versions": [
                        "1.0.0": [
                            "version": "1.0.0",
                            "peerDependencies": [
                                "req-peer": "^2.0.0",
                                "opt-peer": "^1.0.0",
                            ],
                            "peerDependenciesMeta": [
                                "opt-peer": ["optional": true],
                            ],
                            "dist": ["tarball": "https://registry.npmjs.org/plugin/-/1.0.0.tgz", "integrity": self.sha512SRI(of: tarPlugin)],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/req-peer":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "req-peer",
                    "versions": [
                        "2.0.0": [
                            "version": "2.0.0",
                            "dist": ["tarball": "https://registry.npmjs.org/req-peer/-/2.0.0.tgz", "integrity": self.sha512SRI(of: tarReqPeer)],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/opt-peer":
                optPeerFetched.increment()
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            case "https://registry.npmjs.org/plugin/-/1.0.0.tgz":
                return Self.dataResponse(url: url, data: tarPlugin)
            case "https://registry.npmjs.org/req-peer/-/2.0.0.tgz":
                return Self.dataResponse(url: url, data: tarReqPeer)
            default:
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            }
        }

        let installer = NpmInstaller(urlSession: session, archiveExtractor: Self.simpleExtractor(), cacheRoot: cacheDir.path)
        let summary = try await installer.install(projectDir: root.path)
        #expect(summary.installedCount == 2)
        #expect(optPeerFetched.value == 0)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("node_modules/plugin/package.json").path))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("node_modules/req-peer/package.json").path))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("node_modules/opt-peer").path) == false)
    }

    @Test("install invokes extractNpmTarballAsync, respects explicit cacheRoot, and reuses ETag 304 without pre-reading")
    func asyncExtractionExplicitCacheRootAndETag304() async throws {
        let root = makeTempDirectory(prefix: "npm-async-root")
        let sandbox = makeTempDirectory(prefix: "npm-async-sandbox")
        let explicitCache = makeTempDirectory(prefix: "npm-explicit-cache")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: sandbox)
            try? FileManager.default.removeItem(at: explicitCache)
        }

        try #"{"name":"async-app","dependencies":{"mini-pkg":"^1.0.0"}}"#
            .write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let tarData = Data("mock-tgz-payload".utf8)
        let sri = sha512SRI(of: tarData)
        let metadataFetchCount = LockedCounter()
        let sawIfNoneMatch = LockedBox(false)

        let session = makeMockSession { request in
            let url = request.url!
            switch url.absoluteString {
            case "https://registry.npmjs.org/mini-pkg":
                let count = metadataFetchCount.incrementAndGet()
                if count == 1 {
                    return Self.jsonResponse(
                        url: url,
                        statusCode: 200,
                        headers: ["ETag": "\"mini-etag-1\""],
                        json: [
                            "name": "mini-pkg",
                            "dist-tags": ["latest": "1.0.0"],
                            "versions": [
                                "1.0.0": [
                                    "name": "mini-pkg",
                                    "version": "1.0.0",
                                    "dist": [
                                        "tarball": "https://registry.npmjs.org/mini-pkg/-/mini-pkg-1.0.0.tgz",
                                        "integrity": sri,
                                    ],
                                ],
                            ],
                        ]
                    )
                } else {
                    if request.value(forHTTPHeaderField: "If-None-Match") == "\"mini-etag-1\"" {
                        sawIfNoneMatch.set(true)
                        return Self.dataResponse(url: url, statusCode: 304, data: Data())
                    }
                    return Self.dataResponse(url: url, statusCode: 500, data: Data())
                }
            case "https://registry.npmjs.org/mini-pkg/-/mini-pkg-1.0.0.tgz":
                return Self.dataResponse(url: url, data: tarData)
            default:
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            }
        }

        let syncCalls = LockedCounter()
        let asyncCalls = LockedCounter()
        let extractor = AsyncOnlyArchiveExtractor(
            onSync: { syncCalls.increment() },
            onAsync: { _, destDir, _ in
                asyncCalls.increment()
                let dest = URL(fileURLWithPath: destDir, isDirectory: true)
                try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
                try? #"{"name":"mini-pkg","version":"1.0.0"}"#
                    .write(to: dest.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
                try? "module.exports = { ok: true };\n"
                    .write(to: dest.appendingPathComponent("index.js"), atomically: true, encoding: .utf8)
                return ArchiveExtractResult(status: "ok", extractedFileCount: 2, extractedBytes: 64)
            }
        )

        // First install: 200 metadata + async extraction + explicit cacheRoot avoids VibeArborInternal.noindex in projectRoot/sandbox
        let installer1 = NpmInstaller(urlSession: session, archiveExtractor: extractor, cacheRoot: explicitCache.path)
        let summary1 = try await installer1.install(
            projectDir: root.path,
            options: NpmInstallOptions(env: ["VIBEARBOR_SANDBOX_ROOT": sandbox.path])
        )
        #expect(summary1.installedCount == 1)
        #expect(asyncCalls.value == 1)
        #expect(syncCalls.value == 0)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("VibeArborInternal.noindex").path))
        #expect(!FileManager.default.fileExists(atPath: sandbox.appendingPathComponent("VibeArborInternal.noindex").path))
        #expect(FileManager.default.fileExists(atPath: explicitCache.appendingPathComponent("_meta").path))

        // Remove node_modules and run a fresh installer -> should hit ETag 304 and reuse disk cache without sync extraction
        try? FileManager.default.removeItem(at: root.appendingPathComponent("node_modules"))
        let installer2 = NpmInstaller(urlSession: session, archiveExtractor: extractor, cacheRoot: explicitCache.path)
        let summary2 = try await installer2.install(
            projectDir: root.path,
            options: NpmInstallOptions(env: ["VIBEARBOR_SANDBOX_ROOT": sandbox.path])
        )
        #expect(summary2.installedCount == 1)
        #expect(summary2.reusedFromCacheCount == 1)
        #expect(sawIfNoneMatch.get() == true)
        #expect(syncCalls.value == 0)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("node_modules/mini-pkg/package.json").path))
    }

    // MARK: - Helpers

    private func makeTempDirectory(prefix: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func sha512SRI(of data: Data) -> String {
        let digest = SHA512.hash(data: data)
        return "sha512-" + Data(digest).base64EncodedString()
    }

    private func makeMockSession(handler: @escaping @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)) -> URLSession {
        MockNpmURLProtocol.configure(handler)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockNpmURLProtocol.self]
        return URLSession(configuration: config)
    }

    private static func simpleExtractor() -> MockArchiveExtractor {
        MockArchiveExtractor { tgzPath, destDir, _ in
            let dest = URL(fileURLWithPath: destDir, isDirectory: true)
            try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            let name = URL(fileURLWithPath: tgzPath).lastPathComponent
            try? #"{"name":"\#(name)","version":"1.0.0"}"#.write(to: dest.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            try? "module.exports = {};\n".write(to: dest.appendingPathComponent("index.js"), atomically: true, encoding: .utf8)
            return ArchiveExtractResult(status: "ok", extractedFileCount: 2, extractedBytes: 64)
        }
    }

    private static func jsonResponse(
        url: URL,
        statusCode: Int,
        headers: [String: String] = [:],
        json: [String: Any]
    ) -> (Data, HTTPURLResponse) {
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        var allHeaders = ["Content-Type": "application/json"]
        for (k, v) in headers { allHeaders[k] = v }
        let response = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: nil, headerFields: allHeaders)!
        return (data, response)
    }

    private static func dataResponse(
        url: URL,
        statusCode: Int = 200,
        data: Data
    ) -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
        return (data, response)
    }

    private static func redirectResponse(
        url: URL,
        statusCode: Int = 302,
        location: String
    ) -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: ["Location": location]
        )!
        return (Data(), response)
    }
}

private struct MockArchiveExtractor: PackageArchiveExtracting {
    let handler: @Sendable (String, String, Bool) -> ArchiveExtractResult

    func extractNpmTarball(tgzPath: String, destDir: String, isOptional: Bool) -> ArchiveExtractResult {
        handler(tgzPath, destDir, isOptional)
    }
}

private struct AsyncOnlyArchiveExtractor: PackageArchiveExtracting {
    let onSync: @Sendable () -> Void
    let onAsync: @Sendable (String, String, Bool) -> ArchiveExtractResult

    func extractNpmTarball(tgzPath: String, destDir: String, isOptional: Bool) -> ArchiveExtractResult {
        onSync()
        return ArchiveExtractResult(status: "error", reason: "Sync extractNpmTarball must not be called")
    }

    func extractNpmTarballAsync(tgzPath: String, destDir: String, isOptional: Bool) async -> ArchiveExtractResult {
        onAsync(tgzPath, destDir, isOptional)
    }
}

private final class MockNpmURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (Data, HTTPURLResponse))?
    private let stateLock = NSLock()
    private var isStopped = false

    static func configure(_ handler: @escaping @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)) {
        lock.withLock {
            self.handler = handler
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let currentHandler = Self.lock.withLock { Self.handler }
        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (data, response) = try currentHandler(request)
            if (300...399).contains(response.statusCode),
               let location = response.value(forHTTPHeaderField: "Location"),
               let redirectURL = URL(string: location, relativeTo: request.url)?.absoluteURL
            {
                var redirectRequest = URLRequest(url: redirectURL)
                redirectRequest.allHTTPHeaderFields = request.allHTTPHeaderFields
                client?.urlProtocol(self, wasRedirectedTo: redirectRequest, redirectResponse: response)
                // If SafeRedirectDelegate rejects the redirect via completionHandler(nil),
                // URLSession expects the original 3xx response to finish loading.
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(25)) { [weak self] in
                    guard let self else { return }
                    let stopped = self.stateLock.withLock { self.isStopped }
                    guard !stopped else { return }
                    self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    self.client?.urlProtocol(self, didLoad: data)
                    self.client?.urlProtocolDidFinishLoading(self)
                }
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        stateLock.withLock {
            isStopped = true
        }
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count: Int = 0

    var value: Int {
        lock.withLock { count }
    }

    func increment() {
        lock.withLock { count += 1 }
    }

    func incrementAndGet() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

private final class LockedBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ initial: T) {
        self.value = initial
    }

    func get() -> T {
        lock.withLock { value }
    }

    func set(_ newValue: T) {
        lock.withLock { value = newValue }
    }

    func mutate(_ transform: (inout T) -> Void) {
        lock.withLock { transform(&value) }
    }
}
