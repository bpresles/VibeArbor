import Foundation
import Observation
import VibeArborContracts
import WebKit

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Errors raised by `BrowserURLPolicy` and `BrowserBridge`.
public enum BrowserBridgeError: Error, LocalizedError, Sendable, Equatable {
    case disallowedScheme(String)
    case invalidURL(String)
    case paneNotFound(UUID)
    case forbiddenEvaluation(String)
    case webViewUnavailable(UUID)
    case evaluationFailed(String)
    case snapshotFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .disallowedScheme(scheme):
            return "Disallowed URL scheme '\(scheme)'. Only http, https, and about:blank are permitted."
        case let .invalidURL(raw):
            return "Invalid browser URL '\(raw)'."
        case let .paneNotFound(paneID):
            return "Browser pane '\(paneID.uuidString)' was not found in the active workspace."
        case let .forbiddenEvaluation(reason):
            return "Automated JavaScript evaluation blocked: \(reason)"
        case let .webViewUnavailable(paneID):
            return "Browser pane '\(paneID.uuidString)' does not have an active mounted WKWebView."
        case let .evaluationFailed(message):
            return "JavaScript evaluation failed: \(message)"
        case let .snapshotFailed(message):
            return "Screenshot capture failed: \(message)"
        }
    }
}

/// Strict URL and automated JavaScript evaluation security policy for embedded browser panes.
public enum BrowserURLPolicy: Sendable {
    private static let allowedSchemes: Set<String> = ["http", "https"]
    private static let explicitlyDisallowedSchemes: Set<String> = [
        "file",
        "chrome",
        "data",
        "javascript",
        "blob",
        "ftp",
        "vbscript",
        "ws",
        "wss",
        "mailto",
        "tel",
        "sms",
        "view-source",
        "itms-services",
    ]

