import Foundation
import UIKit
import VibeArborCore

/// Supported programming and markup languages for native `UITextView` syntax highlighting.
public enum SyntaxLanguage: String, Sendable, CaseIterable {
    case typescript
    case javascript
    case swift
    case rust
    case json
    case toml
    case html
    case css
    case sql
    case shell
    case markdown
    case plainText

    /// Resolves the syntax language from a file path's extension.
    public static func detect(filePath: String) -> SyntaxLanguage {
        let ext = URL(fileURLWithPath: filePath).pathExtension.lowercased()
        switch ext {
        case "ts", "tsx", "mts", "cts":
            return .typescript
        case "js", "jsx", "mjs", "cjs":
            return .javascript
        case "swift":
            return .swift
        case "rs":
            return .rust
        case "json", "jsonc":
            return .json
        case "toml":
            return .toml
        case "html", "htm", "xhtml":
            return .html
        case "css", "scss":
            return .css
        case "sql":
            return .sql
        case "sh", "bash", "zsh":
            return .shell
        case "md", "markdown":
            return .markdown
        default:
            return .plainText
        }
    }
}

/// Pure UIKit/Foundation syntax highlighter with adaptive Light/Dark `UIColor` tokens
/// and viewport-capped incremental highlighting for files larger than 150 KB.
public struct SyntaxHighlighter: Sendable {
    /// Maximum UTF-8 byte size for full-buffer regex highlighting (150 KB).
    public static let maxFullHighlightByteCount: Int = 150 * 1024
    /// Maximum UTF-16 character window highlighted around the visible viewport for huge files.
    public static let maxViewportHighlightLength: Int = 24_000

    public init() {}

