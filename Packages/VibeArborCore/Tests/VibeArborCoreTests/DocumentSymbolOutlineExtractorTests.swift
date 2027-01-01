import Foundation
import Testing
@testable import VibeArborCore

@Suite("DocumentSymbolOutlineExtractor")
struct DocumentSymbolOutlineExtractorTests {

    // MARK: - Language Detection

    @Test("Detects all supported file extensions and returns nil for unsupported")
    func languageDetection() {
        let expected: [(String, DocumentSymbolLanguage?)] = [
            ("app.ts", .typescript),
            ("Component.tsx", .typescript),
            ("mod.mts", .typescript),
            ("mod.cts", .typescript),
            ("index.js", .javascript),
            ("App.jsx", .javascript),
            ("mod.mjs", .javascript),
            ("mod.cjs", .javascript),
            ("File.swift", .swift),
            ("lib.rs", .rust),
            ("main.py", .python),
            ("server.go", .go),
            ("README.md", .markdown),
            ("GUIDE.markdown", .markdown),
            ("post.mdx", .markdown),
            ("package.json", .json),
            ("tsconfig.jsonc", .json),
            ("ci.yaml", .yaml),
            ("docker-compose.yml", .yaml),
            ("Cargo.toml", .toml),
            ("styles.css", .css),
            ("theme.scss", .css),
            ("index.html", .html),
            ("page.htm", .html),
            ("deploy.sh", .shell),
            ("init.bash", .shell),
            ("env.zsh", .shell),
            ("schema.sql", .sql),
            ("notes.txt", nil),
            ("Makefile", nil),
        ]

        for (path, lang) in expected {
            #expect(DocumentSymbolLanguage.detect(filePath: path) == lang, "Path: \(path)")
        }
        #expect(DocumentSymbolOutlineExtractor.extract(text: "class Foo {}", filePath: "notes.txt").isEmpty)
    }

    // MARK: - SyntaxLexicalScanner New Modes & Masking

    @Test("SyntaxLexicalScanner supports python, yaml, go, html modes and maskStringsAndComments preserves UTF-16 offsets and CRLF")
    func lexicalScannerNewModesAndMasking() {
        let py = """
        # comment
        a = 'hello # not comment'
        b = "world \\" # still string"
        doc = '''
        def fake():
            pass
        '''
        raw = \"\"\"
        class Fake:
            pass
        \"\"\"
        def real():
            return 1
        """
        let pyMasked = SyntaxLexicalScanner.maskStringsAndComments(in: py, mode: .python)
        #expect(!pyMasked.contains("comment"))
        #expect(!pyMasked.contains("fake"))
        #expect(!pyMasked.contains("Fake"))
        #expect(pyMasked.contains("def real():"))

        let yaml = """
        # top comment
        url: https://example.com#anchor
        single: 'it''s # ok' # trailing comment
        double: "a \\" # b"
        """
        let yamlTokens = SyntaxLexicalScanner.scan(yaml, mode: .yaml)
        let yamlComments = yamlTokens.filter { $0.kind == .comment }.map {
            (yaml as NSString).substring(with: $0.range.nsRange)
        }
        let yamlStrings = yamlTokens.filter { $0.kind == .string }.map {
            (yaml as NSString).substring(with: $0.range.nsRange)
        }
        #expect(yamlComments == ["# top comment", "# trailing comment"])
        #expect(yamlStrings == ["'it''s # ok'", #""a \" # b""#])

        let go = """
        // line comment
        /* block /* not nested */
        const s = "/* not comment */"
        const r = `raw
        func fake() {}`
        const q = '"'
        func Real() {}
        """
        let goMasked = SyntaxLexicalScanner.maskStringsAndComments(in: go, mode: .go)
        #expect(!goMasked.contains("fake"))
        #expect(goMasked.contains("func Real() {}"))

        let html = """
        <!-- <section id="nope"></section> -->
        <p>It's a paragraph</p>
        <section id="hero" title='<!-- still attr -->'>Hi</section>
        """
        let htmlTokens = SyntaxLexicalScanner.scan(html, mode: .html)
        let htmlComments = htmlTokens.filter { $0.kind == .comment }.map {
            (html as NSString).substring(with: $0.range.nsRange)
        }
        let htmlStrings = htmlTokens.filter { $0.kind == .string }.map {
            (html as NSString).substring(with: $0.range.nsRange)
        }
        #expect(htmlComments == [#"<!-- <section id="nope"></section> -->"#])
        #expect(htmlStrings == [#""hero""#, "'<!-- still attr -->'"])

        // Emoji + multi-byte UTF-8 + CRLF UTF-16 offset preservation
        let crlfEmoji = "let x = \"😀 café\"\r\n/* line1\r\nline2 😀 */\r\nfunc target() {}"
        let masked = SyntaxLexicalScanner.maskStringsAndComments(in: crlfEmoji, mode: .swift)
        #expect((masked as NSString).length == (crlfEmoji as NSString).length)
        let origRange = (crlfEmoji as NSString).range(of: "func target() {}")
        let maskedRange = (masked as NSString).range(of: "func target() {}")
        #expect(origRange == maskedRange)
        #expect(masked.utf16.filter { $0 == 10 }.count == crlfEmoji.utf16.filter { $0 == 10 }.count)
        #expect(masked.components(separatedBy: "\r\n").count == crlfEmoji.components(separatedBy: "\r\n").count)
    }