    /// Validates and normalizes user or CLI-provided URLs.
    /// Allows `http://`, `https://`, and `about:blank`; auto-upgrades bare host/port inputs to `http://`;
    /// strictly rejects `file://`, `chrome://`, `data:`, `javascript:`, `blob:`, `ftp:`, and `about:srcdoc`.
    public static func validateAndNormalize(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw BrowserBridgeError.invalidURL(raw)
        }
        guard !trimmed.contains(where: \.isWhitespace) else {
            throw BrowserBridgeError.invalidURL(raw)
        }
        guard !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw BrowserBridgeError.invalidURL(raw)
        }

        let normalizedString: String

        if trimmed.hasPrefix("[") {
            // Bare IPv6 host such as `[::1]:3000`.
            normalizedString = "http://\(trimmed)"
        } else if let colonIndex = firstColonBeforeDelimiter(in: trimmed) {
            let prefix = String(trimmed[..<colonIndex])
            let afterColon = String(trimmed[trimmed.index(after: colonIndex)...])
            let lowerPrefix = prefix.lowercased()

            if lowerPrefix == "about" {
                if trimmed.lowercased() == "about:blank", let blankURL = URL(string: "about:blank") {
                    return blankURL
                }
                throw BrowserBridgeError.disallowedScheme("about")
            }

            if afterColon.hasPrefix("//") {
                guard allowedSchemes.contains(lowerPrefix) else {
                    throw BrowserBridgeError.disallowedScheme(lowerPrefix)
                }
                normalizedString = trimmed
            } else if explicitlyDisallowedSchemes.contains(lowerPrefix) {
                throw BrowserBridgeError.disallowedScheme(lowerPrefix)
            } else if isValidPortSuffix(afterColon) && isValidBareHostPrefix(prefix) {
                normalizedString = "http://\(trimmed)"
            } else if isNumericPortSuffix(afterColon) && isValidBareHostPrefix(prefix) {
                throw BrowserBridgeError.invalidURL(raw)
            } else if isRFC3986SchemeName(prefix) {
                throw BrowserBridgeError.disallowedScheme(lowerPrefix)
            } else {
                throw BrowserBridgeError.invalidURL(raw)
            }
        } else {
            let hostEnd = trimmed.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? trimmed.endIndex
            let bareHost = String(trimmed[..<hostEnd])
            guard isValidBareHostWithoutScheme(bareHost) else {
                throw BrowserBridgeError.invalidURL(raw)
            }
            normalizedString = "http://\(trimmed)"
        }

        guard Self.hasValidOptionalPortInAuthority(normalizedString) else {
            throw BrowserBridgeError.invalidURL(raw)
        }

        guard let url = URL(string: normalizedString) else {
            throw BrowserBridgeError.invalidURL(raw)
        }
        guard let scheme = url.scheme?.lowercased() else {
            throw BrowserBridgeError.invalidURL(raw)
        }
        guard allowedSchemes.contains(scheme) else {
            throw BrowserBridgeError.disallowedScheme(scheme)
        }
        if let port = url.port, !(1...65535).contains(port) {
            throw BrowserBridgeError.invalidURL(raw)
        }
        guard let host = url.host, !host.isEmpty, isValidURLHost(host) else {
            throw BrowserBridgeError.invalidURL(raw)
        }
        return url
    }

    /// Normalizes a raw link captured from terminal output (explicit `http://` or `https://` only),
    /// stripping trailing sentence punctuation and unbalanced closing delimiters before policy validation.
    public static func normalizeTerminalLinkURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else {
            return nil
        }

        var cleaned = trimmed
        let trailingPunctuation: Set<Character> = [".", ",", ";", ":", "!", "?"]
        let delimiterPairs: [Character: Character] = [")": "(", "]": "[", ">": "<"]

        while let last = cleaned.last {
            if trailingPunctuation.contains(last) {
                cleaned.removeLast()
            } else if let opening = delimiterPairs[last] {
                let openCount = cleaned.filter { $0 == opening }.count
                let closeCount = cleaned.filter { $0 == last }.count
                if closeCount > openCount {
                    cleaned.removeLast()
                } else {
                    break
                }
            } else {
                break
            }
        }

        return try? BrowserURLPolicy.validateAndNormalize(cleaned)
    }

    private static let allowedReadOnlyProperties: Set<String> = [
        "document.title",
        "window.document.title",
        "document.readyState",
        "window.document.readyState",
        "document.URL",
        "window.document.URL",
        "document.referrer",
        "window.document.referrer",
        "document.characterSet",
        "window.document.characterSet",
        "document.contentType",
        "window.document.contentType",
        "document.body.innerText",
        "window.document.body.innerText",
        "document.body.textContent",
        "window.document.body.textContent",
        "document.body.childElementCount",
        "window.document.body.childElementCount",
        "document.head.childElementCount",
        "document.links.length",
        "window.document.links.length",
        "document.images.length",
        "window.document.images.length",
        "document.forms.length",
        "window.document.forms.length",
        "document.scripts.length",
        "window.document.scripts.length",
        "location.href",
        "window.location.href",
        "document.location.href",
        "location.pathname",
        "window.location.pathname",
        "document.location.pathname",
        "location.origin",
        "window.location.origin",
        "location.protocol",
        "window.location.protocol",
        "location.host",
        "window.location.host",
        "location.hostname",
        "window.location.hostname",
        "location.port",
        "window.location.port",
        "location.search",
        "window.location.search",
        "location.hash",
        "window.location.hash",
        "innerWidth",
        "innerHeight",
        "window.innerWidth",
        "window.innerHeight",
        "screen.width",
        "screen.height",
        "document.documentElement.scrollWidth",
        "document.documentElement.scrollHeight",
        "document.documentElement.clientWidth",
        "document.documentElement.clientHeight",
    ]

    private static let stringValuedReadOnlyProperties: Set<String> = [
        "document.title",
        "window.document.title",
        "document.readyState",
        "window.document.readyState",
        "document.URL",
        "window.document.URL",
        "document.referrer",
        "window.document.referrer",
        "document.characterSet",
        "window.document.characterSet",
        "document.contentType",
        "window.document.contentType",
        "document.body.innerText",
        "window.document.body.innerText",
        "document.body.textContent",
        "window.document.body.textContent",
        "location.href",
        "window.location.href",
        "document.location.href",
        "location.pathname",
        "window.location.pathname",
        "document.location.pathname",
        "location.origin",
        "window.location.origin",
        "location.protocol",
        "window.location.protocol",
        "location.host",
        "window.location.host",
        "location.hostname",
        "window.location.hostname",
        "location.port",
        "window.location.port",
        "location.search",
        "window.location.search",
        "location.hash",
        "window.location.hash",
    ]

    private static let allowedQuerySelectorProperties: Set<String> = [
        "textContent",
        "innerText",
        "tagName",
        "id",
        "className",
        "href",
        "src",
        "alt",
        "title",
        "role",
        "ariaLabel",
        "childElementCount",
        "disabled",
        "checked",
    ]

    private static let stringValuedQuerySelectorProperties: Set<String> = [
        "textContent",
        "innerText",
        "tagName",
        "id",
        "className",
        "href",
        "src",
        "alt",
        "title",
        "role",
        "ariaLabel",
    ]

    /// Blocks obvious attempts by automated CLI evaluation to exfiltrate cookies or Web Storage.
    public static func isForbiddenAutomatedEval(_ code: String) -> Bool {
        let collapsed = String(
            code.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
        ).lowercased()

        let blockedPatterns = [
            "document.cookie",
            "document['cookie']",
            "document[\"cookie\"]",
            "document[`cookie`]",
            "localstorage",
            "sessionstorage",
        ]
        return blockedPatterns.contains { collapsed.contains($0) }
    }

    /// Strict allowlist for automated read-only CLI evaluation (`browser eval`).
    /// Permits only explicit read-only DOM/viewport property lookups, simple `document.querySelector('...')`
    /// and `document.querySelectorAll('...')` reads, `JSON.stringify([...])` of safe read-only items,
    /// and pure arithmetic/string/number literals.
    public static func isAllowedReadOnlyAutomatedEval(_ code: String) -> Bool {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 512 else {
            return false
        }
        guard !isForbiddenAutomatedEval(trimmed) else {
            return false
        }
        guard !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return false
        }
        if trimmed.contains(";")
            || trimmed.contains("=")
            || trimmed.contains("`")
            || trimmed.contains("${")
            || trimmed.contains("//")
            || trimmed.contains("/*")
        {
            return false
        }

        if isAllowedReadOnlyPropertyExpression(trimmed) {
            return true
        }
        if isSimpleQuerySelectorRead(trimmed) {
            return true
        }
        if isSimpleQuerySelectorAllRead(trimmed) {
            return true
        }
        if isSafeJSONStringifyArray(trimmed) {
            return true
        }
        if isPureArithmeticExpression(trimmed) {
            return true
        }
        if isPureLiteral(trimmed) {
            return true
        }
        return false
    }

    private static func isAllowedReadOnlyPropertyExpression(_ expr: String) -> Bool {
        if allowedReadOnlyProperties.contains(expr) {
            return true
        }
        if expr.hasSuffix(".length") {
            let base = String(expr.dropLast(".length".count))
            return stringValuedReadOnlyProperties.contains(base)
        }
        return false
    }

    private static func isAllowedElementPropertyAccess(_ propExpr: String) -> Bool {
        if allowedQuerySelectorProperties.contains(propExpr) {
            return true
        }
        if propExpr.hasSuffix(".length") {
            let base = String(propExpr.dropLast(".length".count))
            return stringValuedQuerySelectorProperties.contains(base)
        }
        return false
    }

    private static func parseQuotedSelectorPrefix(
        in input: String,
        methodPrefix: String
    ) -> (selector: String, remainder: String)? {
        var rest = input
        if rest.hasPrefix("window.") {
            rest.removeFirst("window.".count)
        }
        guard rest.hasPrefix(methodPrefix) else {
            return nil
        }
        rest.removeFirst(methodPrefix.count)
        rest = rest.trimmingCharacters(in: .whitespaces)

        guard let quote = rest.first, quote == "'" || quote == "\"" else {
            return nil
        }
        rest.removeFirst()

        guard let closingQuoteIndex = rest.firstIndex(of: quote) else {
            return nil
        }
        let selector = String(rest[..<closingQuoteIndex])
        guard !selector.isEmpty,
              !selector.contains("\\"),
              !selector.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else {
            return nil
        }

        rest = String(rest[rest.index(after: closingQuoteIndex)...]).trimmingCharacters(in: .whitespaces)
        guard rest.hasPrefix(")") else {
            return nil
        }
        rest.removeFirst()
        rest = rest.trimmingCharacters(in: .whitespaces)
        return (selector, rest)
    }

    private static func isSimpleQuerySelectorRead(_ expr: String) -> Bool {
        guard let parsed = parseQuotedSelectorPrefix(in: expr, methodPrefix: "document.querySelector(") else {
            return false
        }
        var rest = parsed.remainder
        if rest.hasPrefix("?.") {
            rest.removeFirst(2)
        } else if rest.hasPrefix(".") {
            rest.removeFirst()
        } else {
            return false
        }

        return isAllowedElementPropertyAccess(rest)
    }

    private static func isSimpleQuerySelectorAllRead(_ expr: String) -> Bool {
        guard let parsed = parseQuotedSelectorPrefix(in: expr, methodPrefix: "document.querySelectorAll(") else {
            return false
        }
        var rest = parsed.remainder
        if rest == ".length" {
            return true
        }
        guard rest.hasPrefix("[") else {
            return false
        }
        rest.removeFirst()
        guard let closeBracket = rest.firstIndex(of: "]") else {
            return false
        }
        let indexStr = String(rest[..<closeBracket])
        guard !indexStr.isEmpty,
              indexStr.count <= 4,
              indexStr.allSatisfy(\.isASCII),
              indexStr.allSatisfy(\.isNumber),
              let indexVal = Int(indexStr),
              (0...9999).contains(indexVal)
        else {
            return false
        }

        rest = String(rest[rest.index(after: closeBracket)...]).trimmingCharacters(in: .whitespaces)
        if rest.hasPrefix("?.") {
            rest.removeFirst(2)
        } else if rest.hasPrefix(".") {
            rest.removeFirst()
        } else {
            return false
        }

        return isAllowedElementPropertyAccess(rest)
    }

    private static func isSafeJSONStringifyArray(_ expr: String) -> Bool {
        let prefix = "JSON.stringify("
        guard expr.hasPrefix(prefix), expr.hasSuffix(")") else {
            return false
        }
        let inner = String(expr.dropFirst(prefix.count).dropLast())
            .trimmingCharacters(in: .whitespaces)
        guard inner.hasPrefix("["), inner.hasSuffix("]") else {
            return false
        }
        let listBody = String(inner.dropFirst().dropLast())
            .trimmingCharacters(in: .whitespaces)
        if listBody.isEmpty {
            return true
        }

        guard let items = splitTopLevelCommaList(listBody) else {
            return false
        }
        return items.allSatisfy { item in
            let cleaned = item.trimmingCharacters(in: .whitespaces)
            return !cleaned.isEmpty
                && (isAllowedReadOnlyPropertyExpression(cleaned)
                    || isSimpleQuerySelectorRead(cleaned)
                    || isSimpleQuerySelectorAllRead(cleaned)
                    || isPureLiteral(cleaned))
        }
    }

    private static func splitTopLevelCommaList(_ value: String) -> [String]? {
        var items: [String] = []
        var current = ""
        var activeQuote: Character?

        for char in value {
            if let quote = activeQuote {
                if char == "\\" {
                    return nil
                }
                current.append(char)
                if char == quote {
                    activeQuote = nil
                }
            } else if char == "'" || char == "\"" {
                activeQuote = char
                current.append(char)
            } else if char == "," {
                items.append(current)
                current = ""
            } else {
                current.append(char)
            }
        }
        if activeQuote != nil {
            return nil
        }
        items.append(current)
        return items
    }

    private static func isPureArithmeticExpression(_ expr: String) -> Bool {
        var hasDigit = false
        var parenDepth = 0
        var previousNonSpace: Character?

        for char in expr {
            if char == " " || char == "\t" {
                continue
            }
            if char.isASCII && char.isNumber {
                hasDigit = true
            } else if char == "(" {
                parenDepth += 1
            } else if char == ")" {
                parenDepth -= 1
                if parenDepth < 0 || previousNonSpace == "(" {
                    return false
                }
            } else if char == "." || char == "+" || char == "-" || char == "*" || char == "/" || char == "%" {
                if char == "." && previousNonSpace == "." {
                    return false
                }
            } else {
                return false
            }
            previousNonSpace = char
        }
        return hasDigit && parenDepth == 0
    }

    private static func isPureLiteral(_ expr: String) -> Bool {
        if expr == "true" || expr == "false" || expr == "null" {
            return true
        }
        if isPlainNumberLiteral(expr) {
            return true
        }
        guard let quote = expr.first, quote == "'" || quote == "\"",
              expr.count >= 2, expr.last == quote
        else {
            return false
        }
        let body = expr.dropFirst().dropLast()
        return !body.contains(quote) && !body.contains("\\")
    }

    private static func isPlainNumberLiteral(_ expr: String) -> Bool {
        var slice = expr[...]
        if slice.first == "-" || slice.first == "+" {
            slice = slice.dropFirst()
        }
        guard !slice.isEmpty else { return false }
        var sawDot = false
        var sawDigit = false
        for char in slice {
            if char.isASCII && char.isNumber {
                sawDigit = true
            } else if char == "." && !sawDot {
                sawDot = true
            } else {
                return false
            }
        }
        return sawDigit
    }

    private static func firstColonBeforeDelimiter(in value: String) -> String.Index? {
        for index in value.indices {
            let character = value[index]
            if character == ":" {
                return index
            }
            if character == "/" || character == "?" || character == "#" {
                return nil
            }
        }
        return nil
    }

    private static func isNumericPortSuffix(_ suffix: String) -> Bool {
        let portEnd = suffix.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? suffix.endIndex
        let portSlice = suffix[..<portEnd]
        return !portSlice.isEmpty && portSlice.allSatisfy(\.isASCII) && portSlice.allSatisfy(\.isNumber)
    }

    private static func hasValidOptionalPortInAuthority(_ urlString: String) -> Bool {
        guard let schemeRange = urlString.range(of: "://") else {
            return true
        }
        let afterScheme = urlString[schemeRange.upperBound...]
        let authorityEnd = afterScheme.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? afterScheme.endIndex
        let authority = afterScheme[..<authorityEnd]
        let hostAndPort: Substring
        if let atIndex = authority.lastIndex(of: "@") {
            hostAndPort = authority[authority.index(after: atIndex)...]
        } else {
            hostAndPort = authority
        }
        let portPart: Substring?
        if hostAndPort.hasPrefix("[") {
            guard let closeBracket = hostAndPort.firstIndex(of: "]") else {
                return false
            }
            let afterBracket = hostAndPort[hostAndPort.index(after: closeBracket)...]
            if afterBracket.isEmpty {
                portPart = nil
            } else if afterBracket.hasPrefix(":") {
                portPart = afterBracket.dropFirst()
            } else {
                return false
            }
        } else if let colonIndex = hostAndPort.firstIndex(of: ":") {
            portPart = hostAndPort[hostAndPort.index(after: colonIndex)...]
        } else {
            portPart = nil
        }

        guard let portPart else {
            return true
        }
        guard !portPart.isEmpty,
              portPart.allSatisfy(\.isASCII),
              portPart.allSatisfy(\.isNumber),
              let port = Int(portPart),
              (1...65535).contains(port)
        else {
            return false
        }
        return true
    }

    private static func isValidPortSuffix(_ suffix: String) -> Bool {
        let portEnd = suffix.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? suffix.endIndex
        let portSlice = suffix[..<portEnd]
        guard !portSlice.isEmpty, portSlice.allSatisfy(\.isASCII), portSlice.allSatisfy(\.isNumber) else {
            return false
        }
        guard let port = Int(portSlice), (1...65535).contains(port) else {
            return false
        }
        return true
    }

    private static func isValidBareHostPrefix(_ prefix: String) -> Bool {
        guard !prefix.isEmpty else { return false }
        return prefix.allSatisfy { char in
            char.isASCII && (char.isLetter || char.isNumber || char == "." || char == "-")
        }
    }

    private static func isValidBareHostWithoutScheme(_ host: String) -> Bool {
        guard !host.isEmpty else { return false }
        if host.lowercased() == "localhost" {
            return true
        }
        if isValidIPv4(host) {
            return true
        }
        return isValidMultiLabelDomain(host)
    }

    private static func isValidIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty
                && part.allSatisfy(\.isASCII)
                && part.allSatisfy(\.isNumber)
                && (0...255).contains(Int(part) ?? -1)
        }
    }

    private static func isValidMultiLabelDomain(_ host: String) -> Bool {
        guard !host.hasPrefix("."), !host.hasSuffix("."), !host.contains("..") else {
            return false
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        return labels.allSatisfy { label in
            !label.isEmpty
                && !label.hasPrefix("-")
                && !label.hasSuffix("-")
                && label.allSatisfy { char in
                    char.isASCII && (char.isLetter || char.isNumber || char == "-")
                }
        }
    }

    private static func isValidURLHost(_ host: String) -> Bool {
        guard !host.isEmpty, !host.contains(where: \.isWhitespace) else {
            return false
        }
        if host.contains(":") {
            // IPv6 host (e.g. `::1` or `fe80::1%en0`).
            return host.allSatisfy { char in
                char.isASCII && (char.isHexDigit || char == ":" || char == "." || char == "%" || char.isLetter || char.isNumber)
            }
        }
        guard !host.hasPrefix("."), !host.hasSuffix("."), !host.contains("..") else {
            return false
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return labels.allSatisfy { label in
            !label.isEmpty
                && !label.hasPrefix("-")
                && !label.hasSuffix("-")
                && label.allSatisfy { char in
                    char.isASCII && (char.isLetter || char.isNumber || char == "-")
                }
        }
    }

    private static func isRFC3986SchemeName(_ prefix: String) -> Bool {
        guard let first = prefix.first, first.isASCII, first.isLetter else {
            return false
        }
        return prefix.allSatisfy { char in
            char.isASCII && (char.isLetter || char.isNumber || char == "+" || char == "-" || char == ".")
        }
    }
}

/// Bridges `BrowserBridge` commands to a live mounted `WKWebView` (or test double).
@MainActor
public protocol BrowserPaneHostDelegate: AnyObject {
    var supportsNavigationWait: Bool { get }
    func load(url: URL)
    func evaluateJavaScriptString(_ code: String) async throws -> String
    func captureSnapshotPNG() async throws -> Data
}

public extension BrowserPaneHostDelegate {
    var supportsNavigationWait: Bool { false }
}

/// Default `BrowserPaneHostDelegate` backed by a weakly-held `WKWebView`.
@MainActor
public final class BrowserPaneController: BrowserPaneHostDelegate {
    public weak var webView: WKWebView?

    public var supportsNavigationWait: Bool { webView != nil }

    public init(webView: WKWebView? = nil) {
        self.webView = webView
    }

    public func load(url: URL) {
        webView?.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
    }

    public func evaluateJavaScriptString(_ code: String) async throws -> String {
        guard let webView else {
            throw BrowserBridgeError.evaluationFailed("WKWebView is no longer mounted.")
        }
        return try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(code) { value, error in
                if let error {
                    continuation.resume(throwing: BrowserBridgeError.evaluationFailed(error.localizedDescription))
                } else {
                    continuation.resume(returning: Self.stringifyEvaluationResult(value))
                }
            }
        }
    }

    public func captureSnapshotPNG() async throws -> Data {
        guard let webView else {
            throw BrowserBridgeError.snapshotFailed("WKWebView is no longer mounted.")
        }
        let configuration = WKSnapshotConfiguration()
        #if canImport(UIKit)
        let image = try await webView.takeSnapshot(configuration: configuration)
        guard let pngData = image.pngData() else {
            throw BrowserBridgeError.snapshotFailed("Unable to encode UIImage as PNG.")
        }
        return pngData
        #elseif canImport(AppKit)
        let image = try await webView.takeSnapshot(configuration: configuration)
        guard
            let tiffData = image.tiffRepresentation,
            let bitmap = NSBitmapImageRep(data: tiffData),
            let pngData = bitmap.representation(using: .png, properties: [:])
        else {
            throw BrowserBridgeError.snapshotFailed("Unable to encode NSImage as PNG.")
        }
        return pngData
        #else
        throw BrowserBridgeError.snapshotFailed("Unsupported platform for WKWebView snapshot.")
        #endif
    }

    private static func stringifyEvaluationResult(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else {
            return ""
        }
        if let string = value as? String {
            return string
        }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            return number.stringValue
        }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
           let json = String(data: data, encoding: .utf8)
        {
            return json
        }
        return String(describing: value)
    }
}