    /// Returns a syntax-highlighted `NSAttributedString` for `text`.
    public static func highlight(
        _ text: String,
        filePath: String,
        baseFont: UIFont,
        boldFont: UIFont? = nil,
        visibleRange: NSRange? = nil,
        userInterfaceStyle: UIUserInterfaceStyle = .unspecified
    ) -> NSAttributedString {
        let plainColor = Palette.resolve(Palette.plain, for: userInterfaceStyle)
        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: baseFont,
                .foregroundColor: plainColor,
            ]
        )
        applyHighlighting(
            to: attributed,
            filePath: filePath,
            baseFont: baseFont,
            boldFont: boldFont,
            visibleRange: visibleRange,
            userInterfaceStyle: userInterfaceStyle
        )
        return attributed
    }

    /// Applies syntax highlighting attributes directly to `textStorage` (or any `NSMutableAttributedString`).
    /// For files exceeding `maxFullHighlightByteCount`, only `visibleRange` (capped to 24k chars, or the
    /// top viewport when `visibleRange` is `nil`/empty) is highlighted to keep memory under 30 MB and scrolling at 120 Hz.
    @discardableResult
    public static func applyHighlighting(
        to attributedString: NSMutableAttributedString,
        filePath: String,
        baseFont: UIFont,
        boldFont: UIFont? = nil,
        visibleRange: NSRange? = nil,
        userInterfaceStyle: UIUserInterfaceStyle = .unspecified
    ) -> NSRange? {
        let fullRange = NSRange(location: 0, length: attributedString.length)
        guard fullRange.length > 0 else { return nil }

        let language = SyntaxLanguage.detect(filePath: filePath)
        let string = attributedString.string
        let isHugeFile = string.utf8.count > maxFullHighlightByteCount

        let targetRange: NSRange
        if isHugeFile {
            let nsString = string as NSString
            let effectiveVisibleRange: NSRange
            if let visibleRange, visibleRange.length > 0 {
                effectiveVisibleRange = visibleRange
            } else {
                effectiveVisibleRange = NSRange(
                    location: 0,
                    length: min(nsString.length, maxViewportHighlightLength)
                )
            }
            targetRange = clampedLineAlignedRange(
                effectiveVisibleRange,
                in: nsString,
                maxLength: maxViewportHighlightLength
            )
        } else {
            targetRange = fullRange
        }

        attributedString.beginEditing()
        defer { attributedString.endEditing() }

        attributedString.addAttributes(
            [
                .font: baseFont,
                .foregroundColor: Palette.resolve(Palette.plain, for: userInterfaceStyle),
            ],
            range: targetRange
        )

        guard language != .plainText else {
            return targetRange
        }

        let rules = CompiledRuleSet.rules(for: language)
        let resolvedBoldFont: UIFont = boldFont ?? {
            if let descriptor = baseFont.fontDescriptor.withSymbolicTraits(.traitBold) {
                let candidate = UIFont(descriptor: descriptor, size: baseFont.pointSize)
                if candidate.familyName == baseFont.familyName {
                    return candidate
                }
            }
            return baseFont
        }()
        for rule in rules {
            let resolvedColor = Palette.resolve(rule.color, for: userInterfaceStyle)
            rule.regex.enumerateMatches(in: string, options: [], range: targetRange) { match, _, _ in
                guard let match else { return }
                let range = match.range(at: rule.captureGroup)
                guard range.location != NSNotFound, range.length > 0 else { return }
                attributedString.addAttribute(.foregroundColor, value: resolvedColor, range: range)
                if rule.isBold {
                    attributedString.addAttribute(.font, value: resolvedBoldFont, range: range)
                }
            }
        }

        if let lexicalMode = language.lexicalMode {
            let scanRange = EditorTextRange(location: targetRange.location, length: targetRange.length)
            let tokens = SyntaxLexicalScanner.scan(string, in: scanRange, mode: lexicalMode)
            if !tokens.isEmpty {
                let stringColor = Palette.resolve(Palette.string, for: userInterfaceStyle)
                let commentColor = Palette.resolve(Palette.comment, for: userInterfaceStyle)
                let propertyColor = Palette.resolve(Palette.property, for: userInterfaceStyle)
                let totalLength = attributedString.length
                for token in tokens {
                    guard token.range.location >= 0,
                          token.range.length > 0,
                          token.range.upperBound <= totalLength
                    else {
                        continue
                    }
                    let tokenColor: UIColor = switch token.kind {
                    case .string: stringColor
                    case .comment: commentColor
                    case .jsonPropertyKey: propertyColor
                    }
                    attributedString.addAttributes(
                        [
                            .foregroundColor: tokenColor,
                            .font: baseFont,
                        ],
                        range: token.range.nsRange
                    )
                }
            }
        }

        return targetRange
    }

    private static func clampedLineAlignedRange(
        _ visibleRange: NSRange,
        in nsString: NSString,
        maxLength: Int
    ) -> NSRange {
        let total = nsString.length
        guard total > 0 else { return NSRange(location: 0, length: 0) }
        let safeLoc = max(0, min(visibleRange.location, total - 1))
        let safeEnd = max(safeLoc, min(total, NSMaxRange(visibleRange)))
        let padding = 2000
        let rawStart = max(0, safeLoc - padding)
        let rawEnd = min(total, safeEnd + padding)
        let span = min(maxLength, rawEnd - rawStart)
        let boundedRange = NSRange(location: rawStart, length: max(0, span))
        return nsString.lineRange(for: boundedRange)
    }
}

// MARK: - Dynamic Light/Dark Palette

private enum Palette {
    private static func dynamic(light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) -> UIColor {
        UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1.0)
        }
    }

    static func resolve(_ color: UIColor, for style: UIUserInterfaceStyle) -> UIColor {
        guard style != .unspecified else { return color }
        return color.resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
    }

    static let plain = dynamic(light: (0.10, 0.12, 0.14), dark: (0.91, 0.93, 0.96))       // #1A1E24 / #E8EEF5
    static let keyword = dynamic(light: (0.68, 0.08, 0.34), dark: (1.00, 0.48, 0.70))     // #AD1457 / #FF7AB2
    static let type = dynamic(light: (0.00, 0.47, 0.42), dark: (0.42, 0.87, 1.00))        // #00796B / #6BDFFF
    static let string = dynamic(light: (0.78, 0.16, 0.16), dark: (1.00, 0.54, 0.48))      // #C62828 / #FF8A7A
    static let number = dynamic(light: (0.78, 0.36, 0.00), dark: (1.00, 0.82, 0.40))      // #C75B00 / #FFD166
    static let comment = dynamic(light: (0.38, 0.44, 0.50), dark: (0.50, 0.55, 0.61))     // #607080 / #7F8C9B
    static let annotation = dynamic(light: (0.42, 0.11, 0.60), dark: (0.78, 0.57, 0.92))  // #6A1B9A / #C792EA
    static let property = dynamic(light: (0.08, 0.40, 0.75), dark: (0.47, 0.72, 1.00))    // #1565C0 / #78B7FF
    static let heading = dynamic(light: (0.08, 0.40, 0.75), dark: (0.47, 0.72, 1.00))     // #1565C0 / #78B7FF
    static let tag = dynamic(light: (0.16, 0.21, 0.58), dark: (0.51, 0.67, 1.00))         // #283593 / #82AAFF
}

