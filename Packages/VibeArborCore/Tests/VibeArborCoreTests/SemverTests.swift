import Foundation
import Testing
@testable import VibeArborCore

@Suite("Semver Parser & Range Matcher")
struct SemverTests {
    @Test("Parses versions, prereleases, build metadata, and SemVer ordering")
    func versionParsingAndOrdering() throws {
        let v1 = try #require(SemverVersion.parse("1.2.3"))
        #expect(v1.major == 1)
        #expect(v1.minor == 2)
        #expect(v1.patch == 3)
        #expect(v1.isPrerelease == false)

        let vPrefixed = try #require(SemverVersion.parse("v1.2.3"))
        #expect(vPrefixed == v1)

        let vWithBuild = try #require(SemverVersion.parse("1.2.3+build.45"))
        #expect(vWithBuild == v1)

        let alpha1 = try #require(SemverVersion.parse("1.0.0-alpha.1"))
        let alphaBeta = try #require(SemverVersion.parse("1.0.0-alpha.beta"))
        let beta = try #require(SemverVersion.parse("1.0.0-beta"))
        let rc1 = try #require(SemverVersion.parse("1.0.0-rc.1"))
        let release = try #require(SemverVersion.parse("1.0.0"))

        #expect(alpha1 < alphaBeta)
        #expect(alphaBeta < beta)
        #expect(beta < rc1)
        #expect(rc1 < release)

        let numericPre = try #require(SemverVersion.parse("1.0.0-1"))
        let alphaPre = try #require(SemverVersion.parse("1.0.0-alpha"))
        #expect(numericPre < alphaPre)

        #expect(SemverVersion.parse("01.2.3") == nil)
        #expect(SemverVersion.parse("1.2") == nil)
        #expect(SemverVersion.parse("") == nil)
    }

    @Test("Caret ranges handle major > 0, 0.x.y, and 0.0.x rules")
    func caretRanges() {
        #expect(SemverRange.satisfies("1.2.3", range: "^1.2.3") == true)
        #expect(SemverRange.satisfies("1.9.9", range: "^1.2.3") == true)
        #expect(SemverRange.satisfies("2.0.0", range: "^1.2.3") == false)
        #expect(SemverRange.satisfies("2.0.0-alpha.1", range: "^1.2.3") == false)
        #expect(SemverRange.satisfies("1.2.2", range: "^1.2.3") == false)

        // 0.x.y
        #expect(SemverRange.satisfies("0.2.3", range: "^0.2.3") == true)
        #expect(SemverRange.satisfies("0.2.9", range: "^0.2.3") == true)
        #expect(SemverRange.satisfies("0.3.0", range: "^0.2.3") == false)
        #expect(SemverRange.satisfies("0.2.2", range: "^0.2.3") == false)

        // 0.0.x
        #expect(SemverRange.satisfies("0.0.3", range: "^0.0.3") == true)
        #expect(SemverRange.satisfies("0.0.4", range: "^0.0.3") == false)
        #expect(SemverRange.satisfies("0.0.2", range: "^0.0.3") == false)

        // Partial caret
        #expect(SemverRange.satisfies("0.5.1", range: "^0.x") == true)
        #expect(SemverRange.satisfies("1.0.0", range: "^0.x") == false)
        #expect(SemverRange.satisfies("0.0.9", range: "^0.0.x") == true)
        #expect(SemverRange.satisfies("0.1.0", range: "^0.0.x") == false)
    }