/// Workspace-scoped coordinator tracking mounted browser panes, console/network logs, JS eval, and snapshots.
@MainActor
@Observable
public final class BrowserBridge {
    public static let maxLogEntries = 500

    private struct RegisteredPane {
        let paneID: UUID
        let workspaceID: UUID
        let order: Int
        var registrationToken: UUID
        var title: String
        var currentURL: String?
        var allowLAN: Bool
        var consoleLogs: [BrowserConsoleEntry]
        var networkLogs: [BrowserNetworkEntry]
        var hostDelegate: (any BrowserPaneHostDelegate)?
    }

    private var panes: [UUID: RegisteredPane] = [:]
    private var nextOrder: Int = 0
    private var navigationWaiters: [UUID: [(waiterID: UUID, continuation: CheckedContinuation<String?, Error>)]] = [:]
    private var hostReadyWaiters: [UUID: [(waiterID: UUID, continuation: CheckedContinuation<Void, Never>)]] = [:]

    public init() {}

    /// Registers or updates a live browser pane scoped strictly to `(workspaceID, paneID)`.
    public func registerPane(
        paneID: UUID,
        workspaceID: UUID,
        title: String,
        currentURL: String? = nil,
        allowLAN: Bool = false,
        webView: WKWebView? = nil,
        hostDelegate: (any BrowserPaneHostDelegate)? = nil,
        registrationToken: UUID = UUID()
    ) {
        let resolvedDelegate: (any BrowserPaneHostDelegate)? = hostDelegate
            ?? webView.map { BrowserPaneController(webView: $0) }

        if var existing = panes[paneID], existing.workspaceID == workspaceID {
            existing.title = title
            if let currentURL {
                existing.currentURL = currentURL
            }
            existing.allowLAN = allowLAN
            existing.registrationToken = registrationToken
            if let resolvedDelegate {
                existing.hostDelegate = resolvedDelegate
            }
            panes[paneID] = existing
            if resolvedDelegate != nil {
                resumeHostReadyWaiters(for: paneID)
            }
            return
        }

        if panes[paneID] != nil {
            if let waiters = navigationWaiters.removeValue(forKey: paneID) {
                for waiter in waiters {
                    waiter.continuation.resume(throwing: BrowserBridgeError.paneNotFound(paneID))
                }
            }
            resumeHostReadyWaiters(for: paneID)
        }

        let order = nextOrder
        nextOrder += 1
        panes[paneID] = RegisteredPane(
            paneID: paneID,
            workspaceID: workspaceID,
            order: order,
            registrationToken: registrationToken,
            title: title,
            currentURL: currentURL,
            allowLAN: allowLAN,
            consoleLogs: [],
            networkLogs: [],
            hostDelegate: resolvedDelegate
        )
        if resolvedDelegate != nil {
            resumeHostReadyWaiters(for: paneID)
        }
    }