// MARK: - Precompiled Language Rules

private struct HighlightRule: @unchecked Sendable {
    let regex: NSRegularExpression
    let color: UIColor
    let captureGroup: Int
    let isBold: Bool

    init(
        _ pattern: String,
        options: NSRegularExpression.Options = [],
        color: UIColor,
        captureGroup: Int = 0,
        isBold: Bool = false
    ) {
        // Patterns are compile-time constants verified across all supported languages.
        self.regex = (try? NSRegularExpression(pattern: pattern, options: options))
            ?? (try! NSRegularExpression(pattern: "(?!)"))
        self.color = color
        self.captureGroup = captureGroup
        self.isBold = isBold
    }
}

private enum CompiledRuleSet {
    static func rules(for language: SyntaxLanguage) -> [HighlightRule] {
        switch language {
        case .typescript, .javascript:
            return jsTsRules
        case .swift:
            return swiftRules
        case .rust:
            return rustRules
        case .json:
            return jsonRules
        case .toml:
            return tomlRules
        case .html:
            return htmlRules
        case .css:
            return cssRules
        case .sql:
            return sqlRules
        case .shell:
            return shellRules
        case .markdown:
            return markdownRules
        case .plainText:
            return []
        }
    }

    private static let jsTsRules: [HighlightRule] = [
        HighlightRule(#"\b\d+(?:\.\d+)?(?:n)?\b|\b0x[0-9a-fA-F]+\b"#, color: Palette.number),
        HighlightRule(#"\b[A-Z][A-Za-z0-9_]*\b"#, color: Palette.type),
        HighlightRule(
            #"\b(?:any|as|async|await|boolean|break|case|catch|class|const|continue|debugger|declare|default|delete|do|else|enum|export|extends|false|finally|for|from|function|if|implements|import|in|instanceof|interface|keyof|let|module|namespace|never|new|null|number|of|override|private|protected|public|readonly|return|satisfies|static|string|super|switch|this|throw|true|try|type|typeof|undefined|unknown|var|void|while|yield)\b"#,
            color: Palette.keyword
        ),
        HighlightRule(#"@[A-Za-z_][A-Za-z0-9_]*"#, color: Palette.annotation),
    ]

    private static let swiftRules: [HighlightRule] = [
        HighlightRule(#"\b\d+(?:\.\d+)?\b|\b0x[0-9a-fA-F]+\b"#, color: Palette.number),
        HighlightRule(#"\b[A-Z][A-Za-z0-9_]*\b"#, color: Palette.type),
        HighlightRule(
            #"\b(?:actor|as|associatedtype|async|await|break|case|catch|class|continue|default|defer|deinit|do|else|enum|extension|fallthrough|false|fileprivate|for|func|guard|if|import|in|init|inout|internal|is|let|nil|nonisolated|open|operator|override|private|protocol|public|repeat|rethrows|return|self|Self|some|static|struct|subscript|super|switch|throw|throws|true|try|typealias|var|where|while)\b"#,
            color: Palette.keyword
        ),
        HighlightRule(#"@[A-Za-z_][A-Za-z0-9_]*|#[A-Za-z_][A-Za-z0-9_]*"#, color: Palette.annotation),
    ]

    private static let rustRules: [HighlightRule] = [
        HighlightRule(#"\b\d+(?:_\d+)*(?:\.\d+)?(?:u8|u16|u32|u64|usize|i8|i16|i32|i64|isize|f32|f64)?\b"#, color: Palette.number),
        HighlightRule(#"\b[A-Z][A-Za-z0-9_]*\b"#, color: Palette.type),
        HighlightRule(
            #"\b(?:as|async|await|break|const|continue|crate|dyn|else|enum|extern|false|fn|for|if|impl|in|let|loop|match|mod|move|mut|pub|ref|return|self|Self|static|struct|super|trait|true|type|unsafe|use|where|while)\b"#,
            color: Palette.keyword
        ),
        HighlightRule(#"#!?\[[^\]]*\]|'[a-z_][A-Za-z0-9_]*"#, color: Palette.annotation),
    ]

    private static let jsonRules: [HighlightRule] = [
        HighlightRule(#"\b-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?\b"#, color: Palette.number),
        HighlightRule(#"\b(?:true|false|null)\b"#, color: Palette.keyword),
    ]

    private static let tomlRules: [HighlightRule] = [
        HighlightRule(#"^\s*\[+[^\]]+\]+"#, options: [.anchorsMatchLines], color: Palette.type, isBold: true),
        HighlightRule(#"^\s*([A-Za-z0-9_.-]+)\s*="#, options: [.anchorsMatchLines], color: Palette.property, captureGroup: 1),
        HighlightRule(#"\b(?:true|false)\b"#, color: Palette.keyword),
        HighlightRule(#"\b\d+(?:\.\d+)?\b"#, color: Palette.number),
    ]

    private static let htmlRules: [HighlightRule] = [
        HighlightRule(#"</?([A-Za-z][A-Za-z0-9:-]*)"#, color: Palette.tag, captureGroup: 1),
        HighlightRule(#"\s([A-Za-z_:][A-Za-z0-9_.:-]*)\s*="#, color: Palette.property, captureGroup: 1),
        HighlightRule(#"'(?:[^'\n]*)'|"(?:[^"\n]*)""#, color: Palette.string),
        HighlightRule(#"<!--[\s\S]*?-->"#, color: Palette.comment),
    ]

    private static let cssRules: [HighlightRule] = [
        HighlightRule(#"@[a-zA-Z-]+"#, color: Palette.annotation),
        HighlightRule(#"([a-zA-Z-]+)\s*:"#, color: Palette.property, captureGroup: 1),
        HighlightRule(#"#[0-9a-fA-F]{3,8}\b|\b\d+(?:\.\d+)?(?:px|rem|em|vh|vw|%|s|ms)?\b"#, color: Palette.number),
    ]

    private static let sqlRules: [HighlightRule] = [
        HighlightRule(#"\b\d+(?:\.\d+)?\b"#, color: Palette.number),
        HighlightRule(
            #"(?i)\b(?:ADD|ALL|ALTER|AND|AS|ASC|BETWEEN|BY|CASE|CHECK|COLUMN|CONSTRAINT|CREATE|DATABASE|DEFAULT|DELETE|DESC|DISTINCT|DROP|ELSE|END|EXISTS|FROM|FULL|GROUP|HAVING|IN|INDEX|INNER|INSERT|INTO|IS|JOIN|KEY|LEFT|LIKE|LIMIT|NOT|NULL|ON|OR|ORDER|OUTER|PRIMARY|REFERENCES|RIGHT|SELECT|SET|TABLE|THEN|UNION|UNIQUE|UPDATE|VALUES|VIEW|WHEN|WHERE)\b"#,
            color: Palette.keyword
        ),
    ]

    private static let shellRules: [HighlightRule] = [
        HighlightRule(#"\$[A-Za-z_][A-Za-z0-9_]*|\$\{[^}]+\}|\$[0-9@*?#]"#, color: Palette.annotation),
        HighlightRule(
            #"\b(?:break|case|cd|continue|do|done|echo|elif|else|esac|eval|exec|exit|export|fi|for|function|if|in|local|readonly|return|set|shift|source|then|trap|unset|until|while)\b"#,
            color: Palette.keyword
        ),
        HighlightRule(#"\b\d+\b"#, color: Palette.number),
    ]

    private static let markdownRules: [HighlightRule] = [
        HighlightRule(#"^#{1,6}\s+[^\n]+"#, options: [.anchorsMatchLines], color: Palette.heading, isBold: true),
        HighlightRule(#"\*\*[^*\n]+\*\*|__[^_\n]+__"#, color: Palette.keyword, isBold: true),
        HighlightRule(#"`[^`\n]+`"#, color: Palette.string),
        HighlightRule(#"```[\s\S]*?```"#, color: Palette.annotation),
        HighlightRule(#"\[[^\]]+\]\([^)]+\)"#, color: Palette.type),
    ]
}

private extension SyntaxLanguage {
    var lexicalMode: SyntaxLexicalMode? {
        switch self {
        case .typescript, .javascript:
            return .javascript
        case .swift:
            return .swift
        case .rust:
            return .rust
        case .json:
            return .json
        case .css:
            return .css
        case .toml:
            return .toml
        case .sql:
            return .sql
        case .shell:
            return .shell
        case .html, .markdown, .plainText:
            return nil
        }
    }
}
