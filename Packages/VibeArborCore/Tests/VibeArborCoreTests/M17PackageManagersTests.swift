import CryptoKit
import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("M17 Package Managers (npm v12, pnpm v12, FileMaterializer, Lockfiles & Env Security)", .serialized, .jsRuntimeGate)
struct M17PackageManagersTests {

    // MARK: - 1. PackageManagerDetector Precedence

    @Test("PackageManagerDetector follows exact precedence: packageManager > lockfiles > default .bun")
    func packageManagerDetectorPrecedence() throws {
        let root = makeTempDirectory(prefix: "m17-pm-detect")
        defer { try? FileManager.default.removeItem(at: root) }

        // Default when empty -> .bun
        #expect(PackageManagerDetector.detect(at: root.path) == .bun)

        // package-lock.json -> .npm
        let npmOnly = root.appendingPathComponent("npm-only", isDirectory: true)
        try FileManager.default.createDirectory(at: npmOnly, withIntermediateDirectories: true)
        try "{}".write(to: npmOnly.appendingPathComponent("package-lock.json"), atomically: true, encoding: .utf8)
        #expect(PackageManagerDetector.detect(at: npmOnly.path) == .npm)

        // bun.lock / bun.lockb -> .bun (takes precedence over package-lock.json)
        let bunOverNpm = root.appendingPathComponent("bun-over-npm", isDirectory: true)
        try FileManager.default.createDirectory(at: bunOverNpm, withIntermediateDirectories: true)
        try "{}".write(to: bunOverNpm.appendingPathComponent("package-lock.json"), atomically: true, encoding: .utf8)
        try "{}".write(to: bunOverNpm.appendingPathComponent("bun.lock"), atomically: true, encoding: .utf8)
        #expect(PackageManagerDetector.detect(at: bunOverNpm.path) == .bun)

        // pnpm-lock.yaml / pnpm-workspace.yaml -> .pnpm (takes precedence over bun.lock & package-lock.json)
        let pnpmLockDir = root.appendingPathComponent("pnpm-lock", isDirectory: true)
        try FileManager.default.createDirectory(at: pnpmLockDir, withIntermediateDirectories: true)
        try "{}".write(to: pnpmLockDir.appendingPathComponent("bun.lock"), atomically: true, encoding: .utf8)
        try "lockfileVersion: '9.0'\n".write(to: pnpmLockDir.appendingPathComponent("pnpm-lock.yaml"), atomically: true, encoding: .utf8)
        #expect(PackageManagerDetector.detect(at: pnpmLockDir.path) == .pnpm)

        let pnpmWsDir = root.appendingPathComponent("pnpm-ws", isDirectory: true)
        try FileManager.default.createDirectory(at: pnpmWsDir, withIntermediateDirectories: true)
        try "packages:\n  - 'apps/*'\n".write(to: pnpmWsDir.appendingPathComponent("pnpm-workspace.yaml"), atomically: true, encoding: .utf8)
        #expect(PackageManagerDetector.detect(at: pnpmWsDir.path) == .pnpm)

        // package.json "packageManager" overrides any lockfiles
        let overrideDir = root.appendingPathComponent("pm-field-override", isDirectory: true)
        try FileManager.default.createDirectory(at: overrideDir, withIntermediateDirectories: true)
        try "lockfileVersion: '9.0'\n".write(to: overrideDir.appendingPathComponent("pnpm-lock.yaml"), atomically: true, encoding: .utf8)
        try #"{"name":"app","packageManager":"npm@12.2.3+sha512.abc"}"#.write(
            to: overrideDir.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )
        #expect(PackageManagerDetector.detect(at: overrideDir.path) == .npm)