    public func unregisterPane(paneID: UUID, registrationToken: UUID? = nil) {
        if let registrationToken, let existing = panes[paneID] {
            guard existing.registrationToken == registrationToken else {
                return
            }
        }
        panes.removeValue(forKey: paneID)
        if let waiters = navigationWaiters.removeValue(forKey: paneID) {
            for waiter in waiters {
                waiter.continuation.resume(throwing: BrowserBridgeError.webViewUnavailable(paneID))
            }
        }
        resumeHostReadyWaiters(for: paneID)
    }

    public func notifyNavigationFinished(paneID: UUID, urlString: String?) {
        if var pane = panes[paneID] {
            pane.currentURL = urlString ?? pane.currentURL
            panes[paneID] = pane
        }
        let resolvedURL = urlString ?? panes[paneID]?.currentURL
        if let waiters = navigationWaiters.removeValue(forKey: paneID) {
            for waiter in waiters {
                waiter.continuation.resume(returning: resolvedURL)
            }
        }
    }

    public func notifyNavigationFailed(paneID: UUID, errorMessage: String) {
        if let waiters = navigationWaiters.removeValue(forKey: paneID) {
            for waiter in waiters {
                waiter.continuation.resume(
                    throwing: BrowserBridgeError.evaluationFailed("Navigation failed: \(errorMessage)")
                )
            }
        }
    }

