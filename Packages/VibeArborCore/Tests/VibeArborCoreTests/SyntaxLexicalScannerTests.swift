import Foundation
import Testing
@testable import VibeArborCore

@Suite("SyntaxLexicalScanner")
struct SyntaxLexicalScannerTests {
    private func slice(_ text: String, _ token: SyntaxLexicalToken) -> String {
        (text as NSString).substring(with: token.range.nsRange)
    }

    @Test("eslint.config.js glob wildcards inside strings are never treated as JSDoc or comments")
    func eslintConfigGlobsAndRealComments() {
        let code = """
        /** Real JSDoc */
        const PRIMARY_FORBIDDEN_PATTERN = {
          group: ['../secondary', '../secondary/**', '**/adapters/secondary/**', '**/composition/**'],
          message: 'Les adaptateurs primaires (src/adapters/primary/) ne doivent jamais importer src/adapters/secondary/.',
        }
        // Real line comment
        export default [
          { files: ['**/*.{ts,tsx}'] },
          { files: ['vite.config.ts', 'scripts/**/*.ts', 'api/**/*.ts'] },
        ]
        """

        let tokens = SyntaxLexicalScanner.scan(code, mode: .javascript)
        let comments = tokens.filter { $0.kind == .comment }.map { slice(code, $0) }
        let strings = tokens.filter { $0.kind == .string }.map { slice(code, $0) }

        #expect(comments == ["/** Real JSDoc */", "// Real line comment"])
        #expect(strings == [
            "'../secondary'",
            "'../secondary/**'",
            "'**/adapters/secondary/**'",
            "'**/composition/**'",
            "'Les adaptateurs primaires (src/adapters/primary/) ne doivent jamais importer src/adapters/secondary/.'",
            "'**/*.{ts,tsx}'",
            "'vite.config.ts'",
            "'scripts/**/*.ts'",
            "'api/**/*.ts'",
        ])
    }

    @Test("JavaScript handles URLs, escaped quotes, quotes in comments, and template interpolations")
    func javascriptEdgeCases() {
        let code = #"""
        const url = 'https://example.com'
        const local = "http://127.0.0.1:5173"
        const escaped = 'it\'s /* not comment'
        // don't open string
        /* 'also not string' */
        const tpl = `src/**/*.ts ${a ? `nested ${b}` : '/**'} /* literal */ end`
        """#

        let tokens = SyntaxLexicalScanner.scan(code, mode: .javascript)
        let comments = tokens.filter { $0.kind == .comment }.map { slice(code, $0) }
        let strings = tokens.filter { $0.kind == .string }.map { slice(code, $0) }

        #expect(comments == ["// don't open string", "/* 'also not string' */"])
        #expect(strings.contains("'https://example.com'"))
        #expect(strings.contains(#""http://127.0.0.1:5173""#))
        #expect(strings.contains(#"'it\'s /* not comment'"#))
        #expect(strings.contains("'/**'"))
        #expect(strings.contains("`src/**/*.ts "))
        #expect(strings.contains(" /* literal */ end`"))
    }

    @Test("Swift handles nested block comments, raw strings, and multiline strings containing comment tokens")
    func swiftNestedAndMultiline() {
        let code = ##"""
        let glob = """
        ../secondary/** /* not a comment */
        """
        let raw = #"path\"#
        let rawMulti = #"""
        say "/*" and keep "# intact
        """#
        /* outer /* inner */ still comment */ let x = "ok"
        """##

        let tokens = SyntaxLexicalScanner.scan(code, mode: .swift)
        #expect(tokens.filter { $0.kind == .comment }.map { slice(code, $0) } == [
            "/* outer /* inner */ still comment */",
        ])
        #expect(tokens.filter { $0.kind == .string }.map { slice(code, $0) } == [
            #""""\#n../secondary/** /* not a comment */\#n""""#,
            ##"#"path\"#"##,
            ##"#"""\##nsay "/*" and keep "# intact\##n"""#"##,
            #""ok""#,
        ])
    }

    @Test("Rust handles raw strings, nested comments, char and byte char literals, and lifetimes")
    func rustRules() {
        let code = ##"""
        fn demo<'a>(x: &'static str) {
            let r = r#"/* not comment */"#;
            let b = br##"hello /* still string */"##;
            let quote = '"';
            let byte_quote = b'"';
            let byte_esc = b'\'';
            let byte_hex = b'\x7f';
            let esc = '\'';
            let hex = '\x7f';
            let uni = '\u{1F600}';
            /* outer /* inner */ end */
            let after = "ok";
        }
        """##

        let tokens = SyntaxLexicalScanner.scan(code, mode: .rust)
        let comments = tokens.filter { $0.kind == .comment }.map { slice(code, $0) }
        let strings = tokens.filter { $0.kind == .string }.map { slice(code, $0) }

        #expect(comments == ["/* outer /* inner */ end */"])
        #expect(strings == [
            ##"r#"/* not comment */"#"##,
            ###"br##"hello /* still string */"##"###,
            #"'"'"#,
            #"b'"'"#,
            #"b'\''"#,
            #"b'\x7f'"#,
            #"'\''"#,
            #"'\x7f'"#,
            #"'\u{1F600}'"#,
            #""ok""#,
        ])
    }

    @Test("JSON and JSONC distinguish property keys, comment-like string values, and real comments")
    func jsonAndJsonc() {
        let code = #"""
        {
          // line comment
          "url": "https://example.com",
          "glob": "**/foo/*", /* block */
          "key/*x*/" : true
        }
        """#

        let tokens = SyntaxLexicalScanner.scan(code, mode: .json)
        #expect(tokens.filter { $0.kind == .comment }.map { slice(code, $0) } == [
            "// line comment",
            "/* block */",
        ])
        #expect(tokens.filter { $0.kind == .jsonPropertyKey }.map { slice(code, $0) } == [
            #""url""#,
            #""glob""#,
            #""key/*x*/""#,
        ])
        #expect(tokens.filter { $0.kind == .string }.map { slice(code, $0) } == [
            #""https://example.com""#,
            #""**/foo/*""#,
        ])
    }

    @Test("CSS, TOML, SQL, and Shell keep comment delimiters inside strings")
    func otherLanguages() {
        let css = #"a::before { content: "/*"; background: url('https://example.com'); mask: url(https://cdn.example.com/a.svg); } /* real */ // scss"#
        let cssTokens = SyntaxLexicalScanner.scan(css, mode: .css)
        #expect(cssTokens.filter { $0.kind == .comment }.map { slice(css, $0) } == ["/* real */", "// scss"])
        #expect(cssTokens.filter { $0.kind == .string }.map { slice(css, $0) } == [#""/*""#, "'https://example.com'"])

        let toml = "title = \"a # b\"\nmulti = \"\"\"\n# inside\"\"\"\"\nlit = '''\n# raw'''' # real"
        let tomlTokens = SyntaxLexicalScanner.scan(toml, mode: .toml)
        #expect(tomlTokens.filter { $0.kind == .comment }.map { slice(toml, $0) } == ["# real"])
        #expect(tomlTokens.filter { $0.kind == .string }.map { slice(toml, $0) } == [
            #""a # b""#,
            "\"\"\"\n# inside\"\"\"\"",
            "'''\n# raw''''",
        ])

        let sql = "SELECT 'it''s -- ok' /* real */ -- line"
        let sqlTokens = SyntaxLexicalScanner.scan(sql, mode: .sql)
        #expect(sqlTokens.filter { $0.kind == .comment }.map { slice(sql, $0) } == ["/* real */", "-- line"])
        #expect(sqlTokens.filter { $0.kind == .string }.map { slice(sql, $0) } == ["'it''s -- ok'"])

        let shell = "echo \"a # b\" $# ${#arr} foo#bar # real"
        let shellTokens = SyntaxLexicalScanner.scan(shell, mode: .shell)
        #expect(shellTokens.filter { $0.kind == .comment }.map { slice(shell, $0) } == ["# real"])
        #expect(shellTokens.filter { $0.kind == .string }.map { slice(shell, $0) } == [#""a # b""#])
    }

    @Test("Viewport sub-range returns exact global UTF-16 offsets and handles empty/out-of-bounds/overflow ranges")
    func subRangeOffsets() {
        let prefix = "😀 const a = 'ignored';\n"
        let target = "const b = '../secondary/**' // real"
        let full = prefix + target
        let nsPrefixLen = (prefix as NSString).length
        let nsTargetLen = (target as NSString).length

        let tokens = SyntaxLexicalScanner.scan(
            full,
            in: EditorTextRange(location: nsPrefixLen, length: nsTargetLen),
            mode: .javascript
        )
        #expect(tokens.map { slice(full, $0) } == ["'../secondary/**'", "// real"])
        #expect(tokens.allSatisfy { $0.range.location >= nsPrefixLen })

        let hugeLenTokens = SyntaxLexicalScanner.scan(
            full,
            in: EditorTextRange(location: nsPrefixLen, length: Int.max),
            mode: .javascript
        )
        #expect(hugeLenTokens.map { slice(full, $0) } == ["'../secondary/**'", "// real"])

        #expect(SyntaxLexicalScanner.scan(full, in: EditorTextRange(location: 0, length: 0), mode: .javascript).isEmpty)
        #expect(SyntaxLexicalScanner.scan(full, in: EditorTextRange(location: 9_999, length: 10), mode: .javascript).isEmpty)
    }
}