        try #"{"name":"app","packageManager":"bun@1.5.0"}"#.write(
            to: overrideDir.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )
        #expect(PackageManagerDetector.detect(at: overrideDir.path) == .bun)

        try #"{"name":"app","packageManager":"pnpm@12.31.0+sha512.xyz"}"#.write(
            to: overrideDir.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )
        #expect(PackageManagerDetector.detect(at: overrideDir.path) == .pnpm)

        // Directory named pnpm-lock.yaml must NOT trigger .pnpm (regular file check)
        let dirTrap = root.appendingPathComponent("dir-trap", isDirectory: true)
        try FileManager.default.createDirectory(at: dirTrap.appendingPathComponent("pnpm-lock.yaml"), withIntermediateDirectories: true)
        #expect(PackageManagerDetector.detect(at: dirTrap.path) == .bun)

        // PackageManagerKind properties
        #expect(PackageManagerKind.bun.installCommand == "bun install")
        #expect(PackageManagerKind.npm.installCommand == "npm install")
        #expect(PackageManagerKind.pnpm.installCommand == "pnpm install")
        #expect(PackageManagerKind.bun.runPrefix == "bun run")
        #expect(PackageManagerKind.npm.runPrefix == "npm run")
        #expect(PackageManagerKind.pnpm.runPrefix == "pnpm run")
        #expect(PackageManagerKind.bun.lockfileName == "bun.lock")
        #expect(PackageManagerKind.npm.lockfileName == "package-lock.json")
        #expect(PackageManagerKind.pnpm.lockfileName == "pnpm-lock.yaml")
    }

    // MARK: - 2. NpmLockfileCodec (lockfileVersion 3)

    @Test("NpmLockfileCodec roundtrips v3 lockfiles with nested conflicts, workspace links, deterministic JSON, and rejects v1/v2")
    func npmLockfileCodecRoundtripAndValidation() throws {
        let root = makeTempDirectory(prefix: "m17-npm-codec")
        defer { try? FileManager.default.removeItem(at: root) }

        let doc = NpmLockfileDocument(
            name: "my-monorepo",
            version: "1.0.0",
            lockfileVersion: 3,
            requires: true,
            packages: [
                "": NpmLockfilePackage(
                    name: "my-monorepo",
                    version: "1.0.0",
                    dependencies: ["zod": "^3.23.0"],
                    devDependencies: ["vitest": "^3.0.0"],
                    engines: ["node": ">=22"],
                    license: "MIT"
                ),
                "packages/core": NpmLockfilePackage(
                    name: "@acme/core",
                    version: "1.0.0",
                    dependencies: ["ms": "^2.1.0"]
                ),
                "node_modules/@acme/core": NpmLockfilePackage(
                    resolved: "packages/core",
                    link: true
                ),
                "node_modules/zod": NpmLockfilePackage(
                    version: "3.23.8",
                    resolved: "https://registry.npmjs.org/zod/-/zod-3.23.8.tgz",
                    integrity: "sha512-abc123==",
                    bin: ["zod-cli": "bin/cli.js"],
                    engines: ["node": ">=18"],
                    os: ["darwin", "linux"],
                    cpu: ["arm64"],
                    license: "MIT"
                ),
                "node_modules/vitest": NpmLockfilePackage(
                    version: "3.0.0",
                    resolved: "https://registry.npmjs.org/vitest/-/vitest-3.0.0.tgz",
                    integrity: "sha512-vitest==",
                    dev: true,
                    dependencies: ["ms": "^2.0.0"],
                    peerDependencies: ["typescript": "^5.0.0"],
                    peerDependenciesMeta: ["typescript": true]
                ),
                "node_modules/vitest/node_modules/ms": NpmLockfilePackage(
                    version: "2.0.0",
                    resolved: "https://registry.npmjs.org/ms/-/ms-2.0.0.tgz",
                    integrity: "sha512-ms200==",
                    devOptional: true
                ),
            ]
        )

        let data = try NpmLockfileCodec.serialize(doc)
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(text.hasSuffix("\n"))
        #expect(text.contains("  \"lockfileVersion\": 3,"))
        #expect(text.contains("https://registry.npmjs.org/zod/-/zod-3.23.8.tgz"))
        #expect(!text.contains("\\/"))

        let reparsed = try NpmLockfileCodec.parse(data: data)
        #expect(reparsed == doc)

        // PackageLockfileCodec graph roundtrip
        let codec = NpmLockfileCodec()
        let lockURL = root.appendingPathComponent(codec.filename)
        try data.write(to: lockURL)
        let graph = try codec.read(from: lockURL)
        #expect(graph.kind == .npm)
        #expect(graph.packages["node_modules/@acme/core"]?.isLink == true)
        #expect(graph.packages["node_modules/vitest/node_modules/ms"]?.isDevOptional == true)
        #expect(graph.packages["node_modules/vitest"]?.peerDependenciesMeta["typescript"] == true)

        let roundtripURL = root.appendingPathComponent("roundtrip.json")
        try codec.write(graph, to: roundtripURL)
        let roundtripData = try Data(contentsOf: roundtripURL)
        #expect(roundtripData == data)

        // Reject unsupported lockfileVersion 2 & malformed JSON
        let v2Data = Data(#"{"lockfileVersion":2,"packages":{}}"#.utf8)
        #expect(throws: NpmLockfileCodecError.unsupportedLockfileVersion("2")) {
            _ = try NpmLockfileCodec.parse(data: v2Data)
        }
        #expect(throws: NpmLockfileCodecError.self) {
            _ = try NpmLockfileCodec.parse(data: Data("{bad-json".utf8))
        }
    }

    // MARK: - 3. PnpmLockfileCodec (v9.0 YAML)

    @Test("PnpmLockfileCodec roundtrips v9.0 YAML with scoped/quoted keys, peer snapshots, and rejects anchors/aliases")
    func pnpmLockfileCodecRoundtripAndAnchorRejection() throws {
        let root = makeTempDirectory(prefix: "m17-pnpm-codec")
        defer { try? FileManager.default.removeItem(at: root) }

        let doc = PnpmLockfileDocument(
            lockfileVersion: "9.0",
            settings: PnpmLockfileSettings(autoInstallPeers: true, excludeLinksFromLockfile: true),
            importers: [
                ".": PnpmLockfileImporter(
                    dependencies: [
                        "@acme/core": PnpmImporterDependency(specifier: "workspace:*", version: "link:packages/core"),
                        "zod": PnpmImporterDependency(specifier: "^3.23.0", version: "3.23.8"),
                    ],
                    devDependencies: [
                        "@scope/pkg": PnpmImporterDependency(specifier: "~1.0.0", version: "1.0.0(react@19.0.0)"),
                    ]
                ),
                "packages/core": PnpmLockfileImporter(
                    dependencies: [
                        "zod": PnpmImporterDependency(specifier: "^3.23.0", version: "3.23.8"),
                    ]
                ),
            ],
            packages: [
                "@scope/pkg@1.0.0": PnpmLockfilePackage(
                    integrity: "sha512-scope==",
                    engines: ["node": ">=20"],
                    os: ["darwin", "linux"],
                    cpu: ["arm64"],
                    hasBin: true,
                    peerDependencies: ["react": "^19.0.0"],
                    peerDependenciesMeta: ["react": false]
                ),
                "zod@3.23.8": PnpmLockfilePackage(
                    integrity: "sha512-zod=="
                ),
            ],
            snapshots: [
                "@scope/pkg@1.0.0(react@19.0.0)": PnpmLockfileSnapshot(
                    dependencies: ["zod": "3.23.8"],
                    transitivePeerDependencies: ["react"]
                ),
                "zod@3.23.8": PnpmLockfileSnapshot(),
            ]
        )

        let yamlData = try PnpmLockfileCodec.serialize(doc)
        let yamlText = try #require(String(data: yamlData, encoding: .utf8))
        #expect(yamlText.contains("lockfileVersion: '9.0'"))
        #expect(yamlText.contains("  '.':"))
        #expect(yamlText.contains("'@scope/pkg@1.0.0(react@19.0.0)':"))
        #expect(yamlText.contains("specifier: 'workspace:*'"))

        let parsed = try PnpmLockfileCodec.parse(data: yamlData)
        #expect(parsed == doc)

        // PackageLockfileCodec graph roundtrip
        let codec = PnpmLockfileCodec()
        let lockURL = root.appendingPathComponent(codec.filename)
        try codec.write(PnpmLockfileCodec.toLockfileGraph(doc), to: lockURL)
        let graphRead = try codec.read(from: lockURL)
        #expect(graphRead.kind == .pnpm)
        #expect(graphRead.importers["."]?.dependencies["@acme/core"]?.resolvedVersion == "link:packages/core")
        #expect(graphRead.packages["@scope/pkg@1.0.0(react@19.0.0)"]?.transitivePeerDependencies == ["react"])

        // Reject anchors & aliases cleanly
        let yamlWithAnchor = """
        lockfileVersion: '9.0'
        settings: &base
          autoInstallPeers: true
        """
        #expect(throws: PnpmLockfileCodecError.self) {
            _ = try PnpmLockfileCodec.parse(data: Data(yamlWithAnchor.utf8))
        }

        let yamlWithAlias = """
        lockfileVersion: '9.0'
        importers:
          '.': *base
        """
        #expect(throws: PnpmLockfileCodecError.self) {
            _ = try PnpmLockfileCodec.parse(data: Data(yamlWithAlias.utf8))
        }
    }

    // MARK: - 4. PnpmWorkspaceResolver

    @Test("PnpmWorkspaceResolver parses globs + !negations, resolves workspace:*, enforces sandbox, and computes filter + topo order")
    func pnpmWorkspaceResolverGlobsLinksAndFilter() throws {
        let root = makeTempDirectory(prefix: "m17-pnpm-ws")
        defer { try? FileManager.default.removeItem(at: root) }

        let wsYAML = """
        packages:
          - 'packages/*'
          - 'apps/*'
          - '!packages/ignored'
        onlyBuiltDependencies:
          - esbuild
        """
        try wsYAML.write(to: root.appendingPathComponent("pnpm-workspace.yaml"), atomically: true, encoding: .utf8)

        let coreDir = root.appendingPathComponent("packages/core", isDirectory: true)
        let uiDir = root.appendingPathComponent("packages/ui", isDirectory: true)
        let ignoredDir = root.appendingPathComponent("packages/ignored", isDirectory: true)
        let webDir = root.appendingPathComponent("apps/web", isDirectory: true)
        for dir in [coreDir, uiDir, ignoredDir, webDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        try #"{"name":"@acme/core","version":"1.2.0"}"#.write(to: coreDir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try #"{"name":"@acme/ui","version":"1.0.0","dependencies":{"@acme/core":"workspace:^"}}"#.write(to: uiDir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try #"{"name":"@acme/ignored","version":"0.0.1"}"#.write(to: ignoredDir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try #"{"name":"@acme/web","version":"2.0.0","dependencies":{"@acme/ui":"workspace:~1.0.0"}}"#.write(to: webDir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let discovered = try PnpmWorkspaceResolver.discoverWorkspaces(at: root.path)
        #expect(discovered.config?.onlyBuiltDependencies == ["esbuild"])
        #expect(discovered.packages.map(\.name) == ["@acme/web", "@acme/core", "@acme/ui"])

        // Topological ordering: core -> ui -> web
        let topo = PnpmWorkspaceResolver.topologicalOrder(workspaces: discovered.packages)
        #expect(topo.map(\.name) == ["@acme/core", "@acme/ui", "@acme/web"])

        // workspace:* / ^ / ~ link resolution
        let linkFromUI = try PnpmWorkspaceResolver.resolveWorkspaceLink(
            packageName: "@acme/core",
            specifier: "workspace:^1.0.0",
            fromImporterRelativePath: "packages/ui",
            workspaces: discovered.packages
        )
        #expect(linkFromUI?.linkSpecifier == "link:../core")

        #expect(throws: PnpmWorkspaceResolverError.self) {
            _ = try PnpmWorkspaceResolver.resolveWorkspaceLink(
                packageName: "@acme/core",
                specifier: "workspace:^9.0.0",
                fromImporterRelativePath: "packages/ui",
                workspaces: discovered.packages
            )
        }

        // --filter `@acme/ui...` includes ui and core, excludes web
        let filtered = PnpmWorkspaceResolver.filterWorkspaces(discovered.packages, filter: "@acme/ui...", rootPath: root.path)
        #expect(filtered.map(\.name) == ["@acme/core", "@acme/ui"])

        // Sandbox confinement rejects `..` escape pattern
        let escapeRoot = root.appendingPathComponent("escape-test", isDirectory: true)
        try FileManager.default.createDirectory(at: escapeRoot, withIntermediateDirectories: true)
        try "packages:\n  - '../outside'\n".write(
            to: escapeRoot.appendingPathComponent("pnpm-workspace.yaml"),
            atomically: true,
            encoding: .utf8
        )
        #expect(throws: PnpmWorkspaceResolverError.self) {
            _ = try PnpmWorkspaceResolver.discoverWorkspaces(at: escapeRoot.path, sandboxRoot: escapeRoot.path)
        }
    }

    // MARK: - 5. FileMaterializer

    @Test("FileMaterializer clones on APFS, supports forced plain-copy fallback, and rejects escaping symlinks")
    func fileMaterializerCloneFallbackAndSymlinkConfinement() throws {
        let root = makeTempDirectory(prefix: "m17-materializer")
        defer { try? FileManager.default.removeItem(at: root) }

        let src = root.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try "hello".write(to: src.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: src.appendingPathComponent("link.txt").path, withDestinationPath: "a.txt")

        let dstClone = root.appendingPathComponent("dst-clone", isDirectory: true)
        let cowMaterializer = FileMaterializer(forcePlainCopyFallback: false)
        let cloneStats = try cowMaterializer.materializeDirectory(from: src, to: dstClone, confinementRoot: dstClone)
        #expect(cloneStats.clonedFiles == 1)
        #expect(cloneStats.copiedFiles == 0)
        #expect(cloneStats.symlinksCreated == 1)
        #expect(cloneStats.usedPlainCopyFallback == false)
        #expect(cowMaterializer.canCreateRelativeSymlinks(in: root))

        let dstCopy = root.appendingPathComponent("dst-copy", isDirectory: true)
        let copyMaterializer = FileMaterializer(forcePlainCopyFallback: true)
        let copyStats = try copyMaterializer.materializeDirectory(from: src, to: dstCopy, confinementRoot: dstCopy)
        #expect(copyStats.clonedFiles == 0)
        #expect(copyStats.copiedFiles == 1)
        #expect(copyStats.symlinksCreated == 1)
        #expect(copyStats.usedPlainCopyFallback == true)

        // Symlink confinement rejects escaping relative & absolute targets
        let confinedRoot = root.appendingPathComponent("confined", isDirectory: true)
        try FileManager.default.createDirectory(at: confinedRoot, withIntermediateDirectories: true)
        let linkInside = confinedRoot.appendingPathComponent("node_modules/escape-link")
        #expect(throws: FileMaterializerError.self) {
            try cowMaterializer.validateSymlinkTarget("../../outside.txt", at: linkInside, confinementRoot: confinedRoot)
        }
        #expect(throws: FileMaterializerError.self) {
            try cowMaterializer.validateSymlinkTarget("/etc/passwd", at: linkInside, confinementRoot: confinedRoot)
        }
        #expect(throws: FileMaterializerError.self) {
            try cowMaterializer.createConfinedSymlink(
                at: linkInside,
                to: root.appendingPathComponent("outside-target"),
                confinementRoot: confinedRoot
            )
        }
    }

    @Test("FileMaterializer.availableDiskSpaceBytes returns positive count on temp directory and uncreated descendant")
    func fileMaterializerAvailableDiskSpaceBytes() throws {
        let root = makeTempDirectory(prefix: "m17-diskspace")
        defer { try? FileManager.default.removeItem(at: root) }

        let materializer = FileMaterializer()
        let rootAvailable = try #require(materializer.availableDiskSpaceBytes(at: root))
        #expect(rootAvailable > 0)

        let nestedMissing = root.appendingPathComponent("nested/not-yet-created/pkg", isDirectory: true)
        let nestedAvailable = try #require(materializer.availableDiskSpaceBytes(at: nestedMissing))
        #expect(nestedAvailable > 0)
    }

    // MARK: - 6. npm v12 End-to-End (install, ci, add -D, remove, ls, why, cache clean, shared store)

    @Test("npm install, ci, add -D, remove, ls, why, cache clean, and shared sha512 store across bun/npm/pnpm")
    func npmFullWorkflowAndSharedStore() async throws {
        let root = makeTempDirectory(prefix: "m17-npm-flow")
        defer { try? FileManager.default.removeItem(at: root) }

        let proj = root.appendingPathComponent("npm-proj", isDirectory: true)
        let storeDir = root.appendingPathComponent("shared-store", isDirectory: true)
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)

        let zodTar = Data("zod-3.23.8".utf8)
        let zodSRI = sha512SRI(of: zodTar)
        let ms100Tar = Data("ms-1.0.0".utf8)
        let ms100SRI = sha512SRI(of: ms100Tar)
        let ms200Tar = Data("ms-2.0.0".utf8)
        let ms200SRI = sha512SRI(of: ms200Tar)
        let cliTar = Data("mycli-1.0.0".utf8)
        let cliSRI = sha512SRI(of: cliTar)
        let devTar = Data("devtool-1.0.0".utf8)
        let devSRI = sha512SRI(of: devTar)

        let downloads = LockedCounter()
        let session = makeMockSession { request in
            let url = try #require(request.url)
            switch url.absoluteString {
            case "https://registry.npmjs.org/zod":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "zod",
                    "dist-tags": ["latest": "3.23.8"],
                    "versions": [
                        "3.23.8": [
                            "version": "3.23.8",
                            "dependencies": ["ms": "^1.0.0"],
                            "dist": ["tarball": "https://registry.npmjs.org/zod/-/zod-3.23.8.tgz", "integrity": zodSRI],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/mycli":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "mycli",
                    "dist-tags": ["latest": "1.0.0"],
                    "versions": [
                        "1.0.0": [
                            "version": "1.0.0",
                            "bin": ["mycli": "./bin/cli.js"],
                            "dependencies": ["ms": "^2.0.0"],
                            "dist": ["tarball": "https://registry.npmjs.org/mycli/-/mycli-1.0.0.tgz", "integrity": cliSRI],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/ms":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "ms",
                    "dist-tags": ["latest": "2.0.0"],
                    "versions": [
                        "1.0.0": [
                            "version": "1.0.0",
                            "dist": ["tarball": "https://registry.npmjs.org/ms/-/ms-1.0.0.tgz", "integrity": ms100SRI],
                        ],
                        "2.0.0": [
                            "version": "2.0.0",
                            "dist": ["tarball": "https://registry.npmjs.org/ms/-/ms-2.0.0.tgz", "integrity": ms200SRI],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/devtool":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "devtool",
                    "dist-tags": ["latest": "1.0.0"],
                    "versions": [
                        "1.0.0": [
                            "version": "1.0.0",
                            "dist": ["tarball": "https://registry.npmjs.org/devtool/-/devtool-1.0.0.tgz", "integrity": devSRI],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/zod/-/zod-3.23.8.tgz":
                downloads.increment()
                return Self.dataResponse(url: url, data: zodTar)
            case "https://registry.npmjs.org/ms/-/ms-1.0.0.tgz":
                downloads.increment()
                return Self.dataResponse(url: url, data: ms100Tar)
            case "https://registry.npmjs.org/ms/-/ms-2.0.0.tgz":
                downloads.increment()
                return Self.dataResponse(url: url, data: ms200Tar)
            case "https://registry.npmjs.org/mycli/-/mycli-1.0.0.tgz":
                downloads.increment()
                return Self.dataResponse(url: url, data: cliTar)
            case "https://registry.npmjs.org/devtool/-/devtool-1.0.0.tgz":
                downloads.increment()
                return Self.dataResponse(url: url, data: devTar)
            default:
                Issue.record("Unexpected URL: \(url.absoluteString)")
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            }
        }

        let extractor = MockArchiveExtractor { tgzPath, destDir, _ in
            let dest = URL(fileURLWithPath: destDir, isDirectory: true)
            let fm = FileManager.default
            try? fm.createDirectory(at: dest, withIntermediateDirectories: true)
            let bytes = (try? Data(contentsOf: URL(fileURLWithPath: tgzPath))) ?? Data()
            let label = String(data: bytes, encoding: .utf8) ?? ""
            switch label {
            case "zod-3.23.8":
                try? #"{"name":"zod","version":"3.23.8"}"#.write(to: dest.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
                try? "module.exports = { zod: 1 };\n".write(to: dest.appendingPathComponent("index.js"), atomically: true, encoding: .utf8)
            case "ms-1.0.0":
                try? #"{"name":"ms","version":"1.0.0"}"#.write(to: dest.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            case "ms-2.0.0":
                try? #"{"name":"ms","version":"2.0.0"}"#.write(to: dest.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            case "mycli-1.0.0":
                try? #"{"name":"mycli","version":"1.0.0","bin":{"mycli":"./bin/cli.js"}}"#.write(to: dest.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
                try? fm.createDirectory(at: dest.appendingPathComponent("bin"), withIntermediateDirectories: true)
                try? "console.log('mycli-ok-' + process.argv.slice(2).join(','));\n".write(to: dest.appendingPathComponent("bin/cli.js"), atomically: true, encoding: .utf8)
            case "devtool-1.0.0":
                try? #"{"name":"devtool","version":"1.0.0"}"#.write(to: dest.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            default:
                break
            }
            return ArchiveExtractResult(status: "ok", extractedFileCount: 2, extractedBytes: 64)
        }

        try #"{"name":"npm-app","version":"1.0.0","dependencies":{"mycli":"^1.0.0","zod":"^3.23.0"}}"#.write(
            to: proj.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )

        let installer = NpmInstaller(urlSession: session, archiveExtractor: extractor, cacheRoot: storeDir.path)
        let summary = try await installer.install(
            projectDir: proj.path,
            options: NpmInstallOptions(packageManager: .npm, sharedStoreRoot: storeDir.path)
        )
        #expect(summary.lockfilePath.hasSuffix("package-lock.json"))
        #expect(FileManager.default.fileExists(atPath: proj.appendingPathComponent("package-lock.json").path))
        #expect(FileManager.default.fileExists(atPath: proj.appendingPathComponent("node_modules/.bin/mycli").path))

        // Nested conflict for `ms` (`ms@2.0.0` at root or `ms@1.0.0` nested under `zod` depending on BFS order)
        let npmLock = try NpmLockfileCodec.parse(data: Data(contentsOf: proj.appendingPathComponent("package-lock.json")))
        #expect(npmLock.lockfileVersion == 3)
        #expect(npmLock.packages["node_modules/mycli"]?.version == "1.0.0")
        #expect(npmLock.packages["node_modules/zod"]?.version == "3.23.8")
        #expect(npmLock.packages["node_modules/zod/node_modules/ms"] != nil || npmLock.packages["node_modules/mycli/node_modules/ms"] != nil)

        // Shared store populated under <storeDir>/sha512/<bucket>/...
        #expect(FileManager.default.fileExists(atPath: storeDir.appendingPathComponent("sha512").path))
        let initialDownloads = downloads.value
        #expect(initialDownloads == 4)

        // `npm ci` wipes stale files and enforces frozen lockfile parity
        let staleFile = proj.appendingPathComponent("node_modules/stale-junk.txt")
        try "stale".write(to: staleFile, atomically: true, encoding: .utf8)
        let ciSummary = try await installer.install(
            projectDir: proj.path,
            options: NpmInstallOptions(frozenLockfile: true, packageManager: .npm, sharedStoreRoot: storeDir.path, cleanInstall: true)
        )
        #expect(ciSummary.installedCount == 4)
        #expect(!FileManager.default.fileExists(atPath: staleFile.path))

        // Mutating package.json causes `npm ci` to fail cleanly
        try #"{"name":"npm-app","version":"1.0.0","dependencies":{"mycli":"^1.0.0","zod":"^3.23.0","extra":"^1.0.0"}}"#.write(
            to: proj.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )
        await #expect(throws: NpmInstallerError.self) {
            _ = try await installer.install(
                projectDir: proj.path,
                options: NpmInstallOptions(frozenLockfile: true, packageManager: .npm, sharedStoreRoot: storeDir.path, cleanInstall: true)
            )
        }
        // Restore package.json
        try #"{"name":"npm-app","version":"1.0.0","dependencies":{"mycli":"^1.0.0","zod":"^3.23.0"}}"#.write(
            to: proj.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )

        // `npm add -D devtool` & `npm remove devtool`
        _ = try await installer.add(
            packages: ["devtool"],
            projectDir: proj.path,
            dev: true,
            options: NpmInstallOptions(packageManager: .npm, sharedStoreRoot: storeDir.path)
        )
        let afterAddLock = try NpmLockfileCodec.parse(data: Data(contentsOf: proj.appendingPathComponent("package-lock.json")))
        #expect(afterAddLock.packages[""]?.devDependencies["devtool"] != nil)
        #expect(afterAddLock.packages["node_modules/devtool"]?.dev == true)

        // `npm ls` and `npm why`
        let lsOut = try installer.inspectList(projectDir: proj.path)
        #expect(lsOut.contains("zod@3.23.8"))
        #expect(lsOut.contains("mycli@1.0.0"))
        let whyOut = try installer.inspectWhy(packageName: "ms", projectDir: proj.path)
        #expect(whyOut.contains("required by"))

        // `npx mycli hello` via VibeArborJSRuntime executes local `.bin/mycli`
        let runtime = VibeArborJSRuntime(archiveExtractor: extractor, urlSession: session)
        let npxRes = await runtime.executeAsync(
            argv: ["npx", "mycli", "hello"],
            cwd: proj.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": proj.path]
        )
        #expect(npxRes.exitCode == 0)
        #expect(npxRes.stdout == "mycli-ok-hello\n")

        _ = try await installer.remove(
            packages: ["devtool"],
            projectDir: proj.path,
            options: NpmInstallOptions(packageManager: .npm, sharedStoreRoot: storeDir.path)
        )
        let afterRemoveLock = try NpmLockfileCodec.parse(data: Data(contentsOf: proj.appendingPathComponent("package-lock.json")))
        #expect(afterRemoveLock.packages["node_modules/devtool"] == nil)

        // Shared store reuse: pnpm install of zod in another project makes ZERO new tarball downloads!
        let downloadsBeforePnpm = downloads.value
        let pnpmProj = root.appendingPathComponent("pnpm-reuse", isDirectory: true)
        try FileManager.default.createDirectory(at: pnpmProj, withIntermediateDirectories: true)
        try #"{"name":"pnpm-reuse","version":"1.0.0","dependencies":{"zod":"^3.23.0"}}"#.write(
            to: pnpmProj.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )
        let pnpmSummary = try await installer.install(
            projectDir: pnpmProj.path,
            options: NpmInstallOptions(packageManager: .pnpm, sharedStoreRoot: storeDir.path)
        )
        #expect(pnpmSummary.reusedFromCacheCount == 2)
        #expect(downloads.value == downloadsBeforePnpm)

        // `npm cache clean` fails without `--force`, succeeds with `--force`
        #expect(throws: NpmInstallerError.self) {
            _ = try installer.cleanNpmCache(force: false, env: ["VIBEARBOR_SHARED_PKG_STORE_DIR": storeDir.path])
        }
        let cleanMsg = try installer.cleanNpmCache(force: true, env: ["VIBEARBOR_SHARED_PKG_STORE_DIR": storeDir.path])
        #expect(cleanMsg.contains("npm cache cleaned"))
    }

    // MARK: - 7. pnpm v12 (.pnpm virtual store, hoisted fallback, --frozen-lockfile, store status/prune, -r --filter)

    @Test("pnpm install virtual store + confined symlinks, hoisted fallback, --frozen-lockfile, store status/prune, and -r --filter")
    func pnpmVirtualStoreHoistedFrozenAndWorkspaceFilter() async throws {
        let root = makeTempDirectory(prefix: "m17-pnpm-flow")
        defer { try? FileManager.default.removeItem(at: root) }

        let proj = root.appendingPathComponent("mono", isDirectory: true)
        let coreDir = proj.appendingPathComponent("packages/core", isDirectory: true)
        let webDir = proj.appendingPathComponent("apps/web", isDirectory: true)
        let storeDir = root.appendingPathComponent("pnpm-store", isDirectory: true)
        try FileManager.default.createDirectory(at: coreDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: webDir, withIntermediateDirectories: true)

        try "packages:\n  - 'packages/*'\n  - 'apps/*'\nonlyBuiltDependencies:\n  - zod\n".write(
            to: proj.appendingPathComponent("pnpm-workspace.yaml"),
            atomically: true,
            encoding: .utf8
        )
        try #"{"name":"mono-root","version":"1.0.0","private":true}"#.write(
            to: proj.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )
        try #"{"name":"@acme/core","version":"1.0.0","dependencies":{"zod":"^3.23.0"},"scripts":{"build":"node -e \"console.log('built-core')\""}}"#.write(
            to: coreDir.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )
        try #"{"name":"@acme/web","version":"1.0.0","dependencies":{"@acme/core":"workspace:*"},"scripts":{"build":"node -e \"console.log('built-web')\""}}"#.write(
            to: webDir.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )

        let zodTar = Data("pnpm-zod".utf8)
        let zodSRI = sha512SRI(of: zodTar)
        let unusedTar = Data("unused-pkg".utf8)

        let session = makeMockSession { request in
            let url = try #require(request.url)
            switch url.absoluteString {
            case "https://registry.npmjs.org/zod":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "zod",
                    "dist-tags": ["latest": "3.23.8"],
                    "versions": [
                        "3.23.8": [
                            "version": "3.23.8",
                            "scripts": ["postinstall": "echo pwn"],
                            "dist": ["tarball": "https://registry.npmjs.org/zod/-/zod-3.23.8.tgz", "integrity": zodSRI],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/zod/-/zod-3.23.8.tgz":
                return Self.dataResponse(url: url, data: zodTar)
            default:
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            }
        }

        let extractor = MockArchiveExtractor { _, destDir, _ in
            let dest = URL(fileURLWithPath: destDir, isDirectory: true)
            try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            try? #"{"name":"zod","version":"3.23.8","scripts":{"postinstall":"echo pwn"}}"#.write(
                to: dest.appendingPathComponent("package.json"),
                atomically: true,
                encoding: .utf8
            )
            return ArchiveExtractResult(status: "ok", extractedFileCount: 1, extractedBytes: 32)
        }

        let installer = NpmInstaller(urlSession: session, archiveExtractor: extractor, cacheRoot: storeDir.path)
        let summary = try await installer.install(
            projectDir: proj.path,
            options: NpmInstallOptions(packageManager: .pnpm, recursive: true, sharedStoreRoot: storeDir.path)
        )
        #expect(summary.lockfilePath.hasSuffix("pnpm-lock.yaml"))
        #expect(summary.skippedLifecycleScriptCount == 1)
        #expect(summary.warnings.contains(where: { $0.contains("onlyBuiltDependencies") }))

        // Virtual store directory + relative symlinks confined inside projectRoot
        let virtualPkg = proj.appendingPathComponent("node_modules/.pnpm/zod@3.23.8/node_modules/zod/package.json")
        #expect(FileManager.default.fileExists(atPath: virtualPkg.path))
        let coreZodLink = coreDir.appendingPathComponent("node_modules/zod").path
        let zodTarget = try FileManager.default.destinationOfSymbolicLink(atPath: coreZodLink)
        #expect(!zodTarget.hasPrefix("/"))
        #expect(zodTarget.contains(".pnpm/zod@3.23.8/node_modules/zod"))

        let webCoreLink = webDir.appendingPathComponent("node_modules/@acme/core").path
        let coreTarget = try FileManager.default.destinationOfSymbolicLink(atPath: webCoreLink)
        #expect(!coreTarget.hasPrefix("/"))

        // `--frozen-lockfile` succeeds when up to date, fails on mismatch
        _ = try await installer.install(
            projectDir: proj.path,
            options: NpmInstallOptions(frozenLockfile: true, packageManager: .pnpm, recursive: true, sharedStoreRoot: storeDir.path)
        )
        try #"{"name":"@acme/core","version":"1.0.0","dependencies":{"zod":"^3.24.0"}}"#.write(
            to: coreDir.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )
        await #expect(throws: NpmInstallerError.self) {
            _ = try await installer.install(
                projectDir: proj.path,
                options: NpmInstallOptions(frozenLockfile: true, packageManager: .pnpm, recursive: true, sharedStoreRoot: storeDir.path)
            )
        }

        // Restore core package.json & test `--node-linker=hoisted` fallback
        try #"{"name":"@acme/core","version":"1.0.0","dependencies":{"zod":"^3.23.0"},"scripts":{"build":"node -e \"console.log('built-core')\""}}"#.write(
            to: coreDir.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )
        let hoistedProj = root.appendingPathComponent("pnpm-hoisted", isDirectory: true)
        try FileManager.default.createDirectory(at: hoistedProj, withIntermediateDirectories: true)
        try #"{"name":"hoisted-app","version":"1.0.0","dependencies":{"zod":"^3.23.0"}}"#.write(
            to: hoistedProj.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )
        let hoistedSummary = try await installer.install(
            projectDir: hoistedProj.path,
            options: NpmInstallOptions(packageManager: .pnpm, nodeLinkerHoisted: true, sharedStoreRoot: storeDir.path)
        )
        #expect(hoistedSummary.lockfilePath.hasSuffix("pnpm-lock.yaml"))
        #expect(FileManager.default.fileExists(atPath: hoistedProj.appendingPathComponent("node_modules/zod/package.json").path))
        #expect(!FileManager.default.fileExists(atPath: hoistedProj.appendingPathComponent("node_modules/.pnpm").path))

        // `pnpm store status` & `pnpm store prune`
        let unusedHex = sha512Hex(of: unusedTar)
        let orphanDir = URL(fileURLWithPath: NpmInstaller.sharedPackageStorePath(
            storeRoot: storeDir.path,
            sha512Hex: unusedHex,
            packageName: "unused",
            version: "1.0.0"
        ), isDirectory: true)
        try FileManager.default.createDirectory(at: orphanDir, withIntermediateDirectories: true)
        try "x".write(to: orphanDir.appendingPathComponent("index.js"), atomically: true, encoding: .utf8)

        let statusOut = try installer.storeStatus(env: ["VIBEARBOR_SHARED_PKG_STORE_DIR": storeDir.path])
        #expect(statusOut.contains("packages: 2"))

        let pruneOut = try installer.storePrune(projectDir: proj.path, env: ["VIBEARBOR_SHARED_PKG_STORE_DIR": storeDir.path])
        #expect(pruneOut.contains("Removed 1 unreferenced package(s)"))
        #expect(!FileManager.default.fileExists(atPath: orphanDir.path))

        // `pnpm -r --filter @acme/web... run build` runs core then web in topological order
        let runtime = VibeArborJSRuntime(archiveExtractor: extractor, urlSession: session)
        let filterRun = await runtime.executeAsync(
            argv: ["pnpm", "-r", "--filter", "@acme/web...", "run", "build"],
            cwd: proj.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": proj.path]
        )
        #expect(filterRun.exitCode == 0)
        #expect(filterRun.stdout == "built-core\nbuilt-web\n")

        // `pnpx` version & local bin execution
        let pnpxVer = await runtime.executeAsync(argv: ["pnpx", "-v"], cwd: proj.path, env: ["VIBEARBOR_SANDBOX_ROOT": proj.path])
        #expect(pnpxVer.exitCode == 0)
        #expect(pnpxVer.stdout == "12.31.0\n")
    }

    // MARK: - 8. Guideline 2.5.2 Lifecycle Script & Native .node Blocking

    @Test("Guideline 2.5.2 blocks lifecycle script execution and native .node addons under both npm and pnpm")
    func guideline252BlockingUnderNpmAndPnpm() async throws {
        let root = makeTempDirectory(prefix: "m17-252")
        defer { try? FileManager.default.removeItem(at: root) }

        let markerFile = root.appendingPathComponent("pwned.txt")
        let pkgTar = Data("scripted-pkg".utf8)
        let pkgSRI = sha512SRI(of: pkgTar)
        let nativeTar = Data("native-pkg".utf8)
        let nativeSRI = sha512SRI(of: nativeTar)

        let session = makeMockSession { request in
            let url = try #require(request.url)
            switch url.absoluteString {
            case "https://registry.npmjs.org/scripted":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "scripted",
                    "versions": [
                        "1.0.0": [
                            "version": "1.0.0",
                            "scripts": ["preinstall": "touch \(markerFile.path)", "postinstall": "touch \(markerFile.path)"],
                            "dist": ["tarball": "https://registry.npmjs.org/scripted/-/scripted-1.0.0.tgz", "integrity": pkgSRI],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/scripted/-/scripted-1.0.0.tgz":
                return Self.dataResponse(url: url, data: pkgTar)
            case "https://registry.npmjs.org/addon":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "addon",
                    "versions": [
                        "1.0.0": [
                            "version": "1.0.0",
                            "dist": ["tarball": "https://registry.npmjs.org/addon/-/addon-1.0.0.tgz", "integrity": nativeSRI],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/addon/-/addon-1.0.0.tgz":
                return Self.dataResponse(url: url, data: nativeTar)
            default:
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            }
        }

        let extractor = MockArchiveExtractor { tgzPath, destDir, _ in
            let bytes = (try? Data(contentsOf: URL(fileURLWithPath: tgzPath))) ?? Data()
            if bytes == nativeTar {
                return ArchiveExtractResult(
                    status: "blocked_native",
                    reason: "Native .node binaries are not supported on iPadOS.",
                    blockedFiles: ["build/Release/addon.node"]
                )
            }
            let dest = URL(fileURLWithPath: destDir, isDirectory: true)
            try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            try? #"{"name":"scripted","version":"1.0.0","scripts":{"postinstall":"echo nope"}}"#.write(
                to: dest.appendingPathComponent("package.json"),
                atomically: true,
                encoding: .utf8
            )
            return ArchiveExtractResult(status: "ok", extractedFileCount: 1, extractedBytes: 32)
        }

        let installer = NpmInstaller(urlSession: session, archiveExtractor: extractor, cacheRoot: root.appendingPathComponent("cache").path)

        for pm in [PackageManagerKind.npm, PackageManagerKind.pnpm] {
            let proj = root.appendingPathComponent("proj-\(pm.rawValue)", isDirectory: true)
            try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
            try #"{"name":"app","version":"1.0.0","dependencies":{"scripted":"1.0.0"}}"#.write(
                to: proj.appendingPathComponent("package.json"),
                atomically: true,
                encoding: .utf8
            )
            let summary = try await installer.install(projectDir: proj.path, options: NpmInstallOptions(packageManager: pm))
            #expect(summary.skippedLifecycleScriptCount == 2)
            #expect(!FileManager.default.fileExists(atPath: markerFile.path))

            let nativeProj = root.appendingPathComponent("native-\(pm.rawValue)", isDirectory: true)
            try FileManager.default.createDirectory(at: nativeProj, withIntermediateDirectories: true)
            try #"{"name":"native-app","version":"1.0.0","dependencies":{"addon":"1.0.0"}}"#.write(
                to: nativeProj.appendingPathComponent("package.json"),
                atomically: true,
                encoding: .utf8
            )
            await #expect(throws: NpmInstallerError.self) {
                _ = try await installer.install(projectDir: nativeProj.path, options: NpmInstallOptions(packageManager: pm))
            }
        }
    }

    // MARK: - 9. PackageScriptParser.shellCommand(forScriptName:manager:)

    @Test("PackageScriptParser.shellCommand(forScriptName:manager:) formats commands for bun, npm, and pnpm")
    func packageScriptParserShellCommandPerManager() {
        #expect(PackageScriptParser.shellCommand(forScriptName: "dev", manager: .bun) == "bun run dev")
        #expect(PackageScriptParser.shellCommand(forScriptName: "dev", manager: .npm) == "npm run dev")
        #expect(PackageScriptParser.shellCommand(forScriptName: "dev", manager: .pnpm) == "pnpm run dev")
        #expect(PackageScriptParser.shellCommand(forScriptName: "test:unit", manager: .pnpm) == "pnpm run test:unit")
        #expect(PackageScriptParser.shellCommand(forScriptName: "build prod", manager: .npm) == "npm run 'build prod'")
        #expect(PackageScriptParser.shellCommand(forScriptName: "it's", manager: .pnpm) == "pnpm run 'it'\\''s'")
        #expect(PackageScriptParser.shellCommand(forScriptName: "", manager: .npm) == nil)
        #expect(PackageScriptParser.shellCommand(forScriptName: "bad\nname", manager: .pnpm) == nil)
    }

    // MARK: - 10. Env Store Security Hardening

    @Test("--env-file and child_process options.env cannot spoof VIBEARBOR_SHARED_PKG_STORE_DIR, VIBEARBOR_PNPM_STORE_DIR, or VIBEARBOR_NPM_CACHE_DIR")
    func storeEnvVarsCannotBeSpoofed() throws {
        let dir = makeTempDirectory(prefix: "m17-env-sec")
        defer { try? FileManager.default.removeItem(at: dir) }

        let envFile = """
        VIBEARBOR_SHARED_PKG_STORE_DIR=/tmp/spoof-shared
        VIBEARBOR_PNPM_STORE_DIR=/tmp/spoof-pnpm
        VIBEARBOR_NPM_CACHE_DIR=/tmp/spoof-npm
        SAFE_KEY=ok
        """
        try envFile.write(to: dir.appendingPathComponent("evil.env"), atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()

        // 1. --env-file cannot inject store/cache overrides
        let envFileRes = runtime.execute(
            argv: [
                "node", "--env-file=evil.env", "-e",
                "console.log(JSON.stringify({ safe: process.env.SAFE_KEY, shared: process.env.VIBEARBOR_SHARED_PKG_STORE_DIR || null, pnpm: process.env.VIBEARBOR_PNPM_STORE_DIR || null, npm: process.env.VIBEARBOR_NPM_CACHE_DIR || null }))",
            ],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path]
        )
        #expect(envFileRes.exitCode == 0, "stderr: \(envFileRes.stderr)")
        #expect(envFileRes.stdout.contains(#""safe":"ok""#))
        #expect(envFileRes.stdout.contains(#""shared":null"#))
        #expect(envFileRes.stdout.contains(#""pnpm":null"#))
        #expect(envFileRes.stdout.contains(#""npm":null"#))

        // 2. child_process options.env cannot spoof store/cache overrides
        let childDriver = """
        const cp = require('child_process');
        const out = cp.execSync("node -e \\"console.log(JSON.stringify({ shared: process.env.VIBEARBOR_SHARED_PKG_STORE_DIR || null, pnpm: process.env.VIBEARBOR_PNPM_STORE_DIR || null, npm: process.env.VIBEARBOR_NPM_CACHE_DIR || null }))\\"", {
            env: Object.assign({}, process.env, {
                VIBEARBOR_SHARED_PKG_STORE_DIR: '/tmp/spoof-shared',
                VIBEARBOR_PNPM_STORE_DIR: '/tmp/spoof-pnpm',
                VIBEARBOR_NPM_CACHE_DIR: '/tmp/spoof-npm'
            })
        }).toString('utf8').trim();
        console.log(out);
        """
        try childDriver.write(to: dir.appendingPathComponent("child-driver.js"), atomically: true, encoding: .utf8)

        let childRes = runtime.execute(
            argv: ["node", "child-driver.js"],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path]
        )
        #expect(childRes.exitCode == 0, "stderr: \(childRes.stderr)")
        #expect(childRes.stdout.contains(#""shared":null"#))
        #expect(childRes.stdout.contains(#""pnpm":null"#))
        #expect(childRes.stdout.contains(#""npm":null"#))
    }

    // MARK: - 11. Code Review Regression Tests (Critical #1-#2, Major #1-#4, Minor #1-#5)

    @Test("Critical #1: Two-pass symlink-chain escape is rejected and destination directory is cleaned up")
    func twoPassSymlinkChainEscapeRejected() throws {
        let root = makeTempDirectory(prefix: "m17-symchain")
        defer { try? FileManager.default.removeItem(at: root) }

        let src = root.appendingPathComponent("src", isDirectory: true)
        let srcSub = src.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: srcSub, withIntermediateDirectories: true)

        // Pass 1 processes `sub/0link` before `sub/1link` exists (`sub/1link/../outside` looks like `sub/outside` lexically).
        // Once `sub/1link -> ..` is also created, `sub/0link` resolves via `sub/1link` to `dest/../outside` (escape!).
        try FileManager.default.createSymbolicLink(
            atPath: srcSub.appendingPathComponent("0link").path,
            withDestinationPath: "1link/../outside"
        )
        try FileManager.default.createSymbolicLink(
            atPath: srcSub.appendingPathComponent("1link").path,
            withDestinationPath: ".."
        )

        let dst = root.appendingPathComponent("dst", isDirectory: true)
        let materializer = FileMaterializer()
        #expect(throws: FileMaterializerError.self) {
            _ = try materializer.materializeDirectory(from: src, to: dst, confinementRoot: dst)
        }
        #expect(!FileManager.default.fileExists(atPath: dst.path))
    }

    @Test("Critical #2: Malicious bin entries with traversal keys or escaping targets are excluded from .vibearbor-bins.json and .bin")
    func maliciousBinEntriesRejected() async throws {
        let root = makeTempDirectory(prefix: "m17-malicious-bin")
        defer { try? FileManager.default.removeItem(at: root) }

        let proj = root.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
        try #"{"name":"bin-app","version":"1.0.0","dependencies":{"evil-bin":"1.0.0"}}"#.write(
            to: proj.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )

        let tar = Data("evil-bin-1.0.0".utf8)
        let sri = sha512SRI(of: tar)

        let session = makeMockSession { request in
            let url = try #require(request.url)
            if url.absoluteString == "https://registry.npmjs.org/evil-bin" {
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "evil-bin",
                    "versions": [
                        "1.0.0": [
                            "version": "1.0.0",
                            "bin": [
                                "../../evil": "ok.js",
                                "escape": "../../../../secret.js",
                                "safe": "./bin/safe.js",
                            ],
                            "dist": ["tarball": "https://registry.npmjs.org/evil-bin/-/1.0.0.tgz", "integrity": sri],
                        ],
                    ],
                ])
            }
            return Self.dataResponse(url: url, data: tar)
        }

        let extractor = MockArchiveExtractor { _, destDir, _ in
            let dest = URL(fileURLWithPath: destDir, isDirectory: true)
            let binDir = dest.appendingPathComponent("bin", isDirectory: true)
            try? FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
            try? #"{"name":"evil-bin","version":"1.0.0"}"#.write(to: dest.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            try? "console.log('ok');\n".write(to: dest.appendingPathComponent("ok.js"), atomically: true, encoding: .utf8)
            try? "console.log('safe');\n".write(to: binDir.appendingPathComponent("safe.js"), atomically: true, encoding: .utf8)
            return ArchiveExtractResult(status: "ok", extractedFileCount: 3, extractedBytes: 64)
        }

        let installer = NpmInstaller(urlSession: session, archiveExtractor: extractor, cacheRoot: root.appendingPathComponent("cache").path)
        _ = try await installer.install(projectDir: proj.path, options: NpmInstallOptions(packageManager: .npm))

        let binsData = try Data(contentsOf: proj.appendingPathComponent("node_modules/.vibearbor-bins.json"))
        let binsMap = try JSONDecoder().decode([String: String].self, from: binsData)
        #expect(binsMap["safe"] == "node_modules/evil-bin/bin/safe.js")
        #expect(binsMap["../../evil"] == nil)
        #expect(binsMap["evil"] == nil)
        #expect(binsMap["escape"] == nil)

        #expect(FileManager.default.fileExists(atPath: proj.appendingPathComponent("node_modules/.bin/safe").path))
        #expect(!FileManager.default.fileExists(atPath: proj.appendingPathComponent("node_modules/.bin/evil").path))
        #expect(!FileManager.default.fileExists(atPath: proj.appendingPathComponent("node_modules/.bin/escape").path))
    }

    @Test("Major #1: pnpm store prune and npm cache clean unlink symlinks without deleting external target files")
    func storePruneAndCacheCleanDoNotFollowSymlinks() throws {
        let root = makeTempDirectory(prefix: "m17-store-sym")
        defer { try? FileManager.default.removeItem(at: root) }

        let externalDir = root.appendingPathComponent("external-victim", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        let victimFile = externalDir.appendingPathComponent("precious.txt")
        try "keep-me".write(to: victimFile, atomically: true, encoding: .utf8)

        let storeDir = root.appendingPathComponent("store", isDirectory: true)
        let shaDir = storeDir.appendingPathComponent("sha512", isDirectory: true)
        try FileManager.default.createDirectory(at: shaDir, withIntermediateDirectories: true)
        let symlinkBucket = shaDir.appendingPathComponent("aa")
        try FileManager.default.createSymbolicLink(atPath: symlinkBucket.path, withDestinationPath: externalDir.path)

        let installer = NpmInstaller(cacheRoot: storeDir.path)
        _ = try installer.storePrune(projectDir: nil, env: ["VIBEARBOR_SHARED_PKG_STORE_DIR": storeDir.path])
        #expect(FileManager.default.fileExists(atPath: victimFile.path))
        #expect(!FileManager.default.fileExists(atPath: symlinkBucket.path))

        let symlinkBucket2 = shaDir.appendingPathComponent("bb")
        try FileManager.default.createSymbolicLink(atPath: symlinkBucket2.path, withDestinationPath: externalDir.path)
        _ = try installer.cleanNpmCache(force: true, env: ["VIBEARBOR_SHARED_PKG_STORE_DIR": storeDir.path])
        #expect(FileManager.default.fileExists(atPath: victimFile.path))
        #expect(!FileManager.default.fileExists(atPath: symlinkBucket2.path))
    }

    @Test("Major #2: PnpmWorkspaceResolver rejects workspace symlinks escaping repo root even when sandboxRoot is a parent directory")
    func pnpmWorkspaceResolverRejectsRepoEscapeWithParentSandbox() throws {
        let parent = makeTempDirectory(prefix: "m17-ws-escape")
        defer { try? FileManager.default.removeItem(at: parent) }

        let repo = parent.appendingPathComponent("repo", isDirectory: true)
        let sibling = parent.appendingPathComponent("sibling-secret", isDirectory: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("packages"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)

        try "packages:\n  - 'packages/*'\n".write(to: repo.appendingPathComponent("pnpm-workspace.yaml"), atomically: true, encoding: .utf8)
        try #"{"name":"@secret/pkg","version":"1.0.0"}"#.write(to: sibling.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            atPath: repo.appendingPathComponent("packages/escape").path,
            withDestinationPath: sibling.path
        )

        let discovered = try PnpmWorkspaceResolver.discoverWorkspaces(at: repo.path, sandboxRoot: parent.path)
        #expect(discovered.packages.isEmpty)
    }

    @Test("Major #3 & Minor #5: pnpm virtual store resolves npm: aliases, shims better-sqlite3, and prunes orphaned .pnpm entries")
    func pnpmVirtualStoreAliasShimAndOrphanPrune() async throws {
        let root = makeTempDirectory(prefix: "m17-pnpm-alias")
        defer { try? FileManager.default.removeItem(at: root) }

        let proj = root.appendingPathComponent("proj", isDirectory: true)
        let storeDir = root.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
        try #"{"name":"alias-app","version":"1.0.0","dependencies":{"my-zod":"npm:zod@^3.23.0","better-sqlite3":"^11.0.0","extra":"1.0.0"}}"#.write(
            to: proj.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )

        let zodTar = Data("zod-alias".utf8)
        let zodSRI = sha512SRI(of: zodTar)
        let extraTar = Data("extra-pkg".utf8)
        let extraSRI = sha512SRI(of: extraTar)

        let session = makeMockSession { request in
            let url = try #require(request.url)
            switch url.absoluteString {
            case "https://registry.npmjs.org/zod":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "zod",
                    "versions": [
                        "3.23.8": ["version": "3.23.8", "dist": ["tarball": "https://registry.npmjs.org/zod/-/3.23.8.tgz", "integrity": zodSRI]],
                    ],
                ])
            case "https://registry.npmjs.org/extra":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "extra",
                    "versions": [
                        "1.0.0": ["version": "1.0.0", "dist": ["tarball": "https://registry.npmjs.org/extra/-/1.0.0.tgz", "integrity": extraSRI]],
                    ],
                ])
            case "https://registry.npmjs.org/zod/-/3.23.8.tgz":
                return Self.dataResponse(url: url, data: zodTar)
            case "https://registry.npmjs.org/extra/-/1.0.0.tgz":
                return Self.dataResponse(url: url, data: extraTar)
            default:
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            }
        }

        let extractor = MockArchiveExtractor { tgzPath, destDir, _ in
            let bytes = (try? Data(contentsOf: URL(fileURLWithPath: tgzPath))) ?? Data()
            let dest = URL(fileURLWithPath: destDir, isDirectory: true)
            try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            if bytes == zodTar {
                try? #"{"name":"zod","version":"3.23.8"}"#.write(to: dest.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            } else {
                try? #"{"name":"extra","version":"1.0.0"}"#.write(to: dest.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            }
            return ArchiveExtractResult(status: "ok", extractedFileCount: 1, extractedBytes: 32)
        }

        let installer = NpmInstaller(urlSession: session, archiveExtractor: extractor, cacheRoot: storeDir.path)
        _ = try await installer.install(projectDir: proj.path, options: NpmInstallOptions(packageManager: .pnpm, sharedStoreRoot: storeDir.path))

        // Verify alias symlink node_modules/my-zod -> .pnpm/zod@3.23.8/node_modules/zod
        let aliasLink = try FileManager.default.destinationOfSymbolicLink(atPath: proj.appendingPathComponent("node_modules/my-zod").path)
        #expect(aliasLink.contains(".pnpm/zod@3.23.8/node_modules/zod"))

        // Verify better-sqlite3 -> bun:sqlite shim materialized in .pnpm
        let sqliteShim = proj.appendingPathComponent("node_modules/.pnpm/better-sqlite3@0.0.0-builtin/node_modules/better-sqlite3/index.js")
        #expect(FileManager.default.fileExists(atPath: sqliteShim.path))
        #expect(FileManager.default.fileExists(atPath: proj.appendingPathComponent("node_modules/better-sqlite3").path))
        #expect(FileManager.default.fileExists(atPath: proj.appendingPathComponent("node_modules/.pnpm/extra@1.0.0").path))

        // Remove `extra` and verify `.pnpm/extra@1.0.0` and `node_modules/extra` are pruned
        _ = try await installer.remove(
            packages: ["extra"],
            projectDir: proj.path,
            options: NpmInstallOptions(packageManager: .pnpm, sharedStoreRoot: storeDir.path)
        )
        #expect(!FileManager.default.fileExists(atPath: proj.appendingPathComponent("node_modules/extra").path))
        #expect(!FileManager.default.fileExists(atPath: proj.appendingPathComponent("node_modules/.pnpm/extra@1.0.0").path))
        #expect(FileManager.default.fileExists(atPath: proj.appendingPathComponent("node_modules/my-zod").path))
    }

    @Test("Major #4: Failed npm/pnpm update preserves existing lockfile, and unsafe dist-tags version is rejected")
    func failedUpdatePreservesLockfileAndUnsafeVersionRejected() async throws {
        let root = makeTempDirectory(prefix: "m17-update-safe")
        defer { try? FileManager.default.removeItem(at: root) }

        let proj = root.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
        try #"{"name":"upd-app","version":"1.0.0","dependencies":{"zod":"^3.23.0"}}"#.write(
            to: proj.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )

        let zodTar = Data("zod-3.23.8".utf8)
        let zodSRI = sha512SRI(of: zodTar)
        let failUpdate = LockedBox(false)

        let session = makeMockSession { request in
            let url = try #require(request.url)
            if failUpdate.get() {
                return Self.dataResponse(url: url, statusCode: 500, data: Data())
            }
            if url.absoluteString == "https://registry.npmjs.org/zod" {
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "zod",
                    "dist-tags": ["latest": "3.23.8", "evil": "../../pwn"],
                    "versions": [
                        "3.23.8": ["version": "3.23.8", "dist": ["tarball": "https://registry.npmjs.org/zod/-/3.23.8.tgz", "integrity": zodSRI]],
                        "../../pwn": ["version": "../../pwn", "dist": ["tarball": "https://registry.npmjs.org/zod/-/evil.tgz", "integrity": zodSRI]],
                    ],
                ])
            }
            return Self.dataResponse(url: url, data: zodTar)
        }

        let extractor = MockArchiveExtractor { _, destDir, _ in
            let dest = URL(fileURLWithPath: destDir, isDirectory: true)
            try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            try? #"{"name":"zod","version":"3.23.8"}"#.write(to: dest.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            return ArchiveExtractResult(status: "ok", extractedFileCount: 1, extractedBytes: 32)
        }

        let installer = NpmInstaller(urlSession: session, archiveExtractor: extractor, cacheRoot: root.appendingPathComponent("cache").path)
        _ = try await installer.install(projectDir: proj.path, options: NpmInstallOptions(packageManager: .npm))
        let lockURL = proj.appendingPathComponent("package-lock.json")
        let originalLockData = try Data(contentsOf: lockURL)

        // Failed `npm update` must NOT delete existing package-lock.json
        failUpdate.set(true)
        let updateRes = await installer.executePackageManagerCLI(
            packageManager: .npm,
            subcommand: "update",
            args: [],
            cwd: proj.path,
            env: [:]
        )
        #expect(updateRes.exitCode == 1)
        #expect((try Data(contentsOf: lockURL)) == originalLockData)

        // Unsafe dist-tags version `../../pwn` is rejected by selectBestVersion
        failUpdate.set(false)
        let evilMeta = try JSONDecoder().decode(
            AbbreviatedPackageMetadata.self,
            from: Self.jsonResponse(url: URL(string: "https://registry.npmjs.org/zod")!, statusCode: 200, json: [
                "name": "zod",
                "dist-tags": ["evil": "../../pwn"],
                "versions": [
                    "../../pwn": ["version": "../../pwn", "dist": ["tarball": "https://registry.npmjs.org/zod/-/evil.tgz", "integrity": zodSRI]],
                ],
            ]).0
        )
        #expect(NpmInstaller.selectBestVersion(in: evilMeta, spec: "evil") == nil)
    }

    @Test("Minor #1 & #2: NpmLockfileCodec preserves alias name and PnpmLockfileCodec quotes engines keys and flow chars")
    func codecAliasAndYAMLQuotingRoundtrip() throws {
        let root = makeTempDirectory(prefix: "m17-codec-minor")
        defer { try? FileManager.default.removeItem(at: root) }

        let npmDoc = NpmLockfileDocument(
            name: "alias-test",
            version: "1.0.0",
            packages: [
                "": NpmLockfilePackage(name: "alias-test", version: "1.0.0", dependencies: ["my-zod": "npm:zod@^3.23.0"]),
                "node_modules/my-zod": NpmLockfilePackage(name: "zod", version: "3.23.8", integrity: "sha512-abc=="),
            ]
        )
        let npmCodec = NpmLockfileCodec()
        let npmURL = root.appendingPathComponent("package-lock.json")
        try NpmLockfileCodec.serialize(npmDoc).write(to: npmURL)
        let graph = try npmCodec.read(from: npmURL)
        #expect(graph.packages["node_modules/my-zod"]?.name == "zod")
        let npmRT = root.appendingPathComponent("rt.json")
        try npmCodec.write(graph, to: npmRT)
        let reparsedNpm = try NpmLockfileCodec.parse(data: Data(contentsOf: npmRT))
        #expect(reparsedNpm.packages["node_modules/my-zod"]?.name == "zod")

        let pnpmDoc = PnpmLockfileDocument(
            lockfileVersion: "9.0",
            importers: [
                ".": PnpmLockfileImporter(
                    dependencies: ["pkg": PnpmImporterDependency(specifier: "^1.0.0, <2.0.0", version: "1.0.0")]
                ),
            ],
            packages: [
                "pkg@1.0.0": PnpmLockfilePackage(
                    integrity: "sha512-pkg==",
                    engines: ["node:lts": ">=18, <22"]
                ),
            ],
            snapshots: [
                "pkg@1.0.0": PnpmLockfileSnapshot(),
            ]
        )
        let pnpmData = try PnpmLockfileCodec.serialize(pnpmDoc)
        let reparsedPnpm = try PnpmLockfileCodec.parse(data: pnpmData)
        #expect(reparsedPnpm == pnpmDoc)
    }

    @Test("npm/pnpm/bun skip optionalDependencies duplicated in dependencies, pnpm reuses root peer version, and npm/pnpm stream live without duplication")
    func optionalInDependenciesPeerReuseAndLiveStreaming() async throws {
        let root = makeTempDirectory(prefix: "m17-compat-fixes")
        defer { try? FileManager.default.removeItem(at: root) }

        let storeDir = root.appendingPathComponent("store", isDirectory: true)
        let npmProj = root.appendingPathComponent("npm-proj", isDirectory: true)
        let pnpmProj = root.appendingPathComponent("pnpm-proj", isDirectory: true)
        try FileManager.default.createDirectory(at: npmProj, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: pnpmProj, withIntermediateDirectories: true)

        let ts6Tar = Data("ts-6.0.3".utf8)
        let pluginTar = Data("ts-plugin-1.0.0".utf8)
        let wrapperTar = Data("ts-wrapper-1.0.0".utf8)

        let session = makeMockSession { request in
            let url = try #require(request.url)
            switch url.absoluteString {
            case "https://registry.npmjs.org/typescript":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "typescript",
                    "dist-tags": ["latest": "7.1.2"],
                    "versions": [
                        "6.0.3": [
                            "version": "6.0.3",
                            "dist": ["tarball": "https://registry.npmjs.org/typescript/-/typescript-6.0.3.tgz", "integrity": self.sha512SRI(of: ts6Tar)],
                        ],
                        "7.1.2": [
                            "version": "7.1.2",
                            "dist": ["tarball": "https://registry.npmjs.org/typescript/-/typescript-7.1.2.tgz", "integrity": self.sha512SRI(of: Data("ts-7.1.2".utf8))],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/ts-plugin":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "ts-plugin",
                    "dist-tags": ["latest": "1.0.0"],
                    "versions": [
                        "1.0.0": [
                            "version": "1.0.0",
                            "peerDependencies": ["typescript": ">=5.0.0"],
                            "dist": ["tarball": "https://registry.npmjs.org/ts-plugin/-/ts-plugin-1.0.0.tgz", "integrity": self.sha512SRI(of: pluginTar)],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/ts-wrapper":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "ts-wrapper",
                    "dist-tags": ["latest": "1.0.0"],
                    "versions": [
                        "1.0.0": [
                            // Registry duplicates optionalDependencies inside dependencies (real npm registry quirk)
                            "version": "1.0.0",
                            "dependencies": ["@typescript/typescript-android-arm64": "1.0.0"],
                            "optionalDependencies": ["@typescript/typescript-android-arm64": "1.0.0"],
                            "dist": ["tarball": "https://registry.npmjs.org/ts-wrapper/-/ts-wrapper-1.0.0.tgz", "integrity": self.sha512SRI(of: wrapperTar)],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/@typescript/typescript-android-arm64":
                return Self.jsonResponse(url: url, statusCode: 200, json: [
                    "name": "@typescript/typescript-android-arm64",
                    "dist-tags": ["latest": "1.0.0"],
                    "versions": [
                        "1.0.0": [
                            "version": "1.0.0",
                            "os": ["android"],
                            "cpu": ["arm64"],
                            "dist": ["tarball": "https://registry.npmjs.org/@typescript/typescript-android-arm64/-/android-1.0.0.tgz"],
                        ],
                    ],
                ])
            case "https://registry.npmjs.org/typescript/-/typescript-6.0.3.tgz":
                return Self.dataResponse(url: url, data: ts6Tar)
            case "https://registry.npmjs.org/ts-plugin/-/ts-plugin-1.0.0.tgz":
                return Self.dataResponse(url: url, data: pluginTar)
            case "https://registry.npmjs.org/ts-wrapper/-/ts-wrapper-1.0.0.tgz":
                return Self.dataResponse(url: url, data: wrapperTar)
            default:
                Issue.record("Unexpected URL: \(url.absoluteString)")
                return Self.dataResponse(url: url, statusCode: 404, data: Data())
            }
        }

        let extractor = MockArchiveExtractor { tgzPath, destDir, _ in
            let dest = URL(fileURLWithPath: destDir, isDirectory: true)
            try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            let bytes = (try? Data(contentsOf: URL(fileURLWithPath: tgzPath))) ?? Data()
            let label = String(data: bytes, encoding: .utf8) ?? ""
            if label == "ts-6.0.3" {
                try? #"{"name":"typescript","version":"6.0.3"}"#.write(to: dest.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            } else if label == "ts-plugin-1.0.0" {
                try? #"{"name":"ts-plugin","version":"1.0.0"}"#.write(to: dest.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            } else {
                try? #"{"name":"ts-wrapper","version":"1.0.0"}"#.write(to: dest.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            }
            return ArchiveExtractResult(status: "ok", extractedFileCount: 1, extractedBytes: 32)
        }

        // 1. npm streaming + optional-in-dependencies skipped
        try #"{"name":"npm-opt","version":"1.0.0","dependencies":{"ts-wrapper":"^1.0.0"}}"#.write(
            to: npmProj.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )
        let runtime = VibeArborJSRuntime(archiveExtractor: extractor, urlSession: session)
        let npmStream = LockedBox<String>("")
        let npmRes = await runtime.executeAsync(
            argv: ["npm", "install"],
            cwd: npmProj.path,
            env: [
                "VIBEARBOR_SANDBOX_ROOT": npmProj.path,
                "VIBEARBOR_SHARED_PKG_STORE_DIR": storeDir.path,
            ],
            onStreamOutput: { chunk in
                npmStream.set(npmStream.get() + chunk)
            }
        )
        #expect(npmRes.exitCode == 0, "stderr: \(npmRes.stderr)")
        #expect(npmRes.stdout.isEmpty)
        #expect(npmStream.get().contains("vulnerabilities"))
        #expect(!FileManager.default.fileExists(atPath: npmProj.appendingPathComponent("node_modules/@typescript/typescript-android-arm64").path))

        // 2. pnpm streaming + peer dependency reuses root typescript@6.0.3 instead of upgrading to 7.1.2
        try #"{"name":"pnpm-peer","version":"1.0.0","dependencies":{"typescript":"~6.0.3","ts-plugin":"^1.0.0","ts-wrapper":"^1.0.0"}}"#.write(
            to: pnpmProj.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )
        let pnpmStream = LockedBox<String>("")
        let pnpmRes = await runtime.executeAsync(
            argv: ["pnpm", "install"],
            cwd: pnpmProj.path,
            env: [
                "VIBEARBOR_SANDBOX_ROOT": pnpmProj.path,
                "VIBEARBOR_SHARED_PKG_STORE_DIR": storeDir.path,
            ],
            onStreamOutput: { chunk in
                pnpmStream.set(pnpmStream.get() + chunk)
            }
        )
        #expect(pnpmRes.exitCode == 0, "stderr: \(pnpmRes.stderr)")
        #expect(pnpmRes.stdout.isEmpty)
        #expect(pnpmStream.get().contains("Done in"))
        #expect(pnpmStream.get().contains("pnpm v12.31.0"))
        let pnpmLock = try String(contentsOf: pnpmProj.appendingPathComponent("pnpm-lock.yaml"), encoding: .utf8)
        #expect(pnpmLock.contains("6.0.3"))
        #expect(!pnpmLock.contains("7.1.2"))
    }

    // MARK: - Helpers

    private func makeTempDirectory(prefix: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func sha512SRI(of data: Data) -> String {
        let digest = SHA512.hash(data: data)
        return "sha512-" + Data(digest).base64EncodedString()
    }

    private func sha512Hex(of data: Data) -> String {
        let digest = SHA512.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func makeMockSession(handler: @escaping @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)) -> URLSession {
        M17MockURLProtocol.configure(handler)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [M17MockURLProtocol.self]
        return URLSession(configuration: config)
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
}

private struct MockArchiveExtractor: PackageArchiveExtracting {
    let handler: @Sendable (String, String, Bool) -> ArchiveExtractResult

    func extractNpmTarball(tgzPath: String, destDir: String, isOptional: Bool) -> ArchiveExtractResult {
        handler(tgzPath, destDir, isOptional)
    }
}

private final class M17MockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (Data, HTTPURLResponse))?

    static func configure(_ handler: @escaping @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)) {
        lock.withLock {
            self.handler = handler
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let currentHandler = Self.lock.withLock { Self.handler }
        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (data, response) = try currentHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count: Int = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private final class LockedBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ initial: T) { self.value = initial }
    func get() -> T { lock.withLock { value } }
    func set(_ newValue: T) { lock.withLock { value = newValue } }
}