    public func recordConsoleEntry(paneID: UUID, entry: BrowserConsoleEntry) {
        guard var pane = panes[paneID] else { return }
        pane.consoleLogs.append(entry)
        if pane.consoleLogs.count > Self.maxLogEntries {
            pane.consoleLogs.removeFirst(pane.consoleLogs.count - Self.maxLogEntries)
        }
        panes[paneID] = pane
    }

    public func recordNetworkEntry(paneID: UUID, entry: BrowserNetworkEntry) {
        guard var pane = panes[paneID] else { return }
        pane.networkLogs.append(entry)
        if pane.networkLogs.count > Self.maxLogEntries {
            pane.networkLogs.removeFirst(pane.networkLogs.count - Self.maxLogEntries)
        }
        panes[paneID] = pane
    }

    public func clearLogs(paneID: UUID) {
        guard var pane = panes[paneID] else { return }
        pane.consoleLogs.removeAll()
        pane.networkLogs.removeAll()
        panes[paneID] = pane
    }

    public func clearConsoleLogs(paneID: UUID) {
        guard var pane = panes[paneID] else { return }
        pane.consoleLogs.removeAll()
        panes[paneID] = pane
    }

    public func clearNetworkLogs(paneID: UUID) {
        guard var pane = panes[paneID] else { return }
        pane.networkLogs.removeAll()
        panes[paneID] = pane
    }