    @Test("Tilde, comparator, x-range, space-AND, OR, and hyphen ranges")
    func tildeComparatorOrAndHyphenRanges() {
        // Tilde
        #expect(SemverRange.satisfies("1.2.3", range: "~1.2.3") == true)
        #expect(SemverRange.satisfies("1.2.9", range: "~1.2.3") == true)
        #expect(SemverRange.satisfies("1.3.0", range: "~1.2.3") == false)
        #expect(SemverRange.satisfies("1.2.0", range: "~1.2") == true)
        #expect(SemverRange.satisfies("1.3.0", range: "~1.2") == false)
        #expect(SemverRange.satisfies("1.9.0", range: "~1") == true)
        #expect(SemverRange.satisfies("2.0.0", range: "~1") == false)

        // Comparators & space-AND
        #expect(SemverRange.satisfies("1.5.0", range: ">=1.2.0 <2.0.0") == true)
        #expect(SemverRange.satisfies("2.0.0", range: ">=1.2.0 <2.0.0") == false)
        #expect(SemverRange.satisfies("1.2.3", range: ">= 1.2.3 <= 1.2.5") == true)
        #expect(SemverRange.satisfies("1.2.6", range: ">= 1.2.3 <= 1.2.5") == false)
        #expect(SemverRange.satisfies("2.0.0", range: ">1") == true)
        #expect(SemverRange.satisfies("1.9.9", range: ">1") == false)
        #expect(SemverRange.satisfies("1.2.3", range: "=1.2.3") == true)

        // OR union
        #expect(SemverRange.satisfies("1.0.5", range: "^1.0.0 || ^2.1.0") == true)
        #expect(SemverRange.satisfies("2.2.0", range: "^1.0.0 || ^2.1.0") == true)
        #expect(SemverRange.satisfies("2.0.9", range: "^1.0.0 || ^2.1.0") == false)

        // Empty || branches must never evaluate as `*`
        #expect(SemverRange.parse("^1.0.0 || ") == nil)
        #expect(SemverRange.parse(" || ^1.0.0") == nil)
        #expect(SemverRange.parse("||") == nil)
        #expect(SemverRange.satisfies("2.0.0", range: "^1.0.0 || ") == false)
        #expect(SemverRange.satisfies("2.0.0", range: " || ^1.0.0") == false)
        #expect(SemverRange.satisfies("2.0.0", range: "^1.0.0 || || ^3.0.0") == false)
        #expect(SemverRange.parse("") == .any)

        // Hyphen ranges
        #expect(SemverRange.satisfies("1.2.3", range: "1.2.3 - 2.3.4") == true)
        #expect(SemverRange.satisfies("2.3.4", range: "1.2.3 - 2.3.4") == true)
        #expect(SemverRange.satisfies("2.3.5", range: "1.2.3 - 2.3.4") == false)
        #expect(SemverRange.satisfies("1.2.2", range: "1.2.3 - 2.3.4") == false)
        #expect(SemverRange.satisfies("2.3.9", range: "1.2 - 2.3") == true)
        #expect(SemverRange.satisfies("2.4.0", range: "1.2 - 2.3") == false)

        // X-ranges & wildcards
        #expect(SemverRange.satisfies("1.4.2", range: "1.x") == true)
        #expect(SemverRange.satisfies("2.0.0", range: "1.x") == false)
        #expect(SemverRange.satisfies("1.2.9", range: "1.2.X") == true)
        #expect(SemverRange.satisfies("3.0.0", range: "*") == true)
        #expect(SemverRange.satisfies("3.0.0-alpha.1", range: "*") == false)
    }

    @Test("Prerelease matching and bestMatch selection")
    func prereleaseAndBestMatch() {
        // Prereleases are excluded unless range shares same major.minor.patch tuple with a prerelease comparator.
        #expect(SemverRange.satisfies("1.2.3-beta.1", range: "^1.2.3-alpha.1") == true)
        #expect(SemverRange.satisfies("1.2.4-alpha.1", range: "^1.2.3-alpha.1") == false)
        #expect(SemverRange.satisfies("1.2.4", range: "^1.2.3-alpha.1") == true)

        let versions = ["1.0.0", "1.2.0", "1.3.0-alpha.1", "1.2.5", "2.0.0"]
        #expect(SemverRange.bestMatch(in: versions, matching: "^1.0.0") == "1.2.5")

        let onlyPre = ["1.2.3-alpha.1", "1.2.3-beta.2", "1.2.3-rc.1"]
        #expect(SemverRange.bestMatch(in: onlyPre, matching: ">=1.2.3-alpha.1 <2.0.0") == "1.2.3-rc.1")

        let preAndStable = ["1.2.3-alpha.1", "1.2.3-rc.1", "1.2.3", "1.2.4-alpha.1"]
        #expect(SemverRange.bestMatch(in: preAndStable, matching: "^1.2.3-alpha.1") == "1.2.3")
    }

