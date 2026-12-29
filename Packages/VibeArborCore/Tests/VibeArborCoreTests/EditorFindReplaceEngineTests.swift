import Foundation
import Testing
@testable import VibeArborCore

@Suite("EditorFindReplaceEngine")
struct EditorFindReplaceEngineTests {
    @Test("Empty query and missing text return empty matches")
    func emptyAndMissing() {
        #expect(EditorFindReplaceEngine.findMatches(in: "hello world", query: "").isEmpty)
        #expect(EditorFindReplaceEngine.findMatches(in: "", query: "hello").isEmpty)
        #expect(EditorFindReplaceEngine.findMatches(in: "hello world", query: "xyz").isEmpty)
    }

    @Test("Case sensitivity handles ASCII, French accents, and emoji UTF-16 offsets")
    func caseSensitivityAndUnicode() {
        let text = "😀 Café café CAFÉ"
        let insensitive = EditorFindReplaceEngine.findMatches(in: text, query: "café", caseSensitive: false)
        #expect(insensitive.count == 3)
        // "😀 " is 3 UTF-16 code units (surrogate pair + space).
        #expect(insensitive[0] == EditorTextRange(location: 3, length: 4))
        #expect((text as NSString).substring(with: insensitive[0].nsRange) == "Café")
        #expect((text as NSString).substring(with: insensitive[1].nsRange) == "café")
        #expect((text as NSString).substring(with: insensitive[2].nsRange) == "CAFÉ")

        let sensitive = EditorFindReplaceEngine.findMatches(in: text, query: "café", caseSensitive: true)
        #expect(sensitive.count == 1)
        #expect((text as NSString).substring(with: sensitive[0].nsRange) == "café")

        let sensitiveAccentUpper = EditorFindReplaceEngine.findMatches(in: text, query: "CAFÉ", caseSensitive: true)
        #expect(sensitiveAccentUpper.count == 1)
        #expect((text as NSString).substring(with: sensitiveAccentUpper[0].nsRange) == "CAFÉ")
    }