    public func updateCurrentURL(paneID: UUID, urlString: String?) {
        guard var pane = panes[paneID] else { return }
        pane.currentURL = urlString
        panes[paneID] = pane
    }

    public func listPanes(workspaceID: UUID) -> [BrowserPaneSummary] {
        panes.values
            .filter { $0.workspaceID == workspaceID }
            .sorted { $0.order < $1.order }
            .map { pane in
                BrowserPaneSummary(
                    paneID: pane.paneID,
                    workspaceID: pane.workspaceID,
                    title: pane.title,
                    currentURL: pane.currentURL,
                    allowLAN: pane.allowLAN
                )
            }
    }

    @discardableResult
    public func open(
        workspaceID: UUID,
        urlString: String,
        title: String? = nil,
        allowLAN: Bool = false,
        paneID: UUID = UUID()
    ) throws -> BrowserPaneSummary {
        let validatedURL = try BrowserURLPolicy.validateAndNormalize(urlString)
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = (trimmedTitle?.isEmpty == false ? trimmedTitle : nil)
            ?? validatedURL.host
            ?? validatedURL.absoluteString

        registerPane(
            paneID: paneID,
            workspaceID: workspaceID,
            title: resolvedTitle,
            currentURL: validatedURL.absoluteString,
            allowLAN: allowLAN
        )

        return BrowserPaneSummary(
            paneID: paneID,
            workspaceID: workspaceID,
            title: resolvedTitle,
            currentURL: validatedURL.absoluteString,
            allowLAN: allowLAN
        )
    }