    @Test("Parses npm: aliases and workspace: protocol specifiers")
    func npmAliasesAndWorkspaceSpecifiers() {
        let alias = SemverDependencySpec.parse("npm:wrap-ansi@^7.0.0")
        if case let .npmAlias(packageName, range) = alias {
            #expect(packageName == "wrap-ansi")
            #expect(range.satisfies("7.0.2") == true)
            #expect(range.satisfies("8.0.0") == false)
        } else {
            Issue.record("Expected npmAlias")
        }

        let scopedAlias = SemverDependencySpec.parse("npm:@myorg/pkg@~1.2.0")
        if case let .npmAlias(packageName, range) = scopedAlias {
            #expect(packageName == "@myorg/pkg")
            #expect(range.satisfies("1.2.4") == true)
            #expect(range.satisfies("1.3.0") == false)
        } else {
            Issue.record("Expected scoped npmAlias")
        }

        let wsAny = SemverDependencySpec.parse("workspace:*")
        let wsCaret = SemverDependencySpec.parse("workspace:^")
        let wsTilde = SemverDependencySpec.parse("workspace:~")
        let wsExplicit = SemverDependencySpec.parse("workspace:^2.0.0")

        let v123 = SemverVersion.parse("1.2.3")
        let v210 = SemverVersion.parse("2.1.0")
        if case let .workspace(spec) = wsAny { #expect(spec.matches(workspaceVersion: v123) == true) } else { Issue.record("Expected workspace:*") }
        if case let .workspace(spec) = wsCaret {
            #expect(spec.matches(workspaceVersion: v123) == true)
            #expect(spec.resolvedRange(forWorkspaceVersion: v123).satisfies("1.9.0") == true)
            #expect(spec.resolvedRange(forWorkspaceVersion: v123).satisfies("2.0.0") == false)
        } else {
            Issue.record("Expected workspace:^")
        }
        if case let .workspace(spec) = wsTilde {
            #expect(spec.matches(workspaceVersion: v123) == true)
            #expect(spec.resolvedRange(forWorkspaceVersion: v123).satisfies("1.2.9") == true)
            #expect(spec.resolvedRange(forWorkspaceVersion: v123).satisfies("1.3.0") == false)
        } else {
            Issue.record("Expected workspace:~")
        }
        if case let .workspace(spec) = wsExplicit {
            #expect(spec.matches(workspaceVersion: v210) == true)
            #expect(spec.matches(workspaceVersion: v123) == false)
        } else {
            Issue.record("Expected workspace:^2.0.0")
        }
    }

    @Test("Handles dist-tag branches inside || unions while preserving single dist-tags and empty-branch rejection")
    func distTagUnions() {
        #expect(SemverRange.satisfies("3.5.0", range: ">=3.0.0 || insiders") == true)
        #expect(SemverRange.satisfies("2.9.0", range: ">=3.0.0 || insiders") == false)
        #expect(SemverRange.satisfies("3.5.0", range: "insiders || >=3.0.0") == true)
        #expect(SemverRange.satisfies("3.1.0", range: "^3.0.0 || ^4.0.0-alpha.0 || insiders") == true)
        #expect(SemverRange.satisfies("4.0.0-alpha.2", range: "^3.0.0 || ^4.0.0-alpha.0 || insiders") == true)
        #expect(SemverRange.satisfies("5.0.0", range: "^3.0.0 || ^4.0.0-alpha.0 || insiders") == false)

        // Single dist-tag must remain nil in SemverRange.parse and parse as .distTag in SemverDependencySpec
        #expect(SemverRange.parse("insiders") == nil)
        #expect(SemverDependencySpec.parse("insiders") == .distTag("insiders"))

        // Pure dist-tag union has no comparator sets so SemverRange.parse returns nil
        #expect(SemverRange.parse("foo || bar") == nil)

        // Empty or malformed || branches must still return nil
        #expect(SemverRange.parse("^1.0.0 || ") == nil)
        #expect(SemverRange.parse(" || ^1.0.0") == nil)
        #expect(SemverRange.parse("||") == nil)
        #expect(SemverRange.parse("^1.0.0 || || ^3.0.0") == nil)
        #expect(SemverRange.parse(">=3.0.0 || >=") == nil)
    }

    @Test("selectBestVersion validates || dist-tag unions and honors pinned prerelease dist-tags")
    func selectBestVersionDistTagUnions() throws {
        let registryJSON = """
        {
          "name": "demo-pkg",
          "dist-tags": {
            "latest": "3.2.0",
            "insiders": "4.0.0-insiders.1"
          },
          "versions": {
            "3.2.0": { "version": "3.2.0" },
            "4.0.0-insiders.1": { "version": "4.0.0-insiders.1" }
          }
        }
        """
        let metadata = try JSONDecoder().decode(AbbreviatedPackageMetadata.self, from: Data(registryJSON.utf8))
        let pinnedInsiders = try #require(SemverVersion.parse("4.0.0-insiders.1"))

        // Malformed union must be rejected even though `latest` is a valid dist-tag.
        #expect(NpmInstaller.selectBestVersion(in: metadata, spec: ">= || latest") == nil)
        #expect(NpmInstaller.selectBestVersion(in: metadata, spec: " || latest") == nil)

        // Unpinned `>=3.0.0 || insiders` prefers the stable semver match.
        #expect(NpmInstaller.selectBestVersion(in: metadata, spec: ">=3.0.0 || insiders")?.version == "3.2.0")

        // Pinned prerelease matching the `insiders` dist-tag target is preferred over unpinned semver match.
        let selectedPinned = NpmInstaller.selectBestVersion(
            in: metadata,
            spec: ">=3.0.0 || insiders",
            pinnedVersions: [pinnedInsiders]
        )
        #expect(selectedPinned?.version == "4.0.0-insiders.1")

        // Unsatisfied semver range falls back to dist-tag branch; pinned target also works there.
        #expect(NpmInstaller.selectBestVersion(in: metadata, spec: ">=99.0.0 || latest")?.version == "3.2.0")
        #expect(
            NpmInstaller.selectBestVersion(
                in: metadata,
                spec: "canary || insiders",
                pinnedVersions: [pinnedInsiders]
            )?.version == "4.0.0-insiders.1"
        )
    }
}