    @Test("Matches are non-overlapping")
    func nonOverlappingMatches() {
        let matches = EditorFindReplaceEngine.findMatches(in: "aaaa", query: "aa")
        #expect(matches == [
            EditorTextRange(location: 0, length: 2),
            EditorTextRange(location: 2, length: 2),
        ])
    }

    @Test("initialMatchIndex and steppedMatchIndex wrap around correctly")
    func navigationWrapAround() {
        let text = "foo one foo two foo"
        let matches = EditorFindReplaceEngine.findMatches(in: text, query: "foo")
        #expect(matches.count == 3)

        #expect(EditorFindReplaceEngine.initialMatchIndex(in: [], nearUTF16Offset: 0) == nil)
        #expect(EditorFindReplaceEngine.initialMatchIndex(in: matches, nearUTF16Offset: 0) == 0)
        #expect(EditorFindReplaceEngine.initialMatchIndex(in: matches, nearUTF16Offset: 5) == 1)
        #expect(EditorFindReplaceEngine.initialMatchIndex(in: matches, nearUTF16Offset: 100) == 0)

        #expect(EditorFindReplaceEngine.steppedMatchIndex(in: matches, currentIndex: 2, cursorUTF16Offset: 0, direction: .next) == 0)
        #expect(EditorFindReplaceEngine.steppedMatchIndex(in: matches, currentIndex: 0, cursorUTF16Offset: 0, direction: .previous) == 2)
        #expect(EditorFindReplaceEngine.steppedMatchIndex(in: matches, currentIndex: nil, cursorUTF16Offset: 9, direction: .next) == 2)
        #expect(EditorFindReplaceEngine.steppedMatchIndex(in: matches, currentIndex: nil, cursorUTF16Offset: 9, direction: .previous) == 0)
        #expect(EditorFindReplaceEngine.steppedMatchIndex(in: matches, currentIndex: nil, cursorUTF16Offset: 1, direction: .previous) == 2)
    }

    @Test("replaceMatchAndStep supports next, previous, empty replacement, and avoids self-loop")
    func replaceAndStep() {
        let text = "foo 1 foo 2 foo"
        let matches = EditorFindReplaceEngine.findMatches(in: text, query: "foo")

        // Replacement containing query must advance past inserted range on .next.
        let nextResult = EditorFindReplaceEngine.replaceMatchAndStep(
            in: text,
            query: "foo",
            replacement: "foobar",
            matches: matches,
            activeIndex: 0,
            direction: .next
        )
        #expect(nextResult?.updatedText == "foobar 1 foo 2 foo")
        #expect(nextResult?.insertedRange == EditorTextRange(location: 0, length: 6))
        #expect(nextResult?.nextActiveMatchIndex == 1)
        if let nextResult, let idx = nextResult.nextActiveMatchIndex {
            #expect(nextResult.remainingMatches[idx].location == 9)
        }

        // Empty replacement stepping .previous from index 1 should land on index 0.
        let prevResult = EditorFindReplaceEngine.replaceMatchAndStep(
            in: text,
            query: "foo",
            replacement: "",
            matches: matches,
            activeIndex: 1,
            direction: .previous
        )
        #expect(prevResult?.updatedText == "foo 1  2 foo")
        #expect(prevResult?.insertedRange == EditorTextRange(location: 6, length: 0))
        #expect(prevResult?.remainingMatches.count == 2)
        #expect(prevResult?.nextActiveMatchIndex == 0)

        // When only remaining match is inside the newly inserted text, wrap safely instead of crashing.
        let singleMatches = EditorFindReplaceEngine.findMatches(in: "foo", query: "foo")
        let singleResult = EditorFindReplaceEngine.replaceMatchAndStep(
            in: "foo",
            query: "foo",
            replacement: "foobar",
            matches: singleMatches,
            activeIndex: 0,
            direction: .next
        )
        #expect(singleResult?.updatedText == "foobar")
        #expect(singleResult?.remainingMatches.count == 1)
        #expect(singleResult?.nextActiveMatchIndex == 0)

        // When replacement eliminates final match, nextActiveMatchIndex is nil.
        let clearResult = EditorFindReplaceEngine.replaceMatchAndStep(
            in: "foo",
            query: "foo",
            replacement: "baz",
            matches: singleMatches,
            activeIndex: 0,
            direction: .previous
        )
        #expect(clearResult?.updatedText == "baz")
        #expect(clearResult?.remainingMatches.isEmpty == true)
        #expect(clearResult?.nextActiveMatchIndex == nil)
    }

    @Test("replaceAll handles single-pass safety, empty replacement, accents/emojis, and zero matches")
    func replaceAllCases() {
        let zero = EditorFindReplaceEngine.replaceAll(in: "hello", query: "xyz", replacement: "abc")
        #expect(zero == EditorReplaceAllResult(updatedText: "hello", replacementCount: 0))

        let selfExpanding = EditorFindReplaceEngine.replaceAll(in: "aba", query: "a", replacement: "aa")
        #expect(selfExpanding == EditorReplaceAllResult(updatedText: "aabaa", replacementCount: 2))

        let emptyReplace = EditorFindReplaceEngine.replaceAll(in: "x-y-z", query: "-", replacement: "")
        #expect(emptyReplace == EditorReplaceAllResult(updatedText: "xyz", replacementCount: 2))

        let unicode = EditorFindReplaceEngine.replaceAll(
            in: "🚀 été ÉTÉ Été",
            query: "été",
            replacement: "hiver",
            caseSensitive: false
        )
        #expect(unicode == EditorReplaceAllResult(updatedText: "🚀 hiver hiver hiver", replacementCount: 3))

        let sensitive = EditorFindReplaceEngine.replaceAll(
            in: "🚀 été ÉTÉ Été",
            query: "été",
            replacement: "hiver",
            caseSensitive: true
        )
        #expect(sensitive == EditorReplaceAllResult(updatedText: "🚀 hiver ÉTÉ Été", replacementCount: 1))
    }

    @Test("findMatches caps results at maxMatches while replaceAll replaces every occurrence")
    func maxMatchesCap() {
        let text = String(repeating: "x ", count: 25)
        let capped = EditorFindReplaceEngine.findMatches(in: text, query: "x", maxMatches: 10)
        #expect(capped.count == 10)

        let replaced = EditorFindReplaceEngine.replaceAll(in: text, query: "x", replacement: "y")
        #expect(replaced.replacementCount == 25)
        #expect(!replaced.updatedText.contains("x"))
    }
}
