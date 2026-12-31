import CryptoKit
import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("NpmInstaller & BunShimResolver M8.1", .serialized, .jsRuntimeGate)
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

        // Verify standard bun.lock (and ensure vibearbor.lock.json is never created)
        #expect(URL(fileURLWithPath: summary1.lockfilePath).lastPathComponent == "bun.lock")
        #expect(!FileManager.default.fileExists(atPath: project1.appendingPathComponent("vibearbor.lock.json").path))
        let lockData = try Data(contentsOf: URL(fileURLWithPath: summary1.lockfilePath))
        let lock = try BunLockfileCodec.parse(data: lockData)
        #expect(lock.lockfileVersion == 1)
        #expect(lock.packages["zod"]?.parsedNameAndVersion?.version.description == "3.23.8")
        #expect(lock.packages["zod"]?.integrity == zodSRI)
        #expect(lock.packages["my-cli"]?.metadata?.bin["mycli"] == "bin/cli.js")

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

        // bun.lock must NOT be mutated and vibearbor.lock.json must not exist
        #expect(try String(contentsOf: bunLockURL, encoding: .utf8) == bunLockOriginal)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("vibearbor.lock.json").path))

        let lock = try BunLockfileCodec.parse(data: Data(contentsOf: URL(fileURLWithPath: summary.lockfilePath)))
        #expect(lock.packages["pinpkg"]?.parsedNameAndVersion?.version.description == "1.2.0")

        // Also test binary bun.lockb warning + bun.lock output
        let lockbDir = makeTempDirectory(prefix: "npm-lockb")
        try #"{"name":"lockb-app","dependencies":{}}"#.write(to: lockbDir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try Data([0x00, 0x01, 0x02]).write(to: lockbDir.appendingPathComponent("bun.lockb"))
        let lockbSummary = try await installer.install(projectDir: lockbDir.path)
        #expect(lockbSummary.warnings.contains { $0.contains("bun.lockb") })
        #expect(FileManager.default.fileExists(atPath: lockbDir.appendingPathComponent("bun.lock").path))
        #expect(!FileManager.default.fileExists(atPath: lockbDir.appendingPathComponent("vibearbor.lock.json").path))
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

        let lock = try BunLockfileCodec.parse(data: Data(contentsOf: URL(fileURLWithPath: summary.lockfilePath)))
        let workspaceMap = lock.workspacePathByName()
        #expect(workspaceMap["@acme/shared"] == "packages/shared")
        #expect(workspaceMap["frontend"] == "frontend")
        #expect(workspaceMap["backend"] == "backend")

        // Both hoisted root ms and nested workspace ms must exist in separate node_modules and bun.lock entries
        let rootMs = lock.packages["ms"]?.parsedNameAndVersion?.version.description
        let nestedInShared = lock.packages["@acme/shared/ms"]?.parsedNameAndVersion?.version.description
        let nestedInBackend = lock.packages["backend/ms"]?.parsedNameAndVersion?.version.description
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
        #expect(summary.warnings.contains { $0.contains("Skipped 2 lifecycle script(s)") && !$0.contains("App Store") && !$0.contains("2.5.2") })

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
                #expect(error.localizedDescription.contains("Blocked native binary"))
                #expect(!error.localizedDescription.contains("App Store"))
                #expect(!error.localizedDescription.contains("2.5.2"))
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

        let lockText = try String(contentsOf: root.appendingPathComponent("bun.lock"), encoding: .utf8)
        #expect(!lockText.contains("ghp_super_secret_token_do_not_log"))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("vibearbor.lock.json").path))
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

        let lock = try BunLockfileCodec.parse(data: Data(contentsOf: URL(fileURLWithPath: summary.lockfilePath)))
        #expect(lock.packages["pkg-a"]?.parsedNameAndVersion?.version.description == "1.0.0")
        #expect(lock.packages["pkg-b"]?.parsedNameAndVersion?.version.description == "1.0.0")
        #expect(lock.packages["pkg-c"]?.parsedNameAndVersion?.version.description == "1.0.0")
        #expect(lock.packages["pkg-c/pkg-a"]?.parsedNameAndVersion?.version.description == "2.0.0")
        #expect(lock.packages["pkg-c/pkg-a/pkg-b"]?.parsedNameAndVersion?.version.description == "2.0.0")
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

    // MARK: - Native bun.lock Support

    @Test("NpmInstaller preserves JSONC bun.lock byte-for-byte on no-op install with shims and skipped optionals")
    func noOpBunInstallPreservesJsoncBunLock() async throws {
        let root = makeTempDirectory(prefix: "npm-noop-bunlock")
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        try """
        {
          "name": "simulateur2027",
          "dependencies": {
            "esbuild": "^0.24.0",
            "zod": "^3.23.0"
          },
          "optionalDependencies": {
            "@tailwindcss/oxide-darwin-arm64": "^4.0.0"
          }
        }
        """.write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let originalBunLock = """
        {
          // Preserve existing comments, trailing commas, and lockfileVersion 2
          "lockfileVersion": 2,
          "configVersion": 1,
          "workspaces": {
            "": {
              "name": "simulateur2027",
              "dependencies": {
                "esbuild": "^0.24.0",
                "zod": "^3.23.0",
              },
              "optionalDependencies": {
                "@tailwindcss/oxide-darwin-arm64": "^4.0.0",
              },
            },
          },
          "packages": {
            "@tailwindcss/oxide-darwin-arm64": ["@tailwindcss/oxide-darwin-arm64@4.0.0", "", {"os": "darwin", "cpu": "arm64"}, "sha512-oxide"],
            "esbuild": ["esbuild@0.24.2", "", {"bin": {"esbuild": "bin/esbuild"}}, "sha512-esbuild"],
            "zod": ["zod@3.23.8", "", {}, "sha512-zod"],
          },
        }
        """
        let bunLockURL = root.appendingPathComponent("bun.lock")
        let originalBytes = Data(originalBunLock.utf8)
        try originalBytes.write(to: bunLockURL)

        let tarZod = Data("zod-3.23.8".utf8)
        let sriZod = sha512SRI(of: tarZod)
        let session = makeMockSession { request in
            let url = try #require(request.url)
            switch url.absoluteString {
            case "https://registry.npmjs.org/zod":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "zod",
                    "versions": [
                        "3.23.8": ["version": "3.23.8", "dist": ["tarball": "https://registry.npmjs.org/zod/-/3.23.8.tgz", "integrity": sriZod]],
                        "3.24.0": ["version": "3.24.0", "dist": ["tarball": "https://registry.npmjs.org/zod/-/3.24.0.tgz", "integrity": "sha512-newer"]],
                    ],
                ])
            case "https://registry.npmjs.org/zod/-/3.23.8.tgz":
                return Self.dataResponse(url: url, data: tarZod)
            default:
                Issue.record("Unexpected URL: \(url.absoluteString)")
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            }
        }

        let installer = NpmInstaller(urlSession: session, archiveExtractor: Self.simpleExtractor(), cacheRoot: cacheDir.path)
        let cliResult = await installer.executeCLI(subcommand: "install", args: [], cwd: root.path, env: [:])
        #expect(cliResult.exitCode == 0, "stderr: \(cliResult.stderr)")
        #expect(cliResult.stdout.hasPrefix("bun install v1.5.0 (vibearbor)\n"))
        #expect(cliResult.stdout.contains("+ esbuild@0.24.2\n"))
        #expect(cliResult.stdout.contains("+ zod@3.23.8\n"))
        #expect(cliResult.stdout.contains("2 packages installed ["))
        #expect(try Data(contentsOf: bunLockURL) == originalBytes)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("vibearbor.lock.json").path))
    }

    @Test("Fresh bun.lock generation captures metadata, aliases, nested/workspace keys, and round-trips cleanly")
    func freshBunLockGenerationAndCodecRoundTrip() async throws {
        let root = makeTempDirectory(prefix: "npm-fresh-bunlock")
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        let sharedDir = root.appendingPathComponent("packages/shared", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true)

        try """
        {
          "name": "fresh-app",
          "version": "1.0.0",
          "workspaces": ["packages/*"],
          "dependencies": {
            "@acme/shared": "workspace:*",
            "pkg-a": "^1.0.0",
            "pkg-c": "^1.0.0",
            "tailwindcss-v3": "npm:tailwindcss@^3.4.0"
          }
        }
        """.write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        try """
        {
          "name": "@acme/shared",
          "version": "1.0.0",
          "dependencies": {
            "pkg-a": "^2.0.0"
          }
        }
        """.write(to: sharedDir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let tarA1 = Data("a1".utf8)
        let tarA2 = Data("a2".utf8)
        let tarC1 = Data("c1".utf8)
        let tarTW = Data("tw3419".utf8)
        let sriA1 = sha512SRI(of: tarA1)
        let sriA2 = sha512SRI(of: tarA2)
        let sriC1 = sha512SRI(of: tarC1)
        let sriTW = sha512SRI(of: tarTW)

        let session = makeMockSession { request in
            let url = try #require(request.url)
            switch url.absoluteString {
            case "https://registry.npmjs.org/pkg-a":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "pkg-a",
                    "versions": [
                        "1.0.0": [
                            "version": "1.0.0",
                            "bin": ["pkga": "./bin/pkga.js"],
                            "peerDependencies": ["react": "^18.0.0"],
                            "peerDependenciesMeta": ["react": ["optional": true]],
                            "dist": ["tarball": "https://registry.npmjs.org/pkg-a/-/1.0.0.tgz", "integrity": sriA1],
                        ],
                        "2.0.0": [
                            "version": "2.0.0",
                            "dist": ["tarball": "https://registry.npmjs.org/pkg-a/-/2.0.0.tgz", "integrity": sriA2],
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
                            "dist": ["tarball": "https://registry.npmjs.org/pkg-c/-/1.0.0.tgz", "integrity": sriC1],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/tailwindcss":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "tailwindcss",
                    "versions": [
                        "3.4.19": [
                            "version": "3.4.19",
                            "os": ["!win32"],
                            "dist": ["tarball": "https://registry.npmjs.org/tailwindcss/-/3.4.19.tgz", "integrity": sriTW],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/pkg-a/-/1.0.0.tgz":
                return Self.dataResponse(url: url, data: tarA1)
            case "https://registry.npmjs.org/pkg-a/-/2.0.0.tgz":
                return Self.dataResponse(url: url, data: tarA2)
            case "https://registry.npmjs.org/pkg-c/-/1.0.0.tgz":
                return Self.dataResponse(url: url, data: tarC1)
            case "https://registry.npmjs.org/tailwindcss/-/3.4.19.tgz":
                return Self.dataResponse(url: url, data: tarTW)
            default:
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            }
        }

        let installer = NpmInstaller(urlSession: session, archiveExtractor: Self.simpleExtractor(), cacheRoot: cacheDir.path)
        let summary = try await installer.install(projectDir: root.path)
        #expect(URL(fileURLWithPath: summary.lockfilePath).lastPathComponent == "bun.lock")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("vibearbor.lock.json").path))

        let lockData = try Data(contentsOf: URL(fileURLWithPath: summary.lockfilePath))
        let doc = try BunLockfileCodec.parse(data: lockData)
        #expect(doc.lockfileVersion == 1)
        #expect(doc.configVersion == nil)
        #expect(doc.workspaces[""]?.dependencies["tailwindcss-v3"] == "npm:tailwindcss@^3.4.0")
        #expect(doc.workspaces["packages/shared"]?.name == "@acme/shared")
        #expect(doc.packages["@acme/shared"] == .workspace(identifier: "@acme/shared@workspace:packages/shared"))
        #expect(doc.packages["@acme/shared/pkg-a"]?.parsedNameAndVersion?.version.description == "2.0.0")
        #expect(doc.packages["pkg-c/pkg-a"]?.parsedNameAndVersion?.version.description == "2.0.0")

        let pkgA = doc.packages["pkg-a"]
        #expect(pkgA?.metadata?.bin["pkga"] == "bin/pkga.js")
        #expect(pkgA?.metadata?.peerDependencies["react"] == "^18.0.0")
        #expect(pkgA?.metadata?.optionalPeers == ["react"])
        #expect(pkgA?.integrity == sriA1)

        let aliasEntry = doc.packages["tailwindcss-v3"]
        #expect(aliasEntry?.identifier == "tailwindcss@3.4.19")
        #expect(aliasEntry?.metadata?.os == ["!win32"])
        #expect(aliasEntry?.integrity == sriTW)

        // Round-trip serialization
        let reserialized = try BunLockfileCodec.serialize(doc)
        let reparsed = try BunLockfileCodec.parse(data: reserialized)
        #expect(reparsed == doc)

        // Invalid lockfile rejection
        #expect(throws: BunLockfileCodecError.self) {
            _ = try BunLockfileCodec.parse(data: Data("[]".utf8))
        }
        #expect(throws: BunLockfileCodecError.self) {
            _ = try BunLockfileCodec.parse(data: Data("{\"packages\":{\"x\":123}}".utf8))
        }
    }

    @Test("bun add & bun remove update bun.lock, preserve shims, and prune transitive orphan scoped packages")
    func bunAddAndRemoveUpdateLockfileAndPruneOrphans() async throws {
        let root = makeTempDirectory(prefix: "npm-add-remove-bunlock")
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        try """
        {
          "name": "add-remove-app",
          "dependencies": {
            "esbuild": "^0.24.0"
          }
        }
        """.write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let initialLock = """
        {
          "lockfileVersion": 1,
          "workspaces": {
            "": {
              "name": "add-remove-app",
              "dependencies": {
                "esbuild": "^0.24.0",
              },
            },
          },
          "packages": {
            "esbuild": ["esbuild@0.24.2", "", {}, "sha512-esbuild"],
          },
        }
        """
        let bunLockURL = root.appendingPathComponent("bun.lock")
        try initialLock.write(to: bunLockURL, atomically: true, encoding: .utf8)

        let tarParent = Data("parent-1.0.0".utf8)
        let tarChild = Data("child-1.0.0".utf8)
        let sriParent = sha512SRI(of: tarParent)
        let sriChild = sha512SRI(of: tarChild)

        let session = makeMockSession { request in
            let url = try #require(request.url)
            switch url.absoluteString {
            case "https://registry.npmjs.org/parent-pkg":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "parent-pkg",
                    "dist-tags": ["latest": "1.0.0"],
                    "versions": [
                        "1.0.0": [
                            "version": "1.0.0",
                            "dependencies": ["@scope/child": "^1.0.0"],
                            "dist": ["tarball": "https://registry.npmjs.org/parent-pkg/-/1.0.0.tgz", "integrity": sriParent],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/@scope%2Fchild",
                 "https://registry.npmjs.org/%40scope%2Fchild",
                 "https://registry.npmjs.org/@scope%2fchild",
                 "https://registry.npmjs.org/@scope/child":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "@scope/child",
                    "versions": [
                        "1.0.0": [
                            "version": "1.0.0",
                            "dist": ["tarball": "https://registry.npmjs.org/@scope/child/-/1.0.0.tgz", "integrity": sriChild],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/parent-pkg/-/1.0.0.tgz":
                return Self.dataResponse(url: url, data: tarParent)
            case "https://registry.npmjs.org/@scope/child/-/1.0.0.tgz":
                return Self.dataResponse(url: url, data: tarChild)
            default:
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            }
        }

        let installer = NpmInstaller(urlSession: session, archiveExtractor: Self.simpleExtractor(), cacheRoot: cacheDir.path)
        _ = try await installer.add(packages: ["parent-pkg@^1.0.0"], projectDir: root.path)

        let afterAdd = try BunLockfileCodec.parse(data: Data(contentsOf: bunLockURL))
        #expect(afterAdd.packages["parent-pkg"] != nil)
        #expect(afterAdd.packages["@scope/child"] != nil)
        #expect(afterAdd.packages["esbuild"]?.identifier == "esbuild@0.24.2")
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("node_modules/@scope/child/package.json").path))

        _ = try await installer.remove(packages: ["parent-pkg"], projectDir: root.path)
        let afterRemove = try BunLockfileCodec.parse(data: Data(contentsOf: bunLockURL))
        #expect(afterRemove.packages["parent-pkg"] == nil)
        #expect(afterRemove.packages["@scope/child"] == nil)
        #expect(afterRemove.packages["esbuild"]?.identifier == "esbuild@0.24.2")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("node_modules/parent-pkg").path))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("node_modules/@scope/child").path))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("node_modules/@scope").path))
    }

    @Test("NpmInstaller --frozen-lockfile enforces bun.lock presence, valid syntax, and package.json parity")
    func frozenLockfileStrictValidation() async throws {
        let tarZod = Data("zod-3.23.8".utf8)
        let sriZod = sha512SRI(of: tarZod)
        let session = makeMockSession { request in
            let url = try #require(request.url)
            switch url.absoluteString {
            case "https://registry.npmjs.org/zod":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "zod",
                    "versions": [
                        "3.23.8": ["version": "3.23.8", "dist": ["tarball": "https://registry.npmjs.org/zod/-/3.23.8.tgz", "integrity": sriZod]],
                    ],
                ])
            case "https://registry.npmjs.org/zod/-/3.23.8.tgz":
                return Self.dataResponse(url: url, data: tarZod)
            default:
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            }
        }

        // 1. Missing bun.lock -> frozenLockfileViolation
        do {
            let dir = makeTempDirectory(prefix: "npm-frozen-missing")
            try #"{"name":"a","dependencies":{}}"#.write(to: dir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            let installer = NpmInstaller(urlSession: session, archiveExtractor: Self.simpleExtractor(), cacheRoot: dir.appendingPathComponent("cache").path)
            await #expect(throws: NpmInstallerError.self) {
                _ = try await installer.install(projectDir: dir.path, options: NpmInstallOptions(frozenLockfile: true))
            }
        }

        // 2. Binary bun.lockb -> frozenLockfileViolation
        do {
            let dir = makeTempDirectory(prefix: "npm-frozen-lockb")
            try #"{"name":"a","dependencies":{}}"#.write(to: dir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            try Data([0x01, 0x02]).write(to: dir.appendingPathComponent("bun.lockb"))
            let installer = NpmInstaller(urlSession: session, archiveExtractor: Self.simpleExtractor(), cacheRoot: dir.appendingPathComponent("cache").path)
            await #expect(throws: NpmInstallerError.self) {
                _ = try await installer.install(projectDir: dir.path, options: NpmInstallOptions(frozenLockfile: true))
            }
        }

        // 3. Unparseable bun.lock -> frozenLockfileViolation
        do {
            let dir = makeTempDirectory(prefix: "npm-frozen-corrupt")
            try #"{"name":"a","dependencies":{}}"#.write(to: dir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            try "{not valid json".write(to: dir.appendingPathComponent("bun.lock"), atomically: true, encoding: .utf8)
            let installer = NpmInstaller(urlSession: session, archiveExtractor: Self.simpleExtractor(), cacheRoot: dir.appendingPathComponent("cache").path)
            await #expect(throws: NpmInstallerError.self) {
                _ = try await installer.install(projectDir: dir.path, options: NpmInstallOptions(frozenLockfile: true))
            }
        }

        // 4. package.json drift (added or removed dep) -> frozenLockfileViolation; exact match -> succeeds without mutating bun.lock
        do {
            let dir = makeTempDirectory(prefix: "npm-frozen-parity")
            let lockURL = dir.appendingPathComponent("bun.lock")
            let lockText = """
            {
              "lockfileVersion": 1,
              "workspaces": {
                "": {
                  "name": "parity-app",
                  "dependencies": {
                    "zod": "^3.23.0"
                  }
                }
              },
              "packages": {
                "zod": ["zod@3.23.8", "", {}, "\(sriZod)"]
              }
            }
            """
            try lockText.write(to: lockURL, atomically: true, encoding: .utf8)

            let installer = NpmInstaller(urlSession: session, archiveExtractor: Self.simpleExtractor(), cacheRoot: dir.appendingPathComponent("cache").path)

            // Removed dependency in package.json -> violation
            try #"{"name":"parity-app","dependencies":{}}"#.write(to: dir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            await #expect(throws: NpmInstallerError.self) {
                _ = try await installer.install(projectDir: dir.path, options: NpmInstallOptions(frozenLockfile: true))
            }

            // Added extra dependency in package.json -> violation
            try #"{"name":"parity-app","dependencies":{"zod":"^3.23.0","extra":"^1.0.0"}}"#.write(to: dir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            await #expect(throws: NpmInstallerError.self) {
                _ = try await installer.install(projectDir: dir.path, options: NpmInstallOptions(frozenLockfile: true))
            }

            // Matching package.json -> succeeds and leaves bun.lock untouched
            try #"{"name":"parity-app","dependencies":{"zod":"^3.23.0"}}"#.write(to: dir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            let summary = try await installer.install(projectDir: dir.path, options: NpmInstallOptions(frozenLockfile: true))
            #expect(summary.installedCount == 1)
            #expect(try String(contentsOf: lockURL, encoding: .utf8) == lockText)
        }
    }

    @Test("BunLockfileCodec.installRelativePath rejects traversal keys and prevents bun remove outside node_modules")
    func bunLockfileCodecSecurityAndPruneSafety() async throws {
        let wsMap = ["@acme/shared": "packages/shared", "evil-ws": "../outside"]
        for badKey in ["../src", "foo/../../etc", ".hidden", "@scope", "foo//bar", "/abs", "pkg/", "pkg\0", "pkg\\sub", "evil-ws/ms"] {
            #expect(BunLockfileCodec.installRelativePath(forLockfileKey: badKey, workspacePathByName: wsMap) == nil)
        }

        #expect(BunLockfileCodec.installRelativePath(forLockfileKey: "zod", workspacePathByName: wsMap) == "node_modules/zod")
        #expect(BunLockfileCodec.installRelativePath(forLockfileKey: "@types/node", workspacePathByName: wsMap) == "node_modules/@types/node")
        #expect(
            BunLockfileCodec.installRelativePath(forLockfileKey: "pkg-c/pkg-a/pkg-b", workspacePathByName: wsMap)
                == "node_modules/pkg-c/node_modules/pkg-a/node_modules/pkg-b"
        )
        #expect(
            BunLockfileCodec.installRelativePath(forLockfileKey: "@acme/shared/ms", workspacePathByName: wsMap)
                == "packages/shared/node_modules/ms"
        )

        // Ensure a poisoned bun.lock traversal key cannot delete src/ during bun remove
        let root = makeTempDirectory(prefix: "npm-prune-guard")
        let srcDir = root.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        let keepFile = srcDir.appendingPathComponent("index.ts")
        try "export const ok = true;\n".write(to: keepFile, atomically: true, encoding: .utf8)
        try #"{"name":"guard-app","dependencies":{}}"#.write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try """
        {
          "lockfileVersion": 1,
          "workspaces": {"": {"name": "guard-app"}},
          "packages": {
            "../src": ["evil@1.0.0", "", {}, "sha512-x"]
          }
        }
        """.write(to: root.appendingPathComponent("bun.lock"), atomically: true, encoding: .utf8)

        let installer = NpmInstaller(archiveExtractor: Self.simpleExtractor(), cacheRoot: root.appendingPathComponent("cache").path)
        _ = try await installer.remove(packages: ["nonexistent"], projectDir: root.path)
        #expect(FileManager.default.fileExists(atPath: keepFile.path))
    }

    // MARK: - Live Streaming Progress & Authentic Bun 1.5.0 CLI Output

    @Test("executeCLI streams live Bun 1.5.0 progress phases and clears line before returning stdout")
    func executeCLIStreamsLiveProgressAndBun15Format() async throws {
        let root = makeTempDirectory(prefix: "npm-stream-cli")
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        try """
        {
          "name": "stream-app",
          "dependencies": {
            "zod": "^3.23.0"
          }
        }
        """.write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let tarZod = Data("zod-3.23.8".utf8)
        let sriZod = sha512SRI(of: tarZod)
        let session = makeMockSession { request in
            let url = try #require(request.url)
            switch url.absoluteString {
            case "https://registry.npmjs.org/zod":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "zod",
                    "versions": [
                        "3.23.8": ["version": "3.23.8", "dist": ["tarball": "https://registry.npmjs.org/zod/-/3.23.8.tgz", "integrity": sriZod]],
                    ],
                ])
            case "https://registry.npmjs.org/zod/-/3.23.8.tgz":
                return Self.dataResponse(url: url, data: tarZod)
            default:
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            }
        }

        let matchingExtractor = MockArchiveExtractor { _, destDir, _ in
            let dest = URL(fileURLWithPath: destDir, isDirectory: true)
            try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            try? #"{"name":"zod","version":"3.23.8"}"#.write(to: dest.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            try? "module.exports = {};\n".write(to: dest.appendingPathComponent("index.js"), atomically: true, encoding: .utf8)
            return ArchiveExtractResult(status: "ok", extractedFileCount: 2, extractedBytes: 64)
        }

        let chunks = LockedBox<[String]>([])
        let installer = NpmInstaller(urlSession: session, archiveExtractor: matchingExtractor, cacheRoot: cacheDir.path)
        let res = await installer.executeCLI(subcommand: "install", args: [], cwd: root.path, env: [:]) { chunk in
            chunks.mutate { $0.append(chunk) }
        }

        #expect(res.exitCode == 0, "stderr: \(res.stderr)")
        let streamed = chunks.get()
        #expect(streamed.first?.contains("bun install") == true)
        #expect(streamed.first?.contains("v1.5.0") == true)
        let joinedStream = streamed.joined()
        #expect(joinedStream.contains("🔍"))
        #expect(joinedStream.contains("🚚"))
        #expect(joinedStream.contains("📦"))
        #expect(joinedStream.contains("🔒"))
        #expect(streamed.last == "\r\u{1B}[2K")

        #expect(res.stdout.contains("\u{1B}[32m+\u{1B}[0m "))
        #expect(res.stdout.contains("zod"))
        #expect(res.stdout.contains("@3.23.8"))
        #expect(res.stdout.contains("\u{1B}[32m1\u{1B}[0m package installed"))
    }

    @Test("Repeat bun install prints Checked ... (no changes) and skips re-cloning materialized packages")
    func repeatBunInstallReportsNoChangesAndSkipsReclone() async throws {
        let root = makeTempDirectory(prefix: "npm-repeat-noop")
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        try """
        {
          "name": "repeat-app",
          "dependencies": {
            "zod": "^3.23.0"
          }
        }
        """.write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let tarZod = Data("zod-3.23.8".utf8)
        let sriZod = sha512SRI(of: tarZod)
        let session = makeMockSession { request in
            let url = try #require(request.url)
            switch url.absoluteString {
            case "https://registry.npmjs.org/zod":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "zod",
                    "versions": [
                        "3.23.8": ["version": "3.23.8", "dist": ["tarball": "https://registry.npmjs.org/zod/-/3.23.8.tgz", "integrity": sriZod]],
                    ],
                ])
            case "https://registry.npmjs.org/zod/-/3.23.8.tgz":
                return Self.dataResponse(url: url, data: tarZod)
            default:
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            }
        }

        let matchingExtractor = MockArchiveExtractor { _, destDir, _ in
            let dest = URL(fileURLWithPath: destDir, isDirectory: true)
            try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            try? #"{"name":"zod","version":"3.23.8"}"#.write(to: dest.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            try? "module.exports = {};\n".write(to: dest.appendingPathComponent("index.js"), atomically: true, encoding: .utf8)
            return ArchiveExtractResult(status: "ok", extractedFileCount: 2, extractedBytes: 64)
        }

        let installer = NpmInstaller(urlSession: session, archiveExtractor: matchingExtractor, cacheRoot: cacheDir.path)
        let first = await installer.executeCLI(subcommand: "install", args: [], cwd: root.path, env: [:])
        #expect(first.exitCode == 0)
        #expect(first.stdout.contains("+ zod@3.23.8"))

        // Drop a marker file inside node_modules/zod; if repeat install skips re-cloning, the marker stays intact.
        let markerURL = root.appendingPathComponent("node_modules/zod/.skip-reclone-marker")
        try Data("keep".utf8).write(to: markerURL)

        let second = await installer.executeCLI(subcommand: "install", args: [], cwd: root.path, env: [:])
        #expect(second.exitCode == 0)
        #expect(second.stdout.contains("Checked 1 install across 2 packages (no changes)"))
        #expect(FileManager.default.fileExists(atPath: markerURL.path))
    }

    @Test("bun add and bun remove emit authentic Bun 1.5.0 installed/removed summaries")
    func bunAddAndRemoveAuthenticOutput() async throws {
        let root = makeTempDirectory(prefix: "npm-add-remove-fmt")
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        try #"{"name":"fmt-app","dependencies":{}}"#.write(
            to: root.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )

        let tarZod = Data("zod-3.23.8".utf8)
        let sriZod = sha512SRI(of: tarZod)
        let session = makeMockSession { request in
            let url = try #require(request.url)
            switch url.absoluteString {
            case "https://registry.npmjs.org/zod":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "zod",
                    "dist-tags": ["latest": "3.23.8"],
                    "versions": [
                        "3.23.8": ["version": "3.23.8", "dist": ["tarball": "https://registry.npmjs.org/zod/-/3.23.8.tgz", "integrity": sriZod]],
                    ],
                ])
            case "https://registry.npmjs.org/zod/-/3.23.8.tgz":
                return Self.dataResponse(url: url, data: tarZod)
            default:
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            }
        }

        let installer = NpmInstaller(urlSession: session, archiveExtractor: Self.simpleExtractor(), cacheRoot: cacheDir.path)
        let addRes = await installer.executeCLI(subcommand: "add", args: ["zod"], cwd: root.path, env: [:])
        #expect(addRes.exitCode == 0, "stderr: \(addRes.stderr)")
        #expect(addRes.stdout.hasPrefix("bun add v1.5.0 (vibearbor)\n"))
        #expect(addRes.stdout.contains("installed zod@3.23.8\n"))
        #expect(addRes.stdout.contains("1 package installed ["))

        let rmRes = await installer.executeCLI(subcommand: "rm", args: ["zod"], cwd: root.path, env: [:])
        #expect(rmRes.exitCode == 0, "stderr: \(rmRes.stderr)")
        #expect(rmRes.stdout.hasPrefix("bun remove v1.5.0 (vibearbor)\n"))
        #expect(rmRes.stdout.contains("- zod\n"))
        #expect(rmRes.stdout.contains("1 package removed ["))
    }

    @Test("executeCLI streaming error path still emits final line clear before returning stderr")
    func executeCLIStreamingErrorClearsProgressLine() async throws {
        let root = makeTempDirectory(prefix: "npm-stream-err")
        let chunks = LockedBox<[String]>([])
        let installer = NpmInstaller(cacheRoot: root.appendingPathComponent("cache").path)

        let res = await installer.executeCLI(subcommand: "install", args: [], cwd: root.path, env: [:]) { chunk in
            chunks.mutate { $0.append(chunk) }
        }
        #expect(res.exitCode == 1)
        #expect(res.stderr.contains("error:"))

        let streamed = chunks.get()
        #expect(streamed.first?.contains("bun install") == true)
        #expect(streamed.last == "\r\u{1B}[2K")
    }

    @Test("Non-interactive executeCLI output has zero ANSI escapes and starts with bun install v1.5.0")
    func nonInteractiveExecuteCLIHasNoANSIEscapes() async throws {
        let root = makeTempDirectory(prefix: "npm-plain-cli")
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        try #"{"name":"plain-app","dependencies":{"zod":"^3.23.0"}}"#.write(
            to: root.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )

        let tarZod = Data("zod-3.23.8".utf8)
        let sriZod = sha512SRI(of: tarZod)
        let session = makeMockSession { request in
            let url = try #require(request.url)
            switch url.absoluteString {
            case "https://registry.npmjs.org/zod":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "zod",
                    "versions": [
                        "3.23.8": ["version": "3.23.8", "dist": ["tarball": "https://registry.npmjs.org/zod/-/3.23.8.tgz", "integrity": sriZod]],
                    ],
                ])
            case "https://registry.npmjs.org/zod/-/3.23.8.tgz":
                return Self.dataResponse(url: url, data: tarZod)
            default:
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            }
        }

        let installer = NpmInstaller(urlSession: session, archiveExtractor: Self.simpleExtractor(), cacheRoot: cacheDir.path)
        let res = await installer.executeCLI(subcommand: "i", args: [], cwd: root.path, env: [:])
        #expect(res.exitCode == 0, "stderr: \(res.stderr)")
        #expect(res.stdout.hasPrefix("bun install v1.5.0 (vibearbor)\n"))
        #expect(res.stdout.contains("+ zod@3.23.8\n"))
        #expect(res.stdout.contains("1 package installed ["))
        #expect(!res.stdout.contains("\u{1B}["))
    }

    @Test("Resilient AbbreviatedPackageMetadata and PackageManifest decoding tolerates legacy punycode arrays/objects and corrupt entries")
    func resilientRegistryAndManifestDecoding() throws {
        // 1. punycode-style registry metadata: legacy array engines, object license, string os, bool bin, plus a corrupt version
        let registryJSON = """
        {
          "name": "punycode",
          "dist-tags": { "latest": "2.3.1", "legacy": null },
          "versions": {
            "0.0.1337": {
              "name": "punycode",
              "version": "0.0.1337",
              "engines": ["node", "rhino"],
              "license": { "type": "MIT" },
              "os": "linux",
              "bin": false,
              "dist": { "tarball": "https://registry.npmjs.org/punycode/-/punycode-0.0.1337.tgz" }
            },
            "corrupt-no-version": {
              "name": "punycode"
            },
            "2.3.1": {
              "name": "punycode",
              "version": "2.3.1",
              "engines": { "node": ">=6" },
              "license": "MIT",
              "dist": {
                "tarball": "https://registry.npmjs.org/punycode/-/punycode-2.3.1.tgz",
                "integrity": "sha512-dummy=="
              }
            }
          }
        }
        """
        let metadata = try JSONDecoder().decode(AbbreviatedPackageMetadata.self, from: Data(registryJSON.utf8))
        #expect(metadata.distTags["latest"] == "2.3.1")
        #expect(metadata.versions["0.0.1337"]?.version == "0.0.1337")
        #expect(metadata.versions["0.0.1337"]?.license == "MIT")
        #expect(metadata.versions["0.0.1337"]?.os == ["linux"])
        #expect(metadata.versions["0.0.1337"]?.engines == nil)
        #expect(metadata.versions["corrupt-no-version"] == nil)
        #expect(metadata.versions["2.3.1"]?.version == "2.3.1")

        let selected = NpmInstaller.selectBestVersion(in: metadata, spec: "^2.1.0")
        #expect(selected?.version == "2.3.1")

        // 2. PackageManifest tolerates legacy engines/license/bin/os while non-object JSON still throws invalidPackageJSON
        let legacyManifestJSON = """
        {
          "name": "legacy-app",
          "version": "1.0.0",
          "engines": ["node"],
          "license": { "type": "MIT" },
          "bin": false,
          "os": "darwin",
          "dependencies": { "punycode": "^2.1.0", "bad": null }
        }
        """
        let manifest = try JSONDecoder().decode(PackageManifest.self, from: Data(legacyManifestJSON.utf8))
        #expect(manifest.name == "legacy-app")
        #expect(manifest.license == "MIT")
        #expect(manifest.os == ["darwin"])
        #expect(manifest.engines == nil)
        #expect(manifest.dependencies?["punycode"] == "^2.1.0")
        #expect(manifest.dependencies?["bad"] == nil)

        let tmpDir = makeTempDirectory(prefix: "npm-bad-manifest")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let badPkgURL = tmpDir.appendingPathComponent("package.json")
        try "[1, 2, 3]".write(to: badPkgURL, atomically: true, encoding: .utf8)
        do {
            _ = try NpmInstaller.loadPackageManifest(at: badPkgURL)
            Issue.record("Expected NpmInstallerError.invalidPackageJSON for non-object JSON")
        } catch let err as NpmInstallerError {
            if case .invalidPackageJSON = err {
                // expected
            } else {
                Issue.record("Expected invalidPackageJSON, got \(err)")
            }
        }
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