    public func navigate(workspaceID: UUID, paneID: UUID, urlString: String) throws {
        var pane = try ownedPane(workspaceID: workspaceID, paneID: paneID)
        let validatedURL = try BrowserURLPolicy.validateAndNormalize(urlString)
        pane.currentURL = validatedURL.absoluteString
        panes[paneID] = pane
        pane.hostDelegate?.load(url: validatedURL)
    }

    public func navigateAndWait(
        workspaceID: UUID,
        paneID: UUID,
        urlString: String,
        timeoutSeconds: TimeInterval = 10
    ) async throws -> String {
        var pane = try ownedPane(workspaceID: workspaceID, paneID: paneID)
        let validatedURL = try BrowserURLPolicy.validateAndNormalize(urlString)

        if pane.hostDelegate == nil && timeoutSeconds > 0 {
            await waitForHostReady(paneID: paneID, timeoutSeconds: min(timeoutSeconds, 1.5))
            try Task.checkCancellation()
        }

        pane = try ownedPane(workspaceID: workspaceID, paneID: paneID)
        pane.currentURL = validatedURL.absoluteString
        panes[paneID] = pane

        guard let hostDelegate = pane.hostDelegate,
              hostDelegate.supportsNavigationWait,
              timeoutSeconds > 0
        else {
            pane.hostDelegate?.load(url: validatedURL)
            return validatedURL.absoluteString
        }

        try Task.checkCancellation()
        let safeTimeout = min(max(timeoutSeconds, 0.1), 60)
        let waiterID = UUID()
        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(safeTimeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.failNavigationWaiter(
                paneID: paneID,
                waiterID: waiterID,
                error: BrowserBridgeError.evaluationFailed(
                    "Timed out waiting for navigation to '\(validatedURL.absoluteString)' after \(Int(safeTimeout.rounded()))s."
                )
            )
        }
        defer { timeoutTask.cancel() }

        let finalURL: String? = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                navigationWaiters[paneID, default: []].append((waiterID: waiterID, continuation: continuation))
                hostDelegate.load(url: validatedURL)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.failNavigationWaiter(paneID: paneID, waiterID: waiterID, error: CancellationError())
            }
        }

        return finalURL ?? validatedURL.absoluteString
    }

    public func consoleLogs(
        workspaceID: UUID,
        paneID: UUID,
        maxLines: Int? = nil
    ) -> [BrowserConsoleEntry] {
        guard let pane = panes[paneID], pane.workspaceID == workspaceID else {
            return []
        }
        guard let maxLines else {
            return pane.consoleLogs
        }
        guard maxLines > 0 else { return [] }
        return Array(pane.consoleLogs.suffix(maxLines))
    }

    public func networkLogs(
        workspaceID: UUID,
        paneID: UUID,
        maxLines: Int? = nil
    ) -> [BrowserNetworkEntry] {
        guard let pane = panes[paneID], pane.workspaceID == workspaceID else {
            return []
        }
        guard let maxLines else {
            return pane.networkLogs
        }
        guard maxLines > 0 else { return [] }
        return Array(pane.networkLogs.suffix(maxLines))
    }

    public func evaluateJS(
        workspaceID: UUID,
        paneID: UUID,
        code: String,
        enforceAutomatedPolicy: Bool = true
    ) async throws -> String {
        let pane = try ownedPane(workspaceID: workspaceID, paneID: paneID)
        if enforceAutomatedPolicy {
            if BrowserURLPolicy.isForbiddenAutomatedEval(code) {
                throw BrowserBridgeError.forbiddenEvaluation(
                    "Access to document.cookie, localStorage, or sessionStorage is prohibited for automated CLI eval."
                )
            }
            if !BrowserURLPolicy.isAllowedReadOnlyAutomatedEval(code) {
                throw BrowserBridgeError.forbiddenEvaluation(
                    "Automated CLI eval only permits explicit read-only DOM/expression inspection."
                )
            }
        }
        guard let hostDelegate = pane.hostDelegate else {
            throw BrowserBridgeError.webViewUnavailable(paneID)
        }
        return try await hostDelegate.evaluateJavaScriptString(code)
    }

    public func captureScreenshotPNG(workspaceID: UUID, paneID: UUID) async throws -> Data {
        let pane = try ownedPane(workspaceID: workspaceID, paneID: paneID)
        guard let hostDelegate = pane.hostDelegate else {
            throw BrowserBridgeError.webViewUnavailable(paneID)
        }
        return try await hostDelegate.captureSnapshotPNG()
    }

    public func setAllowLAN(workspaceID: UUID, paneID: UUID, allowLAN: Bool) throws {
        var pane = try ownedPane(workspaceID: workspaceID, paneID: paneID)
        pane.allowLAN = allowLAN
        panes[paneID] = pane
    }

    private func ownedPane(workspaceID: UUID, paneID: UUID) throws -> RegisteredPane {
        guard let pane = panes[paneID], pane.workspaceID == workspaceID else {
            throw BrowserBridgeError.paneNotFound(paneID)
        }
        return pane
    }

    private func waitForHostReady(paneID: UUID, timeoutSeconds: TimeInterval) async {
        let waiterID = UUID()
        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(timeoutSeconds, 0.05) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.resumeHostReadyWaiter(paneID: paneID, waiterID: waiterID)
        }
        defer { timeoutTask.cancel() }

        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || panes[paneID]?.hostDelegate != nil {
                    continuation.resume()
                    return
                }
                hostReadyWaiters[paneID, default: []].append((waiterID: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resumeHostReadyWaiter(paneID: paneID, waiterID: waiterID)
            }
        }
    }

    private func resumeHostReadyWaiters(for paneID: UUID) {
        if let waiters = hostReadyWaiters.removeValue(forKey: paneID) {
            for waiter in waiters {
                waiter.continuation.resume()
            }
        }
    }

    private func resumeHostReadyWaiter(paneID: UUID, waiterID: UUID) {
        guard var waiters = hostReadyWaiters[paneID],
              let idx = waiters.firstIndex(where: { $0.waiterID == waiterID })
        else {
            return
        }
        let entry = waiters.remove(at: idx)
        if waiters.isEmpty {
            hostReadyWaiters.removeValue(forKey: paneID)
        } else {
            hostReadyWaiters[paneID] = waiters
        }
        entry.continuation.resume()
    }

    private func failNavigationWaiter(paneID: UUID, waiterID: UUID, error: Error) {
        guard var waiters = navigationWaiters[paneID],
              let idx = waiters.firstIndex(where: { $0.waiterID == waiterID })
        else {
            return
        }
        let entry = waiters.remove(at: idx)
        if waiters.isEmpty {
            navigationWaiters.removeValue(forKey: paneID)
        } else {
            navigationWaiters[paneID] = waiters
        }
        entry.continuation.resume(throwing: error)
    }
}