    // MARK: - TypeScript / JavaScript

    @Test("Extracts TypeScript and JavaScript declarations, nesting, arrow functions, and class members")
    func typescriptAndJavascriptExtraction() {
        let code = """
        export type UserID = string
        export interface Repository<T> {
          readonly count: number;
          findById(id: UserID): Promise<T>;
        }
        export namespace Auth {
          export enum Role {
            Admin = 'admin',
            Guest = 'guest',
          }
          export async function login(user: string) {
            const localHelper = () => 1;
            return localHelper();
          }
        }
        export class Service {
          private readonly apiUrl: string = "https://api.example.com";
          constructor(apiUrl: string) {
            this.apiUrl = apiUrl;
          }
          async fetchAll(
            limit: number
          ): Promise<void> {
            if (limit > 0) {
              return;
            }
          }
          onReady = (ok: boolean) => {
            return ok;
          }
        }
        export const makeService = (url: string): Service => new Service(url);
        const double = x => x * 2;
        export const legacyInit = function() {
          return true;
        };
        const mathVal = (1 + 2) * 3;
        """

        let items = DocumentSymbolOutlineExtractor.extract(text: code, filePath: "service.ts")
        #expect(items.map(\.name) == [
            "UserID", "Repository", "Auth", "Service", "makeService", "double", "legacyInit",
        ])
        #expect(items.map(\.kind) == [
            .typeAlias, .interface, .module, .class, .function, .function, .function,
        ])
        #expect(items[0].keywordLabel == "type")
        #expect(items[0].line == 1)
        #expect(items[0].column == 13)

        let repo = items[1]
        #expect(repo.children.map(\.name) == ["count", "findById"])
        #expect(repo.children.map(\.kind) == [.property, .method])
        #expect(repo.endLine == 5)

        let auth = items[2]
        #expect(auth.keywordLabel == "namespace")
        #expect(auth.children.map(\.name) == ["Role", "login"])
        #expect(auth.children.map(\.kind) == [.enum, .function])
        #expect(auth.children[1].children.isEmpty) // localHelper ignored

        let service = items[3]
        #expect(service.children.map(\.name) == ["apiUrl", "constructor", "fetchAll", "onReady"])
        #expect(service.children.map(\.kind) == [.property, .constructor, .method, .method])
        #expect(service.children[2].line == 21)
        #expect(service.children[2].endLine == 27)
        #expect(service.endLine == 31)
    }

    // MARK: - Swift

    @Test("Extracts Swift types, extensions, methods, init, and type/file properties while ignoring local let/var")
    func swiftExtraction() {
        let code = """
        let globalVersion = "1.0"
        typealias Handler = () -> Void

        @MainActor
        public final actor Store {
            private(set) var count: Int = 0
            class var sharedName: String {
                let localComputed = "x"
                return localComputed
            }

            init(initial: Int) {
                let temp = initial
                self.count = temp
            }

            public func increment(by delta: Int) {
                let next = count + delta
                var audit = "ok"
                count = next
            }
        }

        extension Store: Sendable {
            func reset() {
                let zero = 0
                _ = zero
            }
        }
        """

        let items = DocumentSymbolOutlineExtractor.extract(text: code, filePath: "Store.swift")
        #expect(items.map(\.name) == ["globalVersion", "Handler", "Store", "Store"])
        #expect(items.map(\.kind) == [.constant, .typeAlias, .actor, .extension])
        #expect(items[0].keywordLabel == "let")
        #expect(items[1].keywordLabel == "typealias")

        let store = items[2]
        #expect(store.keywordLabel == "actor")
        #expect(store.line == 5)
        #expect(store.endLine == 22)
        #expect(store.children.map(\.name) == ["count", "sharedName", "init", "increment"])
        #expect(store.children.map(\.kind) == [.property, .property, .constructor, .method])
        #expect(store.children[2].endLine == 15)
        #expect(store.children[3].endLine == 21)

        // All local `let`/`var` inside init, func, and computed property must be ignored
        let flatNames = DocumentSymbolOutlineExtractor.flatten(items).map(\.symbol.name)
        #expect(!flatNames.contains("localComputed"))
        #expect(!flatNames.contains("temp"))
        #expect(!flatNames.contains("next"))
        #expect(!flatNames.contains("audit"))
        #expect(!flatNames.contains("zero"))

        let ext = items[3]
        #expect(ext.children.map(\.name) == ["reset"])
        #expect(ext.children[0].kind == .method)
    }

    // MARK: - Rust

    @Test("Extracts Rust modules, structs, enums, traits, impl blocks, functions, constants, and statics")
    func rustExtraction() {
        let code = """
        pub mod networking {
            pub const TIMEOUT_MS: u64 = 5_000;
            pub static mut COUNTER: usize = 0;

            #[derive(Debug)]
            pub struct Client {
                host: String,
            }

            pub enum State {
                Ready,
                Closed,
            }

            pub trait Transport {
                type Output;
                fn send(&self, bytes: &[u8]);
            }

            impl<T> Transport for Client where T: Send {
                type Output = usize;
                const MAX_SIZE: usize = 1024;
                pub fn send(&self, bytes: &[u8]) {
                    let local = bytes.len();
                    _ = local;
                }
            }
        }

        pub const fn helper() -> i32 {
            42
        }
        """

        let items = DocumentSymbolOutlineExtractor.extract(text: code, filePath: "lib.rs")
        #expect(items.map(\.name) == ["networking", "helper"])
        #expect(items.map(\.kind) == [.module, .function])
        #expect(items[1].keywordLabel == "fn")

        let net = items[0]
        #expect(net.children.map(\.name) == [
            "TIMEOUT_MS", "COUNTER", "Client", "State", "Transport", "Transport for Client",
        ])
        #expect(net.children.map(\.kind) == [
            .constant, .variable, .struct, .enum, .trait, .extension,
        ])

        let traitItem = net.children[4]
        #expect(traitItem.children.map(\.name) == ["Output", "send"])
        #expect(traitItem.children.map(\.kind) == [.typeAlias, .method])

        let implItem = net.children[5]
        #expect(implItem.keywordLabel == "impl")
        #expect(implItem.children.map(\.name) == ["Output", "MAX_SIZE", "send"])
        #expect(implItem.children.map(\.kind) == [.typeAlias, .constant, .method])
    }

    // MARK: - Python

    @Test("Extracts Python classes, methods, async defs, functions, and top-level constants by indentation")
    func pythonExtraction() {
        let code = """
        MAX_RETRIES = 3
        API_URL: str = "https://example.com"
        lower_var = 10

        class Worker:
            LOCAL_CLASS_CONST = 99

            def __init__(
                self,
                name: str
            ) -> None:
                self.name = name

            async def run(self):
                INNER_CONST = 1
                def helper():
                    return INNER_CONST
                return helper()

        def main():
            pass
        """

        let items = DocumentSymbolOutlineExtractor.extract(text: code, filePath: "worker.py")
        #expect(items.map(\.name) == ["MAX_RETRIES", "API_URL", "Worker", "main"])
        #expect(items.map(\.kind) == [.constant, .constant, .class, .function])

        let worker = items[2]
        #expect(worker.line == 5)
        #expect(worker.endLine == 18)
        #expect(worker.children.map(\.name) == ["__init__", "run"])
        #expect(worker.children.map(\.kind) == [.constructor, .method])
        #expect(worker.children[1].keywordLabel == "async def")
        #expect(worker.children[1].children.map(\.name) == ["helper"])
        #expect(worker.children[1].children[0].kind == .function)
    }

    // MARK: - Go

    @Test("Extracts Go structs, interfaces, functions, receiver methods, consts, and vars")
    func goExtraction() {
        let code = """
        package main

        const DefaultPort = 8080
        var GlobalLogger = "stdout"

        const (
            StatusOK = 200
            StatusErr = 500
        )

        type Server struct {
            Port int
        }

        type Handler interface {
            Serve()
        }

        type ID string

        func (s *Server) Start(addr string) error {
            var local = addr
            _ = local
            return nil
        }

        func NewServer(port int) *Server {
            return &Server{Port: port}
        }
        """

        let items = DocumentSymbolOutlineExtractor.extract(text: code, filePath: "server.go")
        #expect(items.map(\.name) == [
            "DefaultPort", "GlobalLogger", "StatusOK", "StatusErr",
            "Server", "Handler", "ID", "(*Server).Start", "NewServer",
        ])
        #expect(items.map(\.kind) == [
            .constant, .variable, .constant, .constant,
            .struct, .interface, .typeAlias, .method, .function,
        ])
        #expect(items[4].keywordLabel == "struct")
        #expect(items[5].keywordLabel == "interface")
        #expect(items[7].keywordLabel == "func")
        #expect(items[7].endLine == 25)
    }

    // MARK: - Markdown

    @Test("Extracts Markdown H1-H6 headings nested properly and ignores fenced code blocks")
    func markdownExtraction() {
        let md = """
        # Overview
        Intro text.

        ```bash
        # not a heading
        ## still not a heading
        ```

        ~~~markdown
        # inside tilde fence
        ~~~

        ### Deep Section
        ## Subsection
        #### Detail
        # Appendix
        """

        let items = DocumentSymbolOutlineExtractor.extract(text: md, filePath: "README.md")
        #expect(items.map(\.name) == ["Overview", "Appendix"])
        #expect(items.map(\.kind) == [.heading, .heading])
        #expect(items[0].keywordLabel == "#")
        #expect(items[0].endLine == 15)

        let overviewChildren = items[0].children
        #expect(overviewChildren.map(\.name) == ["Deep Section", "Subsection"])
        #expect(overviewChildren[0].keywordLabel == "###")
        #expect(overviewChildren[1].keywordLabel == "##")
        #expect(overviewChildren[1].children.map(\.name) == ["Detail"])
        #expect(overviewChildren[1].children[0].keywordLabel == "####")
    }

    // MARK: - JSON / YAML / TOML

    @Test("Extracts JSON, YAML, and TOML hierarchy with max depth 4")
    func structuredConfigExtraction() {
        let jsonc = """
        {
          // "commented": 1
          "compilerOptions": {
            "target": "ES2022",
            "paths": {
              "@app/*": {
                "nested4": {
                  "tooDeep5": true
                }
              }
            }
          },
          "fakeObjectInString": "{ \\"nope\\": 1 }"
        }
        """
        let jsonItems = DocumentSymbolOutlineExtractor.extract(text: jsonc, filePath: "tsconfig.jsonc")
        #expect(jsonItems.map(\.name) == ["compilerOptions", "fakeObjectInString"])
        let compiler = jsonItems[0]
        #expect(compiler.children.map(\.name) == ["target", "paths"])
        let paths = compiler.children[1]
        #expect(paths.children.map(\.name) == ["@app/*"])
        let app = paths.children[0]
        #expect(app.children.map(\.name) == ["nested4"])
        #expect(app.children[0].children.isEmpty) // Depth 5 dropped (max depth 4)

        let yaml = """
        name: CI
        jobs:
          build:
            strategy:
              matrix:
                too_deep: true
            steps:
              - name: Test
                run: |
                  fake_key: value
        """
        let yamlItems = DocumentSymbolOutlineExtractor.extract(text: yaml, filePath: "ci.yml")
        #expect(yamlItems.map(\.name) == ["name", "jobs"])
        let jobs = yamlItems[1]
        let build = jobs.children[0]
        #expect(build.children.map(\.name) == ["strategy", "steps"])
        let strategy = build.children[0]
        #expect(strategy.children.map(\.name) == ["matrix"])
        #expect(strategy.children[0].children.isEmpty) // Depth 5 dropped
        let steps = build.children[1]
        #expect(steps.children.map(\.name) == ["name", "run"])
        #expect(steps.children[1].children.isEmpty) // Block scalar `fake_key: value` ignored

        let toml = """
        [package]
        name = "VibeArbor"
        description = \"\"\"
        [fake.table]
        ignored_key = 1
        \"\"\"
        [package.metadata]
        bundle = "com.vibearbor"
        [[targets]]
        path = "Sources"
        """
        let tomlItems = DocumentSymbolOutlineExtractor.extract(text: toml, filePath: "Cargo.toml")
        #expect(tomlItems.map(\.name) == ["package", "targets"])
        #expect(tomlItems[0].keywordLabel == "table")
        #expect(tomlItems[1].keywordLabel == "array")
        #expect(tomlItems[0].children.map(\.name) == ["name", "description", "package.metadata"])
        #expect(tomlItems[0].children[2].children.map(\.name) == ["bundle"])
        let flatToml = DocumentSymbolOutlineExtractor.flatten(tomlItems).map(\.symbol.name)
        #expect(!flatToml.contains("fake.table"))
        #expect(!flatToml.contains("ignored_key"))
    }

    // MARK: - CSS / SCSS

    @Test("Extracts CSS and SCSS selectors, @media, @keyframes, and --* variables")
    func cssAndScssExtraction() {
        let scss = """
        :root {
          --primary-color: #2563eb;
          --radius-md: 8px;
        }
        @keyframes fadeIn {
          from { opacity: 0; }
          to { opacity: 1; }
        }
        @media (max-width: 768px) {
          .card,
          .panel {
            color: var(--primary-color);
            &.active {
              border-color: red;
            }
          }
        }
        """

        let items = DocumentSymbolOutlineExtractor.extract(text: scss, filePath: "theme.scss")
        #expect(items.map(\.name) == [":root", "fadeIn", "(max-width: 768px)"])
        #expect(items[0].children.map(\.name) == ["--primary-color", "--radius-md"])
        #expect(items[0].children.map(\.kind) == [.variable, .variable])
        #expect(items[1].keywordLabel == "@keyframes")
        #expect(items[1].children.isEmpty)
        #expect(items[2].keywordLabel == "@media")
        #expect(items[2].children.map(\.name) == [".card, .panel"])
        #expect(items[2].children[0].children.map(\.name) == ["&.active"])
    }

    // MARK: - HTML

    @Test("Extracts HTML semantic tags and id attributes while ignoring comments and script/style")
    func htmlExtraction() {
        let html = """
        <!DOCTYPE html>
        <html>
        <head>
          <style>
            .x { color: red; }
          </style>
        </head>
        <body>
          <!-- <section id="commented-out"></section> -->
          <header id="top-bar">
            <nav>Menu</nav>
          </header>
          <main>
            <div class="wrapper">
              <section id="hero">Hero</section>
              <input id="search-box" type="text">
            </div>
          </main>
          <footer>End</footer>
          <script>
            const tpl = '<article id="in-script"></article>';
          </script>
        </body>
        </html>
        """

        let items = DocumentSymbolOutlineExtractor.extract(text: html, filePath: "index.html")
        #expect(items.map(\.name) == ["header#top-bar", "main", "footer"])
        #expect(items[0].children.map(\.name) == ["nav"])
        #expect(items[1].children.map(\.name) == ["section#hero", "input#search-box"])
        let flatNames = DocumentSymbolOutlineExtractor.flatten(items).map(\.symbol.name)
        #expect(!flatNames.contains("section#commented-out"))
        #expect(!flatNames.contains("article#in-script"))
    }

    // MARK: - Shell & SQL

    @Test("Extracts Shell functions and top-level exports, and SQL CREATE statements")
    func shellAndSqlExtraction() {
        let sh = """
        #!/usr/bin/env bash
        export APP_ENV="production"
        function build_app() {
          export LOCAL_VAR="ignored"
          echo "ok"
        }
        run_tests() {
          swift test
        }
        """
        let shItems = DocumentSymbolOutlineExtractor.extract(text: sh, filePath: "ci.sh")
        #expect(shItems.map(\.name) == ["APP_ENV", "build_app", "run_tests"])
        #expect(shItems.map(\.kind) == [.variable, .function, .function])
        #expect(shItems[0].keywordLabel == "export")

        let sql = """
        -- CREATE TABLE fake_comment (id INT);
        CREATE TABLE IF NOT EXISTS public.users (
          id INT PRIMARY KEY
        );
        CREATE OR REPLACE
        FUNCTION get_user(uid INT) RETURNS INT AS $$
        BEGIN
          RETURN uid;
        END;
        $$ LANGUAGE plpgsql;
        CREATE TEMP VIEW active_users AS SELECT * FROM users;
        CREATE UNIQUE INDEX idx_users_id ON public.users (id);
        """
        let sqlItems = DocumentSymbolOutlineExtractor.extract(text: sql, filePath: "schema.sql")
        #expect(sqlItems.map(\.name) == ["public.users", "get_user", "active_users", "idx_users_id"])
        #expect(sqlItems.map(\.keywordLabel) == ["TABLE", "FUNCTION", "VIEW", "INDEX"])
        #expect(sqlItems[1].line == 5)
        #expect(sqlItems[1].endLine == 10)
    }

    // MARK: - Lexical Non-Regression

    @Test("Ignores declarations inside strings and comments across all languages")
    func lexicalNonRegression() {
        let ts = """
        // function commentedLine() {}
        /*
         class CommentedBlock {
           method() {}
         }
        */
        const s = "export class StringClass {}";
        const tpl = `
          export interface StringInterface {}
        `;
        export function realFunc() {}
        """
        #expect(DocumentSymbolOutlineExtractor.extract(text: ts, filePath: "a.ts").map(\.name) == ["realFunc"])

        let swift = """
        // struct CommentedStruct {}
        /* outer /* struct NestedComment {} */ struct StillComment {} */
        let s = "func stringFunc() {}"
        let multi = \"\"\"
        class MultilineStringClass {
            func nope() {}
        }
        \"\"\"
        struct RealStruct {}
        """
        #expect(DocumentSymbolOutlineExtractor.extract(text: swift, filePath: "a.swift").map(\.name) == ["s", "multi", "RealStruct"])

        let py = """
        # def commented_py():
        doc = '''
        class NopeClass:
            def nope_method(self):
                pass
        '''
        def real_py():
            pass
        """
        #expect(DocumentSymbolOutlineExtractor.extract(text: py, filePath: "a.py").map(\.name) == ["real_py"])
    }

    // MARK: - Active Symbol Lookup, Flatten Filtering, Caps & Scale

    @Test("activeSymbolID resolves deepest enclosing symbol across nested members and sibling boundaries")
    func activeSymbolLookup() {
        let swift = """
        class Service {
            let id: String

            func process() {
                let step = 1
                _ = step
            }
        }
        func topHelper() {}
        """
        let items = DocumentSymbolOutlineExtractor.extract(text: swift, filePath: "Service.swift")
        let service = items[0]
        let idProp = service.children[0]
        let processMethod = service.children[1]
        let topHelper = items[1]

        #expect(DocumentSymbolOutlineExtractor.activeSymbolID(in: items, cursorLine: 1) == service.id)
        #expect(DocumentSymbolOutlineExtractor.activeSymbolID(in: items, cursorLine: 2) == idProp.id)
        #expect(DocumentSymbolOutlineExtractor.activeSymbolID(in: items, cursorLine: 3) == service.id)
        #expect(DocumentSymbolOutlineExtractor.activeSymbolID(in: items, cursorLine: 5) == processMethod.id)
        #expect(DocumentSymbolOutlineExtractor.activeSymbolID(in: items, cursorLine: 8) == service.id)
        #expect(DocumentSymbolOutlineExtractor.activeSymbolID(in: items, cursorLine: 9) == topHelper.id)

        // Markdown sections with nil/computed endLines
        let md = """
        # Chapter 1
        Intro
        ## Section A
        Content
        # Chapter 2
        More
        """
        let mdItems = DocumentSymbolOutlineExtractor.extract(text: md, filePath: "doc.md")
        #expect(DocumentSymbolOutlineExtractor.activeSymbolID(in: mdItems, cursorLine: 2) == mdItems[0].id)
        #expect(DocumentSymbolOutlineExtractor.activeSymbolID(in: mdItems, cursorLine: 4) == mdItems[0].children[0].id)
        #expect(DocumentSymbolOutlineExtractor.activeSymbolID(in: mdItems, cursorLine: 6) == mdItems[1].id)
        #expect(DocumentSymbolOutlineExtractor.activeSymbolID(in: mdItems, cursorLine: 0) == nil)
    }

    @Test("flatten filters case-insensitively while preserving ancestor chain and respects maxSymbols cap")
    func flattenFilterAndMaxSymbolsCap() {
        let ts = """
        namespace Domain {
          class UserRepository {
            findUserByEmail() {}
            deleteAll() {}
          }
          class OrderRepository {
            findOrder() {}
          }
        }
        """
        let items = DocumentSymbolOutlineExtractor.extract(text: ts, filePath: "repo.ts")
        let allRows = DocumentSymbolOutlineExtractor.flatten(items)
        #expect(allRows.count == 6)
        #expect(allRows.map(\.depth) == [0, 1, 2, 2, 1, 2])

        let filtered = DocumentSymbolOutlineExtractor.flatten(items, query: "EMAIL")
        #expect(filtered.map(\.symbol.name) == ["Domain", "UserRepository", "findUserByEmail"])
        #expect(filtered.map(\.depth) == [0, 1, 2])

        // maxSymbols cap across nested items
        let capped = DocumentSymbolOutlineExtractor.extract(text: ts, filePath: "repo.ts", maxSymbols: 3)
        let cappedRows = DocumentSymbolOutlineExtractor.flatten(capped)
        #expect(cappedRows.count == 3)
        #expect(cappedRows.map(\.symbol.name) == ["Domain", "UserRepository", "findUserByEmail"])
    }

    @Test("Large >512 KB files truncate safely at UTF-8 boundary and stay within defaultMaxSymbols")
    func largeFilePerformanceAndSafety() {
        // Place multi-byte UTF-8 emojis repeatedly so >512 KB boundary lands near multi-byte characters
        let unit = "func item_\u{1F600}() { let x = \"hello\" }\n"
        let repeatCount = (600 * 1024) / unit.utf8.count
        let largeCode = String(repeating: unit, count: repeatCount)
        #expect(largeCode.utf8.count > DocumentSymbolOutlineExtractor.maxScannedUTF8Bytes)

        let extracted = DocumentSymbolOutlineExtractor.extract(text: largeCode, filePath: "Huge.swift")
        #expect(extracted.count == DocumentSymbolOutlineExtractor.defaultMaxSymbols)
        #expect(Set(extracted.map(\.id)).count == extracted.count)
    }

    // MARK: - Review Regression Tests

    @Test("Handles YAML plain-scalar quotes/contractions and sequence block scalars")
    func yamlPlainScalarContractionsAndSequenceBlockScalar() {
        let yaml = """
        title: It's fine
        note: don't edit
        size: 5" screen
        steps:
          - run: |
              echo hi
              fake_nested: 1
          - name: NextStep
        """
        let items = DocumentSymbolOutlineExtractor.extract(text: yaml, filePath: "workflow.yaml")
        #expect(items.map(\.name) == ["title", "note", "size", "steps"])
        let steps = items[3]
        #expect(steps.children.map(\.name) == ["run", "name"])
        #expect(steps.children[0].children.isEmpty)
        #expect(steps.children[1].children.isEmpty)
    }

    @Test("Handles HTML script raw-text containing '<' and '<!--' before real footer")
    func htmlScriptWithLessThanAndCommentLiteral() {
        let html = """
        <html>
        <body>
          <script>
            for (let i = 0; i < 10; i++) {
              const marker = "<!--";
              const fake = '<section id="nope"></section>';
            }
          </script>
          <footer id="site-footer">Copyright</footer>
        </body>
        </html>
        """
        let tokens = SyntaxLexicalScanner.scan(html, mode: .html)
        #expect(tokens.filter { $0.kind == .comment }.isEmpty)

        let items = DocumentSymbolOutlineExtractor.extract(text: html, filePath: "page.html")
        #expect(items.map(\.name) == ["footer#site-footer"])
        #expect(items[0].line == 9)
    }

    @Test("Handles semicolon-free JS/TS parenthesized expression before arrow function and typed class arrow property")
    func semicolonFreeParenthesizedExprAndTypedClassArrow() {
        let ts = """
        const a = (1)
        const b = (x) => x
        class Panel {
          onClick: (ev: Event) => void = (ev) => {
            return;
          }
        }
        """
        let items = DocumentSymbolOutlineExtractor.extract(text: ts, filePath: "panel.ts")
        #expect(items.map(\.name) == ["b", "Panel"])
        #expect(items[0].endLine == 2)
        #expect(items[1].children.map(\.name) == ["onClick"])
        #expect(items[1].children.map(\.kind) == [.method])
        #expect(items[1].children[0].endLine == 6)
    }

    @Test("Handles SQL non-CREATE line without semicolon followed by CREATE TABLE")
    func sqlNonCreateLineWithoutSemicolonRecovery() {
        let sql = """
        SELECT 1
        CREATE TABLE users (
          id INT PRIMARY KEY
        );
        """
        let items = DocumentSymbolOutlineExtractor.extract(text: sql, filePath: "init.sql")
        #expect(items.map(\.name) == ["users"])
        #expect(items[0].keywordLabel == "TABLE")
        #expect(items[0].line == 2)
        #expect(items[0].endLine == 4)
    }

    @Test("Handles Swift protocol bodyless declarations, Go generic receiver, Python prefixed strings, and duplicate ID disambiguation")
    func protocolGenericReceiverPrefixedStringsAndDuplicateIDs() {
        let swift = """
        protocol ServiceProtocol {
            init(id: Int)
            func fetch()
            var state: Int { get }
        }
        """
        let swiftItems = DocumentSymbolOutlineExtractor.extract(text: swift, filePath: "Proto.swift")
        #expect(swiftItems.count == 1)
        #expect(swiftItems[0].children.map(\.name) == ["init", "fetch", "state"])
        #expect(swiftItems[0].children[0].endLine == 2)
        #expect(swiftItems[0].children[1].endLine == 3)

        let go = """
        func (m *Map[K, V]) Get(key K) V {
            var zero V
            return zero
        }
        """
        let goItems = DocumentSymbolOutlineExtractor.extract(text: go, filePath: "map.go")
        #expect(goItems.map(\.name) == ["(*Map[K, V]).Get"])

        let py = """
        prefix = r"def fake(): pass"
        f_multi = rf'''
        class Fake:
            pass
        '''
        def real_fn():
            pass
        """
        let pyItems = DocumentSymbolOutlineExtractor.extract(text: py, filePath: "prefixed.py")
        #expect(pyItems.map(\.name) == ["real_fn"])

        // Duplicate ID `#2` disambiguation (e.g. Go receiver method or repeated symbol at same line/col)
        let dupCSS = """
        .btn { color: red; } .btn { color: blue; }
        """
        let cssItems = DocumentSymbolOutlineExtractor.extract(text: dupCSS, filePath: "dup.css")
        #expect(cssItems.count == 2)
        // Both have distinct IDs even if line/name match
        #expect(Set(cssItems.map(\.id)).count == 2)

        let sameColMarkdown = "# Same\n"
        _ = sameColMarkdown
        let dupRowIDs = DocumentSymbolOutlineExtractor.extract(
            text: """
            class A {
                init() {}
                init() {}
            }
            """,
            filePath: "Dup.swift"
        )
        #expect(dupRowIDs[0].children.count == 2)
        #expect(Set(dupRowIDs[0].children.map(\.id)).count == 2)

        // Ensure `#2` suffix triggers when exact kind:name:line:col collides
        let collidingCSS = ":root { --x: 1; } :root { --x: 2; }"
        let collidingItems = DocumentSymbolOutlineExtractor.extract(text: collidingCSS, filePath: "c.css")
        #expect(collidingItems.count == 2)
        #expect(Set(collidingItems.map(\.id)).count == 2)
    }

    @Test("SyntaxLexicalScanner sub-range slicing returns exact global UTF-16 offsets for python, go, yaml, html")
    func lexicalScannerSubRangeForNewModes() {
        let py = "x = 1\ny = 'a # b' # c"
        let pyPrefix = ("x = 1\n" as NSString).length
        let pyTokens = SyntaxLexicalScanner.scan(
            py,
            in: EditorTextRange(location: pyPrefix, length: (py as NSString).length - pyPrefix),
            mode: .python
        )
        #expect(pyTokens.map { (py as NSString).substring(with: $0.range.nsRange) } == ["'a # b'", "# c"])

        let go = "package p\nvar s = `a // b` /* c */"
        let goPrefix = ("package p\n" as NSString).length
        let goTokens = SyntaxLexicalScanner.scan(
            go,
            in: EditorTextRange(location: goPrefix, length: (go as NSString).length - goPrefix),
            mode: .go
        )
        #expect(goTokens.map { (go as NSString).substring(with: $0.range.nsRange) } == ["`a // b`", "/* c */"])

        let yaml = "a: 1\nb: 'c # d' # e"
        let yamlPrefix = ("a: 1\n" as NSString).length
        let yamlTokens = SyntaxLexicalScanner.scan(
            yaml,
            in: EditorTextRange(location: yamlPrefix, length: (yaml as NSString).length - yamlPrefix),
            mode: .yaml
        )
        #expect(yamlTokens.map { (yaml as NSString).substring(with: $0.range.nsRange) } == ["'c # d'", "# e"])

        let html = "<div></div>\n<p id=\"x\"><!-- c --></p>"
        let htmlPrefix = ("<div></div>\n" as NSString).length
        let htmlTokens = SyntaxLexicalScanner.scan(
            html,
            in: EditorTextRange(location: htmlPrefix, length: (html as NSString).length - htmlPrefix),
            mode: .html
        )
        #expect(htmlTokens.map { (html as NSString).substring(with: $0.range.nsRange) } == [#""x""#, "<!-- c -->"])
    }
}
