import Foundation

/// UTF-16 range value representing a text match or selection inside the code editor buffer.
public struct EditorTextRange: Equatable, Hashable, Sendable {
    public let location: Int
    public let length: Int

    public var upperBound: Int {
        location + length
    }

    public var nsRange: NSRange {
        NSRange(location: location, length: length)
    }

    public init(location: Int, length: Int) {
        self.location = max(0, location)
        self.length = max(0, length)
    }
}

/// Search navigation direction for in-file Find & Replace.
public enum EditorFindDirection: Sendable {
    case next
    case previous
}

/// Result of replacing a single match and stepping to the next/previous remaining match.
public struct EditorReplaceStepResult: Equatable, Sendable {
    public let updatedText: String
    public let replacedRange: EditorTextRange
    public let insertedRange: EditorTextRange
    public let remainingMatches: [EditorTextRange]
    public let nextActiveMatchIndex: Int?

    public init(
        updatedText: String,
        replacedRange: EditorTextRange,
        insertedRange: EditorTextRange,
        remainingMatches: [EditorTextRange],
        nextActiveMatchIndex: Int?
    ) {
        self.updatedText = updatedText
        self.replacedRange = replacedRange
        self.insertedRange = insertedRange
        self.remainingMatches = remainingMatches
        self.nextActiveMatchIndex = nextActiveMatchIndex
    }
}

/// Result of a single-pass Replace All operation.
public struct EditorReplaceAllResult: Equatable, Sendable {
    public let updatedText: String
    public let replacementCount: Int

    public init(updatedText: String, replacementCount: Int) {
        self.updatedText = updatedText
        self.replacementCount = replacementCount
    }
}

/// Pure, UTF-16-safe in-file Find & Replace engine for `CodeEditorPaneView`.
public enum EditorFindReplaceEngine {
    public static let defaultMaxMatches = 10_000

    /// Returns non-overlapping literal matches in UTF-16 offsets, capped at `maxMatches`.
    public static func findMatches(
        in text: String,
        query: String,
        caseSensitive: Bool = false,
        maxMatches: Int = defaultMaxMatches
    ) -> [EditorTextRange] {
        guard !query.isEmpty, maxMatches > 0 else { return [] }

        let nsText = text as NSString
        let totalLength = nsText.length
        guard totalLength > 0 else { return [] }

        let options: NSString.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
        var matches: [EditorTextRange] = []
        var searchStart = 0

        while searchStart < totalLength && matches.count < maxMatches {
            let searchRange = NSRange(location: searchStart, length: totalLength - searchStart)
            let found = nsText.range(of: query, options: options, range: searchRange)
            guard found.location != NSNotFound, found.length > 0 else {
                break
            }
            matches.append(EditorTextRange(location: found.location, length: found.length))
            let nextStart = NSMaxRange(found)
            guard nextStart > searchStart else { break }
            searchStart = nextStart
        }

        return matches
    }

    /// Selects the first match at or after `cursorUTF16Offset`, wrapping to index `0`.
    public static func initialMatchIndex(
        in matches: [EditorTextRange],
        nearUTF16Offset cursorUTF16Offset: Int
    ) -> Int? {
        guard !matches.isEmpty else { return nil }
        let offset = max(0, cursorUTF16Offset)
        return matches.firstIndex(where: { $0.location >= offset }) ?? 0
    }

    /// Steps to the next or previous match with wrap-around.
    public static func steppedMatchIndex(
        in matches: [EditorTextRange],
        currentIndex: Int?,
        cursorUTF16Offset: Int,
        direction: EditorFindDirection
    ) -> Int? {
        guard !matches.isEmpty else { return nil }

        if let currentIndex, matches.indices.contains(currentIndex) {
            switch direction {
            case .next:
                return (currentIndex + 1) % matches.count
            case .previous:
                return (currentIndex - 1 + matches.count) % matches.count
            }
        }

        let offset = max(0, cursorUTF16Offset)
        switch direction {
        case .next:
            return matches.firstIndex(where: { $0.location >= offset }) ?? 0
        case .previous:
            return matches.lastIndex(where: { $0.upperBound <= offset }) ?? (matches.count - 1)
        }
    }

    /// Replaces the match at `activeIndex` and steps past the inserted text to avoid self-loops
    /// when `replacement` itself contains `query`.
    public static func replaceMatchAndStep(
        in text: String,
        query: String,
        replacement: String,
        caseSensitive: Bool = false,
        matches: [EditorTextRange],
        activeIndex: Int,
        direction: EditorFindDirection,
        maxMatches: Int = defaultMaxMatches
    ) -> EditorReplaceStepResult? {
        guard !query.isEmpty, matches.indices.contains(activeIndex) else { return nil }
        let target = matches[activeIndex]
        let nsText = text as NSString
        guard target.location >= 0, target.upperBound <= nsText.length else { return nil }

        let updatedText = nsText.replacingCharacters(in: target.nsRange, with: replacement)
        let insertedRange = EditorTextRange(
            location: target.location,
            length: (replacement as NSString).length
        )
        let remainingMatches = findMatches(
            in: updatedText,
            query: query,
            caseSensitive: caseSensitive,
            maxMatches: maxMatches
        )

        let nextActiveMatchIndex: Int?
        if remainingMatches.isEmpty {
            nextActiveMatchIndex = nil
        } else {
            switch direction {
            case .next:
                nextActiveMatchIndex = remainingMatches.firstIndex(where: { $0.location >= insertedRange.upperBound })
                    ?? remainingMatches.firstIndex(where: { $0.upperBound <= insertedRange.location })
                    ?? 0
            case .previous:
                nextActiveMatchIndex = remainingMatches.lastIndex(where: { $0.upperBound <= insertedRange.location })
                    ?? remainingMatches.lastIndex(where: { $0.location >= insertedRange.upperBound })
                    ?? (remainingMatches.count - 1)
            }
        }

        return EditorReplaceStepResult(
            updatedText: updatedText,
            replacedRange: target,
            insertedRange: insertedRange,
            remainingMatches: remainingMatches,
            nextActiveMatchIndex: nextActiveMatchIndex
        )
    }

    /// Performs a single-pass O(N) replacement of every literal match (safe when `replacement` contains `query`).
    public static func replaceAll(
        in text: String,
        query: String,
        replacement: String,
        caseSensitive: Bool = false
    ) -> EditorReplaceAllResult {
        let matches = findMatches(
            in: text,
            query: query,
            caseSensitive: caseSensitive,
            maxMatches: Int.max
        )
        guard !matches.isEmpty else {
            return EditorReplaceAllResult(updatedText: text, replacementCount: 0)
        }

        let nsText = text as NSString
        let builder = NSMutableString(capacity: max(nsText.length, 16))
        var cursor = 0

        for match in matches {
            if match.location > cursor {
                let prefixRange = NSRange(location: cursor, length: match.location - cursor)
                builder.append(nsText.substring(with: prefixRange))
            }
            builder.append(replacement)
            cursor = match.upperBound
        }

        if cursor < nsText.length {
            let tailRange = NSRange(location: cursor, length: nsText.length - cursor)
            builder.append(nsText.substring(with: tailRange))
        }

        return EditorReplaceAllResult(
            updatedText: builder as String,
            replacementCount: matches.count
        )
    }
}
