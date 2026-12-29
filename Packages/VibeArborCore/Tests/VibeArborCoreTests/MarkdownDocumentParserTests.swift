import Foundation
import Testing
@testable import VibeArborCore

@Suite("MarkdownDocumentParser GFM & Security Tests")
struct MarkdownDocumentParserTests {
    @Test("isMarkdownFile recognizes .md, .markdown, and .mdx case-insensitively")
    func markdownExtensionDetection() {
        #expect(MarkdownDocumentParser.isMarkdownFile(path: "/repo/README.md"))
        #expect(MarkdownDocumentParser.isMarkdownFile(path: "/repo/CHANGELOG.MARKDOWN"))
        #expect(MarkdownDocumentParser.isMarkdownFile(path: "/repo/docs/guide.mdx"))
        #expect(!MarkdownDocumentParser.isMarkdownFile(path: "/repo/src/App.tsx"))
        #expect(!MarkdownDocumentParser.isMarkdownFile(path: "/repo/package.json"))
    }

    @Test("Parses headings H1-H6, paragraphs, and thematic breaks")
    func headingsParagraphsAndThematicBreaks() {
        let md = """
        # Heading 1
        ## Heading 2
        ### Heading 3
        #### Heading 4
        ##### Heading 5
        ###### Heading 6 ###

        First paragraph line one
        line two.

        ---

        ***

        ___
        """
        let blocks = MarkdownDocumentParser.parse(md)
        #expect(blocks == [
            .heading(level: 1, text: "Heading 1"),
            .heading(level: 2, text: "Heading 2"),
            .heading(level: 3, text: "Heading 3"),
            .heading(level: 4, text: "Heading 4"),
            .heading(level: 5, text: "Heading 5"),
            .heading(level: 6, text: "Heading 6"),
            .paragraph(text: "First paragraph line one line two."),
            .thematicBreak,
            .thematicBreak,
            .thematicBreak,
        ])
    }

    @Test("Parses fenced code blocks with backticks, tildes, variable fence length, and unclosed EOF")
    func fencedCodeBlocks() {
        let md = """
        ```ts
        const x: number = 42;
        ```

        ~~~~bash
        echo "hello"
        ~~~
        echo "still inside 4-tilde fence"
        ~~~~

        ```json
        {"unclosed": true}
        """
        let blocks = MarkdownDocumentParser.parse(md)
        #expect(blocks == [
            .codeBlock(language: "ts", code: "const x: number = 42;"),
            .codeBlock(language: "bash", code: "echo \"hello\"\n~~~\necho \"still inside 4-tilde fence\""),
            .codeBlock(language: "json", code: "{\"unclosed\": true}"),
        ])
    }

    @Test("Parses GFM tables with alignments, escaped pipes, and multiple rows")
    func gfmTables() {
        let md = """
        | Feature | Status | Count | Notes |
        | :--- | :---: | ---: | --- |
        | Parser | Ready | 12 | Supports \\| pipes |
        | Preview | Live | 3 | Fast |
        """
        let blocks = MarkdownDocumentParser.parse(md)
        #expect(blocks == [
            .table(
                headers: ["Feature", "Status", "Count", "Notes"],
                alignments: [.left, .center, .right, .none],
                rows: [
                    ["Parser", "Ready", "12", "Supports | pipes"],
                    ["Preview", "Live", "3", "Fast"],
                ]
            ),
        ])
    }

    @Test("Parses ordered, unordered, and GFM task lists")
    func listsAndTaskCheckboxes() {
        let md = """
        - Alpha
        * Beta
        + Gamma

        1. First
        2. Second

        - [ ] Todo item
        - [x] Done lowercase
        - [X] Done uppercase
        """
        let blocks = MarkdownDocumentParser.parse(md)
        #expect(blocks == [
            .list(ordered: false, items: [
                MarkdownListItem(text: "Alpha", isChecked: nil),
                MarkdownListItem(text: "Beta", isChecked: nil),
                MarkdownListItem(text: "Gamma", isChecked: nil),
            ]),
            .list(ordered: true, items: [
                MarkdownListItem(text: "First", isChecked: nil),
                MarkdownListItem(text: "Second", isChecked: nil),
            ]),
            .list(ordered: false, items: [
                MarkdownListItem(text: "Todo item", isChecked: false),
                MarkdownListItem(text: "Done lowercase", isChecked: true),
                MarkdownListItem(text: "Done uppercase", isChecked: true),
            ]),
        ])
    }

    @Test("Parses blockquotes and all 5 GitHub alert types case-insensitively")
    func blockquotesAndGitHubAlerts() {
        let md = """
        > Standard quote line 1
        > Standard quote line 2

        > [!NOTE]
        > Note details

        > [!tip]
        > Tip details

        > [!IMPORTANT]
        > Important details

        > [!WARNING]
        > Warning details

        > [!CAUTION]
        > Caution details
        """
        let blocks = MarkdownDocumentParser.parse(md)
        #expect(blocks == [
            .blockquote(text: "Standard quote line 1\nStandard quote line 2"),
            .alert(kind: .note, text: "Note details"),
            .alert(kind: .tip, text: "Tip details"),
            .alert(kind: .important, text: "Important details"),
            .alert(kind: .warning, text: "Warning details"),
            .alert(kind: .caution, text: "Caution details"),
        ])
    }

    @Test("Parses standalone images")
    func standaloneImageExtraction() {
        let md = """
        ![Architecture diagram](./assets/arch.png)
        """
        let blocks = MarkdownDocumentParser.parse(md)
        #expect(blocks == [
            .image(alt: "Architecture diagram", source: "./assets/arch.png"),
        ])
    }

    @Test("resolveLocalImagePath allows workspace images and blocks traversals, schemes, symlinks, and non-images")
    func localImagePathSandboxing() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-md-img-\(UUID().uuidString)", isDirectory: true)
        let workspaceDir = tempRoot.appendingPathComponent("workspace", isDirectory: true)
        let docsDir = workspaceDir.appendingPathComponent("docs", isDirectory: true)
        let assetsDir = workspaceDir.appendingPathComponent("assets", isDirectory: true)
        let outsideDir = tempRoot.appendingPathComponent("outside", isDirectory: true)

        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let validImage = assetsDir.appendingPathComponent("diagram.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: validImage)

        let textFile = assetsDir.appendingPathComponent("notes.txt")
        try Data("plain text".utf8).write(to: textFile)

        let outsideImage = outsideDir.appendingPathComponent("secret.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: outsideImage)

        let escapingSymlink = assetsDir.appendingPathComponent("escape.png")
        try FileManager.default.createSymbolicLink(at: escapingSymlink, withDestinationURL: outsideImage)

        let docFile = docsDir.appendingPathComponent("README.md").path
        let rootDocFile = workspaceDir.appendingPathComponent("README.md").path

        // Valid relative image inside workspace (with query/fragment)
        let resolved = MarkdownDocumentParser.resolveLocalImagePath(
            source: "../assets/diagram.png?v=1#section",
            relativeToFile: docFile,
            workspaceRoot: workspaceDir.path
        )
        #expect(resolved != nil)
        #expect(resolved?.hasSuffix("/assets/diagram.png") == true)

        // Traversals & absolute paths escaping workspaceRoot
        #expect(MarkdownDocumentParser.resolveLocalImagePath(
            source: "../outside/secret.png",
            relativeToFile: rootDocFile,
            workspaceRoot: workspaceDir.path
        ) == nil)
        #expect(MarkdownDocumentParser.resolveLocalImagePath(
            source: "../../outside/secret.png",
            relativeToFile: docFile,
            workspaceRoot: workspaceDir.path
        ) == nil)
        #expect(MarkdownDocumentParser.resolveLocalImagePath(
            source: outsideImage.path,
            relativeToFile: docFile,
            workspaceRoot: workspaceDir.path
        ) == nil)

        // Escaping symlink
        #expect(MarkdownDocumentParser.resolveLocalImagePath(
            source: "../assets/escape.png",
            relativeToFile: docFile,
            workspaceRoot: workspaceDir.path
        ) == nil)

        // Remote / dangerous schemes and empty source
        #expect(MarkdownDocumentParser.resolveLocalImagePath(
            source: "https://example.com/logo.png",
            relativeToFile: docFile,
            workspaceRoot: workspaceDir.path
        ) == nil)
        #expect(MarkdownDocumentParser.resolveLocalImagePath(
            source: "data:image/png;base64,AAAA",
            relativeToFile: docFile,
            workspaceRoot: workspaceDir.path
        ) == nil)
        #expect(MarkdownDocumentParser.resolveLocalImagePath(
            source: "javascript:alert(1).png",
            relativeToFile: docFile,
            workspaceRoot: workspaceDir.path
        ) == nil)
        #expect(MarkdownDocumentParser.resolveLocalImagePath(
            source: "file:///etc/passwd.png",
            relativeToFile: docFile,
            workspaceRoot: workspaceDir.path
        ) == nil)
        #expect(MarkdownDocumentParser.resolveLocalImagePath(
            source: "",
            relativeToFile: docFile,
            workspaceRoot: workspaceDir.path
        ) == nil)

        // Non-image extension
        #expect(MarkdownDocumentParser.resolveLocalImagePath(
            source: "../assets/notes.txt",
            relativeToFile: docFile,
            workspaceRoot: workspaceDir.path
        ) == nil)

        // Protocol-relative URL & NUL byte rejection
        #expect(MarkdownDocumentParser.resolveLocalImagePath(
            source: "//example.com/logo.png",
            relativeToFile: docFile,
            workspaceRoot: workspaceDir.path
        ) == nil)
        #expect(MarkdownDocumentParser.resolveLocalImagePath(
            source: "../assets/diagram.png\0.png",
            relativeToFile: docFile,
            workspaceRoot: workspaceDir.path
        ) == nil)

        // Symlink inside workspace pointing to a non-image .txt file must be rejected
        let txtSymlink = assetsDir.appendingPathComponent("disguised.png")
        try FileManager.default.createSymbolicLink(at: txtSymlink, withDestinationURL: textFile)
        #expect(MarkdownDocumentParser.resolveLocalImagePath(
            source: "../assets/disguised.png",
            relativeToFile: docFile,
            workspaceRoot: workspaceDir.path
        ) == nil)

        // Filename containing apostrophe without preceding whitespace (`bob's-diagram.png`) is preserved
        let apostropheImage = assetsDir.appendingPathComponent("bob's-diagram.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: apostropheImage)
        let apostropheResolved = MarkdownDocumentParser.resolveLocalImagePath(
            source: "../assets/bob's-diagram.png \"Diagram Title\"",
            relativeToFile: docFile,
            workspaceRoot: workspaceDir.path
        )
        #expect(apostropheResolved?.hasSuffix("/assets/bob's-diagram.png") == true)
    }

    @Test("GFM table rows pad missing cells and truncate extra cells")
    func tableMissingAndExtraCells() {
        let md = """
        | A | B | C |
        | --- | --- | --- |
        | 1 |
        | 1 | 2 | 3 | 4 | 5 |
        """
        let blocks = MarkdownDocumentParser.parse(md)
        #expect(blocks == [
            .table(
                headers: ["A", "B", "C"],
                alignments: [.none, .none, .none],
                rows: [
                    ["1", "", ""],
                    ["1", "2", "3"],
                ]
            ),
        ])
    }

    @Test("Image followed by trailing caption text is parsed as paragraph rather than broken image")
    func imageWithTrailingCaptionIsParagraph() {
        let md = "![alt](a.png) (caption)"
        let blocks = MarkdownDocumentParser.parse(md)
        #expect(blocks == [
            .paragraph(text: "![alt](a.png) (caption)"),
        ])
    }

    @Test("Parses inline and empty GitHub alerts")
    func inlineAndEmptyGitHubAlerts() {
        let md = """
        > [!NOTE] inline text

        > [!WARNING]
        """
        let blocks = MarkdownDocumentParser.parse(md)
        #expect(blocks == [
            .alert(kind: .note, text: "inline text"),
            .alert(kind: .warning, text: ""),
        ])
    }
}
