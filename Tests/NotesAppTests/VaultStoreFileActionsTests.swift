import PDFKit
import WebKit
import SwiftUI
import XCTest
@testable import NotesApp

@MainActor
final class VaultStoreFileActionsTests: XCTestCase {
    private var tempRoot: URL!
    private var vaultRoot: URL!
    private var trashRoot: URL!
    private var defaultsSuiteName: String!
    private var testDefaults: UserDefaults!
    private var revealedURLs: [URL] = []
    private var copiedStrings: [String] = []

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("slate-file-actions-tests-\(UUID().uuidString)")
        vaultRoot = tempRoot.appendingPathComponent("vault")
        trashRoot = tempRoot.appendingPathComponent("trash")
        try FileManager.default.createDirectory(at: vaultRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)

        defaultsSuiteName = "app.slate.tests.\(UUID().uuidString)"
        testDefaults = UserDefaults(suiteName: defaultsSuiteName)!
        revealedURLs = []
        copiedStrings = []
    }

    override func tearDown() async throws {
        if let suite = defaultsSuiteName {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    @discardableResult
    private func writeNote(_ relPath: String, content: String = "# Note\n", in root: URL? = nil) throws -> URL {
        let base = root ?? vaultRoot!
        let url = base.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func makeStore(
        vault: URL? = nil,
        flushEditor: ((@escaping @MainActor (Bool) -> Void) -> Void)? = nil
    ) -> VaultStore {
        let trashDir = trashRoot!
        return VaultStore(
            initialVaultURL: vault ?? vaultRoot,
            defaults: testDefaults,
            startWatching: false,
            flushEditor: flushEditor,
            trashItem: { url in
                let dest = FolderMover.uniqueURL(
                    for: trashDir.appendingPathComponent(url.lastPathComponent),
                    isDirectory: FolderMover.isRealDirectory(at: url)
                )
                try FileManager.default.moveItem(at: url, to: dest)
                return dest
            },
            revealInFinder: { [weak self] url in
                self?.revealedURLs.append(url)
            },
            copyToPasteboard: { [weak self] text in
                self?.copiedStrings.append(text)
            }
        )
    }

    private func bundledEditor(for store: VaultStore) async throws -> WKWebView {
        let bridge = store.editorController
        let config = WebEditorView.configuration(for: store)
        let coordinator = WebEditorView.Coordinator(store: store, controller: bridge)
        config.userContentController.add(coordinator, name: "notesBridge")
        config.userContentController.addScriptMessageHandler(coordinator, contentWorld: .page, name: "saveImages")
        let web = ImageDropWebView(frame: CGRect(x: 0, y: 0, width: 700, height: 500), configuration: config)
        web.coordinator = coordinator
        bridge.attach(webView: web)
        bridge.setWikiLinks(store.wikiLinks)
        bridge.loadDocument(markdown: store.editorText, path: try XCTUnwrap(store.selectedNoteID),
                            readOnly: false, generation: store.editorLoadGeneration)
        web.load(URLRequest(url: URL(string: "notes-editor://app/index.html")!))
        for _ in 0..<100 where !bridge.isReady { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(bridge.isReady)
        return web
    }

    private static let pasteScript = """
        const editor = document.querySelector('.ProseMirror');
        editor.focus();
        editor.dispatchEvent(new FocusEvent('focus'));
        const paste = (text, html, mode) => {
          const data = new DataTransfer();
          data.setData('text/plain', text);
          if (html) data.setData('text/html', html);
          if (mode) data.setData('vscode-editor-data', JSON.stringify({mode}));
          editor.dispatchEvent(new ClipboardEvent('paste', {clipboardData: data, bubbles: true, cancelable: true}));
        };
        const replace = async (selector, text, html) => {
          const target = editor.querySelector(selector).firstChild;
          const changed = new Promise(resolve => document.addEventListener('selectionchange', resolve, {once: true}));
          getSelection().setBaseAndExtent(target, 0, target, target.length);
          await changed;
          paste(text, html);
        };
        """

    private static let mouseScript = """
        const clickLink = (link, detail = 1, drag = false) => {
          const {left, width, top, height} = link.getBoundingClientRect();
          const send = (type, offset, buttons) => link.dispatchEvent(new MouseEvent(type, {
            bubbles: true, cancelable: true, view: window, detail, buttons,
            clientX: left + offset, clientY: top + height / 2
          }));
          send('mousedown', width / 4, 1);
          const end = drag ? width * 3 / 4 : width / 4;
          if (drag) send('mousemove', end, 1);
          send('mouseup', end, 0);
          return !send('click', end, 0);
        };
        """

    private func assertEditorScroll(_ web: WKWebView, at selector: String?, line: UInt = #line) async throws {
        let condition = selector.map {
            "scrollY > 0 && Math.abs(document.querySelector('\($0)')?.getBoundingClientRect().top) < 2"
        } ?? "scrollY === 0"
        for _ in 0..<100 {
            if try await web.evaluateJavaScript(condition) as? Bool == true { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Editor didn't scroll to \(selector ?? "top")", line: line)
    }

    func testMarkdownLinksResolveOnlyExactVaultPaths() throws {
        try writeNote("Docs/Start.md")
        try writeNote("Docs/Café #1.md")
        try writeNote("Root.md")
        try writeNote("Elsewhere/Docs/Missing.md")
        let store = makeStore()
        store.openWikiLink("Docs/Start")
        var external: [String] = []
        func click(_ href: String) {
            store.openMarkdownLink(href) { external.append($0.absoluteString) }
        }
        for target in ["Missing.md", "Root.md", "../../Root.md", "%2e%2e/../Root.md", "/../Root.md"] {
            store.toast = nil
            click(target)
            XCTAssertEqual(store.selectedNoteID, "Docs/Start.md")
            let decoded = try XCTUnwrap(target.removingPercentEncoding)
            XCTAssertEqual(store.toast?.text, "Note not found: \"\(decoded)\"")
        }
        click("./Café%20%231.md#Heading%20One")
        XCTAssertEqual(store.selectedNoteID, "Docs/Café #1.md")
        click("../Root.md")
        XCTAssertEqual(store.selectedNoteID, "Root.md")
        click("Docs/Start.md")
        XCTAssertEqual(store.selectedNoteID, "Docs/Start.md")
        click("/Root.md")
        XCTAssertEqual(store.selectedNoteID, "Root.md")
        let urls = ["https://example.com/Root.md#notes", "//example.org/Root.md", "file.pdf#page=4"]
        urls.forEach(click)
        XCTAssertEqual(external, urls)
    }

    func testDeletedLinkTargetsShowToastButReadErrorsAndRowSelectionShowBanner() throws {
        try writeNote("Start.md")
        let target = try writeNote("Other Note.md")
        let store = makeStore()
        store.openWikiLink("Start")
        let row = try XCTUnwrap(store.allNotes.first { $0.id == "Other Note.md" })
        try FileManager.default.removeItem(at: target)

        store.openMarkdownLink("Other%20Note.md#plan") { _ in XCTFail("Opened externally") }
        XCTAssertEqual(store.toast?.text, "Note not found: \"Other Note.md\"")
        XCTAssertNil(store.errorBanner)
        store.openWikiLink("Other Note")
        XCTAssertEqual(store.toast?.text, "Note not found: \"Other Note\"")
        XCTAssertNil(store.errorBanner)
        XCTAssertEqual(store.selectedNoteID, "Start.md")

        store.toast = nil
        store.selectNote(row)
        XCTAssertNotNil(store.errorBanner)
        XCTAssertNil(store.toast)
        store.errorBanner = nil
        try Data([0xff]).write(to: target)
        store.openWikiLink("Other Note")
        XCTAssertNotNil(store.errorBanner)
        XCTAssertNil(store.toast)
        XCTAssertEqual(store.selectedNoteID, "Start.md")
    }

    func testLinkTargetRemovedFromIndexDuringFlushShowsToast() throws {
        try writeNote("Start.md")
        let target = try writeNote("Other Note.md")
        var finish: (@MainActor (Bool) -> Void)?
        let store = makeStore { finish = $0 }
        store.openWikiLink("Start")
        store.reloadSelectedNoteFromDisk()
        store.openMarkdownLink("Other%20Note.md#plan") { _ in XCTFail("Opened externally") }
        try FileManager.default.removeItem(at: target)
        store.reloadVault()
        XCTAssertFalse(store.allNotes.contains { $0.id == "Other Note.md" })
        try XCTUnwrap(finish)(true)
        XCTAssertEqual(store.toast?.text, "Note not found: \"Other Note.md\"")
        XCTAssertNil(store.errorBanner)
        XCTAssertEqual(store.selectedNoteID, "Start.md")
    }

    func testRenderedLinksPreferMarkdownSlugsAndWikiTextAndSkipRawTags() async throws {
        let filler = String(repeating: "Paragraph\n\n", count: 40)
        try writeNote("Plan.md", content: """
            [Duplicate](#foo-1) [[#foo-1]] [Key](#press-enter) [[#Press Enter]]
            [Image](#-roadmap) [[#Badge Roadmap]] [HTML](#-co) [[#Plans]] [Reference](#read-more)

            \(filler)## Foo

            ## Foo

            ## Foo-1

            ### Press <kbd>Enter</kbd>

            ## ![Badge](badge.png) Roadmap

            ## <img src="badge.png"> CO²

            ## %%draft%% Plans

            ## [Read more][ref]

            \(filler)
            [ref]: Other.md
            """)
        let store = makeStore()
        store.openWikiLink("Plan")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        for (link, index, selector) in [
            ("a.md-link", 0, "h2:nth-of-type(2)"),
            ("a.md-link", 1, "h3"),
            ("a.md-link", 2, "h2:nth-of-type(4)"),
            ("a.md-link", 3, "h2:nth-of-type(5)"),
            ("a.md-link", 4, "h2:nth-of-type(7)"),
            (".wiki-link", 0, "h2:nth-of-type(3)"),
            (".wiki-link", 1, "h3"),
            (".wiki-link", 2, "h2:nth-of-type(4)"),
            (".wiki-link", 3, "h2:nth-of-type(6)")
        ] {
            _ = try await web.evaluateJavaScript("document.querySelectorAll('\(link)')[\(index)].click()")
            try await assertEditorScroll(web, at: selector)
        }
        let text = try await web.evaluateJavaScript("document.querySelector('h3').textContent")
        XCTAssertEqual(text as? String, "Press <kbd>Enter</kbd>")
    }

    func testRenderedLinksUseVisibleReferenceHeadingLabels() async throws {
        let filler = String(repeating: "Paragraph\n\n", count: 40)
        try writeNote("Plan.md", content: """
            [Go](#setup) [Duplicate](#setup-1) [Exact](#Read%20More!) [[#Read More!]]
            [Image](#-roadmap) [[#Badge Roadmap]]

            \(filler)## [_Setup_][guide]

            ## Setup

            ## [**Read** `More`!][]

            ## ![<kbd>Badge</kbd>][guide] Roadmap

            \(filler)
            [guide]: https://example.org
            [**Read** `More`!]: Other.md
            """)
        let store = makeStore()
        store.openWikiLink("Plan")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        for (link, index, heading) in [
            ("a.md-link", 0, 1), ("a.md-link", 1, 2), ("a.md-link", 2, 3),
            ("a.md-link", 3, 4), (".wiki-link", 0, 3), (".wiki-link", 1, 4)
        ] {
            _ = try await web.evaluateJavaScript("document.querySelectorAll('\(link)')[\(index)].click()")
            try await assertEditorScroll(web, at: "h2:nth-of-type(\(heading))")
        }
        XCTAssertEqual(store.headings.map(\.text), ["Setup", "Setup", "Read More!", "Badge Roadmap"])
    }

    func testJumpImmediatelyAfterPastingReferenceHeading() async throws {
        let filler = String(repeating: "Paragraph\n\n", count: 40)
        try writeNote("Plan.md", content: "[Go](#setup)\n\n" + filler + "***\n\nreplace\n\n" + filler)
        let store = makeStore()
        store.openWikiLink("Plan")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        _ = try await web.callAsyncJavaScript("""
            \(Self.pasteScript)
            await replace('hr + p', '## [Setup][guide]\\n\\n[guide]: https://example.org');
            editor.querySelector('a.md-link').click();
            """, arguments: [:], in: nil, contentWorld: .page)
        try await assertEditorScroll(web, at: "h2")
    }

    func testReferenceHeadingJumpsBeforeSaveAfterSaveAndOnReopen() async throws {
        let filler = String(repeating: "Paragraph\n\n", count: 60)
        let original = "[Go](#setup) [Next](#setup-1)\n\n" + filler + "## [Setup][guide]\n\nreplace\n\n" + filler
        let paste = "## [Setup][guide]\n\n[guide]: https://example.org"
        let expected = original.replacingOccurrences(of: "replace", with: paste)
        let note = try writeNote("Plan.md", content: original)
        for reopen in [false, true] {
            let store = makeStore()
            store.openWikiLink("Plan")
            let web = try await bundledEditor(for: store)
            defer { store.editorController.detach(webView: web) }
            if !reopen {
                _ = try await web.callAsyncJavaScript("""
                    \(Self.pasteScript)
                    await replace('h2 + p', markdown);
                    editor.querySelector('a.md-link').click();
                    """, arguments: ["markdown": paste], in: nil, contentWorld: .page)
                try await assertEditorScroll(web, at: "h2:first-of-type")
                await flush(store.editorController)
                XCTAssertEqual(try NoteFile.read(note), expected)
            }
            _ = try await web.evaluateJavaScript("document.querySelectorAll('a.md-link')[1].click()")
            try await assertEditorScroll(web, at: "h2:nth-of-type(2)")
            _ = try await web.evaluateJavaScript("document.querySelector('a.md-link').click()")
            try await assertEditorScroll(web, at: "h2:first-of-type")
            XCTAssertEqual(store.headings.map(\.text), ["Setup", "Setup"])
            await flush(store.editorController)
            XCTAssertEqual(try NoteFile.read(note), expected)
        }
    }

    func testReferenceHeadingJumpKeepsCodeLiteralAndPasteUndoable() async throws {
        let filler = String(repeating: "Paragraph\n\n", count: 60)
        try writeNote("Plan.md", content: """
            [Go](#setup)

            \(filler)## `[Setup][guide]`

            > ### [Setup][guide]

            replace

            \(filler)
            """)
        let store = makeStore()
        store.openWikiLink("Plan")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        _ = try await web.callAsyncJavaScript("""
            \(Self.pasteScript)
            await replace('blockquote + p', '## [Setup][guide]\\n\\n[guide]: https://example.org');
            editor.querySelector('a.md-link').click();
            """, arguments: [:], in: nil, contentWorld: .page)
        try await assertEditorScroll(web, at: "blockquote h3")
        XCTAssertEqual(store.headings.map(\.text), ["[Setup][guide]", "Setup", "Setup"])
        let undone = try await web.callAsyncJavaScript("""
            \(Self.pasteScript)
            const tiptap = editor.editor;
            return tiptap.commands.undo() && editor.querySelector('blockquote + p')?.textContent === 'replace'
              && !editor.querySelector('[data-raw-block]') && !tiptap.can().undo();
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(undone as? Bool, true)
    }

    func testTableCellFormattingDoesNotShiftReferenceHeadingTargets() async throws {
        let filler = String(repeating: "Paragraph\n\n", count: 40)
        try writeNote("Plan.md", content: """
            [Go](#setup)

            | Name |
            | --- |
            | Cell |

            \(filler)## [Setup][guide]

            replace

            \(filler)
            """)
        let store = makeStore()
        store.openWikiLink("Plan")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        _ = try await web.callAsyncJavaScript("""
            \(Self.pasteScript)
            const tiptap = editor.editor;
            const pos = tiptap.view.posAtDOM(editor.querySelector('td p'), 0);
            tiptap.chain().setTextSelection(pos).setHeading({ level: 3 }).run();
            await replace('h2 + p', '## [Setup][guide]\\n\\n[guide]: https://example.org');
            editor.querySelector('a.md-link').click();
            """, arguments: [:], in: nil, contentWorld: .page)
        try await assertEditorScroll(web, at: "h2:first-of-type")
        XCTAssertEqual(store.headings.map(\.text), ["Setup", "Setup"])
        store.editorController.scrollToHeading(1)
        try await assertEditorScroll(web, at: "h2:nth-of-type(2)")
    }

    func testReferenceHeadingJumpAfterRemovingDefinition() async throws {
        let filler = String(repeating: "Paragraph\n\n", count: 60)
        try writeNote("Plan.md", content: """
            [Go](#setup)

            \(filler)## [Setup][guide]

            ## Setup

            [guide]: https://example.org

            \(filler)
            """)
        let store = makeStore()
        store.openWikiLink("Plan")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        _ = try await web.evaluateJavaScript("document.querySelector('a.md-link').click()")
        try await assertEditorScroll(web, at: "h2:first-of-type")
        _ = try await web.callAsyncJavaScript("""
            \(Self.pasteScript)
            const tiptap = editor.editor;
            tiptap.state.doc.forEach((node, pos) => {
              if (node.type.name === 'rawBlock') tiptap.commands.deleteRange({from: pos, to: pos + node.nodeSize});
            });
            editor.querySelector('a.md-link').click();
            """, arguments: [:], in: nil, contentWorld: .page)
        try await assertEditorScroll(web, at: "h2:nth-of-type(2)")
        XCTAssertEqual(store.headings.map(\.text), ["[Setup][guide]", "Setup"])
    }

    func testRenderedLinksIgnoreDragsAndSecondClicks() async throws {
        try writeNote("Plan.md", content: "[Select some text](#one) [[#Two|Wiki label]] [![Badge](badge.png)](#three)")
        let store = makeStore()
        store.openWikiLink("Plan")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        let result = try await web.callAsyncJavaScript("""
            \(Self.mouseScript)
            const opened = [];
            window.webkit.messageHandlers.notesBridge.postMessage = msg => {
              if (msg.type === 'openMarkdownLink') opened.push(msg.target);
              if (msg.type === 'openWikiLink') opened.push(msg.heading);
            };
            const label = document.querySelector('a.md-link');
            const wiki = document.querySelector('.wiki-link');
            if (!clickLink(label, 1, true)) return ['uncanceled drag click'];
            if (!getSelection().toString()) return ['no drag selection'];
            for (const link of [label, wiki]) {
              if (!clickLink(link) || !clickLink(link, 2)) return ['uncanceled click'];
            }
            if (!clickLink(document.querySelector('a.md-link img'))) return ['uncanceled image click'];
            label.click();
            return opened;
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? [String], ["#one", "Two", "#three", "#one"])
    }

    func testRenderedNoteLinksFlushAndJumpAfterLoad() async throws {
        let filler = String(repeating: "Paragraph\n\n", count: 40)
        try writeNote("Folder/Other Note.md", content: "# Other\n\n\(filler)## Next **Steps!**\n\n\(filler)")
        try writeNote("Folder/Other.md", content: "# Other\n")
        for (link, destination) in [
            ("[Other](Folder/Other.md)", "Folder/Other.md"),
            ("[[Other Note#Next Steps!|Other]]", "Folder/Other Note.md"),
            ("[Other](Folder/Other%20Note.md#next-steps)", "Folder/Other Note.md")
        ] {
            let source = try writeNote("Start.md", content: "\(link) [[Missing]]\n\nreplace\n")
            let store = makeStore()
            store.openWikiLink("Start")
            let bridge = store.editorController
            let web = try await bundledEditor(for: store)
            defer { bridge.detach(webView: web) }
            _ = try await web.callAsyncJavaScript("""
                \(Self.pasteScript)
                \(Self.mouseScript)
                await replace('p:last-child', 'saved');
                clickLink(editor.querySelector('.wiki-link, a.md-link'));
                """, arguments: [:], in: nil, contentWorld: .page)
            for _ in 0..<100 where store.selectedNoteID == "Start.md" { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(store.selectedNoteID, destination, link)
            XCTAssertEqual(try NoteFile.read(source), "\(link) [[Missing]]\n\nsaved\n")
            // The old document can still receive clicks before SwiftUI updates the editor.
            _ = try await web.evaluateJavaScript("document.querySelector('[data-wiki-link=Missing]').click()")
            // Supply the selected document as SwiftUI would on the next update.
            bridge.loadDocument(markdown: store.editorText, path: try XCTUnwrap(store.selectedNoteID),
                                readOnly: false, generation: store.editorLoadGeneration)
            try await assertEditorScroll(web, at: link.contains("#") ? "h2" : nil)
            XCTAssertNil(store.toast)
        }
    }

    func testLinkedNoteTopJumpPreservesLeadingRuleOnPaste() async throws {
        try writeNote("Start.md")
        try writeNote("Plan.md", content: "***\n\n# Plan\n")
        for link in ["Plan#missing", "Plan"] {
            let store = makeStore()
            store.openWikiLink("Start")
            store.openWikiLink(link)
            let web = try await bundledEditor(for: store)
            defer { store.editorController.detach(webView: web) }
            for _ in 0..<100 where store.headings.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
            let title = try await web.callAsyncJavaScript("""
                \(Self.pasteScript)
                paste('New ');
                return editor.querySelector('hr:first-child + h1')?.textContent;
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(title as? String, "New Plan", link)
        }
    }

    func testRenderedSameNoteLinksUseLiveHeadingsAndPreserveUndo() async throws {
        let filler = String(repeating: "Paragraph\n\n", count: 40)
        try writeNote("Plan.md", content: """
            [Next](#New%20Étape) [[Plan#missing]] [[#new-étape|Next]]

            \(filler)## Old

            \(filler)
            """)
        let store = makeStore()
        store.openWikiLink("Plan")
        let generation = store.editorLoadGeneration
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        _ = try await web.callAsyncJavaScript("""
            \(Self.pasteScript)
            await replace('h2', 'New Étape');
            editor.querySelector('a.md-link').click();
            """, arguments: [:], in: nil, contentWorld: .page)
        try await assertEditorScroll(web, at: "h2")
        _ = try await web.evaluateJavaScript("document.querySelector('.wiki-link').click()")
        try await assertEditorScroll(web, at: nil)
        _ = try await web.callAsyncJavaScript("""
            \(Self.mouseScript)
            clickLink(document.querySelectorAll('.wiki-link')[1]);
            """, arguments: [:], in: nil, contentWorld: .page)
        try await assertEditorScroll(web, at: "h2")
        XCTAssertNil(store.toast)
        XCTAssertEqual(store.editorLoadGeneration, generation)
        let edits = try await web.callAsyncJavaScript("""
            \(Self.pasteScript)
            paste('Here ');
            const result = [editor.querySelector('h2').textContent, editor.querySelectorAll('.wiki-link').length.toString()];
            const undo = () => editor.dispatchEvent(new KeyboardEvent('keydown',
              {key:'z', metaKey:true, bubbles:true, cancelable:true}));
            undo();
            result.push(editor.querySelector('h2').textContent);
            undo();
            result.push(editor.querySelector('h2').textContent);
            return result;
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(edits as? [String], ["Here New Étape", "2", "New Étape", "Old"])
    }

    func testMarkdownPasteInBundledEditor() async throws {
        let note = try writeNote("Draft.md", content: "*  untouched\n\nreplace\n")
        let png = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        try png.write(to: vaultRoot.appendingPathComponent("image.png"))
        let store = makeStore()
        store.openWikiLink("Draft")
        let bridge = store.editorController
        let web = try await bundledEditor(for: store)
        defer { bridge.detach(webView: web) }
        let markdown = """
        ## Head

        - one
        - two

        | Key | Value |
        | --- | --- |
        | a | b |

        - [x] See [[Plan|next]]

        ![[image.png|300]]
        """
        let result = try await web.callAsyncJavaScript("""
            \(Self.pasteScript)
            await replace(':scope > p:last-child', markdown);
            const image = editor.querySelector('img.image-embed');
            await image?.decode();
            return [editor.querySelector('h2')?.textContent, editor.querySelector('h2 + ul')?.textContent,
                    editor.querySelector('input[type=checkbox]')?.checked, editor.querySelector('.wiki-link')?.textContent,
                    editor.querySelector('table td:last-child')?.textContent, image?.getAttribute('width')].join(':');
            """, arguments: ["markdown": markdown], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? String, "Head:onetwo:true:next:b:300")
        let flushed = await withCheckedContinuation { continuation in
            bridge.flushSave { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(flushed)
        XCTAssertEqual(try NoteFile.read(note), "*  untouched\n\n" + markdown + "\n")
    }

    func testMarkdownPasteFormatsInBundledEditor() async throws {
        try writeNote("Draft.md", content: "")
        let store = makeStore()
        store.openWikiLink("Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        let result = try await web.callAsyncJavaScript("""
            \(Self.pasteScript)
            const key = (key, shiftKey = false) => editor.dispatchEvent(new KeyboardEvent('keydown',
              {key, shiftKey, metaKey: true, bubbles: true, cancelable: true}));
            const results = [];
            for (const [html, mode] of [
              ['<div><span style="color:red">## Plain</span></div>'],
              ['<pre><code><span>## Plain</span></code></pre>', 'markdown'],
              ['<div><span>## Plain</span></div>', 'plaintext'],
              ['<div><span>## Plain</span></div>', 'python'],
              ['<b>Bold</b>'], ['<i>Italic</i>'], ['<s>Strike</s>'], ['<strike>Struck</strike>'],
              ['<h3>Rich</h3>'], ['<ul><li>Rich</li></ul>'], ['<table><tr><td>Rich</td></tr></table>'],
              ['<a href="https://example.org">Rich</a>'], ['<p data-pm-slice="1 1 []">Rich</p>']
            ]) {
              paste('## Plain', html, mode);
              const node = editor.querySelector('h2,h3,li,td,a,pre code,strong,em,s') ?? editor.querySelector('p');
              results.push(node?.tagName + ':' + node?.textContent);
              key('z');
            }
            for (const tag of ['p', 'div']) {
              paste('Call __init__', `<${tag}>Call <code>__init__</code></${tag}>`);
              results.push(editor.querySelector('p code')?.textContent);
              key('z');
            }
            paste('Run npm test', '<p>Run <code>npm test</code></p>');
            await replace('p code', 'build\\tGuide', '<table><tbody><tr><td>build</td><td><a href="https://example.org/guide">Guide</a></td></tr></tbody></table>');
            results.push(editor.querySelector('td a')?.getAttribute('href'));
            key('z');
            key('z');
            paste('    indented prose');
            results.push(editor.querySelector('p')?.textContent);
            key('z');
            paste('## &#42;&#42;literal&#42;&#42;');
            results.push(editor.querySelector('h2')?.textContent);
            key('z');
            key('v', true);
            paste('## **literal**', '<h2>literal</h2>');
            results.push(editor.querySelector('p')?.textContent);
            key('z');
            paste('  first\\nsecond  ');
            results.push([...editor.querySelectorAll('p')].map(p => p.textContent).join('|'));
            key('a');
            paste('https://example.org');
            const link = editor.querySelector('a');
            results.push(link?.textContent, link?.getAttribute('href'));
            return results;
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? [String], ["H2:Plain", "H2:Plain", "H2:Plain", "CODE:## Plain",
                                             "STRONG:Bold", "EM:Italic", "S:Strike", "S:Struck",
                                             "H3:Rich", "LI:Rich", "TD:Rich", "A:Rich", "P:Rich",
                                             "__init__", "__init__", "https://example.org/guide", "    indented prose",
                                             "**literal**", "## **literal**", "  first|second  ", "  first", "https://example.org"])
    }

    private static let wikiClipboardScript = """
        \(pasteScript)
        const tiptap = editor.editor;
        const selectAtom = index => {
          const positions = [];
          tiptap.state.doc.descendants((node, pos) => {
            if (['embed', 'rawInline', 'wikiLink'].includes(node.type.name)) positions.push(pos);
          });
          tiptap.commands.setNodeSelection(positions[index]);
        };
        const copyAtom = (index, action = 'copy') => {
          selectAtom(index);
          const clipboardData = new DataTransfer();
          editor.dispatchEvent(new ClipboardEvent(action, {clipboardData, bubbles: true, cancelable: true}));
          return [clipboardData.getData('text/plain'), clipboardData.getData('text/html')];
        };
        """

    func testEmbedClipboardCutAndPasteUndoSeparately() async throws {
        let source = "![[photo.png|300]]"
        let note = try writeNote("Draft.md", content: source + "\n\nReplace\n\nAfter\n")
        let png = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        let image = vaultRoot.appendingPathComponent("photo.png")
        try png.write(to: image)
        let store = makeStore()
        store.openWikiLink("Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        let result = try await web.callAsyncJavaScript("""
            \(Self.wikiClipboardScript)
            const data = copyAtom(0, 'cut');
            tiptap.commands.setTextSelection({from: 1, to: 8});
            paste(...data);
            const snapshot = () => [editor.querySelector('img')?.getAttribute('width') ?? '-',
                                    editor.textContent].join(':');
            const states = [data[0], snapshot()];
            tiptap.commands.undo();
            states.push(snapshot());
            tiptap.commands.undo();
            states.push(snapshot());
            tiptap.commands.redo();
            tiptap.commands.redo();
            return states;
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? [String], [source, "300:After", "-:ReplaceAfter", "300:ReplaceAfter"])
        await flush(store.editorController)
        XCTAssertEqual(try NoteFile.read(note), source + "\n\nAfter\n")
        XCTAssertEqual(try Data(contentsOf: image), png)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: vaultRoot.path).sorted(), ["Draft.md", "photo.png"])
    }

    func testEmbedClipboardAcrossNotesAndReopen() async throws {
        let sources = ["![[missing.png|300x200]]", "![[001#002|003]]", "![[Plan#^004|Review]]",
                       "![[#Local|Here]]", "![[#^005|Block]]"]
        let original = sources.joined(separator: "\n\n") + "\n"
        let draft = try writeNote("Draft.md", content: original)
        let note = try writeNote("Other.md", content: "Replace\n\n- one\n- two\n\n| A | B |\n| --- | --- |\n| x | y |\n")
        let store = makeStore()
        store.openWikiLink("Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        let result = try await web.callAsyncJavaScript("""
            \(Self.wikiClipboardScript)
            return Array.from({length: count}, (_, i) => copyAtom(i));
            """, arguments: ["count": sources.count], in: nil, contentWorld: .page)
        let copies = try XCTUnwrap(result as? [[String]])
        XCTAssertEqual(copies.map { $0[0] }, sources)
        let other = makeStore()
        other.openWikiLink("Other")
        let destination = try await bundledEditor(for: other)
        defer { other.editorController.detach(webView: destination) }
        _ = try await destination.callAsyncJavaScript("""
            \(Self.pasteScript)
            const targets = ['p', 'li:first-child p', 'li:last-child p', 'td:first-child p', 'td:last-child p'];
            for (const [i, selector] of targets.entries()) await replace(selector, ...copies[i]);
            """, arguments: ["copies": copies], in: nil, contentWorld: .page)
        await flush(other.editorController)
        XCTAssertEqual(try NoteFile.read(draft), original)
        XCTAssertEqual(try NoteFile.read(note), """
            ![[missing.png|300x200]]

            - ![[001#002|003]]
            - ![[Plan#^004|Review]]

            | A | B |
            | --- | --- |
            | ![[#Local\\|Here]] | ![[#^005\\|Block]] |

            """)
        let reopened = makeStore()
        reopened.openWikiLink("Other")
        let reader = try await bundledEditor(for: reopened)
        defer { reopened.editorController.detach(webView: reader) }
        let chips = try await reader.callAsyncJavaScript("""
            const editor = document.querySelector('.ProseMirror');
            const pending = editor.querySelector('img.image-embed');
            if (pending) await new Promise(resolve => {
              pending.addEventListener('error', resolve, {once: true});
              pending.addEventListener('load', resolve, {once: true});
            });
            return [...editor.querySelectorAll('.embed-chip, li .raw-inline, td .raw-inline')]
              .map(chip => chip.textContent.replaceAll('\\\\|', '|'));
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(chips as? [String], sources)
    }

    func testEmbedClipboardInlineAndWikiLink() async throws {
        let inline = "![[Plan#Next|Details]]"
        let link = "[[001#^002|003]]"
        let source = "See \(inline) and \(link)\n\n"
        let note = try writeNote("Draft.md", content: source + "Here\n")
        let store = makeStore()
        store.openWikiLink("Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        let result = try await web.callAsyncJavaScript("""
            \(Self.wikiClipboardScript)
            const inline = copyAtom(0), link = copyAtom(1);
            tiptap.commands.setTextSelection(tiptap.state.doc.content.size - 1);
            paste(...inline);
            paste(...link);
            const label = editor.querySelector('p:last-child .wiki-link')?.textContent;
            tiptap.commands.undo();
            const afterUndo = editor.querySelector('p:last-child').textContent;
            tiptap.commands.redo();
            return [inline[0], link[0], label, afterUndo];
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? [String], [inline, link, "003", "Here" + inline])
        await flush(store.editorController)
        XCTAssertEqual(try NoteFile.read(note), source + "Here" + inline + link + "\n")
    }

    func testEmbedClipboardMalformedHTMLKeepsVisibleText() async throws {
        let note = try writeNote("Draft.md", content: "Replace\n\nTail\n")
        let store = makeStore()
        store.openWikiLink("Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        _ = try await web.callAsyncJavaScript("""
            \(Self.pasteScript)
            await replace('p', '![[Plan#Next|Details]]', '<div data-embed="Plan" target="Plan">![[Plan#Next|Details]]</div>');
            await replace('p:last-child', 'Photo\\nPlan', '<div data-embed="" alias="300">Photo</div>' +
              '<p><span data-wiki-link="">Plan</span></p>');
            """, arguments: [:], in: nil, contentWorld: .page)
        await flush(store.editorController)
        XCTAssertEqual(try NoteFile.read(note), "![[Plan#Next|Details]]\n\nPhoto\n\nPlan\n")
    }

    func testEmbedClipboardLeavesOtherRawCodeIntact() async throws {
        let note = try writeNote("Draft.md", content: "Replace\n")
        let store = makeStore()
        store.openWikiLink("Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        _ = try await web.callAsyncJavaScript("""
            \(Self.pasteScript)
            await replace('p', 'A\\n%% comment %%\\n![[]]', '<table><tr><th>A</th></tr>' +
              '<tr><td><ul><li><code data-raw-inline>%% comment %%</code></li></ul></td></tr>' +
              '<tr><td><code data-raw-inline>![[]]</code></td></tr></table>');
            """, arguments: [:], in: nil, contentWorld: .page)
        await flush(store.editorController)
        XCTAssertEqual(try NoteFile.read(note), "| A |\n| --- |\n| \\%\\% comment \\%\\% |\n| `![[]]` |\n")
    }

    func testEmbedClipboardPreservesEmptyTargetWikiLinks() async throws {
        let links = "[[|Caption]][[#]]"
        let note = try writeNote("Draft.md", content: links + "\n\nHere\n")
        let store = makeStore()
        store.openWikiLink("Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        _ = try await web.callAsyncJavaScript("""
            \(Self.wikiClipboardScript)
            const caption = copyAtom(0), heading = copyAtom(1);
            tiptap.commands.setTextSelection(tiptap.state.doc.content.size - 1);
            paste(...caption);
            paste(...heading);
            """, arguments: [:], in: nil, contentWorld: .page)
        await flush(store.editorController)
        XCTAssertEqual(try NoteFile.read(note), links + "\n\nHere" + links + "\n")
    }

    func testEmbedClipboardReplacesCellChipAndUndoesCellPasteSeparately() async throws {
        let source = "![[new.png|300]]\n\n| A | B |\n| --- | --- |\n"
        let note = try writeNote("Draft.md", content: source + "| a![[old.png]]b | original |\n")
        let store = makeStore()
        store.openWikiLink("Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        let result = try await web.callAsyncJavaScript("""
            \(Self.wikiClipboardScript)
            const data = copyAtom(0);
            selectAtom(1);
            paste(...data);
            const cells = [];
            tiptap.state.doc.descendants((node, pos) => {
              if (node.type.name === 'tableCell') cells.push(pos);
            });
            tiptap.commands.setCellSelection({anchorCell: cells[1]});
            editor.dispatchEvent(new KeyboardEvent('keydown', {key: 'Delete', keyCode: 46, bubbles: true, cancelable: true}));
            const value = () => editor.querySelector('td:last-child').textContent;
            const states = [value()];
            paste(...data);
            const paragraph = editor.querySelector('td:last-child > p');
            const content = tiptap.state.doc.nodeAt(cells[1]).firstChild;
            states.push(paragraph?.isContentEditable ? content.firstChild?.type.name : content.type.name);
            tiptap.commands.undo();
            states.push(value());
            tiptap.commands.undo();
            states.push(value());
            tiptap.commands.redo();
            tiptap.commands.redo();
            return states;
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? [String], ["", "rawInline", "", "original"])
        await flush(store.editorController)
        XCTAssertEqual(try NoteFile.read(note), source + "| a![[new.png\\|300]]b | ![[new.png\\|300]] |\n")
    }

    func testRichCodeBlockClipboardPreservesFenceInfo() async throws {
        let block = "```  C&#35;\t title=\"A&amp;B\" \\*  \nconst n = 1;\n```\n\n"
        let note = try writeNote("Draft.md", content: block + "After\n")
        let store = makeStore()
        store.openWikiLink("Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        let codeClass = try await web.callAsyncJavaScript("""
            \(Self.pasteScript)
            editor.dispatchEvent(new KeyboardEvent('keydown', {key: 'a', metaKey: true, bubbles: true, cancelable: true}));
            const clipboardData = new DataTransfer();
            editor.dispatchEvent(new ClipboardEvent('copy', {clipboardData, bubbles: true, cancelable: true}));
            const html = clipboardData.getData('text/html');
            await replace('p', clipboardData.getData('text/plain'), html);
            const template = document.createElement('template');
            template.innerHTML = html;
            return template.content.querySelector('pre code').className;
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(codeClass as? String, "language-C#")
        await flush(store.editorController)
        XCTAssertEqual(try NoteFile.read(note), block + block + "After\n")
    }

    func testExternalCodeClassesAndMultilineClipboardInfo() async throws {
        let note = try writeNote("Draft.md", content: "Replace\n")
        let store = makeStore()
        store.openWikiLink("Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        _ = try await web.callAsyncJavaScript("""
            \(Self.pasteScript)
            await replace('p', 'Start\\nx\\ny\\nEnd', '<p>Start</p>' +
              '<pre><code class="highlight language-ruby">x</code></pre>' +
              '<pre data-slate-code-info="js&#10;extra"><code class="language-go">y</code></pre><p>End</p>');
            """, arguments: [:], in: nil, contentWorld: .page)
        await flush(store.editorController)
        XCTAssertEqual(try NoteFile.read(note), "Start\n\n```ruby\nx\n```\n\n```go\ny\n```\n\nEnd\n")
    }

    func testCodeLanguagePickerWaitsForIMEAndSkipsTableCells() async throws {
        let source = "```  JS title=test\nx\n```\n\n| Key |\n| --- |\n| cell |\n"
        let note = try writeNote("Draft.md", content: source)
        let store = makeStore()
        store.openWikiLink("Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        let result = try await web.callAsyncJavaScript("""
            \(Self.pasteScript)
            editor.querySelector('.code-block-lang').click();
            const dialog = document.querySelector('dialog[open]');
            const input = dialog.querySelector('input');
            input.value = 'py';
            input.dispatchEvent(new Event('input'));
            const ime = new KeyboardEvent('keydown', {key: 'Enter', bubbles: true, cancelable: true});
            Object.defineProperty(ime, 'keyCode', {value: 229});
            input.dispatchEvent(ime);
            const composing = dialog.open && !ime.defaultPrevented;
            input.dispatchEvent(new KeyboardEvent('keydown', {key: 'Enter', bubbles: true, cancelable: true}));
            return [composing, !dialog.open, editor.querySelector('.code-block-lang').textContent === 'python'];
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? [Bool], [true, true, true])
        await flush(store.editorController)
        XCTAssertEqual(try NoteFile.read(note), source.replacingOccurrences(of: "JS", with: "python"))
        let table = try await web.callAsyncJavaScript("""
            \(Self.pasteScript)
            await replace('td p', 'value');
            notesBridge.runFormatCommand('codeBlock');
            editor.dispatchEvent(new KeyboardEvent('keydown', {key: 'l', metaKey: true, bubbles: true, cancelable: true}));
            return [!!editor.querySelector('td pre code'), !!editor.querySelector('td .code-block-lang'),
                    !!document.querySelector('dialog[open]')];
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(table as? [Bool], [true, false, false])
    }

    func testCopyingPartOfACellDoesNotIncludeOtherCells() async throws {
        try writeNote("Draft.md", content: "A|B\n---|---\nhello there|unselected\n")
        let store = makeStore()
        store.openWikiLink("Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        let result = try await web.callAsyncJavaScript("""
            const editor = document.querySelector('.ProseMirror');
            editor.focus();
            const text = editor.querySelector('td p').firstChild;
            const changed = new Promise(resolve => document.addEventListener('selectionchange', resolve, {once: true}));
            getSelection().setBaseAndExtent(text, 0, text, 5);
            await changed;
            const clipboardData = new DataTransfer();
            editor.dispatchEvent(new ClipboardEvent('copy', {clipboardData, bubbles: true, cancelable: true}));
            return [clipboardData.getData('text/plain'), clipboardData.getData('text/html')];
            """, arguments: [:], in: nil, contentWorld: .page)
        let copied = try XCTUnwrap(result as? [String])
        XCTAssertEqual(copied.first, "hello")
        let html = try XCTUnwrap(copied.last)
        XCTAssertTrue(html.contains("hello"))
        XCTAssertFalse(html.contains("unselected"))
    }

    func testPastedTableSpansSaveAsEditableMarkdownColumns() async throws {
        let note = try writeNote("Draft.md", content: "replace\n")
        let store = makeStore()
        store.openWikiLink("Draft")
        let bridge = store.editorController
        let web = try await bundledEditor(for: store)
        defer { bridge.detach(webView: web) }
        _ = try await web.callAsyncJavaScript("""
            \(Self.pasteScript)
            await replace('p', 'A\\tB\\tC\\nD\\nE\\tF',
              '<table><tr><td rowspan="0" align="right">A</td><td>B</td><td style="text-align:center">C</td></tr>' +
              '<tr><td colspan="2">D</td></tr><tr><td>E</td><td>F</td></tr></table>');
            await replace('tr:first-child p', 'Header');
            """, arguments: [:], in: nil, contentWorld: .page)
        await flush(bridge)
        XCTAssertEqual(try NoteFile.read(note), "| Header | B | C |\n| ---: | --- | :---: |\n|  | D |  |\n|  | E | F |\n")
        bridge.runTableCommand("deleteColumn", selection: try XCTUnwrap(store.activeTable))
        await flush(bridge)
        XCTAssertEqual(try NoteFile.read(note), "| B | C |\n| --- | :---: |\n| D |  |\n| E | F |\n")
    }

    func testPastedRowspansStopAtRowGroupBoundaries() async throws {
        let note = try writeNote("Draft.md", content: "H|I|J\n---|---|---\nx|y|one\nx|y|two\nx|y|three\nx|y|four\n")
        let store = makeStore()
        store.openWikiLink("Draft")
        let bridge = store.editorController
        let web = try await bundledEditor(for: store)
        defer { bridge.detach(webView: web) }
        _ = try await web.callAsyncJavaScript("""
            \(Self.pasteScript)
            await replace('td p', 'A\\tB\\nC\\tD\\nE\\nF\\tG',
              '<table><thead><tr><th rowspan="2">A</th><th rowspan="0">B</th></tr></thead>' +
              '<tbody><tr><td rowspan="0">C</td><td>D</td></tr><tr><td>E</td></tr></tbody>' +
              '<tbody><tr><td>F</td><td>G</td></tr></tbody></table>');
            """, arguments: [:], in: nil, contentWorld: .page)
        await flush(bridge)
        XCTAssertEqual(try NoteFile.read(note),
                       "H|I|J\n---|---|---\n| A | B | one |\n| C | D | two |\n|  | E | three |\n| F | G | four |\n")
    }

    func testTableCommandsFollowEditableSelectionInPastedHTML() async throws {
        let note = try writeNote("Draft.md", content: "replace\n")
        let store = makeStore()
        store.openWikiLink("Draft")
        let bridge = store.editorController
        let web = try await bundledEditor(for: store)
        defer { bridge.detach(webView: web) }
        let highlighted = try await web.callAsyncJavaScript("""
            \(Self.pasteScript)
            await replace('p', 'A\\tB\\nx\\ty',
              '<table><tr><td>A</td><td align="right">B</td></tr><tr><td>x</td><td>y</td></tr></table>');
            await replace('td p', 'Header');
            editor.dispatchEvent(new KeyboardEvent('keydown',
              {key: 'ArrowRight', shiftKey: true, bubbles: true, cancelable: true}));
            const cells = [...editor.querySelectorAll('td')];
            return cells.filter(cell =>
              getComputedStyle(cell).backgroundColor !== getComputedStyle(cells[3]).backgroundColor
            ).map(cell => cell.textContent);
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(highlighted as? [String], ["Header", "B"])
        await flush(bridge)
        let header = try XCTUnwrap(store.activeTable)
        XCTAssertTrue(header.includesHeader)
        XCTAssertEqual(header.columns, 2)
        bridge.runTableCommand("addRowAbove", selection: header)
        bridge.runTableCommand("addRowBelow", selection: header)
        await flush(bridge)
        let body = try XCTUnwrap(store.activeTable)
        XCTAssertFalse(body.includesHeader)
        let styles = try await web.evaluateJavaScript("""
            Array.from(document.querySelectorAll('tr'), row =>
              row.firstElementChild.tagName + ':' + getComputedStyle(row.lastElementChild).textAlign)
            """)
        XCTAssertEqual(styles as? [String], ["TH:right", "TD:right", "TD:right"])
        bridge.runTableCommand("deleteTable", selection: header)
        _ = try await web.callAsyncJavaScript("""
            window.notesBridge.runTableCommand({command: 'deleteTable', path, generation, id});
            """, arguments: ["path": body.path, "generation": body.generation + 1, "id": body.id],
            in: nil, contentWorld: .page)
        bridge.setReadOnly(true, finishingEdits: true)
        XCTAssertNil(store.activeTable)
        bridge.runTableCommand("deleteTable", selection: body)
        await flush(bridge)
        XCTAssertEqual(try NoteFile.read(note), "| Header | B |\n| --- | ---: |\n|  |  |\n| x | y |\n")
        bridge.setReadOnly(false)
        await flush(bridge)
        XCTAssertNotNil(store.activeTable)
        store.editorSurfaceMode = .source
        XCTAssertNil(store.activeTable)
    }

    func testMarkdownPasteInCodeAndTableInBundledEditor() async throws {
        let note = try writeNote("Draft.md", content: "```\ncode\n```\n\n| Key | Value |\n| --- | --- |\n| a | b |\n")
        let store = makeStore()
        store.openWikiLink("Draft")
        let bridge = store.editorController
        let web = try await bundledEditor(for: store)
        defer { bridge.detach(webView: web) }
        let result = try await web.callAsyncJavaScript("""
            \(Self.pasteScript)
            await replace('pre code', '## **literal**\\n- [[Plan]]');
            await replace('td p', 'a\\tB', '<table data-pm-slice="1 1 []"><tbody><tr><td><p><code>a</code></p></td><td><p>B</p></td></tr></tbody></table>');
            const cells = [...editor.querySelectorAll('td')].map(td => td.textContent).join('|');
            editor.dispatchEvent(new KeyboardEvent('keydown', {key: 'z', metaKey: true, bubbles: true, cancelable: true}));
            await replace('td p', '- [x] task');
            await replace('td:last-child p', '1. keep');
            return [cells, editor.querySelector('pre code').textContent, editor.querySelector('td').textContent,
                    editor.querySelector('td:last-child').textContent];
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? [String], ["a|B", "## **literal**\n- [[Plan]]", "- [x] task", "1. keep"])
        let flushed = await withCheckedContinuation { continuation in
            bridge.flushSave { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(flushed)
        let saved = try NoteFile.read(note)
        XCTAssertTrue(saved.contains("```\n## **literal**\n- [[Plan]]\n```"), saved)
        XCTAssertTrue(saved.contains(#"| - \[x] task | 1. keep |"#), saved)
    }

    private static let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="

    private static let imageScript = """
        \(pasteScript)
        const bytes = Uint8Array.from(atob('\(pngBase64)'), c => c.charCodeAt(0));
        const transfer = (...names) => {
          const data = new DataTransfer();
          for (const name of names) data.items.add(new File([bytes], name, {type: 'image/png'}));
          return data;
        };
        const pasteImage = (text = '', html = '<img src="about:blank">') => {
          const data = transfer('image.png');
          if (text) data.setData('text/plain', text);
          if (html) data.setData('text/html', html);
          editor.dispatchEvent(new ClipboardEvent('paste', {clipboardData: data, bubbles: true, cancelable: true}));
        };
        const rendered = async count => {
          const ready = () => editor.querySelectorAll('img.vault-image').length === count;
          if (!ready()) await new Promise(resolve => {
            const finish = () => { observer.disconnect(); clearTimeout(timeout); resolve(); };
            const observer = new MutationObserver(() => { if (ready()) finish(); });
            const timeout = setTimeout(finish, 2000);
            observer.observe(editor, {childList: true, subtree: true});
          });
          const images = [...editor.querySelectorAll('img.vault-image')];
          if (images.length !== count || images.some(img => !img.src.startsWith('notes-vault:'))) return false;
          await Promise.all(images.map(img => img.decode()));
          return images.every(img => img.naturalWidth === 1);
        };
        """

    private func flush(_ bridge: EditorBridgeController) async {
        let flushed = await withCheckedContinuation { continuation in
            bridge.flushSave { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(flushed)
    }

    func testScreenshotReplacesSelectionAndUndoKeepsPNG() async throws {
        let note = try writeNote("Work #1 %20/Draft.md", content: "*  untouched\n\nreplace\n")
        let store = makeStore()
        store.openWikiLink("Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        let rendered = try await web.callAsyncJavaScript("""
            \(Self.imageScript)
            const target = editor.querySelector(':scope > p:last-child').firstChild;
            const changed = new Promise(resolve => document.addEventListener('selectionchange', resolve, {once: true}));
            getSelection().setBaseAndExtent(target, 0, target, target.length);
            await changed;
            pasteImage('', '');
            return await rendered(1);
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(rendered as? Bool, true, store.errorBanner?.details ?? "")
        await flush(store.editorController)
        let files = try FileManager.default.contentsOfDirectory(atPath: note.deletingLastPathComponent().path)
        let png = try XCTUnwrap(files.first { $0.hasSuffix(".png") })
        XCTAssertNotNil(png.range(of: #"[0-9]{8,}"#, options: .regularExpression))
        XCTAssertEqual(try NoteFile.read(note), "*  untouched\n\n![](\(png.replacingOccurrences(of: " ", with: "%20")))\n")
        _ = try await web.evaluateJavaScript("""
            document.querySelector('.ProseMirror').dispatchEvent(new KeyboardEvent('keydown',
              {key: 'z', metaKey: true, bubbles: true, cancelable: true}))
            """)
        await flush(store.editorController)
        XCTAssertEqual(try NoteFile.read(note), "*  untouched\n\nreplace\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: note.deletingLastPathComponent().appendingPathComponent(png).path))
    }

    func testClipboardTextWinsButImageOnlyHTMLUsesLocalBytes() async throws {
        let note = try writeNote("Draft.md", content: "")
        let store = makeStore()
        store.openWikiLink("Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        let result = try await web.callAsyncJavaScript("""
            \(Self.imageScript)
            pasteImage('## Heading');
            const heading = editor.querySelector('h2')?.textContent;
            editor.dispatchEvent(new KeyboardEvent('keydown', {key:'z', metaKey:true, bubbles:true}));
            pasteImage('text');
            editor.dispatchEvent(new KeyboardEvent('keydown', {key:'v', metaKey:true, shiftKey:true, bubbles:true}));
            pasteImage('plain', '<b>formatted</b><img src="about:blank">');
            editor.dispatchEvent(new KeyboardEvent('keydown', {key:'v', metaKey:true, bubbles:true}));
            pasteImage('bold', '<strong>bold</strong><img src="about:blank">');
            pasteImage('', '<title>Page</title><p><img src="about:blank"></p>');
            return [heading, editor.textContent, editor.querySelector('strong')?.textContent, String(await rendered(1))];
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? [String], ["Heading", "textplainbold", "bold", "true"])
        await flush(store.editorController)
        let saved = try NoteFile.read(note)
        XCTAssertTrue(saved.contains("![](Pasted%20image%20"), saved)
        XCTAssertFalse(saved.contains("about:blank"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: vaultRoot.path).filter { $0.hasSuffix(".png") }.count, 1)
    }

    func testRepeatedFlushLocksWaitForScreenshotInIndexedArchive() async throws {
        let note = try writeNote("_Archive/Draft.md", content: "")
        let store = makeStore()
        store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == "_Archive/Draft.md" }))
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        _ = try await web.callAsyncJavaScript("""
            \(Self.imageScript)
            pasteImage();
            """, arguments: [:], in: nil, contentWorld: .page)
        store.editorController.setReadOnly(true, finishingEdits: true)
        store.editorController.setReadOnly(true, finishingEdits: true)
        let coordinator = try XCTUnwrap((web as? ImageDropWebView)?.coordinator)
        XCTAssertFalse(coordinator.dropImages([vaultRoot.appendingPathComponent("new.png")], at: .zero))
        await flush(store.editorController)
        XCTAssertTrue(try NoteFile.read(note).hasPrefix("![](Pasted%20image%20"), store.errorBanner?.details ?? "")
    }

    func testClipboardImagePreviewDoesNotReplaceLiteralCode() async throws {
        let note = try writeNote("Draft.md", content: "```\ncode\n```\n")
        let store = makeStore()
        store.openWikiLink("Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        _ = try await web.callAsyncJavaScript("""
            \(Self.imageScript)
            await replace('pre code', 'start:');
            pasteImage('A\\tB\\nC', '<b>A B C</b><img src="about:blank">');
            """, arguments: [:], in: nil, contentWorld: .page)
        await flush(store.editorController)
        XCTAssertEqual(try NoteFile.read(note), "```\nstart:A\tB\nC\n```\n")
    }

    func testRelativeImagesResolveAgainWhenSwitchingFolders() async throws {
        let source = "![](100%.svg)\n"
        for (folder, width) in [("First folder", 2), ("Other folder", 3)] {
            try writeNote("\(folder)/Draft.md", content: source)
            try writeNote("\(folder)/100%.svg", content: "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"\(width)\" height=\"1\"/>")
        }
        let store = makeStore(flushEditor: { $0(true) })
        store.openWikiLink("First folder/Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        for (folder, width) in [("First folder", 2), ("Other folder", 3)] {
            store.openWikiLink("\(folder)/Draft")
            store.editorController.loadDocument(markdown: source, path: try XCTUnwrap(store.selectedNoteID),
                                                readOnly: false, generation: store.editorLoadGeneration)
            let actual = try await web.callAsyncJavaScript("""
                const img = document.querySelector('img.vault-image');
                await img.decode();
                return img.naturalWidth;
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(actual as? Int, width)
        }
    }

    func testDropAtPointerSavesOrderedImagesAsOneEdit() async throws {
        let note = try writeNote("Work/Draft.md", content: "first\n\nlast\n")
        let settings = try writeNote(".obsidian/app.json", content: #"{"attachmentFolderPath":"Media & photos"}"#)
        let original = try writeNote("Media & photos/a #(?).png", content: "do not overwrite")
        let store = makeStore()
        store.openWikiLink("Work/Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        let result = try await web.callAsyncJavaScript("""
            \(Self.imageScript)
            const p = editor.querySelector('p:last-child').getBoundingClientRect();
            editor.dispatchEvent(new DragEvent('drop', {dataTransfer: transfer('a #(?).png', 'B%20+.PNG'),
              bubbles: true, cancelable: true, clientX: p.left + 1, clientY: p.top + p.height / 2}));
            return await rendered(2);
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? Bool, true, store.errorBanner?.details ?? "")
        await flush(store.editorController)
        XCTAssertEqual(try NoteFile.read(note), "first\n\n![](../Media%20%26%20photos/a%20%23%28%3F%29%202.png)![](../Media%20%26%20photos/B%2520%2B.PNG)last\n")
        XCTAssertEqual(try NoteFile.read(original), "do not overwrite")
        XCTAssertEqual(try NoteFile.read(settings), #"{"attachmentFolderPath":"Media & photos"}"#)
        _ = try await web.evaluateJavaScript("""
            document.querySelector('.ProseMirror').dispatchEvent(new KeyboardEvent('keydown',
              {key: 'z', metaKey: true, bubbles: true, cancelable: true}))
            """)
        await flush(store.editorController)
        XCTAssertEqual(try NoteFile.read(note), "first\n\nlast\n")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: original.deletingLastPathComponent().path).count, 3)
    }

    func testDropBelowRuleInEditorMarginPreservesRule() async throws {
        let note = try writeNote("Draft.md", content: "---\n")
        let store = makeStore()
        store.openWikiLink("Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        let image = try writeNote("photo.png")
        let coordinator = try XCTUnwrap((web as? ImageDropWebView)?.coordinator)
        XCTAssertTrue(coordinator.dropImages([image], at: CGPoint(x: 350, y: 495)))
        for _ in 0..<100 {
            if try await web.evaluateJavaScript("!!document.querySelector('img.vault-image')") as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        await flush(store.editorController)
        XCTAssertEqual(try NoteFile.read(note), "---\n\n![](photo.png)\n")
    }

    private func dropAtStart(_ files: [URL], in web: WKWebView) async throws {
        let coordinates = try await web.evaluateJavaScript("""
            (() => { const p = document.querySelector('.ProseMirror p').getBoundingClientRect();
              return [p.left + 1, p.top + p.height / 2]; })()
            """)
        let point = try XCTUnwrap(coordinates as? [Double])
        let coordinator = try XCTUnwrap((web as? ImageDropWebView)?.coordinator)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(board.writeObjects(files.map { $0 as NSURL }))
        let urls = try XCTUnwrap(ImageDropWebView.images(from: board))
        XCTAssertTrue(coordinator.dropImages(urls, at: CGPoint(x: point[0], y: point[1])))
    }

    func testNativeDropRetryAfterUnreadableImage() async throws {
        let note = try writeNote("Draft.md", content: "target\n")
        let first = tempRoot.appendingPathComponent("z.png")
        let second = tempRoot.appendingPathComponent("a.png")
        let png = try XCTUnwrap(Data(base64Encoded: Self.pngBase64))
        try png.write(to: first)
        try png.write(to: second)
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: second.path)
        let store = makeStore()
        store.openWikiLink("Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }

        try await dropAtStart([first, second], in: web)
        for _ in 0..<100 where store.errorBanner == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(store.errorBanner)
        await flush(store.editorController)
        XCTAssertEqual(try NoteFile.read(note), "target\n")
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: vaultRoot.path), ["Draft.md"])

        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: second.path)
        store.errorBanner = nil
        try await dropAtStart([first, second], in: web)
        let result = try await web.callAsyncJavaScript("""
            \(Self.imageScript)
            return await rendered(2);
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? Bool, true, store.errorBanner?.details ?? "")
        await flush(store.editorController)
        XCTAssertNil(store.errorBanner)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: vaultRoot.path).sorted(), ["Draft.md", "a.png", "z.png"])
        XCTAssertEqual(try NoteFile.read(note), "![](z.png)![](a.png)target\n")
    }

    func testNativeDropLinksOnlyTheActualVaultSource() async throws {
        let note = try writeNote("Work/Draft.md", content: "target\n")
        let inside = try writeNote("Media/example.png")
        let outside = try writeNote("example.png", in: tempRoot)
        let png = try XCTUnwrap(Data(base64Encoded: Self.pngBase64))
        try png.write(to: inside)
        try png.write(to: outside)
        let store = makeStore()
        store.openWikiLink("Work/Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        try await dropAtStart([inside, outside], in: web)
        let result = try await web.callAsyncJavaScript("""
            \(Self.imageScript)
            return await rendered(2);
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? Bool, true, store.errorBanner?.details ?? "")
        await flush(store.editorController)
        XCTAssertEqual(try NoteFile.read(note), "![](../Media/example.png)![](example.png)target\n")
        XCTAssertEqual(try Data(contentsOf: vaultRoot.appendingPathComponent("Work/example.png")), png)
    }

    func testNativeDropSkipsUnsupportedFiles() async throws {
        try writeNote("Draft.md")
        let image = tempRoot.appendingPathComponent("photo.png")
        try XCTUnwrap(Data(base64Encoded: Self.pngBase64)).write(to: image)
        let pdf = try writeNote("other.pdf", in: tempRoot)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(board.writeObjects([image as NSURL, pdf as NSURL]))
        let urls = try XCTUnwrap(ImageDropWebView.images(from: board))
        let links = try await ImageAttachment.save(urls.map(ImageAttachment.file), for: "Draft.md", in: vaultRoot)
        XCTAssertEqual(links, ["photo.png"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: vaultRoot.path).sorted(), ["Draft.md", "photo.png"])
    }

    func testInvalidImageDataDoesNotCreateAttachmentFolder() async throws {
        try writeNote("Draft.md")
        try writeNote(".obsidian/app.json", content: #"{"attachmentFolderPath":"Media"}"#)
        let empty = try writeNote("empty.png", content: "")
        let first = ImageAttachment.upload(name: "first.png", base64: Self.pngBase64)
        for invalid in [ImageAttachment.file(empty), .upload(name: nil, base64: ""), .upload(name: nil, base64: "!")] {
            do {
                _ = try await ImageAttachment.save([first, invalid], for: "Draft.md", in: vaultRoot)
                XCTFail("Expected unreadable image data to reject the batch")
            } catch CocoaError.fileReadCorruptFile { }
            XCTAssertFalse(FileManager.default.fileExists(atPath: vaultRoot.appendingPathComponent("Media").path))
        }
    }

    func testImageAttachmentFolderRulesAndExclusiveWrites() async throws {
        try writeNote("Work/Draft.md")
        for (setting, expected) in [("/", "../"), ("./", ""), ("./sub", "sub/"), ("assets/photos", "../assets/photos/")] {
            try writeNote(".obsidian/app.json", content: #"{"attachmentFolderPath":"\#(setting)"}"#)
            let image = ImageAttachment.upload(name: "photo.gif", base64: "R0lGODlh")
            let links = try await ImageAttachment.save([image, image], for: "Work/Draft.md", in: vaultRoot)
            XCTAssertEqual(links, [expected + "photo.gif", expected + "photo%202.gif"])
            let directory = vaultRoot.appendingPathComponent("Work").appendingPathComponent(expected)
            XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("photo 2.gif")), Data("GIF89a".utf8))
        }
    }

    func testImageAttachmentRejectsTraversalAndSkipsDanglingSymlink() async throws {
        try writeNote("Draft.md")
        let image = ImageAttachment.upload(name: "test.webp", base64: "YWJj")
        try writeNote(".obsidian/app.json", content: #"{"attachmentFolderPath":"../trash"}"#)
        do {
            _ = try await ImageAttachment.save([image], for: "Draft.md", in: vaultRoot)
            XCTFail("Should reject parent traversal")
        } catch FolderMoveError.invalidPath { }
        try writeNote(".obsidian/app.json", content: "not JSON")
        do {
            _ = try await ImageAttachment.save([image], for: "Draft.md", in: vaultRoot)
            XCTFail("Should not guess a destination when settings cannot be read")
        } catch is DecodingError { }
        try writeNote(".obsidian/app.json", content: "{}")
        let link = vaultRoot.appendingPathComponent("test.webp")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: trashRoot.appendingPathComponent("file"))
        let links = try await ImageAttachment.save([image], for: "Draft.md", in: vaultRoot)
        XCTAssertEqual(links, ["test%202.webp"])
        XCTAssertTrue(FolderMover.isSymbolicLink(at: link))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: trashRoot.path), [])
    }

    func testUnsafeImageDestinationShowsErrorWithoutChangingNote() async throws {
        let note = try writeNote("Draft.md", content: "original\n")
        try FileManager.default.createSymbolicLink(at: vaultRoot.appendingPathComponent("escape"), withDestinationURL: trashRoot)
        try writeNote(".obsidian/app.json", content: #"{"attachmentFolderPath":"escape/sub"}"#)
        let store = makeStore()
        store.openWikiLink("Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        _ = try await web.callAsyncJavaScript("""
            \(Self.imageScript)
            pasteImage();
            """, arguments: [:], in: nil, contentWorld: .page)
        for _ in 0..<100 where store.errorBanner == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(store.errorBanner)
        await flush(store.editorController)
        XCTAssertEqual(try NoteFile.read(note), "original\n")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: trashRoot.path), [])
    }

    func testImageReplyDoesNotReplaceNewTypingOrFollowANoteSwitch() async throws {
        final class SavedImages: NSObject, WKScriptMessageHandlerWithReply {
            var requests = 0
            func userContentController(
                _ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                replyHandler: @escaping @MainActor (Any?, String?) -> Void
            ) {
                requests += 1
                replyHandler(["saved.png"], nil)
            }
        }
        let note = try writeNote("Draft.md", content: "")
        let store = makeStore()
        store.openWikiLink("Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        let replies = SavedImages()
        let handlers = web.configuration.userContentController
        handlers.removeScriptMessageHandler(forName: "saveImages", contentWorld: .page)
        handlers.addScriptMessageHandler(replies, contentWorld: .page, name: "saveImages")
        let result = try await web.callAsyncJavaScript("""
            \(Self.pasteScript)
            const p = editor.querySelector('p').getBoundingClientRect();
            const drop = () => window.notesBridge.dropImages({
              path: 'Draft.md', generation, token: 'synthetic', left: p.left + 1, top: p.top + p.height / 2
            });
            const first = drop();
            const snapshot = window.notesBridge.printSnapshot('Draft.md', generation);
            paste('typed');
            await first;
            const printed = (await snapshot).content[0].content ?? [];
            window.notesBridge.flushSave('typing');
            const second = drop();
            window.notesBridge.loadDocument({markdown: 'another', path: 'Other.md', generation: 1234, readOnly: false});
            await second;
            return [printed.map(node => node.text).join(''), editor.innerHTML];
            """, arguments: ["generation": store.editorLoadGeneration], in: nil, contentWorld: .page)
        XCTAssertEqual(replies.requests, 2)
        XCTAssertEqual(result as? [String], ["", "<p>another</p>"])
        await flush(store.editorController)
        XCTAssertEqual(try NoteFile.read(note), "typed\n")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: vaultRoot.path), ["Draft.md"])
    }

    func testImageBridgeRejectsStaleAndReadOnlyWrites() async throws {
        try writeNote("Draft.md")
        let store = makeStore()
        store.openWikiLink("Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        let send = """
            return await window.webkit.messageHandlers.saveImages.postMessage({
              path, generation, files: [{name: 'x.png', base64: 'YWJj'}]
            });
            """
        let generation = store.editorLoadGeneration
        for (path, version) in [("Other.md", generation), ("Draft.md", generation - 1), ("Draft.md", generation)] {
            if path == "Draft.md" && version == generation { store.editorController.setReadOnly(true) }
            _ = try await web.callAsyncJavaScript(send, arguments: ["path": path, "generation": version],
                                                   in: nil, contentWorld: .page)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: vaultRoot.path), ["Draft.md"])
    }

    func testPrintCapturesLiveEditsWithoutChangingTheEditor() async throws {
        try writeNote("Plan.md", content: "# Old\n\n[Keep](https://example.org/)\n")
        let store = makeStore()
        store.openWikiLink("Plan")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        // Keep the native draft stale regardless of how long WebKit takes to return.
        web.configuration.userContentController.removeScriptMessageHandler(forName: "notesBridge")
        store.editorController.setTheme(style: .quietStudio, scheme: .dark)
        let job = NotePrintJob(store: store)
        _ = try await web.callAsyncJavaScript("""
            \(Self.pasteScript)
            await replace('h1', 'Unsaved example.com');
            editor.editor.chain().setTextSelection(12).unsetLink({extendEmptyMarkRange: true}).run();
            getSelection().setBaseAndExtent(editor.querySelector('h1').firstChild, 0,
                                            editor.querySelector('h1').firstChild, 3);
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertFalse(store.editorText.contains("Unsaved"))
        let operation = try await job.prepare()
        XCTAssertEqual(operation.jobTitle, "Plan")
        let printed = try await job.webView.evaluateJavaScript("document.body.innerText")
        XCTAssertEqual((printed as? String)?.components(separatedBy: .newlines).filter { !$0.isEmpty },
                       ["Unsaved example.com", "Keep"])
        let links = try await job.webView.evaluateJavaScript("Array.from(document.links, link => link.href)")
        XCTAssertEqual(links as? [String], ["https://example.org/"])
        let state = try await web.callAsyncJavaScript("""
            const editor = document.querySelector('.ProseMirror');
            const result = [document.documentElement.dataset.mode, getSelection().toString()];
            editor.editor.commands.undo();
            result.push(editor.querySelector('h1 a')?.textContent);
            editor.editor.commands.undo();
            return [...result, editor.querySelector('h1').textContent];
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(state as? [String], ["dark", "Uns", "example.com", "Old"])
        _ = try await web.evaluateJavaScript("""
            const { state, view } = document.querySelector('.ProseMirror').editor;
            const line = state.schema.nodes.paragraph.create(null, state.schema.text('Final line\\n'));
            view.dispatch(state.tr.insert(state.doc.content.size, line));
            """)
        store.editorController.setReadOnly(true)
        XCTAssertTrue(store.canPrintNote)
        let readOnlyJob = NotePrintJob(store: store)
        _ = try await readOnlyJob.prepare()
        let readOnlyText = try await readOnlyJob.webView.evaluateJavaScript("document.body.innerText")
        XCTAssertTrue((readOnlyText as? String)?.contains("Final line") == true)
        store.editorLoadGeneration += 1
        do {
            _ = try await NotePrintJob(store: store).prepare()
            XCTFail("Printed a stale editor generation")
        } catch is CancellationError {}
    }

    func testPrintMarkdownRendersWholeDraftToPDFWithImagesAndSyntax() async throws {
        _ = NSApplication.shared
        let store = makeStore()
        store.editorSurfaceMode = .source
        XCTAssertFalse(store.canPrintNote)
        let note = try writeNote("Work/Report.md", content: "On disk")
        try writeNote("Work/chart.svg", content: """
            <svg xmlns="http://www.w3.org/2000/svg" width="1000" height="80"><rect width="1000" height="80"/></svg>
            """)
        store.reloadVault()
        store.openWikiLink("Work/Report")
        store.editorText = """
            ---
            title: PrivateProperty
            ---
            # StartHere example.com

            [Keep](https://example.org/)

            ![chart](chart.svg)

            ![[chart.svg|100]]

            ![Undecodable](chart.svg)

            ![[missing.png]]

            ![MissingChart](missing.png)

            ```js
            const message = "Hello"
            ```

            \(String(repeating: "A paragraph.\n\n", count: 90))
            ```js
            // EndHere
            ```
            """
        XCTAssertTrue(store.canPrintNote)
        let job = NotePrintJob(store: store)
        job.webView.configuration.userContentController.addUserScript(WKUserScript(source: """
            const decode = HTMLImageElement.prototype.decode;
            HTMLImageElement.prototype.decode = async function() {
                await decode.call(this);
                if (this.alt === 'Undecodable') throw new Error('Decode failed after dimensions arrived');
            };
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let output = tempRoot.appendingPathComponent("Report.pdf")
        let info = NSPrintInfo.shared.copy() as! NSPrintInfo
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = output
        let operation = try await job.prepare(printInfo: info)
        let rendered = try await job.webView.evaluateJavaScript("""
            [...document.querySelectorAll('img.vault-image, img.image-embed')].map(image => image.naturalWidth.toString())
                .concat(document.querySelector('pre .syntax-keyword')?.textContent)
            """)
        XCTAssertEqual(rendered as? [String], ["1000", "1000", "const"])
        let lastBlock = try await job.webView.evaluateJavaScript("""
            document.querySelector('.ProseMirror').lastElementChild.innerText.trim()
            """)
        XCTAssertEqual(lastBlock as? String, "// EndHere")
        let links = try await job.webView.evaluateJavaScript("Array.from(document.links, link => link.href)")
        XCTAssertEqual(links as? [String], ["https://example.org/"])
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        guard operation.printInfo.jobDisposition == .save,
              operation.printInfo.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] as? URL == output else {
            return XCTFail("Expected a file-only print operation")
        }
        let window = NSWindow(contentRect: job.webView.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        await job.present(operation, in: window)
        let pdf = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertGreaterThan(pdf.pageCount, 1)
        let text = try XCTUnwrap(pdf.string)
        XCTAssertTrue(text.contains("StartHere"))
        XCTAssertTrue(pdf.page(at: pdf.pageCount - 1)?.string?.contains("EndHere") == true)
        XCTAssertTrue(text.contains("Hello"))
        XCTAssertTrue(text.contains("MissingChart"))
        XCTAssertTrue(text.contains("missing.png"))
        XCTAssertFalse(text.contains("![[missing.png]]"))
        XCTAssertTrue(text.contains("Undecodable"))
        for excluded in ["Copy", "PrivateProperty", "Properties", "**", "# StartHere"] {
            XCTAssertFalse(text.contains(excluded), excluded)
        }
        XCTAssertEqual(try NoteFile.read(note), "On disk")
    }

    func testImageEmbedsInBundledEditor() async throws {
        let source = "![[photo.png|300]]\n\nBefore ![[a ?&%20 + café.png|300x200]] after\n\n*  untouched\n"
        let note = try writeNote("Work/Draft.md", content: source)
        let png = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        try png.write(to: vaultRoot.appendingPathComponent("Work/photo.png"))
        let attachment = try writeNote("Assets/a ?&%20 + café.png")
        try png.write(to: attachment)
        try writeNote("photo.png", content: "not an image")
        let store = makeStore()
        store.openWikiLink("Work/Draft")
        let bridge = store.editorController
        let web = try await bundledEditor(for: store)
        defer { bridge.detach(webView: web) }
        let result = try await web.callAsyncJavaScript("""
            const editor = document.querySelector('.ProseMirror');
            const images = [...editor.querySelectorAll('img')];
            await Promise.all(images.map(i => i.decode()));
            const sizes = images.map(i => [i.closest('p') ? 'inline' : 'block', i.naturalWidth, i.offsetWidth, i.offsetHeight].join(':'));
            const p = editor.querySelector('p');
            p.style.width = '150px';
            sizes.push([images[1].offsetWidth, images[1].offsetHeight].join(':'));
            p.style.removeProperty('width');
            editor.focus();
            getSelection().collapse(p.firstChild, 6);
            document.execCommand('insertText', false, '!');
            return sizes;
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? [String], ["block:1:300:300", "inline:1:300:200", "150:100"])
        let flushed = await withCheckedContinuation { continuation in
            bridge.flushSave { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(flushed)
        XCTAssertEqual(try NoteFile.read(note), source.replacingOccurrences(of: "Before", with: "Before!"))
    }

    func testWatcherRefreshesMountedImageWithoutReloadingNote() async throws {
        try writeNote("Draft.md", content: "Before\n\n![[photo.svg]]\n")
        let url = try writeNote("photo.svg", content: #"<svg xmlns="http://www.w3.org/2000/svg" width="3" height="1"/>"#)
        let store = VaultStore(initialVaultURL: vaultRoot, defaults: testDefaults)
        store.openWikiLink("Draft")
        let generation = store.editorLoadGeneration
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        let initial = try await web.callAsyncJavaScript("""
            const img = document.querySelector('.ProseMirror img');
            await img.decode();
            return img.naturalWidth;
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(initial as? Int, 3)
        // Let startup events drain so only the file write can trigger this refresh.
        try await Task.sleep(for: .seconds(1))
        try #"<svg xmlns="http://www.w3.org/2000/svg" width="7" height="1"/>"#
            .write(to: url, atomically: false, encoding: .utf8)
        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline {
            let width = try await web.evaluateJavaScript("document.querySelector('.ProseMirror img')?.naturalWidth")
            if width as? Int == 7 {
                XCTAssertEqual(store.editorLoadGeneration, generation)
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("The mounted preview did not pick up the image write")
    }

    func testImageLookupAndFallbackAcrossDocuments() async throws {
        func image(_ path: String, width: Int, in root: URL? = nil) throws {
            try writeNote(path, content: "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"\(width)\" height=\"1\"/>", in: root)
        }
        let source = "![[same.svg]]\n\nInline ![[same.svg]]\n"
        let chips = ["Note#Heading", "missing.png", "bad.png", "duplicate.svg", "wrong/only.svg",
                     "other.pdf", "link.svg", "sub/out.svg", "../../out.svg", "https://example.invalid/out.svg"]
        try writeNote("A/First.md", content: source)
        try writeNote("B/Second.md", content: source)
        try writeNote("B/Fallback.md", content: chips.map { "![[\($0)]]" }.joined(separator: "\n\n")
                      + "\n\nInline ![[bad.png]] and ![[Note]]\n\n![[./Assets/only.svg]]\n\n![old](old%20image.svg)\n")
        try image("Assets/old image.svg", width: 12)
        try FileManager.default.createSymbolicLink(
            at: vaultRoot.appendingPathComponent("B/old image.svg"),
            withDestinationURL: vaultRoot.appendingPathComponent("Assets/old image.svg")
        )
        let caseSensitive = try vaultRoot.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames
        try image(caseSensitive == false ? "A/Same.SVG" : "A/same.svg", width: 2)
        try image("same.svg", width: 3)
        try image("Assets/only.svg", width: 4)
        try image("A/duplicate.svg", width: 5)
        try image("B2/duplicate.svg", width: 6)
        try image("other.pdf", width: 7)
        try writeNote("bad.png", content: "broken")
        try image("out.svg", width: 8, in: tempRoot)
        try image("link.svg", width: 9)
        try image("sub/out.svg", width: 10)
        let alias = tempRoot.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: vaultRoot)
        let store = makeStore(vault: alias, flushEditor: { $0(true) })
        // Replace indexed paths after the scan, including an intermediate folder.
        for (path, destination) in [("link.svg", tempRoot.appendingPathComponent("out.svg")), ("sub", tempRoot!)] {
            let url = vaultRoot.appendingPathComponent(path)
            try FileManager.default.removeItem(at: url)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: destination)
        }
        store.openWikiLink("A/First")
        let bridge = store.editorController
        let web = try await bundledEditor(for: store)
        defer { bridge.detach(webView: web) }
        func check(_ widths: [Int], fallback: [String] = []) async throws {
            bridge.loadDocument(markdown: store.editorText, path: try XCTUnwrap(store.selectedNoteID),
                                readOnly: false, generation: store.editorLoadGeneration)
            let result = try await web.callAsyncJavaScript("""
                const editor = document.querySelector('.ProseMirror');
                await Promise.all([...editor.querySelectorAll('img[src]')].map(i => new Promise(resolve => {
                  if (i.complete) resolve();
                  else {
                    i.addEventListener('load', resolve, {once:true});
                    i.addEventListener('error', resolve, {once:true});
                  }
                })));
                return {widths: [...editor.querySelectorAll('img[src]')].map(i => i.naturalWidth), text: editor.textContent};
                """, arguments: [:], in: nil, contentWorld: .page) as? [String: Any]
            XCTAssertEqual(result?["widths"] as? [Int], widths)
            let text = try XCTUnwrap(result?["text"] as? String)
            for target in fallback { XCTAssertTrue(text.contains("![[\(target)]]"), target) }
        }
        try await check([2, 2])
        store.openWikiLink("B/Fallback")
        try await check([4, 12], fallback: chips + ["Note"])
        store.openWikiLink("B/Second")
        try await check([3, 3])
        let original = vaultRoot.appendingPathComponent("same.svg")
        let date = try XCTUnwrap(original.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        try image("same.svg", width: 9)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: original.path)
        store.reloadVault()
        try await check([9, 9])
        try FileManager.default.removeItem(at: original)
        store.reloadVault()
        try await check([2, 2])
        try image("B2/same.svg", width: 13)
        store.reloadVault()
        try await check([], fallback: ["same.svg"])
        store.openWikiLink("B/Fallback")
        try await check([4, 12], fallback: chips + ["Note"])
        let retained = try await web.evaluateJavaScript("""
            (() => {
              const original = document.querySelector('img[alt="old"]');
              window.notesBridge.refreshImageEmbeds();
              return original !== null && original.isConnected;
            })()
            """) as? Bool
        XCTAssertEqual(retained, true)
        let other = tempRoot.appendingPathComponent("other")
        try writeNote("B/Second.md", content: source, in: other)
        try image("same.svg", width: 11, in: other)
        store.switchVault(to: other)
        try await check([11, 11])
    }

    func testPropertiesStayOutsideRichEditingAndRefreshWithLinkEdits() async throws {
        let head = "---\r\ntitle: fox # keep\r\n<img>: <b>literal</b>\r\nlong: \(String(repeating: "x", count: 120))\r\n---\r\n"
        let note = try writeNote("Draft.md", content: head + "fox\r\n")
        let store = makeStore()
        store.openWikiLink("Draft")
        let bridge = store.editorController
        let web = try await bundledEditor(for: store)
        defer { bridge.detach(webView: web) }
        web.setFrameSize(NSSize(width: 360, height: 500))
        let result = try await web.callAsyncJavaScript("""
            const panel = document.querySelector('details[data-code-controls]');
            const summary = panel.querySelector('summary');
            const editor = document.querySelector('.ProseMirror');
            if (panel.hidden || panel.open || summary.textContent !== 'Properties (3)') return 'not collapsed';
            summary.focus();
            if (document.activeElement !== summary) return 'not focusable';
            summary.click();
            if (!panel.open || panel.isContentEditable || editor.contains(panel) ||
                getComputedStyle(panel).webkitUserSelect !== 'none') return 'not isolated';
            if (panel.querySelector('img,b') || panel.querySelector('dt:nth-of-type(2)').textContent !== '<img>' ||
                panel.querySelector('dd:nth-of-type(2)').textContent !== '<b>literal</b>') return 'not literal';
            if (panel.scrollWidth > panel.clientWidth || panel.getBoundingClientRect().right > innerWidth) return 'overflow';
            window.notesBridge.openFind(true);
            const find = document.querySelector('.find-input');
            find.value = 'fox';
            find.dispatchEvent(new Event('input'));
            if (document.querySelector('.find-count').textContent !== '1 / 1') return 'matched properties';
            document.querySelector('.replace-input').value = 'hare';
            document.querySelector('[name=replace-all]').click();
            if (editor.textContent !== 'hare' || panel.querySelector('dd').textContent !== 'fox') return 'replace';
            summary.click();
            editor.dispatchEvent(new KeyboardEvent('keydown', {key: 'z', metaKey: true, bubbles: true, cancelable: true}));
            if (panel.open || editor.textContent !== 'fox') return 'undo';
            summary.click();
            return 'ok';
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? String, "ok")
        await flush(bridge)
        XCTAssertEqual(try Data(contentsOf: note), Data((head + "fox\r\n").utf8))
        let path = try XCTUnwrap(store.selectedNoteID)
        bridge.applyLinkEdits(markdown: "---\r# keep\rbad: [<img>\r---\rbody", path: path, generation: store.editorLoadGeneration)
        let raw = try await web.evaluateJavaScript("document.querySelector('details[open] pre:not([hidden])').textContent")
        XCTAssertEqual(raw as? String, "# keep\nbad: [<img>\n")
        bridge.applyLinkEdits(markdown: "body", path: path, generation: store.editorLoadGeneration)
        let hidden = try await web.evaluateJavaScript("document.querySelector('details').hidden")
        XCTAssertEqual(hidden as? Bool, true)
    }

    func testEditPropertiesFlushesBeforeMarkdownAndRestoresDisclosureAcrossNotes() async throws {
        let head = "---\ntitle: first\n---"
        let note = try writeNote("Draft.md", content: head)
        try writeNote("Other.md", content: "---\ntitle: second\n---\nBody\n")
        let store = makeStore(flushEditor: { $0(true) })
        store.openWikiLink("Draft")
        let bridge = store.editorController
        let web = try await bundledEditor(for: store)
        let pasted = try await web.callAsyncJavaScript("""
            const panel = document.querySelector('details');
            const expanded = new Promise(resolve => panel.addEventListener('toggle', resolve, {once: true}));
            panel.querySelector('summary').click();
            await expanded;
            \(Self.pasteScript)
            paste('Hello');
            panel.querySelector('button').click();
            return editor.textContent;
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(pasted as? String, "Hello")
        for _ in 0..<100 where store.editorSurfaceMode != .source { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.editorSurfaceMode, .source)
        XCTAssertEqual(try NoteFile.read(note), head + "\nHello\n")
        bridge.detach(webView: web)
        store.updateEditorText("---\ntitle: changed\n---\nHello\n")
        store.toggleEditorSurfaceMode()
        let newWeb = try await bundledEditor(for: store)
        defer { bridge.detach(webView: newWeb) }
        let title = "document.querySelector('details[open]:not([hidden]) dd').textContent"
        let changed = try await newWeb.evaluateJavaScript(title)
        XCTAssertEqual(changed as? String, "changed")
        store.openWikiLink("Other")
        bridge.loadDocument(markdown: store.editorText, path: try XCTUnwrap(store.selectedNoteID),
                            readOnly: false, generation: store.editorLoadGeneration)
        let other = try await newWeb.evaluateJavaScript(title)
        XCTAssertEqual(other as? String, "second")
        _ = try await newWeb.evaluateJavaScript("""
            window.webkit.messageHandlers.notesBridge.postMessage({
              type: 'editProperties', path: 'Other.md', generation: \(store.editorLoadGeneration - 1)
            }); true
            """)
        await flush(bridge)
        XCTAssertEqual(store.editorSurfaceMode, .wysiwyg)
    }

    func testFindAndReplaceInBundledEditor() async throws {
        let note = try writeNote("Draft.md", content: "the **quick** fox\n\nquick fox\n")
        let store = makeStore()
        store.openWikiLink("Draft")
        let bridge = store.editorController
        let web = try await bundledEditor(for: store)
        defer { bridge.detach(webView: web) }
        web.setFrameSize(NSSize(width: 360, height: 500))
        let result = try await web.callAsyncJavaScript("""
            const bar = document.querySelector('.find-bar');
            const find = bar.querySelector('.find-input');
            const replacement = bar.querySelector('.replace-input');
            const count = bar.querySelector('.find-count');
            const editor = document.querySelector('.ProseMirror');
            const key = (target, key, options = {}) => target.dispatchEvent(
              new KeyboardEvent('keydown', {key, bubbles: true, cancelable: true, ...options}));
            editor.focus();
            const text = editor.lastElementChild.firstChild;
            const changed = new Promise(resolve => document.addEventListener('selectionchange', resolve, {once: true}));
            getSelection().setBaseAndExtent(text, 0, text, 5);
            await changed;
            key(editor, 'f', {metaKey: true});
            if (bar.hidden || replacement.offsetWidth) return 'not collapsed';
            if (find.value !== 'quick' || count.textContent !== '2 / 2') return 'selection';
            find.value = 'quick fox';
            find.dispatchEvent(new Event('input'));
            const active = () => [...editor.querySelectorAll('.find-match-active')].map(n => n.textContent).join('');
            if (active() !== 'quick fox' || count.textContent !== '1 / 2') return editor.innerHTML;
            key(find, 'Enter', {shiftKey: true});
            if (count.textContent !== '2 / 2') return 'previous';
            key(find, 'f', {metaKey: true, altKey: true});
            if (!replacement.offsetWidth || find.value !== 'quick fox' || count.textContent !== '2 / 2')
              return 'lost query or match';
            bar.querySelector('[name=toggle]').click();
            key(find, 'Enter');
            bar.querySelector('[name=toggle]').click();
            if (!replacement.offsetWidth || bar.getBoundingClientRect().left < 0 || bar.scrollWidth > bar.clientWidth)
              return 'overflow';
            replacement.value = 'quick fox quick fox';
            key(replacement, 'Enter');
            if (count.textContent !== '3 / 3' || !editor.lastElementChild.querySelector('.find-match-active'))
              return 'did not skip replacement';
            replacement.value = 'hare';
            key(replacement, 'Enter');
            if (count.textContent !== '1 / 2' || active() !== 'quick fox') return 'did not wrap';
            replacement.value = 'quick fox!';
            bar.querySelector('[name=replace-all]').click();
            if (bar.querySelector('[role=status]').textContent !== 'Replaced 2 matches' ||
                editor.querySelector('strong').textContent !== 'quick fox! quick fox!') return bar.innerText;
            if (document.activeElement !== editor) return 'undo focus';
            key(editor, 'z', {metaKey: true});
            if (editor.querySelector('strong').textContent !== 'quick fox quick fox') return 'undo all';
            key(editor, 'z', {metaKey: true});
            if (count.textContent !== '1 / 3') return 'stale after undo';
            key(document.activeElement, 'Escape');
            if (!bar.hidden || editor.querySelector('.find-match')) return 'close';
            return editor.lastElementChild.textContent;
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? String, "quick fox")
        let flushed = await withCheckedContinuation { continuation in
            bridge.flushSave { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(flushed)
        XCTAssertEqual(try NoteFile.read(note), "the **quick fox quick fox**\n\nquick fox\n")
    }

    func testReplaceTracksReadOnlyAndDocumentChanges() async throws {
        try writeNote("Draft.md", content: "fox")
        let store = makeStore()
        store.openWikiLink("Draft")
        let bridge = store.editorController
        let web = try await bundledEditor(for: store)
        defer { bridge.detach(webView: web) }
        bridge.openFind(withReplace: true)
        let result = try await web.callAsyncJavaScript("""
            const bar = document.querySelector('.find-bar');
            const find = bar.querySelector('.find-input');
            const replacement = bar.querySelector('.replace-input');
            const replace = bar.querySelector('[name=replace]');
            const all = bar.querySelector('[name=replace-all]');
            const count = bar.querySelector('.find-count');
            const editor = document.querySelector('.ProseMirror');
            if (!replacement.offsetWidth || !all.disabled) return 'initial controls';
            find.value = 'fox';
            find.dispatchEvent(new Event('input'));
            bar.querySelector('[name=close]').click();
            notesBridge.openFind(true);
            if (count.textContent !== '1 / 1' || !editor.querySelector('.find-match-active')) return 'reopen';
            replacement.value = 'oops';
            const locked = () => {
              replacement.dispatchEvent(new KeyboardEvent('keydown', {key: 'Enter', bubbles: true}));
              all.click();
              return all.disabled && replace.disabled && replacement.disabled && !editor.textContent.includes('oops');
            };
            notesBridge.setReadOnly(true);
            if (!locked() || count.textContent !== '1 / 1') return 'read only';
            notesBridge.setReadOnly(false);
            if (all.disabled || replacement.disabled) return 'still locked';
            const next = {markdown: 'fox fox', path: 'Other.md', generation: 999, readOnly: true};
            notesBridge.loadDocument(next);
            if (!locked() || count.textContent !== '1 / 2') return 'switch';
            notesBridge.loadDocument({...next, readOnly: false});
            if (replace.disabled || replacement.disabled) return 'same-generation unlock';
            notesBridge.applyLinkEdits({...next, markdown: '[[fox]] **fox**'});
            if (count.textContent !== '1 / 1' || !editor.querySelector('strong .find-match-active')) return 'link reload';
            replacement.value = '';
            replace.click();
            if (!all.disabled || count.textContent !== '0 / 0' || editor.querySelector('strong')) return 'delete';
            if (editor.querySelector('.wiki-link')?.getAttribute('data-wiki-link') !== 'fox') return 'changed wiki link';
            notesBridge.loadDocument({...next, generation: 1000, readOnly: false, markdown: 'fox  \\nbar'});
            all.click();
            if (!editor.querySelector('br') || bar.querySelector('[role=status]').textContent !== 'Replaced 1 match')
              return 'lost hard break';
            return editor.textContent;
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? String, "bar")
    }

    func testLabeledLinksInBundledEditor() async throws {
        let note = try writeNote("Draft.md", content: "Guide\n")
        let store = makeStore()
        store.openWikiLink("Draft")
        let bridge = store.editorController
        let web = try await bundledEditor(for: store)
        defer { bridge.detach(webView: web) }
        let result = try await web.callAsyncJavaScript("""
            \(Self.pasteScript)
            const type = async text => {
              for (const char of text) {
                document.execCommand('insertText', false, char);
                await Promise.resolve();
              }
            };
            const key = (key, metaKey = false) => document.activeElement.dispatchEvent(
              new KeyboardEvent('keydown', {key, metaKey, bubbles: true, cancelable: true}));
            const dialog = () => document.querySelector('dialog[open] form');
            const format = () => {
              notesBridge.runFormatCommand('link');
              return dialog();
            };
            const select = async (node, start, end) => {
              const changed = new Promise(resolve => document.addEventListener('selectionchange', resolve, {once: true}));
              getSelection().setBaseAndExtent(node, start, node, end);
              await changed;
            };
            await select(editor.querySelector('p').firstChild, 0, 5);
            const form = format();
            if (form?.elements.text.value !== 'Guide') return 'selection';
            form.elements.url.value = 'javascript:alert(1)';
            form.requestSubmit();
            if (!dialog() || editor.querySelector('a')) return 'unsafe scheme';
            form.elements.url.value = 'Guide.md';
            form.requestSubmit();
            const link = editor.querySelector('a.md-link');
            if (link?.getAttribute('href') !== 'Guide.md') return editor.innerHTML;
            await select(link.firstChild, 2, 2);
            const edit = format();
            if (edit?.elements.text.value !== 'Guide' || edit.elements.url.value !== 'Guide.md') return 'edit';
            edit.elements.text.value = 'Plan';
            edit.elements.url.value = '#setup';
            edit.requestSubmit();
            format().elements.namedItem('remove').click();
            if (editor.querySelector('a') || editor.textContent !== 'Plan') return 'remove';
            key('z', true);
            if (editor.querySelector('a')?.getAttribute('href') !== '#setup') return 'undo';
            editor.dispatchEvent(new FocusEvent('focus'));
            await type(' [site](example.com)! /link');
            key('Enter');
            if (!dialog() || dialog().elements.text.value) return editor.innerHTML;
            key('Escape');
            if (dialog() || document.activeElement !== editor || !editor.textContent.endsWith('/link')) return 'cancel';
            editor.dispatchEvent(new FocusEvent('focus'));
            await type(' /link');
            key('Enter');
            const slash = dialog();
            slash.elements.text.value = 'Other';
            slash.elements.url.value = 'Folder/Other.md';
            slash.requestSubmit();
            await type('!');
            return [...editor.querySelectorAll('a.md-link')].map(a => a.textContent).join(',');
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? String, "Plan,site,Other")
        let flushed = await withCheckedContinuation { continuation in
            bridge.flushSave { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(flushed)
        XCTAssertEqual(try NoteFile.read(note), "[Plan](#setup) [site](https://example.com)! /link [Other](Folder/Other.md)!\n")
    }

    func testLinkEditorCannotCommitAfterReadOnlyOrLoad() async throws {
        try writeNote("Draft.md", content: "Draft")
        let store = makeStore()
        store.openWikiLink("Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        let result = try await web.callAsyncJavaScript("""
            for (const reset of [
              () => notesBridge.setReadOnly(true),
              () => notesBridge.loadDocument({markdown: 'Next', path: 'Next.md', generation: 999, readOnly: false})
            ]) {
              notesBridge.runFormatCommand('link');
              const form = document.querySelector('dialog[open] form');
              form.elements.text.value = 'stale';
              form.elements.url.value = 'example.com';
              reset();
              notesBridge.runFormatCommand('link');
              if (document.querySelector('dialog[open]') && document.querySelector('.ProseMirror').contentEditable === 'false') return 'read only';
              notesBridge.setReadOnly(false);
              form.requestSubmit();
              if (document.querySelector('a.md-link')) return 'stale link';
            }
            return document.querySelector('.ProseMirror').textContent;
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? String, "Next")
    }

    private static let suggestionScript = """
        const editor = document.querySelector('.ProseMirror');
        const menu = document.querySelector('.slash-menu');
        const type = async text => {
          for (const char of text) {
            document.execCommand('insertText', false, char);
            await Promise.resolve();
          }
        };
        const key = key => editor.dispatchEvent(new KeyboardEvent('keydown', {key, bubbles:true, cancelable:true}));
        editor.focus();
        // The offscreen web view has no key window to deliver the focus event.
        editor.dispatchEvent(new FocusEvent('focus'));
        """

    private static let announcementScript = suggestionScript + """

        const regions = document.querySelectorAll('body > [aria-live="polite"]');
        if (regions.length !== 1) return 'expected one polite menu announcement region';
        const region = regions[0];
        let writes = 0;
        const observer = new MutationObserver(records => writes += records.length);
        observer.observe(region, {childList:true, characterData:true, subtree:true});
        const check = (message, count, list) => {
          writes += observer.takeRecords().length;
          if (region.closest('[hidden], [inert], [aria-hidden="true"]') ||
              !region.getClientRects().length || getComputedStyle(region).visibility !== 'visible')
            throw Error('menu announcement region is hidden or inert');
          if (document.activeElement !== editor || editor.hasAttribute('aria-activedescendant'))
            throw Error('expected only live announcements with focus in the editor');
          if (region.textContent !== message || writes !== count)
            throw Error('expected "' + message + '" (' + count + ' writes), got "' + region.textContent + '" (' + writes + ')');
          writes = 0;
          if (!list) {
            if (menu.offsetHeight || menu.querySelector('[aria-selected=true]')) throw Error('stale selection');
            return;
          }
          const options = [...menu.children];
          if (!menu.offsetHeight || menu.role !== 'listbox' || menu.ariaLabel !== list ||
              !options.every(row => row.role === 'option' && row.ariaSelected === String(row.matches('.is-active'))) ||
              menu.querySelectorAll('[aria-selected=true]').length !== 1 ||
              menu.querySelector('.is-active').ariaLabel !== message) throw Error('wrong selection: ' + message);
        };
        """

    private func checkMenuAnnouncements(_ script: String, expected: String, line: UInt = #line) async throws {
        try writeNote("Draft.md", content: "")
        let store = makeStore()
        store.openWikiLink("Draft")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        let result = try await web.callAsyncJavaScript("""
            try {
              \(Self.announcementScript)
              \(script)
            } catch (error) {
              return String(error);
            }
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? String, expected, line: line)
    }

    func testWikiLinkMenuAnnouncesDifferentNotesWithTheSameNameInBundledEditor() async throws {
        try await checkMenuAnnouncements("""
            const notes = Array.from({length:19}, (_, i) => ({
              title:'A' + i, path:'A' + i + '.md', target:'A' + i
            }));
            notes.push(
              {title:'Plan', path:'Home/Plan.md', target:'Home/Plan'},
              {title:'Plan', path:'Work/Plan.md', target:'Work/Plan'}
            );
            notesBridge.setWikiLinks({notes});
            await type('[[');
            check('A0', 1, 'Wikilinks');
            key('ArrowUp');
            check('Plan', 1, 'Wikilinks');
            if (menu.querySelector('.is-active .slash-item-desc').textContent !== 'Home/Plan.md') return 'wrong initial note';
            await type('w');
            check('Plan', 1, 'Wikilinks');
            await type('ork');
            check('Plan', 0, 'Wikilinks');
            return menu.querySelector('.is-active .slash-item-desc').textContent;
            """, expected: "Work/Plan.md")
    }

    func testWikiLinkMenuDistinguishesANoteNamedNoResultsInBundledEditor() async throws {
        try await checkMenuAnnouncements("""
            notesBridge.setWikiLinks({notes:[{title:'No results', path:'No results.md', target:'No results'}]});
            await type('[[');
            check('No results', 1, 'Wikilinks');
            await type('z');
            check('No results', 1);
            if (!key('Escape')) return 'hidden menu consumed Escape';
            check('', 1);
            document.execCommand('delete');
            await Promise.resolve();
            check('No results', 1, 'Wikilinks');
            return menu.querySelector('.is-active .slash-item-desc').textContent;
            """, expected: "No results.md")
    }

    func testWikiLinkMenuAnnouncementsInBundledEditor() async throws {
        try await checkMenuAnnouncements("""
            notesBridge.setWikiLinks({notes: []});
            await type('[[');
            check('No results', 1);
            await type('h');
            check('No results', 0);
            if (!key('Escape')) return 'hidden menu consumed Escape';
            check('', 1);
            await type('ome');
            check('', 0);
            const notes = [
              {title:'Plan', path:'Home/Team/Plan.md', target:'Home/Team/Plan'},
              {title:'Plan', path:'Work/Team/Plan.md', target:'Work/Team/Plan'},
              {title:'Draft', path:'Other/Draft.md', target:'Draft'}
            ];
            notesBridge.setWikiLinks({notes});
            check('Plan', 1, 'Wikilinks');
            await type(']');
            check('', 1);
            await type(' [[');
            check('Plan, Home/Team', 1, 'Wikilinks');
            key('ArrowDown');
            check('Plan, Work/Team', 1, 'Wikilinks');
            key('ArrowUp');
            check('Plan, Home/Team', 1, 'Wikilinks');
            await type('home/');
            check('Plan', 1, 'Wikilinks');
            notesBridge.setWikiLinks({notes});
            key('ArrowDown');
            check('Plan', 0, 'Wikilinks');
            key('Escape');
            check('', 1);
            await type('zzz');
            check('', 0);
            await type('] [[');
            check('Plan, Home/Team', 1, 'Wikilinks');
            menu.lastElementChild.dispatchEvent(new MouseEvent('mouseenter'));
            check('Draft', 1, 'Wikilinks');
            key('Tab');
            check('', 1);
            return editor.querySelector('.wiki-link')?.getAttribute('data-wiki-link');
            """, expected: "Draft")
    }

    func testSlashMenuAnnouncementsInBundledEditor() async throws {
        try await checkMenuAnnouncements("""
            await type('/');
            check('Heading 1', 1, 'Slash commands');
            key('ArrowDown');
            check('Heading 2', 1, 'Slash commands');
            key('ArrowUp');
            check('Heading 1', 1, 'Slash commands');
            await type('h');
            check('Heading 1', 0, 'Slash commands');
            await type('2');
            check('Heading 2', 1, 'Slash commands');
            key('Escape');
            check('', 1);
            await type(' /');
            check('Heading 1', 1, 'Slash commands');
            await type('zzz');
            check('No results', 1);
            if (!key('Escape')) return 'hidden menu consumed Escape';
            check('', 1);
            await type('z');
            check('', 0);
            await type(' ');
            check('', 0);
            await type('/');
            check('Heading 1', 1, 'Slash commands');
            key('Enter');
            check('', 1);
            return editor.querySelector('h1')?.textContent.trim();
            """, expected: "/h2 /zzzz")
    }

    func testWikiLinkMenuInBundledEditor() async throws {
        try writeNote("Draft.md", content: "")
        try writeNote("Home/Plan.md")
        try writeNote("<b>Plain.md")
        let store = makeStore()
        store.openWikiLink("Draft")
        let bridge = store.editorController
        let web = try await bundledEditor(for: store)
        defer { bridge.detach(webView: web) }
        try writeNote("Work/Plan.md")
        for n in 1...20 { try writeNote("Zebra/A\(n).md") }
        try writeNote("Zebra.md")
        store.reloadVault()
        bridge.setWikiLinks(store.wikiLinks)
        let result = try await web.callAsyncJavaScript(Self.suggestionScript + """

            await type('[[');
            if (!menu.offsetHeight || menu.querySelector('b') || !menu.textContent.includes('<b>Plain')) return 'unsafe or missing labels';
            key('Escape');
            await type('Pla');
            if (menu.offsetHeight) return 'Escape reopened';
            await type('n]] [[plan');
            if (!menu.offsetHeight || menu.children.length !== 2) return 'filter';
            const first = menu.querySelector('.is-active');
            key('ArrowDown');
            if (first.matches('.is-active')) return 'selection did not move';
            const selected = menu.querySelector('.is-active .slash-item-desc').textContent;
            key('Enter');
            await type(' [[home/');
            menu.querySelector('button').dispatchEvent(new MouseEvent('mousedown', {bubbles:true, cancelable:true}));
            await type(' [[Note]] [[Note|alias]] [[Note#Heading]] [[The example.com page]]');
            if (editor.querySelectorAll('.wiki-link').length !== 7) return editor.innerHTML;
            await type(' **[[Note]]** [[zebra');
            if (menu.children.length !== 20 || menu.querySelector('.is-active .slash-item-label')?.textContent !== 'Zebra') return 'exact match missing';
            key('Enter');
            await type(' https://example.org ');
            if (!editor.querySelector('a.md-link')) return 'ordinary URL did not autolink';
            return selected;
            """, arguments: [:], in: nil, contentWorld: .page) as? String
        let selected = try XCTUnwrap(result)
        guard ["Home/Plan.md", "Work/Plan.md"].contains(selected) else { return XCTFail(selected) }
        let flushed = await withCheckedContinuation { continuation in
            bridge.flushSave { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(flushed)
        let saved = try NoteFile.read(vaultRoot.appendingPathComponent("Draft.md"))
        let expected = "[[Plan]] [[\(selected.dropLast(3))]] [[Home/Plan]] [[Note]] [[Note|alias]] "
            + "[[Note#Heading]] [[The example.com page]] **[[Note]]** [[Zebra]] https://example.org"
        XCTAssertEqual(saved.trimmingCharacters(in: .newlines), expected)
    }

    func testWikiLinkLiteralExtensionAndArchivedPathFallbacks() throws {
        try writeNote("Work/Plan.md.md")
        try writeNote("Active/Old.md")
        try writeNote("_archive/Old.md")
        try writeNote("References.md", content: "[[Plan.md]] [[_archive/Old]]")
        let store = makeStore()
        store.openWikiLink("Plan.md")
        XCTAssertEqual(store.selectedNoteID, "Work/Plan.md.md")
        XCTAssertEqual(store.backlinksForSelectedNote.map(\.id), ["References.md"])
        store.openWikiLink("_archive/Old.md")
        XCTAssertEqual(store.selectedNoteID, "_archive/Old.md")
        XCTAssertEqual(store.backlinksForSelectedNote.map(\.id), ["References.md"])
    }

    func testWikiLinkExactPathPrecedesStrippedSuffixAndActiveTitlePrecedesArchive() throws {
        try writeNote("Docs/Plan.md.md")
        try writeNote("Deep/Docs/Plan.md")
        try writeNote("Work/Old.md.md")
        try writeNote("_archive/Old.md")
        try writeNote("References.md", content: "[[Docs/Plan.md]] [[Old.md]]")
        let store = makeStore()
        store.openWikiLink("Docs/Plan.md")
        XCTAssertEqual(store.selectedNoteID, "Docs/Plan.md.md")
        XCTAssertEqual(store.backlinksForSelectedNote.map(\.id), ["References.md"])
        store.openWikiLink("Old.md")
        XCTAssertEqual(store.selectedNoteID, "Work/Old.md.md")
    }

    func testWikiLinkBacklinksRespectEscapedBracketsAndBackslashPairs() throws {
        try writeNote("Plan.md")
        try writeNote(#"Plan\]More.md"#)
        try writeNote("Target.md", content: #"[[Plan\]More#Details|label]]"#)
        try writeNote("Alias.md", content: #"[[Plan|a\]b]]"#)
        try writeNote("Pair.md", content: #"\\[[Plan]]"#)
        try writeNote("Escaped.md", content: #"\[[Plan]]"#)
        let store = makeStore()
        store.openWikiLink("Plan")
        XCTAssertEqual(store.backlinksForSelectedNote.map(\.id), ["Alias.md", "Pair.md"])
        store.openWikiLink(#"Plan\]More"#)
        XCTAssertEqual(store.selectedNoteID, #"Plan\]More.md"#)
        XCTAssertEqual(store.backlinksForSelectedNote.map(\.id), ["Target.md"])
    }

    func testWikiLinkSuggestionsOpenOnlyTheirOwnBacklinks() throws {
        let destinations = [
            "Plan.md": "Plan",
            "Team/Plan.md": "Team/Plan",
            "Other/Team/Plan.md": "Other/Team/Plan",
            "Deep/Personal/Plan.md": "Personal/Plan",
            "Deep/Unique.md": "Unique"
        ]
        for (path, target) in destinations {
            try writeNote(path)
            try writeNote("Links/\(path).source.md", content: "See [[\(target.lowercased())#Section|alias]]")
        }
        let store = makeStore()
        let targets = Dictionary(uniqueKeysWithValues: store.wikiLinks.suggestions.map { ($0.path, $0.target) })
        for (path, target) in destinations {
            XCTAssertEqual(targets[path], target)
            store.openWikiLink(target)
            XCTAssertEqual(store.selectedNoteID, path)
            XCTAssertEqual(store.backlinksForSelectedNote.map(\.id), ["Links/\(path).source.md"])
        }
        store.openWikiLink("TEAM/Plan.md")
        XCTAssertEqual(store.selectedNoteID, "Team/Plan.md")
    }

    func testVisibleSearchFindsAddressesAndRefreshesAfterEditing() throws {
        let source = "# Contacts\n\nme&#0000064;example.com\nhttps&#x3a;//www&#0000046;example.org\n"
        let url = try writeNote("Contacts.md", content: source)
        let store = makeStore()
        let email = store.search(query: "ME@example.com", includeArchived: false).first
        XCTAssertEqual(email?.id, "Contacts.md")
        XCTAssertEqual(email?.matchedLineNumber, 3)
        XCTAssertEqual(email?.snippet, "me@example.com")
        let web = store.search(query: "Contacts https://www.example.org", includeArchived: false).first
        XCTAssertEqual(web?.matchedLineNumber, 4)
        XCTAssertEqual(web?.snippet, "https://www.example.org")
        XCTAssertTrue(store.search(query: "me@example.com missing", includeArchived: false).isEmpty)
        XCTAssertEqual(store.search(query: "", includeArchived: false).first?.snippet, "me@example.com")
        store.noteListFilterText = "me@example.com"
        XCTAssertEqual(store.filteredNotesForMiddlePane.first?.previewSnippet, "me@example.com https://www.example.org")
        XCTAssertEqual(store.selectedNote?.content, source)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), source)

        store.updateEditorText("**,**&#111;x")
        XCTAssertTrue(store.flushPendingSave())
        XCTAssertTrue(store.search(query: "me@example.com", includeArchived: false).isEmpty)
        XCTAssertEqual(store.search(query: "ox", includeArchived: false).first?.snippet, "**,**ox")
        XCTAssertEqual(store.selectedNote?.previewSnippet, "**,**ox")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "**,**&#111;x")
    }

    func testVisibleSearchDecodesReferencesBeforeCombiningMarks() throws {
        try writeNote("Accent.md", content: "**,**&#101;\u{0301}lan")
        let store = makeStore()
        XCTAssertEqual(store.search(query: "élan", includeArchived: false).first?.snippet, "**,**élan")
        XCTAssertEqual(store.search(query: "", includeArchived: false).first?.snippet, "**,**élan")
        XCTAssertEqual(store.filteredNotesForMiddlePane.first?.previewSnippet, "**,**élan")
    }

    func testVisibleSearchShowsFirstQueryTermForPathMatchesAndFirstRequiredBodyTermOtherwise() throws {
        try writeNote("Projects/Roadmap.md", content: "Introduction\nProjects due in May")
        let store = makeStore()
        let path = store.search(query: "projects roadmap", includeArchived: false).first
        XCTAssertEqual(path?.matchedLineNumber, 2)
        XCTAssertEqual(path?.snippet, "Projects due in May")
        let mixed = store.search(query: "projects introduction", includeArchived: false).first
        XCTAssertEqual(mixed?.matchedLineNumber, 1)
        XCTAssertEqual(mixed?.snippet, "Introduction")
    }

    func testVisibleSearchFiltersNonbreakingSpacesWithoutChangingPreview() throws {
        try writeNote("Distance.md", content: "10&nbsp;km")
        let store = makeStore()
        store.noteListFilterText = "10 km"
        XCTAssertEqual(store.filteredNotesForMiddlePane.first?.previewSnippet, "10\u{A0}km")
    }

    func testVisibleSearchUsesDecodedTitleWithoutChangingPathsOrParsingDecodedMarkers() throws {
        let id = "Rock &amp; Roll.md"
        try writeNote(id, content: "# Rock &#38; Roll\n&#35; intro &lt;one&gt;\n&#45; two")
        let store = makeStore()
        let result = store.search(query: "rock & roll", includeArchived: false).first
        XCTAssertEqual(result?.matchKind, .title)
        XCTAssertEqual(result?.note.displayTitle, "Rock & Roll")
        XCTAssertEqual(result?.snippet, "# Rock & Roll")
        XCTAssertEqual(result?.note.title, "Rock &amp; Roll")
        XCTAssertEqual(store.wikiLinks.resolve("Rock &amp; Roll"), id)
        XCTAssertNil(store.wikiLinks.resolve("Rock & Roll"))
        let path = store.search(query: id, includeArchived: false).first
        XCTAssertEqual(path?.matchKind, .path)
        XCTAssertEqual(path?.matchedLineNumber, 1)
        XCTAssertEqual(path?.snippet, "# Rock & Roll")
        XCTAssertEqual(store.search(query: "", includeArchived: false).first?.snippet, "# intro <one>")
        store.noteListFilterText = "Rock & Roll"
        XCTAssertEqual(store.filteredNotesForMiddlePane.first?.previewSnippet, "# intro <one> - two")
    }

    func testVisibleSearchSkipsDecodedBlankLinesInBothPreviews() throws {
        try writeNote("Blanks.md", content: "&#32;\n&#32;\nActual text\nSecond line")
        let store = makeStore()
        XCTAssertEqual(store.search(query: "", includeArchived: false).first?.snippet, "Actual text")
        XCTAssertEqual(store.filteredNotesForMiddlePane.first?.previewSnippet, "Actual text Second line")
    }

    func testVisibleSearchDecodesOnceAndLeavesInvalidAndEscapedReferencesAlone() throws {
        let literals = #"&copy; &#xZZ; &#12 &#0; &#xD800; &#1114112; &#00000064; \&amp;"#
        try writeNote("Symbols.md", content: #"&quot;A&apos;s&quot;&nbsp;&#X1F600; &amp;lt; \\&amp; "# + literals)
        let store = makeStore()
        let expected = "\"A's\"\u{A0}\u{1F600} &lt; \\\\& " + literals
        XCTAssertEqual(store.selectedNote?.previewSnippet, expected)
        XCTAssertEqual(store.search(query: "A's", includeArchived: false).first?.snippet, expected)
    }

    func testVisibleSearchCentersLongSnippetInOriginalCaseOnTheSourceLine() throws {
        let padding = String(repeating: "&#x130;", count: 100)
        try writeNote("Long.md", content: "First&#10;line\r\n\(padding)Me&#64;Example.com\(String(repeating: ".", count: 100))")
        let result = makeStore().search(query: "me@example.com", includeArchived: false).first
        XCTAssertEqual(result?.matchedLineNumber, 2)
        XCTAssertTrue(result?.snippet.contains("Me@Example.com") == true)
    }

    func testWikiLinkRefreshPreservesCurrentEditsAndFallsBackToArchive() throws {
        try writeNote("Work/Note.md")
        try writeNote("_archive/Note.md")
        try writeNote("_archive/Old.md")
        try writeNote("Bad|Alias.md")
        try writeNote("Bad#Heading.md")
        try writeNote("Bad[Name].md")
        let store = makeStore()
        store.openWikiLink("Note")
        XCTAssertEqual(store.selectedNoteID, "Work/Note.md")
        XCTAssertEqual(store.wikiLinks.suggestions.map(\.target), ["Note"])
        let generation = store.editorLoadGeneration
        store.updateEditorText("My draft")
        try writeNote("Elsewhere/Note.md")
        store.reloadVault()
        XCTAssertEqual(store.editorLoadGeneration, generation)
        XCTAssertEqual(store.editorText, "My draft")
        XCTAssertEqual(Set(store.wikiLinks.suggestions.map(\.target)), ["Work/Note", "Elsewhere/Note"])
        let firstActive = try XCTUnwrap(store.allNotes.first { !$0.isArchived && $0.title == "Note" })
        store.openWikiLink("Note")
        XCTAssertEqual(store.selectedNoteID, firstActive.id)
        store.openWikiLink("Old")
        XCTAssertEqual(store.selectedNoteID, "_archive/Old.md")
    }

    func testReselectingActiveNoteKeepsEditsAndUndoHistoryUntilExplicitReload() throws {
        let url = try writeNote("Note.md")
        let store = makeStore()
        let note = try XCTUnwrap(store.selectedNote)
        store.updateEditorText("Edited")
        let generation = store.editorLoadGeneration

        store.selectNote(note)

        XCTAssertEqual(store.editorText, "Edited")
        XCTAssertEqual(store.editorLoadGeneration, generation)

        try "Replacement".write(to: url, atomically: true, encoding: .utf8)
        store.reloadSelectedNoteFromDisk()
        XCTAssertEqual(store.editorText, "Replacement")
        XCTAssertGreaterThan(store.editorLoadGeneration, generation)
    }

    func testReopeningFromSidebarUsesLastSavedTextAsUndoBaseline() throws {
        let url = try writeNote("First.md")
        try writeNote("Second.md")
        let store = makeStore()
        let first = try XCTUnwrap(store.rootLooseNotes.first { $0.id == "First.md" })
        let second = try XCTUnwrap(store.rootLooseNotes.first { $0.id == "Second.md" })
        store.selectNote(first)
        store.updateEditorText("Edited")
        store.selectNote(second)

        store.selectNote(first)
        XCTAssertEqual(store.editorText, "Edited")
        store.selectNote(try XCTUnwrap(store.recentNotes.first { $0.id == first.id }))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "Edited")
    }

    func testExternalEditOpensFreshFromStaleRowAndSavesAgainstThatRead() throws {
        let url = try writeNote("A.md", content: "old")
        try writeNote("B.md")
        let store = makeStore()
        let stale = try XCTUnwrap(store.rootLooseNotes.first { $0.id == "A.md" })
        store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == "B.md" }))
        try writeNote("A.md", content: "new")
        store.selectNote(stale)
        XCTAssertEqual(store.editorText, "new")
        store.updateEditorText("new edit")
        XCTAssertTrue(store.flushPendingSave())
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "new edit")
    }

    func testUnreadableRefreshKeepsFreshOpenAndItsSaveBaseline() throws {
        let url = try writeNote("A.md", content: "indexed")
        try writeNote("B.md")
        let store = makeStore()
        store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == "B.md" }))
        try writeNote("A.md", content: "fresh")
        store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == "A.md" }))
        let generation = store.editorLoadGeneration
        try Data([0xff]).write(to: url)
        store.reloadVault()
        store.reloadSelectedNoteFromDisk()
        XCTAssertTrue(store.errorBanner?.summary.contains("A.md") == true)
        XCTAssertEqual(store.editorText, "fresh")
        XCTAssertEqual(store.editorLoadGeneration, generation)

        try writeNote("A.md", content: "fresh")
        store.updateEditorText("edited")
        XCTAssertTrue(store.flushPendingSave())
        XCTAssertEqual(try NoteFile.read(url), "edited")
        XCTAssertFalse(store.externalChangeDetected)
    }

    func testIndexedMixedCaseArchiveOpensAndKeepsConflictBesideOriginal() throws {
        let url = try writeNote("_Archive/A.md", content: "original")
        try writeNote("B.md")
        let store = makeStore()
        store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == "B.md" }))
        store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == "_Archive/A.md" }))
        XCTAssertEqual(store.editorText, "original")
        try writeNote("_Archive/A.md", content: "external")
        store.updateEditorText("mine")
        XCTAssertTrue(store.flushPendingSave())
        XCTAssertEqual(try NoteFile.read(url), "external")
        XCTAssertEqual(store.selectedNoteID, "_Archive/A (Slate conflict).md")
        XCTAssertEqual(store.selectedNote?.content, "mine")
        XCTAssertNil(store.errorBanner)
    }

    func testOpeningIndexedNoteRejectsReplacementSymlinkAncestor() throws {
        let url = try writeNote("Work/A.md")
        try writeNote("B.md", content: "safe")
        let store = makeStore()
        store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == "B.md" }))
        let outside = tempRoot.appendingPathComponent("outside")
        try writeNote("A.md", content: "outside", in: outside)
        let folder = url.deletingLastPathComponent()
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: outside)
        store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == "Work/A.md" }))
        XCTAssertEqual(store.editorText, "safe")
        XCTAssertTrue(store.errorBanner?.summary.contains("Work/A.md") == true)
    }

    func testExternalByteChangeKeepsBothVersionsAndContinuesInOneCopy() throws {
        let url = try writeNote("A.md", content: "caf\u{e9}")
        let store = makeStore()
        let external = "cafe\u{301}"
        try writeNote("A.md", content: external)
        store.updateEditorText("mine")
        store.flushPendingSave()
        XCTAssertEqual(try Data(contentsOf: url), Data(external.utf8))
        XCTAssertTrue(store.externalChangeDetected)
        store.updateEditorText("mine again")
        store.flushPendingSave()
        store.reloadVault()
        XCTAssertEqual(try Data(contentsOf: url), Data(external.utf8))
        XCTAssertEqual(store.allNotes.count, 2)
        XCTAssertEqual(store.allNotes.first { $0.id != "A.md" }?.content, "mine again")
    }

    func testExternalBOMIsNotMistakenForAConflictOrSilentlyDropped() throws {
        let url = try writeNote("A.md", content: "\u{feff}before")
        let store = makeStore()
        store.updateEditorText(store.editorText + " after")
        XCTAssertTrue(store.flushPendingSave())
        XCTAssertEqual(try Data(contentsOf: url), Data("\u{feff}before after".utf8))
        XCTAssertFalse(store.externalChangeDetected)
    }

    func testSymlinkReplacementKeepsDraftBesideRelativeMediaWithoutFollowingLink() throws {
        let original = try writeNote("Work/A.md")
        let target = try writeNote("Outside.md", in: tempRoot)
        let store = makeStore()
        try FileManager.default.removeItem(at: original)
        try FileManager.default.createSymbolicLink(at: original, withDestinationURL: target)
        XCTAssertThrowsError(try NoteFile.read(original))
        let draft = "![diagram](images/diagram.png)"
        store.updateEditorText(draft)
        XCTAssertTrue(store.flushPendingSave())
        let copy = try XCTUnwrap(store.selectedNoteID)
        XCTAssertEqual(copy, "Work/A (Slate conflict).md")
        XCTAssertTrue(store.externalChangeNotice?.contains(copy) == true)
        XCTAssertEqual(store.selectedNote?.content, draft)
        store.updateEditorText(draft + "\nmore")
        XCTAssertTrue(store.flushPendingSave())
        XCTAssertEqual(try NoteFile.read(vaultRoot.appendingPathComponent(copy)), draft + "\nmore")
        XCTAssertTrue(FolderMover.isSymbolicLink(at: original))
        XCTAssertEqual(try NoteFile.read(target), "# Note\n")
    }

    func testSaveRecoversAtRootWhenParentIsReplacedBySymlink() throws {
        let folder = try writeNote("Work/A.md").deletingLastPathComponent()
        let store = makeStore()
        store.updateEditorText("mine")
        let outside = tempRoot.appendingPathComponent("outside")
        try FileManager.default.moveItem(at: folder, to: outside)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: outside)

        XCTAssertTrue(store.flushPendingSave())
        XCTAssertEqual(store.selectedNoteID, "A (Slate conflict).md")
        XCTAssertEqual(try NoteFile.read(vaultRoot.appendingPathComponent("A (Slate conflict).md")), "mine")
        XCTAssertTrue(FolderMover.isSymbolicLink(at: folder))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), ["A.md"])
        XCTAssertEqual(try NoteFile.read(outside.appendingPathComponent("A.md")), "# Note\n")
    }

    func testConflictFallsBackToRootWhenOriginalFolderDisappears() throws {
        let original = try writeNote("Work/A.md")
        let store = makeStore()
        try FileManager.default.removeItem(at: original.deletingLastPathComponent())
        store.updateEditorText("mine")
        XCTAssertTrue(store.flushPendingSave())
        XCTAssertEqual(store.selectedNoteID, "A (Slate conflict).md")
        XCTAssertEqual(store.selectedNote?.content, "mine")
        XCTAssertFalse(FolderMover.itemExists(at: original.deletingLastPathComponent()))
    }

    func testConflictFallsBackToRootWhenSiblingIsNotWritable() throws {
        let original = try writeNote("Work/A.md")
        let store = makeStore()
        try writeNote("Work/A.md", content: "external")
        let folder = original.deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        store.updateEditorText("mine")
        XCTAssertTrue(store.flushPendingSave())
        XCTAssertEqual(store.selectedNoteID, "A (Slate conflict).md")
        XCTAssertEqual(try NoteFile.read(original), "external")
        XCTAssertEqual(store.selectedNote?.content, "mine")
    }

    func testExternalDeletionDuringDebounceSurvivesReloadAndNavigation() throws {
        let url = try writeNote("A.md")
        try writeNote("B.md")
        let store = makeStore()
        store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == "A.md" }))
        store.updateEditorText("unsaved")
        try FileManager.default.removeItem(at: url)
        store.reloadVault()
        store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == "B.md" }))
        store.reloadVault()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(store.allNotes.contains { $0.content == "unsaved" })
    }

    func testUnverifiedBundledSaveKeepsLiveFormulaAndUndo() async throws {
        let url = try writeNote("A.md", content: "$1$\n\n* untouched  \n")
        let store = makeStore()
        let bridge = store.editorController
        let web = try await bundledEditor(for: store)
        defer { bridge.detach(webView: web) }
        _ = try await web.callAsyncJavaScript("""
            const editor = document.querySelector('.ProseMirror');
            editor.focus();
            getSelection().collapse(editor.querySelector('[data-math-inline]').firstChild, 0);
            document.execCommand('insertText', false, '$');
            """, arguments: [:], in: nil, contentWorld: .page)
        let flushed = await withCheckedContinuation { continuation in
            bridge.flushSave { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(flushed)
        XCTAssertEqual(try NoteFile.read(url), "\\$1\n\n* untouched  \n")
        XCTAssertTrue(store.toast?.text.contains("formatting") == true)
        let formulas = try await web.callAsyncJavaScript("""
            const editor = document.querySelector('.ProseMirror');
            const formula = () => editor.querySelector('[data-math-inline]').textContent;
            const before = formula();
            editor.dispatchEvent(new KeyboardEvent('keydown', {key:'z', metaKey:true, bubbles:true, cancelable:true}));
            return [before, formula()];
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(formulas as? [String], ["$1", "1"])
    }

    func testUnverifiedWebSaveWarnsOncePerActiveNoteWithoutReplacingUndo() throws {
        let url = try writeNote("A.md")
        try writeNote("B.md")
        let store = makeStore()
        let a = try XCTUnwrap(store.allNotes.first { $0.id == "A.md" })
        let b = try XCTUnwrap(store.allNotes.first { $0.id == "B.md" })
        store.selectNote(a)
        let first = store.editorLoadGeneration
        func send(_ path: String, _ text: String, generation: Int, verified: Bool = false) {
            store.handleWebEditorContentChanged(
                path: path, markdown: text, headings: [], wordCount: nil, lineCount: nil,
                generation: generation, verified: verified
            )
        }
        send("A.md", "ok", generation: first, verified: true)
        XCTAssertNil(store.toast)
        store.selectNote(b)
        send("A.md", "late", generation: first)
        XCTAssertNil(store.toast)
        XCTAssertEqual(try NoteFile.read(url), "late")
        store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == "A.md" }))
        send("A.md", "stale", generation: first)
        XCTAssertNil(store.toast)
        store.showToast("Moved", undoLabel: "Undo") {}
        let undo = store.toast
        send("A.md", "literal", generation: store.editorLoadGeneration)
        XCTAssertEqual(store.toast, undo)
        XCTAssertEqual(try NoteFile.read(url), "literal")
        store.toast = nil
        send("A.md", "literal", generation: store.editorLoadGeneration)
        XCTAssertTrue(store.toast?.text.contains("formatting") == true)
        store.toast = nil
        store.selectNote(b)
        send("B.md", "other", generation: store.editorLoadGeneration)
        XCTAssertNotNil(store.toast)
        store.toast = nil
        store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == "A.md" }))
        send("A.md", "again", generation: store.editorLoadGeneration)
        XCTAssertNil(store.toast)
        XCTAssertEqual(try NoteFile.read(url), "again")
        try writeNote("New/Other.md")
        store.moveNote(try XCTUnwrap(store.selectedNote), toFolder: "New")
        store.toast = nil
        send("New/A.md", "moved", generation: store.editorLoadGeneration)
        XCTAssertNil(store.toast)
        XCTAssertEqual(try NoteFile.read(vaultRoot.appendingPathComponent("New/A.md")), "moved")
    }

    func testExternalChangeBeforeLateWebSaveUsesLastOpenNotRefreshedIndex() throws {
        let url = try writeNote("A.md")
        try writeNote("B.md", content: "other")
        let store = makeStore()
        store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == "A.md" }))
        store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == "B.md" }))
        try writeNote("A.md", content: "external")
        store.reloadVault()
        store.handleWebEditorContentChanged(path: "A.md", markdown: "late", headings: [], wordCount: nil, lineCount: nil)
        XCTAssertEqual(store.editorText, "other")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "external")
        XCTAssertTrue(store.externalChangeDetected)
        XCTAssertTrue(makeStore().allNotes.contains { $0.content == "late" })
    }

    func testQueuedWebSaveFollowsTwoConflictsOnlyWhileSessionIsActive() throws {
        let original = try writeNote("A.md")
        let store = makeStore()
        let generation = store.editorLoadGeneration
        func send(_ text: String) {
            store.handleWebEditorContentChanged(
                path: "A.md", markdown: text, headings: [], wordCount: nil, lineCount: nil, generation: generation
            )
        }
        func files() throws -> [String: Data] {
            let names = try FileManager.default.contentsOfDirectory(atPath: vaultRoot.path)
            return try Dictionary(uniqueKeysWithValues: names.map {
                ($0, try Data(contentsOf: vaultRoot.appendingPathComponent($0)))
            })
        }

        let externalA = Data("external A\r\n".utf8)
        let externalB = Data("Cafe\u{301}\n".utf8)
        try externalA.write(to: original)
        send("Caf\u{e9}\n")
        let first = try XCTUnwrap(store.selectedNoteID)
        guard first != "A.md" else { return XCTFail("Expected a conflict copy") }
        try externalB.write(to: vaultRoot.appendingPathComponent(first))
        send("second")
        let latest = try XCTUnwrap(store.selectedNote)
        guard latest.id != first, latest.id != "A.md" else { return XCTFail("Expected a second conflict copy") }
        XCTAssertEqual(store.editorLoadGeneration, generation)

        send("queued")
        XCTAssertEqual(store.selectedNoteID, latest.id)
        XCTAssertEqual(store.editorText, "queued")
        XCTAssertEqual(store.editorLoadGeneration, generation)
        XCTAssertEqual(try files(), ["A.md": externalA, first: externalB, latest.id: Data("queued".utf8)])

        try writeNote("Other.md")
        store.reloadVault()
        store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == "Other.md" }))
        let before = try files()
        send("late")
        store.handleWebEditorContentChanged(
            path: latest.id, markdown: "late copy", headings: [], wordCount: nil, lineCount: nil, generation: generation
        )
        XCTAssertEqual(store.selectedNoteID, "Other.md")
        XCTAssertEqual(store.editorText, "# Note\n")
        XCTAssertEqual(try files(), before)
        store.selectNote(latest)
        XCTAssertNotEqual(store.editorLoadGeneration, generation)
        send("stale")
        XCTAssertEqual(try files(), before)
        XCTAssertEqual(store.editorText, "queued")
    }

    func testQueuedWebUndoAfterRecoveryRenamePreservesTextWithoutOverwriting() throws {
        let path = "Work/A.md"
        let original = try writeNote(path, content: "baseline")
        let store = makeStore()
        let generation = store.editorLoadGeneration
        func send(_ text: String) {
            store.handleWebEditorContentChanged(
                path: path, markdown: text, headings: [], wordCount: nil, lineCount: nil, generation: generation
            )
        }
        let external = Data("external\r\n".utf8)
        try external.write(to: original)
        send("first")
        let first = try XCTUnwrap(store.selectedNoteID)
        store.renameSelectedNote(to: "Renamed")
        XCTAssertEqual(store.selectedNoteID, "Work/Renamed.md")
        XCTAssertEqual(store.editorLoadGeneration, generation)
        let replacement = try writeNote(first, content: "replacement")
        send("baseline")
        let copy = try XCTUnwrap(store.selectedNote)
        XCTAssertEqual(copy.folderPath, "Work")
        XCTAssertEqual(copy.content, "baseline")
        XCTAssertEqual(try NoteFile.read(vaultRoot.appendingPathComponent(copy.id)), "baseline")
        XCTAssertEqual(store.editorText, "baseline")
        XCTAssertEqual(store.editorLoadGeneration, generation)
        send("latest")
        XCTAssertTrue(store.flushAllDrafts())
        XCTAssertEqual(store.selectedNoteID, copy.id)
        XCTAssertEqual(store.editorText, "latest")
        XCTAssertEqual(try NoteFile.read(vaultRoot.appendingPathComponent(copy.id)), "latest")
        XCTAssertEqual(try Data(contentsOf: original), external)
        XCTAssertEqual(try NoteFile.read(replacement), "replacement")
        XCTAssertEqual(try NoteFile.read(vaultRoot.appendingPathComponent("Work/Renamed.md")), "first")
        XCTAssertEqual(makeStore().allNotes.count, 4)
    }

    func testReopenedFailedRecoveryDraftFlushesLatestWebEdit() throws {
        let original = try writeNote("A.md", content: "baseline")
        let store = makeStore()
        let generation = store.editorLoadGeneration
        try writeNote("A.md", content: "external")
        store.handleWebEditorContentChanged(
            path: "A.md", markdown: "first", headings: [], wordCount: nil, lineCount: nil, generation: generation
        )
        store.renameSelectedNote(to: "Renamed")
        let renamed = try XCTUnwrap(store.selectedNote)
        let source = try XCTUnwrap(store.allNotes.first { $0.id == "A.md" })
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: vaultRoot.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: vaultRoot.path) }
        store.handleWebEditorContentChanged(
            path: "A.md", markdown: "draft", headings: [], wordCount: nil, lineCount: nil, generation: generation
        )
        XCTAssertNotNil(store.errorBanner)
        store.selectNote(renamed)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: vaultRoot.path)
        store.selectNote(source)
        XCTAssertEqual(store.editorText, "draft")
        store.handleWebEditorContentChanged(
            path: "A.md", markdown: "edited", headings: [], wordCount: nil, lineCount: nil,
            generation: store.editorLoadGeneration
        )
        XCTAssertTrue(store.flushAllDrafts())
        XCTAssertEqual(store.editorText, "edited")
        XCTAssertEqual(store.selectedNote?.content, "edited")
        XCTAssertEqual(try NoteFile.read(original), "external")
        XCTAssertEqual(try NoteFile.read(vaultRoot.appendingPathComponent("Renamed.md")), "first")
        XCTAssertEqual(makeStore().allNotes.map(\.content).sorted(), ["edited", "external", "first"])
    }

    func testExternalReloadWaitsForPendingWebEdit() throws {
        let url = try writeNote("A.md")
        var finish: (@MainActor (Bool) -> Void)?
        let store = makeStore { finish = $0 }
        try writeNote("A.md", content: "external")
        store.reloadSelectedNoteFromDisk()
        XCTAssertEqual(store.editorText, "# Note\n")
        let flushed = try XCTUnwrap(finish)
        store.handleWebEditorContentChanged(path: "A.md", markdown: "pending", headings: [], wordCount: nil, lineCount: nil)
        flushed(true)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "external")
        XCTAssertTrue(makeStore().allNotes.contains { $0.content == "pending" })
        XCTAssertNil(store.errorBanner)
    }

    func testExternalReloadRejectsStaleCallbacksAndKeepsDirtyTextOnUnrelatedRefresh() throws {
        let url = try writeNote("A.md")
        let store = makeStore()
        let generation = store.editorLoadGeneration
        store.updateEditorText("pending")
        try writeNote("B.md")
        store.reloadVault()
        XCTAssertEqual(store.editorText, "pending")
        XCTAssertEqual(store.editorLoadGeneration, generation)
        XCTAssertTrue(store.flushPendingSave())

        try writeNote("A.md", content: "external")
        store.reloadVault()
        store.handleWebEditorContentChanged(
            path: "A.md", markdown: "stale", headings: [], wordCount: nil, lineCount: nil, generation: generation
        )
        XCTAssertEqual(store.editorText, "external")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "external")
    }

    func testExternalDeletionWithFailedDraftRetainsLatestEditThroughRetry() throws {
        let url = try writeNote("A.md")
        try writeNote("B.md")
        let store = makeStore()
        let original = try XCTUnwrap(store.allNotes.first { $0.id == "A.md" })
        let other = try XCTUnwrap(store.allNotes.first { $0.id == "B.md" })
        store.selectNote(original)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: vaultRoot.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: vaultRoot.path) }
        store.updateEditorText("draft")
        XCTAssertFalse(store.flushPendingSave())
        let retry = try XCTUnwrap(store.errorBanner?.retryAction)
        store.selectNote(other)
        store.reloadVault()
        store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == original.id }))
        store.reloadSelectedNoteFromDisk()
        XCTAssertEqual(store.editorText, "draft")
        store.updateEditorText("latest")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: vaultRoot.path)
        retry()
        retry()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(makeStore().allNotes.filter { $0.id != other.id }.map(\.content), ["latest"])
    }

    private func leaveDeletedDraft(_ id: String, selecting nextID: String, in store: VaultStore) throws {
        store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == id }))
        try FileManager.default.removeItem(at: vaultRoot.appendingPathComponent(id))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: vaultRoot.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: vaultRoot.path) }
        store.updateEditorText("draft for \(id)")
        store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == nextID }))
        XCTAssertNotNil(store.errorBanner)
        XCTAssertEqual(store.selectedNoteID, nextID)
    }

    func testUndoingFailedDraftToBaselineRemovesDeletedNoteInBothEditors() throws {
        try writeNote("B.md", content: "other")
        for web in [false, true] {
            let url = try writeNote("A.md", content: "baseline")
            let store = makeStore()
            try leaveDeletedDraft("A.md", selecting: "B.md", in: store)
            store.reloadVault()
            store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == "A.md" }))
            XCTAssertEqual(store.editorText, "draft for A.md")

            if web {
                store.handleWebEditorContentChanged(
                    path: "A.md", markdown: "baseline", headings: [], wordCount: nil, lineCount: nil
                )
            } else {
                store.updateEditorText("baseline")
            }

            XCTAssertEqual(store.allNotes.map(\.id), ["B.md"])
            XCTAssertEqual(store.rootLooseNotes.map(\.id), ["B.md"])
            XCTAssertEqual(store.recentNotes.map(\.id), ["B.md"])
            XCTAssertEqual(store.selectedNoteID, "B.md")
            XCTAssertEqual(store.editorText, "other")
            XCTAssertTrue(store.flushAllDrafts())
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
    }

    func testUndoingDeletedDraftWaitsForPendingWebEditsBeforeReplacingSelection() throws {
        let url = try writeNote("A.md", content: "baseline")
        try writeNote("B.md")
        var finish: (@MainActor (Bool) -> Void)?
        let store = makeStore { finish = $0 }
        try leaveDeletedDraft("A.md", selecting: "B.md", in: store)
        store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == "A.md" }))
        store.handleWebEditorContentChanged(
            path: "A.md", markdown: "baseline", headings: [], wordCount: nil, lineCount: nil
        )
        XCTAssertEqual(store.selectedNoteID, "A.md")
        store.handleWebEditorContentChanged(
            path: "A.md", markdown: "newer edit", headings: [], wordCount: nil, lineCount: nil
        )
        try XCTUnwrap(finish)(true)

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(store.selectedNoteID, "A (Slate conflict).md")
        XCTAssertEqual(try NoteFile.read(vaultRoot.appendingPathComponent("A (Slate conflict).md")), "newer edit")
    }

    private final class ToggleWebView: WKWebView {
        var flushID: UUID?

        override func evaluateJavaScript(
            _ javaScriptString: String,
            completionHandler: (@MainActor @Sendable (Any?, Error?) -> Void)? = nil
        ) {
            if javaScriptString.hasPrefix("window.notesBridge.flushSave('"),
               let id = javaScriptString.split(separator: "'").dropFirst().first {
                flushID = UUID(uuidString: String(id))
            }
            completionHandler?(nil, nil)
        }
    }

    private func switchToMarkdownDuringUndo(
        navigationSucceeds: Bool, unrelatedError: ErrorBanner? = nil,
        afterUndo: (VaultStore) throws -> Void = { _ in }
    ) throws -> VaultStore {
        let url = try writeNote("A.md", content: "baseline")
        var finish: (@MainActor (Bool) -> Void)?
        let store = makeStore { finish = $0 }
        store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == "A.md" }))
        let web = ToggleWebView()
        store.editorController.attach(webView: web)
        store.editorController.markReady()
        defer { store.editorController.detach(webView: web) }

        let fm = FileManager.default
        try fm.removeItem(at: url)
        let originalMode = try permissions(vaultRoot)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: vaultRoot.path)
        store.handleWebEditorContentChanged(
            path: "A.md", markdown: "draft", headings: [], wordCount: nil, lineCount: nil
        )
        try fm.setAttributes([.posixPermissions: originalMode], ofItemAtPath: vaultRoot.path)
        XCTAssertNotNil(store.errorBanner?.retryAction)
        if let unrelatedError { store.errorBanner = unrelatedError }

        store.toggleEditorSurfaceMode()
        let toggleID = try XCTUnwrap(web.flushID)
        XCTAssertEqual(store.editorSurfaceMode, .wysiwyg)
        XCTAssertNil(finish)
        store.handleWebEditorContentChanged(
            path: "A.md", markdown: "baseline", headings: [], wordCount: nil, lineCount: nil
        )
        let finishNavigation = try XCTUnwrap(finish)
        XCTAssertEqual(store.selectedNoteID, "A.md")
        try afterUndo(store)
        store.editorController.finishFlush(toggleID, success: true)
        XCTAssertEqual(store.editorSurfaceMode, .source)
        XCTAssertFalse(store.allNotes.contains { $0.id == "A.md" })
        XCTAssertEqual(store.errorBanner, unrelatedError)
        finishNavigation(navigationSucceeds)
        XCTAssertEqual(store.errorBanner, unrelatedError)
        XCTAssertFalse(fm.fileExists(atPath: url.path))
        return store
    }

    func testMarkdownSwitchDuringUndoClearsDeletedNoteBeforeLateNavigation() throws {
        for success in [true, false] {
            let store = try switchToMarkdownDuringUndo(navigationSucceeds: success)
            XCTAssertTrue(store.allNotes.isEmpty)
            XCTAssertTrue(store.rootLooseNotes.isEmpty)
            XCTAssertTrue(store.recentNotes.isEmpty)
            XCTAssertNil(store.selectedNoteID)
            XCTAssertEqual(store.editorText, "")
        }
    }

    func testMarkdownSwitchDuringUndoKeepsNewerTypingSelected() throws {
        let store = try switchToMarkdownDuringUndo(navigationSucceeds: false) { store in
            store.handleWebEditorContentChanged(
                path: "A.md", markdown: "newer edit", headings: [], wordCount: nil, lineCount: nil
            )
        }
        XCTAssertEqual(store.selectedNoteID, "A (Slate conflict).md")
        XCTAssertEqual(store.editorText, "newer edit")
        XCTAssertEqual(try NoteFile.read(vaultRoot.appendingPathComponent("A (Slate conflict).md")), "newer edit")
    }

    func testMarkdownSwitchDuringUndoKeepsLastSelectionAndUnrelatedError() throws {
        try writeNote("_archive/B.md", content: "second")
        try writeNote("C.md", content: "third")
        let error = ErrorBanner(summary: "Other failure", details: "", retryAction: {})
        let store = try switchToMarkdownDuringUndo(navigationSucceeds: true, unrelatedError: error) { store in
            store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == "C.md" }))
            store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == "_archive/B.md" }))
        }
        XCTAssertEqual(store.selectedNoteID, "_archive/B.md")
        XCTAssertEqual(store.editorText, "second")
    }

    func testRenameIntoDeletedDraftRestoresDraftAndPreservesNewerTyping() throws {
        let destination = try writeNote("A.md", content: "old A")
        try writeNote("B.md", content: "B")
        let store = makeStore()
        try leaveDeletedDraft("A.md", selecting: "B.md", in: store)
        store.renameSelectedNote(to: "A")
        XCTAssertEqual(store.selectedNoteID, "A.md")
        XCTAssertEqual(store.editorText, "draft for A.md")
        store.updateEditorText("newer draft")
        store.reloadVault()
        XCTAssertEqual(store.editorText, "newer draft")
        XCTAssertTrue(store.flushAllDrafts())
        XCTAssertEqual(try NoteFile.read(destination), "B")
        XCTAssertEqual(makeStore().allNotes.filter { $0.id != "A.md" }.map(\.content), ["newer draft"])
    }

    func testMoveIntoDeletedDraftDoesNotClearItWhenMovedBytesMatchItsBaseline() throws {
        let destination = try writeNote("A.md")
        try writeNote("Folder/A.md")
        let store = makeStore()
        try leaveDeletedDraft("A.md", selecting: "Folder/A.md", in: store)
        store.moveNote(try XCTUnwrap(store.selectedNote), toFolder: "")
        XCTAssertEqual(store.selectedNoteID, "A.md")
        XCTAssertEqual(store.editorText, "draft for A.md")
        XCTAssertTrue(store.flushAllDrafts())
        XCTAssertEqual(try NoteFile.read(destination), "draft for A.md")
    }

    func testConflictCopySkipsMissingPathReservedByAnotherDraft() throws {
        let reserved = "A (Slate conflict).md"
        let missing = try writeNote(reserved)
        try writeNote("A.md")
        let store = makeStore()
        try leaveDeletedDraft(reserved, selecting: "A.md", in: store)
        try writeNote("A.md", content: "external")
        store.updateEditorText("mine")
        XCTAssertTrue(store.flushPendingSave())
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        XCTAssertTrue(store.flushAllDrafts())
        XCTAssertEqual(Set(makeStore().allNotes.map(\.content)), ["mine", "external", "draft for \(reserved)"])
    }

    func testInactiveRetryCannotClaimDeletedActivePath() throws {
        let active = "A (Slate conflict).md"
        let missing = try writeNote(active)
        try writeNote("A.md")
        let store = makeStore()
        try leaveDeletedDraft("A.md", selecting: active, in: store)
        let retry = try XCTUnwrap(store.errorBanner?.retryAction)
        try FileManager.default.removeItem(at: missing)
        store.updateEditorText("active edit")
        retry()
        XCTAssertFalse(FolderMover.itemExists(at: missing))
        XCTAssertEqual(store.selectedNoteID, active)
        XCTAssertTrue(store.flushPendingSave())
        XCTAssertEqual(Set(makeStore().allNotes.map(\.content)), ["active edit", "draft for A.md"])
    }

    func testQuitReportsInactiveConflictEvenIfAnotherInactiveDraftStillFails() throws {
        let a = try writeNote("A.md")
        let b = try writeNote("B.md")
        try writeNote("C.md")
        let store = VaultStore(initialVaultURL: vaultRoot, defaults: testDefaults, startWatching: false,
                               exchangeNote: { _, _, _ in throw POSIXError(.EACCES) })
        for id in ["A.md", "B.md", "C.md"] {
            store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == id }))
            if id != "C.md" { store.updateEditorText("draft for \(id)") }
        }
        try writeNote("A.md", content: "external")
        let delegate = NotesAppDelegate()
        delegate.store = store
        var notices: [String] = []
        store.presentRecoveryNotice = { notices.append($0) }
        delegate.confirmQuitDespiteSaveFailure = { _ in false }
        XCTAssertEqual(delegate.applicationShouldTerminate(.shared), .terminateCancel)
        XCTAssertEqual(try NoteFile.read(a), "external")
        let copy = try XCTUnwrap(makeStore().allNotes.first { $0.content == "draft for A.md" })
        XCTAssertTrue(notices.first?.contains(copy.id) == true)
        try FileManager.default.removeItem(at: b)
        XCTAssertEqual(delegate.applicationShouldTerminate(.shared), .terminateNow)
        let second = try XCTUnwrap(makeStore().allNotes.first { $0.content == "draft for B.md" })
        XCTAssertTrue(notices.last?.contains(second.id) == true)
    }

    func testVaultSwitchReportsWebConflictBeforeChangingVaults() throws {
        try writeNote("A.md")
        var finish: (@MainActor (Bool) -> Void)?
        let store = makeStore { finish = $0 }
        var notice: String?
        store.presentRecoveryNotice = { [weak store] message in
            XCTAssertEqual(store?.vaultURL, self.vaultRoot)
            notice = message
        }
        let destination = tempRoot.appendingPathComponent("other")
        try writeNote("Other.md", in: destination)
        store.switchVault(to: destination)
        try writeNote("A.md", content: "external")
        store.handleWebEditorContentChanged(path: "A.md", markdown: "mine", headings: [], wordCount: nil, lineCount: nil)
        try XCTUnwrap(finish)(true)
        XCTAssertEqual(store.vaultURL, destination)
        let copy = try XCTUnwrap(makeStore().allNotes.first { $0.content == "mine" })
        XCTAssertTrue(notice?.contains(copy.id) == true)
    }

    func testSwitchingVaultClearsPreviousReadError() throws {
        try Data([0xff]).write(to: vaultRoot.appendingPathComponent("Bad.md"))
        let store = makeStore()
        XCTAssertNotNil(store.errorBanner)
        let destination = tempRoot.appendingPathComponent("other")
        try writeNote("Other.md", in: destination)
        store.switchVault(to: destination)
        XCTAssertEqual(store.selectedNoteID, "Other.md")
        XCTAssertNil(store.errorBanner)
    }

    func testUnreadableNoteInNewVaultDoesNotReuseOldVaultText() throws {
        try writeNote("A.md", content: "previous vault")
        let store = makeStore()
        let destination = tempRoot.appendingPathComponent("other")
        let unreadable = try writeNote("A.md", in: destination)
        try Data([0xff]).write(to: unreadable)
        store.switchVault(to: destination)
        XCTAssertEqual(store.vaultURL, destination)
        XCTAssertTrue(store.allNotes.isEmpty)
        XCTAssertTrue(store.editorText.isEmpty)
        XCTAssertTrue(store.errorBanner?.summary.contains("A.md") == true)
    }

    func testWebSelectionOpensLastClickAfterOneFlush() throws {
        try writeNote("A.md")
        try writeNote("B.md")
        try writeNote("C.md")
        var pending: [@MainActor (Bool) -> Void] = []
        let store = makeStore { pending.append($0) }
        let original = try XCTUnwrap(store.selectedNoteID)
        let targets = store.allNotes.filter { $0.id != original }
        let web = WKWebView()
        store.editorController.attach(webView: web)
        store.editorController.markReady()
        defer { store.editorController.detach(webView: web) }
        store.selectNote(targets[0])
        store.selectNote(targets[1])
        XCTAssertEqual(store.selectedNoteID, original)
        store.handleWebEditorContentChanged(path: original, markdown: "pending", headings: [], wordCount: nil, lineCount: nil)
        for finish in pending { finish(true) }
        XCTAssertEqual(store.selectedNoteID, targets[1].id)
        XCTAssertNil(store.errorBanner)
        XCTAssertEqual(try NoteFile.read(vaultRoot.appendingPathComponent(original)), "pending")
    }

    func testReloadAndWebSelectionKeepBothIndexRefreshAndLastClickInEitherOrder() throws {
        for reloadFirst in [true, false] {
            let root = tempRoot.appendingPathComponent("reloadFirst-\(reloadFirst)")
            for name in ["A.md", "B.md", "C.md"] { try writeNote(name, in: root) }
            var pending: [@MainActor (Bool) -> Void] = []
            let store = makeStore(vault: root) { pending.append($0) }
            let original = try XCTUnwrap(store.selectedNoteID)
            let targets = store.allNotes.filter { $0.id != original }
            let web = WKWebView()
            store.editorController.attach(webView: web)
            store.editorController.markReady()
            defer { store.editorController.detach(webView: web) }
            try writeNote(original, content: "external", in: root)
            try writeNote("Added.md", in: root)
            if reloadFirst { store.reloadVault() }
            store.selectNote(targets[0])
            if !reloadFirst { store.reloadVault() }
            store.selectNote(targets[1])
            XCTAssertEqual(pending.count, 1)
            for finish in pending { finish(true) }
            XCTAssertEqual(store.selectedNoteID, targets[1].id)
            XCTAssertEqual(store.allNotes.first { $0.id == original }?.content, "external")
            XCTAssertTrue(store.allNotes.contains { $0.id == "Added.md" })
            XCTAssertNil(store.errorBanner)
        }
    }

    func testInboxCreationWaitsForWebFlushThenIndexesAndOpensNewNote() throws {
        try writeNote("A.md")
        var finish: (@MainActor (Bool) -> Void)?
        let store = makeStore { finish = $0 }
        try writeNote("A.md", content: "external")
        store.createNote(title: "New")
        let created = vaultRoot.appendingPathComponent("inbox/New.md")
        XCTAssertFalse(FileManager.default.fileExists(atPath: created.path))
        store.handleWebEditorContentChanged(path: "A.md", markdown: "pending", headings: [], wordCount: nil, lineCount: nil)
        try writeNote(XCTUnwrap(store.selectedNoteID), content: "external copy")
        store.handleWebEditorContentChanged(path: "A.md", markdown: "latest", headings: [], wordCount: nil, lineCount: nil)
        try XCTUnwrap(finish)(true)
        XCTAssertEqual(store.selectedNoteID, "inbox/New.md")
        XCTAssertEqual(store.editorText, try NoteFile.read(created))
        XCTAssertTrue(store.allNotes.contains { $0.content == "latest" })
    }

    func testExistingFolderCreationContinuesAfterLocalDraftRecovery() throws {
        try writeNote("Work/A.md")
        let store = makeStore()
        store.updateEditorText("pending")
        try writeNote("Work/A.md", content: "external")
        store.createNote(title: "New", inExistingFolder: "Work")
        XCTAssertEqual(store.selectedNoteID, "Work/New.md")
        XCTAssertEqual(store.editorText, "# New\n\n")
        XCTAssertEqual(Set(store.allNotes.map(\.content)), ["pending", "external", "# New\n\n"])
    }

    func testRenameStillStopsAfterWebFlushRedirectsToRecovery() throws {
        let original = try writeNote("A.md")
        var finish: (@MainActor (Bool) -> Void)?
        let store = makeStore { finish = $0 }
        store.renameSelectedNote(to: "Renamed")
        try writeNote("A.md", content: "external")
        store.handleWebEditorContentChanged(path: "A.md", markdown: "pending", headings: [], wordCount: nil, lineCount: nil)
        try writeNote(XCTUnwrap(store.selectedNoteID), content: "external copy")
        store.handleWebEditorContentChanged(path: "A.md", markdown: "latest", headings: [], wordCount: nil, lineCount: nil)
        try XCTUnwrap(finish)(true)
        XCTAssertNil(store.errorBanner)
        XCTAssertEqual(try NoteFile.read(original), "external")
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Renamed.md")))
        XCTAssertEqual(store.selectedNote?.content, "latest")
    }

    private func permissions(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? Int)
    }

    func testNormalSavePreservesModeButConflictCopyIsPrivate() throws {
        let original = try writeNote("A.md")
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: original.path)
        let store = makeStore()
        store.updateEditorText("normal")
        XCTAssertTrue(store.flushPendingSave())
        XCTAssertEqual(try permissions(original), 0o640)
        try writeNote("A.md", content: "external")
        store.updateEditorText("mine")
        XCTAssertTrue(store.flushPendingSave())
        let copy = try XCTUnwrap(store.selectedNoteID)
        XCTAssertNotEqual(copy, "A.md")
        XCTAssertEqual(try permissions(vaultRoot.appendingPathComponent(copy)), 0o600)
    }

    func testUnsupportedSwapLeavesOriginalAndUpdatesOneExplainedCopy() throws {
        let original = try writeNote("A.md", content: "original")
        let store = VaultStore(initialVaultURL: vaultRoot, defaults: testDefaults, startWatching: false,
                               exchangeNote: { _, _, _ in throw POSIXError(.ENOTSUP) })
        store.updateEditorText("first")
        XCTAssertTrue(store.flushPendingSave())
        let copy = try XCTUnwrap(store.selectedNoteID)
        XCTAssertNotEqual(copy, "A.md")
        XCTAssertTrue(store.externalChangeNotice?.contains("atomic") == true)
        XCTAssertTrue(store.externalChangeNotice?.contains(copy) == true)
        XCTAssertEqual(try NoteFile.read(vaultRoot.appendingPathComponent(copy)), "first")
        XCTAssertEqual(try permissions(vaultRoot.appendingPathComponent(copy)), 0o600)
        store.updateEditorText("latest")
        XCTAssertTrue(store.flushAllDrafts())
        XCTAssertEqual(try NoteFile.read(original), "original")
        XCTAssertEqual(try NoteFile.read(vaultRoot.appendingPathComponent(copy)), "latest")
        XCTAssertEqual(try permissions(vaultRoot.appendingPathComponent(copy)), 0o600)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: vaultRoot.path)), ["A.md", copy])
        try writeNote(copy, content: "external")
        store.updateEditorText("after conflict")
        XCTAssertTrue(store.flushAllDrafts())
        XCTAssertEqual(try NoteFile.read(vaultRoot.appendingPathComponent(copy)), "external")
        XCTAssertEqual(Set(makeStore().allNotes.map(\.content)), ["original", "external", "after conflict"])
    }

    func testInterruptedRecoveryRestoresPreviousCopyAndRetriesDraft() throws {
        try checkInterruptedRecovery(occupant: nil)
    }

    func testInterruptedRecoveryKeepsNewOccupantAndReportsBackupBeforeRetry() throws {
        try checkInterruptedRecovery(occupant: Data("other writer\r\n".utf8))
    }

    private func checkInterruptedRecovery(occupant: Data?) throws {
        let original = try writeNote("A.md", content: "original\r\n")
        let previous = "\u{feff}first\r\n"
        let draft = "latest\r\n\n"
        let store = VaultStore(initialVaultURL: vaultRoot, defaults: testDefaults, startWatching: false,
                               exchangeNote: { _, _, _ in throw POSIXError(.ENOTSUP) })
        store.updateEditorText(previous)
        XCTAssertTrue(store.flushPendingSave())
        let copyID = try XCTUnwrap(store.selectedNoteID)
        XCTAssertNotEqual(copyID, "A.md")
        let copy = vaultRoot.appendingPathComponent(copyID)
        XCTAssertEqual(try Data(contentsOf: copy), Data(previous.utf8))

        store.saveHook = { step in
            guard case .recoveryMoved = step else { return }
            XCTAssertFalse(FolderMover.itemExists(at: copy))
            if let occupant {
                try occupant.write(to: copy, options: .withoutOverwriting)
            } else {
                throw POSIXError(.EIO)
            }
        }
        store.updateEditorText(draft)
        XCTAssertFalse(store.flushPendingSave())
        let retry = try XCTUnwrap(store.errorBanner?.retryAction)
        XCTAssertEqual(store.selectedNoteID, copyID)
        XCTAssertEqual(store.editorText, draft)
        XCTAssertEqual(try Data(contentsOf: original), Data("original\r\n".utf8))
        XCTAssertEqual(try Data(contentsOf: copy), occupant ?? Data(previous.utf8))
        let files = try FileManager.default.contentsOfDirectory(at: vaultRoot, includingPropertiesForKeys: nil)
        let backups = files.filter { $0.pathExtension == "bak" }
        XCTAssertEqual(files.count, occupant == nil ? 2 : 3)
        XCTAssertEqual(backups.count, occupant == nil ? 0 : 1)
        if occupant != nil {
            let backup = try XCTUnwrap(backups.first)
            XCTAssertEqual(try Data(contentsOf: backup), Data(previous.utf8))
            let notice = try XCTUnwrap(store.externalChangeNotice)
            let path = try XCTUnwrap(notice.firstMatch(of: #/(/[^\n]+\.bak)/#)?.1)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: String(path))), Data(previous.utf8))
        }

        store.saveHook = nil
        retry()
        let savedID = try XCTUnwrap(store.selectedNoteID)
        XCTAssertEqual(try Data(contentsOf: vaultRoot.appendingPathComponent(savedID)), Data(draft.utf8))
        XCTAssertEqual(try Data(contentsOf: original), Data("original\r\n".utf8))
        if let occupant {
            XCTAssertEqual(try Data(contentsOf: copy), occupant)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(backups.first)), Data(previous.utf8))
        } else {
            XCTAssertEqual(savedID, copyID)
        }
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: vaultRoot.path)),
                       Set(files.map(\.lastPathComponent) + [savedID]))
    }

    func testSaveRefusesParentSymlinkInsertedBeforeStagingAndRetriesDraft() throws {
        try checkRedirectBeforeStaging("A.md")
    }

    func testSaveRefusesAncestorSymlinkInsertedBeforeStagingAndRetriesDraft() throws {
        try checkRedirectBeforeStaging("Nested/A.md")
    }

    func testConflictCopyRefusesRedirectedAncestorBeforeWrite() throws {
        try checkRedirectBeforeStaging("Nested/A.md", conflict: true)
    }

    func testSaveRefusesRealFolderReplacementBeforeStaging() throws {
        try checkRedirectBeforeStaging("Nested/A.md", replaceFolder: true)
    }

    func testConflictCopyRefusesRealFolderReplacementBeforeStaging() throws {
        try checkRedirectBeforeStaging("Nested/A.md", conflict: true, replaceFolder: true)
    }

    private func checkRedirectBeforeStaging(_ relative: String, conflict: Bool = false, replaceFolder: Bool = false) throws {
        let fm = FileManager.default
        let original = try writeNote("Work/\(relative)", content: "baseline")
        let parent = vaultRoot.appendingPathComponent("Work")
        let moved = tempRoot.appendingPathComponent("moved")
        let redirect = tempRoot.appendingPathComponent("decoy")
        let decoy = try writeNote(relative, content: "baseline", in: redirect)
        let outside = decoy.deletingLastPathComponent()
        // Even creating and then removing a staging file changes the directory timestamp.
        let stamp = Date(timeIntervalSince1970: 1_600_000_000)
        try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: outside.path)
        let alias = tempRoot.appendingPathComponent("vault-alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: vaultRoot)
        let store = makeStore(vault: alias)
        if conflict { try Data("external".utf8).write(to: original) }
        store.saveHook = { step in
            guard case .beforeStaging = step else { return }
            try fm.moveItem(at: parent, to: moved)
            if replaceFolder {
                try fm.moveItem(at: redirect, to: parent)
            } else {
                try fm.createSymbolicLink(at: parent, withDestinationURL: redirect)
            }
        }
        store.updateEditorText("draft\r\n")
        XCTAssertFalse(store.flushPendingSave())
        XCTAssertEqual(FolderMover.isSymbolicLink(at: parent), !replaceFolder)
        XCTAssertTrue(store.errorBanner?.summary.localizedCaseInsensitiveContains("folder") == true)
        XCTAssertEqual(store.editorText, "draft\r\n")
        let untouched = moved.appendingPathComponent(relative)
        XCTAssertEqual(try NoteFile.read(untouched), conflict ? "external" : "baseline")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: untouched.deletingLastPathComponent().path), ["A.md"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: vaultRoot.path), ["Work"])
        let retry = try XCTUnwrap(store.errorBanner?.retryAction)
        store.saveHook = nil
        if replaceFolder {
            try fm.moveItem(at: parent, to: redirect)
        } else {
            try fm.removeItem(at: parent)
        }
        XCTAssertEqual(try Data(contentsOf: decoy), Data("baseline".utf8))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: outside.path), ["A.md"])
        XCTAssertEqual(try fm.attributesOfItem(atPath: outside.path)[.modificationDate] as? Date, stamp)
        try fm.moveItem(at: moved, to: parent)
        retry()
        let saved = try XCTUnwrap(store.selectedNoteID)
        if conflict {
            XCTAssertEqual(try NoteFile.read(original), "external")
            XCTAssertEqual(saved, "Work/Nested/A (Slate conflict).md")
        } else {
            XCTAssertEqual(saved, "Work/\(relative)")
        }
        XCTAssertEqual(try Data(contentsOf: alias.appendingPathComponent(saved)), Data("draft\r\n".utf8))
        XCTAssertEqual(try Data(contentsOf: decoy), Data("baseline".utf8))
    }

    func testSaveKeepsDraftWhenReplacementFolderHasDifferentNote() throws {
        try checkFolderReplacedBeforeRead(replacement: "someone else's note")
    }

    func testSaveKeepsDraftWhenReplacementFolderHasNoNote() throws {
        try checkFolderReplacedBeforeRead(replacement: nil)
    }

    private func checkFolderReplacedBeforeRead(replacement: String?) throws {
        let fm = FileManager.default
        let note = try writeNote("Work/A.md", content: "baseline")
        let folder = note.deletingLastPathComponent()
        let moved = tempRoot.appendingPathComponent("moved")
        let store = makeStore()
        store.saveHook = { step in
            guard case .directoryOpened = step else { return }
            try fm.moveItem(at: folder, to: moved)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            if let replacement { try Data(replacement.utf8).write(to: note) }
        }
        store.updateEditorText("draft")
        XCTAssertFalse(store.flushPendingSave())
        XCTAssertEqual(store.selectedNoteID, "Work/A.md")
        XCTAssertEqual(store.editorText, "draft")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), replacement == nil ? [] : ["A.md"])
        if let replacement { XCTAssertEqual(try NoteFile.read(note), replacement) }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: vaultRoot.path), ["Work"])
        XCTAssertEqual(try NoteFile.read(moved.appendingPathComponent("A.md")), "baseline")

        store.saveHook = nil
        let retry = try XCTUnwrap(store.errorBanner?.retryAction)
        try fm.removeItem(at: folder)
        try fm.moveItem(at: moved, to: folder)
        retry()
        XCTAssertEqual(try NoteFile.read(note), "draft")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), ["A.md"])
    }

    func testUnsupportedSwapContinuesSavingInRenamedRecoveryCopy() throws {
        let original = try writeNote("A.md", content: "original")
        let store = VaultStore(initialVaultURL: vaultRoot, defaults: testDefaults, startWatching: false,
                               exchangeNote: { _, _, _ in throw POSIXError(.ENOTSUP) })
        store.updateEditorText("first")
        XCTAssertTrue(store.flushPendingSave())
        XCTAssertNotEqual(store.selectedNoteID, "A.md")
        store.renameSelectedNote(to: "Renamed")
        XCTAssertEqual(store.selectedNoteID, "Renamed.md")
        store.updateEditorText("latest")
        XCTAssertTrue(store.flushPendingSave())
        XCTAssertEqual(store.selectedNoteID, "Renamed.md")
        XCTAssertEqual(try NoteFile.read(original), "original")
        XCTAssertEqual(try NoteFile.read(vaultRoot.appendingPathComponent("Renamed.md")), "latest")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: vaultRoot.path)), ["A.md", "Renamed.md"])
    }

    func testExternalReplacementDuringExchangeRemainsRecoverable() throws {
        let original = try writeNote("A.md", content: "original")
        let staged = try writeNote(".stage", content: "local")
        try writeNote("A.md", content: "intervening")
        let result = try NoteFile.exchange(staged, with: original, expected: Data("original".utf8))
        guard case .displaced(let recovery) = result else { return XCTFail("No recovery path") }
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "local")
        XCTAssertEqual(try String(contentsOf: recovery, encoding: .utf8), "intervening")
        XCTAssertTrue(makeStore().allNotes.contains { $0.content == "intervening" })
    }

    func testExternalConflictOnReselectKeepsEditingTheCopy() throws {
        let url = try writeNote("A.md")
        let store = makeStore()
        let note = try XCTUnwrap(store.selectedNote)
        let generation = store.editorLoadGeneration
        try writeNote("A.md", content: "external")
        store.updateEditorText("draft")
        store.selectNote(note)
        XCTAssertEqual(store.editorLoadGeneration, generation)
        XCTAssertEqual(store.editorText, "draft")
        store.handleWebEditorContentChanged(
            path: note.id, markdown: "latest", headings: [], wordCount: nil, lineCount: nil, generation: generation
        )
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "external")
        XCTAssertEqual(makeStore().allNotes.filter { $0.id != note.id }.map(\.content), ["latest"])
    }

    func testUnreadableInactiveNoteKeepsRowAndReportsPath() throws {
        try writeNote("A.md")
        let inactive = try writeNote("B.md")
        let store = makeStore()
        store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == "A.md" }))
        try Data([0xff]).write(to: inactive)
        store.reloadVault()
        XCTAssertTrue(store.allNotes.contains { $0.id == "B.md" })
        XCTAssertTrue(store.errorBanner?.summary.contains("B.md") == true)
        XCTAssertTrue(makeStore().errorBanner?.summary.contains("B.md") == true)
        XCTAssertEqual(try Data(contentsOf: inactive), Data([0xff]))
    }

    func testWatcherSkipsOwnSaveButReadsSamePathWrittenExternally() async throws {
        try writeNote("A.md")
        try Data([0xff]).write(to: vaultRoot.appendingPathComponent("Bad.md"))
        let store = VaultStore(initialVaultURL: vaultRoot, defaults: testDefaults)
        // Let FSEvents deliver creation of the temporary vault itself.
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(store.errorBanner?.summary.contains("Bad.md") == true)
        store.errorBanner = nil
        store.updateEditorText("own")
        XCTAssertTrue(store.flushPendingSave())
        try await Task.sleep(for: .seconds(1))
        XCTAssertNil(store.errorBanner, "An own save re-read unrelated files")
        try writeNote("A.md", content: "external")
        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline, store.editorText != "external" {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(store.editorText, "external")
    }

    func testWatcherReloadsLastSavedBytesRestoredAfterDirectReopen() async throws {
        let url = try writeNote("A.md")
        try writeNote("B.md")
        let store = VaultStore(initialVaultURL: vaultRoot, defaults: testDefaults)
        let a = try XCTUnwrap(store.allNotes.first { $0.id == "A.md" })
        let b = try XCTUnwrap(store.allNotes.first { $0.id == "B.md" })
        store.selectNote(a)
        try await Task.sleep(for: .seconds(1))

        // Stay on the main actor until both external writes are queued for the watcher.
        store.updateEditorText("saved")
        XCTAssertTrue(store.flushPendingSave())
        store.selectNote(b)
        try "external".write(to: url, atomically: false, encoding: .utf8)
        store.selectNote(a)
        XCTAssertEqual(store.editorText, "external")
        try "saved".write(to: url, atomically: false, encoding: .utf8)

        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline, store.editorText != "saved" {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(store.selectedNoteID, "A.md")
        XCTAssertEqual(store.editorText, "saved")
        XCTAssertFalse(store.externalChangeDetected)
    }

    func testExternalWatcherPicksUpChangesAlongsideOwnSave() async throws {
        try writeNote("A.md")
        let removed = try writeNote("B.md")
        let store = VaultStore(initialVaultURL: vaultRoot, defaults: testDefaults)
        store.selectNote(try XCTUnwrap(store.allNotes.first { $0.id == "A.md" }))
        store.updateEditorText("own save")
        XCTAssertTrue(store.flushPendingSave())
        try writeNote("A.md", content: "external")
        try writeNote("New.MD")
        try FileManager.default.removeItem(at: removed)
        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline {
            if store.editorText == "external", store.allNotes.map(\.id).sorted() == ["A.md", "New.MD"] { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Watcher left \(store.editorText) and \(store.allNotes.map(\.id))")
    }

    // MARK: - Note Rename

    func testMovedLinksMatchAssetCaseByVolumeButRequireExactMarkdownPaths() throws {
        let original = "![photo](photo.png) [file](file.pdf) [note](b.md) ![missing](other.png)"
        let source = try writeNote("Work/A.md", content: original)
        try writeNote("Work/Photo.PNG")
        try writeNote("Work/File.PDF")
        try writeNote("Work/B.md")
        try writeNote("New/photo.png")
        try writeNote("New/file.pdf")
        try writeNote("Elsewhere/other.png")
        let store = makeStore()
        store.openWikiLink("Work/A")
        store.moveNote(try XCTUnwrap(store.selectedNote), toFolder: "New")
        let caseSensitive = try vaultRoot.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames
        let expected = "![photo](../Work/Photo.PNG) [file](../Work/File.PDF) [note](b.md) ![missing](other.png)"
        XCTAssertEqual(store.editorText, caseSensitive == false ? expected : original)
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(source), original)
    }

    func testMovedLinksRebaseOnlyInVaultLeafImageSymlinksForMarkdown() throws {
        let original = "![ok](alias.png) ![[alias.png]] ![external](outside.png) ![dir](alias/photo.png) [note](alias.md)"
        let source = try writeNote("Work/A.md", content: original)
        let image = try writeNote("Assets/photo.png", content: "image")
        let outside = try writeNote("outside.png", in: tempRoot)
        let note = try writeNote("B.md", content: "[source](Work/A.md)")
        for (name, target) in [("alias.png", image), ("outside.png", outside),
                               ("alias", image.deletingLastPathComponent()), ("alias.md", note)] {
            try FileManager.default.createSymbolicLink(at: vaultRoot.appendingPathComponent("Work/\(name)"),
                                                      withDestinationURL: target)
        }
        let store = makeStore()
        store.openWikiLink("Work/A")
        store.moveNote(try XCTUnwrap(store.selectedNote), toFolder: "New")
        XCTAssertEqual(store.editorText,
            "![ok](../Work/alias.png) ![[alias.png]] ![external](outside.png) ![dir](alias/photo.png) [note](alias.md)")
        XCTAssertNil(store.images.resolve("alias.png", from: "Work/A.md"))
        XCTAssertTrue(FolderMover.isSymbolicLink(at: vaultRoot.appendingPathComponent("Work/alias.md")))
        XCTAssertEqual(try NoteFile.read(image), "image")
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(source), original)
    }

    func testMovedLinksFindShadowedEmbedsAndEscapedFolderReferences() throws {
        try writeNote("Local/photo.png")
        try writeNote("Other/Old/photo.png")
        let ref = try writeNote("Other/Ref.md", content: "![[Local/photo.png]]")
        let definition = try writeNote("Index.md", content: "[asset]: Other/%4Fld/photo.png")
        let entity = try writeNote("Entity.md", content: "![asset](Other/&#79;ld/photo.png)")
        let store = makeStore()
        store.renameFolder("Other/Old", to: "Local")
        XCTAssertEqual(try NoteFile.read(ref), "![[../Local/photo.png]]")
        XCTAssertEqual(try NoteFile.read(definition), "[asset]: Other/Local/photo.png")
        XCTAssertEqual(try NoteFile.read(entity), "![asset](Other/Local/photo.png)")
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(ref), "![[Local/photo.png]]")
        XCTAssertEqual(try NoteFile.read(definition), "[asset]: Other/%4Fld/photo.png")
        XCTAssertEqual(try NoteFile.read(entity), "![asset](Other/&#79;ld/photo.png)")
    }

    func testMovedLinksEscapeParenthesesPreviouslyBalancedAcrossComponents() throws {
        try writeNote("old(/a).md")
        let original = "[one](old(/a).md)"
        let ref = try writeNote("Ref.md", content: original)
        let store = makeStore()
        store.renameFolder("old(", to: "New Folder")
        XCTAssertEqual(try NoteFile.read(ref), "[one](New%20Folder/a%29.md)")
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(ref), original)
    }

    func testMovedLinksKeepLiteralUnicodeAndSkipUnsafeFragmentSplices() throws {
        try writeNote("日本/B.md")
        try writeNote("old(/a.md")
        let ref = try writeNote("Ref.md", content: #"[one](日本/B.md) [two](old(/a.md#s) "Title")"#)
        let store = makeStore()
        store.renameFolder("日本", to: "資料")
        store.renameFolder("old(", to: "new")
        XCTAssertEqual(try NoteFile.read(ref), #"[one](資料/B.md) [two](old(/a.md#s) "Title")"#)
        XCTAssertTrue(store.toast?.text.contains("1 link skipped") == true)
    }

    func testMovedLinksEscapeLiteralPercentAlongsideNewEscapes() throws {
        let original = "[percent](100%.md)"
        let source = try writeNote("My Folder/A.md", content: original)
        try writeNote("My Folder/100%.md")
        let store = makeStore()
        store.openWikiLink("My Folder/A")
        store.moveNote(try XCTUnwrap(store.selectedNote), toFolder: "Docs")
        XCTAssertEqual(store.editorText, "[percent](../My%20Folder/100%25.md)")
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(source), original)
    }

    func testMovedLinksKeepRebasedPathsRelativeAfterDecoding() throws {
        let original = "[colon](Docs/part:one.md) [B](Docs/%2FB.md)"
        let source = try writeNote("A.md", content: original)
        try writeNote("Docs/part:one.md")
        try writeNote("Docs/B.md")
        try writeNote("B.md")
        let store = makeStore()
        store.openWikiLink("A")
        store.moveNote(try XCTUnwrap(store.selectedNote), toFolder: "Docs")
        XCTAssertEqual(store.editorText, "[colon](part%3Aone.md) [B](B.md)")
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(source), original)
    }

    func testMovedLinksDistinguishNetworkAddressesBeforePercentDecoding() throws {
        try writeNote("Plan.md")
        let original = "[local](%2F%2FPlan.md#Next) [network](//server/Plan.md)"
        let ref = try writeNote("Work/Ref.md", content: original)
        let store = makeStore()
        store.openWikiLink("Plan")
        store.renameSelectedNote(to: "New")
        XCTAssertEqual(try NoteFile.read(ref), "[local](/New.md#Next) [network](//server/Plan.md)")
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(ref), original)
    }

    func testMovedLinksSharedReferenceUsesTheNormalLinkTarget() throws {
        try writeNote("Plan.md")
        try writeNote("Work/Plan.md")
        let prefix = "[read][r] ![preview][r]\n\n[r]: "
        let ref = try writeNote("Work/Ref.md", content: prefix + "%2FPlan.md")
        let store = makeStore()
        store.openMarkdownLink("/Plan.md") { _ in XCTFail("Expected a vault note") }
        store.renameSelectedNote(to: "New")
        XCTAssertEqual(try NoteFile.read(ref), prefix + "/New.md")
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(ref), prefix + "%2FPlan.md")
    }

    func testMovedLinksUseFreshBodyRangesAndUnambiguousTargets() throws {
        try writeNote("Team/Plan.md")
        try writeNote("Other/Plan.md")
        try writeNote("Elsewhere/New.md")
        let url = try writeNote("Refs.md", content: "stale")
        let store = makeStore()
        store.openWikiLink("Team/Plan")
        let prefix = "\u{feff}---\r\nkey: '[[Team/Plan]]'\r\n---\r\n📝 [[Plan]] "
        let suffix = "\r\n\\[[Team/Plan]] `[[Team/Plan]]` [plan](Team/Plan.md)\r\n~~~\r\n[[Team/Plan]]\r\n~~~\r\n"
        let original = prefix + "[[Team/Plan.md#Next\\|a\\]b]] ![[Team/Plan#^id]]" + suffix
        try original.write(to: url, atomically: true, encoding: .utf8)
        store.renameSelectedNote(to: "New")
        let expected = prefix + "[[Team/New#Next\\|a\\]b]] ![[Team/New#^id]]"
            + suffix.replacingOccurrences(of: "(Team/Plan.md)", with: "(Team/New.md)")
        XCTAssertEqual(try Data(contentsOf: url), Data(expected.utf8))
        XCTAssertEqual(store.backlinksForSelectedNote.map(\.id), ["Refs.md"])
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))
    }

    func testMovedLinksRebaseOutgoingPathsWithoutMovingAssets() throws {
        let prefix = "\u{feff}---\r\nkey: '[ref](B.md)'\r\n---\r\n📝 "
        let untouched = """
        [root](/Work/B.md) [fragment](#hi) [missing](Missing.md) [outside](../../B.md)
        [web](https://example.org/B.md) [cdn](//example.org/B.md) `[code](B.md)`
        ![[unique.png]] <img src="photo.png">

        ~~~
        [code](B.md)
        ~~~
        """
        let old = prefix + #"[![alt](photo.png 'img')](  ./B.md?q=1#Hi "title" ) ![[photo.png|300]]"# +
            "\r\n\r\n[pdf]: <A file.pdf#page=3>  'PDF'\r\n\r\n" + untouched
        let original = try writeNote("Work/A.md", content: old)
        try writeNote("Work/B.md")
        try writeNote("Work/unique.png")
        try writeNote("Work/photo.png", content: "original")
        try writeNote("New/photo.png", content: "other")
        let ref = try writeNote("Ref.md", content: "[in](Work/A.md) [[Work/A]]")
        let store = makeStore()
        store.openWikiLink("Work/A")
        try writeNote("Work/A file.pdf")
        store.moveNote(try XCTUnwrap(store.selectedNote), toFolder: "New")
        let expected = prefix + #"[![alt](../Work/photo.png 'img')](  ../Work/B.md?q=1#Hi "title" ) ![[../Work/photo.png|300]]"# +
            "\r\n\r\n[pdf]: <../Work/A file.pdf#page=3>  'PDF'\r\n\r\n" + untouched
        XCTAssertEqual(Data(store.editorText.utf8), Data(expected.utf8))
        XCTAssertEqual(try NoteFile.read(ref), "[in](New/A.md) [[A]]")
        XCTAssertEqual(try NoteFile.read(vaultRoot.appendingPathComponent("Work/photo.png")), "original")
        XCTAssertEqual(try NoteFile.read(vaultRoot.appendingPathComponent("New/photo.png")), "other")
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try Data(contentsOf: original), Data(old.utf8))
        XCTAssertEqual(try NoteFile.read(ref), "[in](Work/A.md) [[Work/A]]")
    }

    func testMovedLinksFollowFolderAssetsAndPreserveDestinationSpelling() throws {
        let internalLinks = "![same](./photo.png) [local](sub/../B.md) ![[photo.png]]"
        try writeNote("Work/A.md", content: internalLinks)
        try writeNote("Work/B.md")
        try writeNote("Work/photo.png")
        let old = #"[one](/Work/B.md) [two](<Work/B.md>) ![[Work/photo.png|200]] ![image](Work/photo.png)"# +
            "\n\n[ref]:   Work/Data%20%281%29.zip?x=3#part \"title\"\n"
        let ref = try writeNote("Ref.md", content: old)
        let store = makeStore()
        try writeNote("Work/Data (1).zip")
        store.renameFolder("Work", to: "New Folder")
        XCTAssertEqual(try NoteFile.read(ref),
            #"[one](/New%20Folder/B.md) [two](<New Folder/B.md>) ![[New Folder/photo.png|200]] ![image](New%20Folder/photo.png)"# +
            "\n\n[ref]:   New%20Folder/Data%20%281%29.zip?x=3#part \"title\"\n")
        XCTAssertEqual(try NoteFile.read(vaultRoot.appendingPathComponent("New Folder/A.md")), internalLinks)
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(ref), old)
    }

    func testMovedLinksArchiveCollisionAndReverseAfterEdits() throws {
        let original = try writeNote("Work/A.md", content: "[read](./doc.md)")
        try writeNote("Work/doc.md")
        try writeNote("Work/guide.pdf")
        try writeNote("_archive/Work/doc.md", content: "existing")
        let ref = try writeNote("Ref.md", content: "[download](Work/doc.md) [guide](Work/guide.pdf)")
        let store = makeStore()
        store.archiveFolder("Work")
        XCTAssertTrue(store.toast?.text.contains("(2 notes)") == true)
        XCTAssertEqual(try NoteFile.read(vaultRoot.appendingPathComponent("_archive/Work/A.md")), "[read](./doc%202.md)")
        XCTAssertEqual(try NoteFile.read(ref), "[download](_archive/Work/doc%202.md) [guide](_archive/Work/guide.pdf)")
        try writeNote("Work/doc.md", content: "new")
        try writeNote("Ref.md", content: "edited [download](<_archive/Work/doc 2.md#part>) [guide](_archive/Work/guide.pdf)")
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(original), "[read](./doc%202.md)")
        XCTAssertEqual(try NoteFile.read(ref), "edited [download](<Work/doc 2.md#part>) [guide](Work/guide.pdf)")
        XCTAssertEqual(try NoteFile.read(vaultRoot.appendingPathComponent("Work/doc.md")), "new")
    }

    func testMovedLinksUndoHandlesCollisionBetweenPreviouslyAdjacentNotes() throws {
        let original = try writeNote("Work/A.md", content: "[local](B.md) [broken](../Missing.md)")
        let mixed = try writeNote("Work/C.md", content: "[root](/Work/B.md) [local](B.md)")
        try writeNote("Work/B.md")
        let store = makeStore()
        store.archiveFolder("Work")
        XCTAssertEqual(try NoteFile.read(vaultRoot.appendingPathComponent("_archive/Work/A.md")),
                       "[local](B.md) [broken](../Missing.md)")
        try writeNote("Work/B.md", content: "occupant")
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(original), "[local](B%202.md) [broken](../Missing.md)")
        XCTAssertEqual(try NoteFile.read(mixed), "[root](/Work/B%202.md) [local](B%202.md)")
    }

    func testMovedLinksUndoRebasesEditedMarkdownAndNewDefinitions() throws {
        let original = try writeNote("Work/A.md", content: "[one](B.md)")
        try writeNote("Work/B.md")
        try writeNote("Other/Photo (1).png")
        let store = makeStore()
        store.openWikiLink("Work/A")
        store.editorSurfaceMode = .source
        store.moveNote(try XCTUnwrap(store.selectedNote), toFolder: "Other")
        XCTAssertEqual(store.editorText, "[one](../Work/B.md)")
        store.updateEditorText(#"[edited](../Work/B.md#details) ![alt](Photo%20\(1\).png) ![ref][photo]"# +
            "\n\n[photo]: Photo&#32;(1).png \"Title\"\n")
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(original),
            #"[edited](../Work/B.md#details) ![alt](../Other/Photo%20\(1\).png) ![ref][photo]"# +
            "\n\n[photo]: ../Other/Photo&#32;(1).png \"Title\"\n")
    }

    func testMovedLinksRespectNewAmbiguityAndUndoRepeatedNormalizedTargets() throws {
        try writeNote("A/Old.md")
        let refs = try writeNote("Refs.md", content: "[[Old]] [[A/Old|first]]\n[[A/Old]]\n[[A/Old]]")
        let store = makeStore()
        store.openWikiLink("A/Old")
        try writeNote("B/Old.md")
        store.renameSelectedNote(to: "Cafe\u{301}")
        XCTAssertEqual(try NoteFile.read(refs), "[[Old]] [[Café|first]]\n[[Café]]\n[[Café]]")
        try Data("[[Old]] [[ Café #Heading|edited]]\n[[Café]]\n[[Cafe\u{301}]]\nappended".utf8).write(to: refs)
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(refs), "[[Old]] [[ A/Old #Heading|edited]]\n[[A/Old]]\n[[A/Old]]\nappended")
    }

    func testMovedLinksReloadExternallyEditedCleanSelection() throws {
        try writeNote("Old.md")
        let ref = try writeNote("Ref.md", content: "[[Old]]")
        let store = makeStore()
        store.openWikiLink("Ref")
        let generation = store.editorLoadGeneration
        try Data("external [[Old]] outside".utf8).write(to: ref)
        store.renameNote(try XCTUnwrap(store.allNotes.first { $0.id == "Old.md" }), to: "New")
        XCTAssertEqual(try NoteFile.read(ref), "external [[New]] outside")
        XCTAssertEqual(store.editorText, "external [[New]] outside")
        XCTAssertGreaterThan(store.editorLoadGeneration, generation)
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(store.editorText, "external [[Old]] outside")
    }

    private func sourceEditor(for store: VaultStore) -> NSHostingView<MarkdownEditorView> {
        store.openWikiLink("Ref")
        store.editorSurfaceMode = .source
        let host = NSHostingView(rootView: MarkdownEditorView(
            controller: store.editorController,
            text: Binding(get: { store.editorText }, set: { store.updateEditorText($0) }),
            palette: .quietStudioLight, isEditable: true
        ))
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        host.layoutSubtreeIfNeeded()
        return host
    }

    func testMovedLinksNativeReloadKeepsDraftAndCursorAndClearsOnlyStaleHistory() async throws {
        _ = NSApplication.shared
        try writeNote("A.md")
        try writeNote("Other.md")
        let ref = try writeNote("Ref.md", content: "[[A]] abcdef")
        let store = makeStore()
        let host = sourceEditor(for: store)
        defer { withExtendedLifetime(host) {} }
        let view = try XCTUnwrap(store.editorController.sourceView)
        let history = try XCTUnwrap(view.undoManager)
        view.insertText("X", replacementRange: NSRange(location: 7, length: 0))
        view.breakUndoCoalescing()
        try await Task.sleep(for: .milliseconds(60))
        view.setSelectedRange(NSRange(location: 8, length: 2))
        store.renameNote(try XCTUnwrap(store.allNotes.first { $0.id == "Other.md" }), to: "Unrelated")
        XCTAssertTrue(history.canUndo)
        store.renameNote(try XCTUnwrap(store.allNotes.first { $0.id == "A.md" }), to: "Longer")
        XCTAssertEqual(view.selectedRange(), NSRange(location: 13, length: 2))
        XCTAssertFalse(history.canUndo)
        XCTAssertFalse(history.canRedo)
        history.undo()
        XCTAssertEqual(view.string, "[[Longer]] aXbcdef")
        XCTAssertEqual(store.editorText, view.string)
        XCTAssertEqual(try NoteFile.read(ref), view.string)
        view.insertText("Q", replacementRange: NSRange(location: 0, length: 0))
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(view.string, "Q[[A]] aXbcdef")
        XCTAssertEqual(try NoteFile.read(ref), view.string)
        XCTAssertFalse(history.canUndo)
    }

    func testMovedLinksUndoResolvesCurrentLinksAndKeepsLaterEdits() throws {
        try writeNote("Old.md")
        let ref = try writeNote("Ref.md", content: "Read [[Old]]")
        let store = makeStore()
        store.openWikiLink("Old")
        store.renameSelectedNote(to: "New")
        XCTAssertEqual(try NoteFile.read(ref), "Read [[New]]")
        try Data("See [[New#Part|details]] and [[Other]] or ![[New]]".utf8).write(to: ref)
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(ref), "See [[Old#Part|details]] and [[Other]] or ![[Old]]")
    }

    func testMovedLinksUndoRestoresOriginalSpellingOnlyForUnchangedNotes() throws {
        try writeNote("Work/A.md")
        let ref = try writeNote("Ref.md", content: "[[Work/A.md|one]]")
        let changed = try writeNote("Changed.md", content: "[[Work/A|two]]")
        let store = makeStore()
        store.openWikiLink("Work/A")
        store.moveNote(try XCTUnwrap(store.selectedNote), toFolder: "Other")
        XCTAssertEqual(try NoteFile.read(changed), "[[A|two]]")
        try Data("edit [[A|two]]".utf8).write(to: changed)
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(ref), "[[Work/A.md|one]]")
        XCTAssertEqual(try NoteFile.read(changed), "edit [[A|two]]")
    }

    func testMovedLinksUndoFollowsNewLinksInPreviouslyUntouchedDraft() throws {
        try writeNote("Old.md")
        let ref = try writeNote("Ref.md", content: "Draft")
        let untouched = try writeNote("Unrelated.md", content: "[[New]]")
        let store = makeStore()
        store.openWikiLink("Ref")
        store.editorSurfaceMode = .source
        store.renameNote(try XCTUnwrap(store.allNotes.first { $0.id == "Old.md" }), to: "New")
        store.updateEditorText("Draft [[New]]")
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(ref), "Draft [[Old]]")
        XCTAssertEqual(store.editorText, "Draft [[Old]]")
        XCTAssertEqual(try NoteFile.read(untouched), "[[New]]")
    }

    func testMovedLinksUndoIncludesNewNotesInRestoredFolder() throws {
        try writeNote("Work/A.md")
        let ref = try writeNote("Ref.md", content: "[[Work/A]]")
        let store = makeStore()
        store.openWikiLink("Work/A")
        store.archiveFolder("Work")
        try writeNote("_archive/Work/B.md")
        try Data("[[_archive/Work/A.md]] [[_archive/Work/B.md]]".utf8).write(to: ref)
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(ref), "[[A]] [[B]]")
    }

    func testMovedLinksNeverRedirectToAnUnreadableExactPath() throws {
        try writeNote("Team/Work/Plan.md")
        let invalid = try writeNote("Work/Plan.md")
        try Data([0xff]).write(to: invalid)
        let ref = try writeNote("Ref.md", content: "[[Work/Plan]]")
        let store = makeStore()
        store.renameFolder("Work", to: "Projects")
        XCTAssertTrue(FileManager.default.fileExists(atPath: vaultRoot.appendingPathComponent("Projects/Plan.md").path))
        XCTAssertEqual(try NoteFile.read(ref), "[[Work/Plan]]")
    }

    func testMovedLinksKeepAmbiguousTargetsWhenAnotherNoteIsUnreadable() throws {
        try writeNote("A/Old.md")
        let ref = try writeNote("Ref.md", content: "[[Old]] [[A/Old]]")
        let store = makeStore()
        store.openWikiLink("A/Old")
        let other = try writeNote("B/Old.md")
        try Data([0xff]).write(to: other)
        store.renameSelectedNote(to: "New")
        XCTAssertEqual(try NoteFile.read(ref), "[[Old]] [[New]]")
        XCTAssertEqual(try Data(contentsOf: other), Data([0xff]))
    }

    func testMovedLinksFolderScanFindsLateTargetsAfterUnrelatedLinks() throws {
        try writeNote("Work/A.md")
        try writeNote("Work/Plan.md")
        try writeNote("Other/Plan.md")
        let prefix = "[[Missing]] [[Plan]] `code` "
        let ref = try writeNote("Ref.md", content: prefix + "![[work/plan.md#Part\\|see\\]this]]")
        let store = makeStore()
        store.renameFolder("Work", to: "Projects")
        XCTAssertEqual(try NoteFile.read(ref), prefix + "![[Projects/Plan#Part\\|see\\]this]]")
    }

    func testMovedLinksIncludeNewDescendantsAndExistingArchiveCasing() throws {
        try writeNote("Work/A.md")
        try writeNote("_archive/work/Existing.md")
        let ref = try writeNote("Ref.md", content: "[[Work/B]] [[Work/C]]")
        let store = makeStore()
        try writeNote("Work/B.md")
        store.renameFolder("Work", to: "Projects")
        XCTAssertEqual(try NoteFile.read(ref), "[[B]] [[Work/C]]")
        try XCTUnwrap(store.toast?.undoAction)()
        try writeNote("Work/C.md")
        store.archiveFolder("Work")
        let archived = try XCTUnwrap(store.allNotes.first { $0.title == "C" })
        XCTAssertEqual(try NoteFile.read(ref), "[[\(archived.folderPath)/B.md]] [[\(archived.id)]]")
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(ref), "[[Work/B]] [[Work/C]]")
        store.archiveNote(try XCTUnwrap(store.allNotes.first { $0.id == "Work/B.md" }))
        XCTAssertEqual(try NoteFile.read(ref), "[[\(archived.folderPath)/B.md]] [[Work/C]]")
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(ref), "[[Work/B]] [[Work/C]]")
    }

    func testMovedLinksReportUnchangedShorthandWhenUndoCollides() throws {
        try writeNote("Work/A.md")
        let ref = try writeNote("Ref.md", content: "[[A]] [[Work/A]]")
        let store = makeStore()
        store.openWikiLink("Work/A")
        store.moveNote(try XCTUnwrap(store.selectedNote), toFolder: "Other")
        XCTAssertEqual(try NoteFile.read(ref), "[[A]] [[A]]")
        try writeNote("Work/A.md", content: "occupant")
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(ref), "[[A]] [[A 2]]")
        XCTAssertTrue(store.toast?.text.contains("1 link skipped") == true)
    }

    func testArchiveMissingNoteRefreshesIndex() throws {
        let url = try writeNote("Work/A.md")
        let store = makeStore()
        let note = try XCTUnwrap(store.selectedNote)
        try FileManager.default.removeItem(at: url)
        store.archiveNote(note)
        XCTAssertTrue(store.allNotes.isEmpty)
        XCTAssertNil(store.errorBanner)
    }

    func testMovedLinksFollowRestoreAndItsUndo() throws {
        try writeNote("_archive/Work/A.md")
        let ref = try writeNote("Ref.md", content: "[[_archive/Work/A.md#Part|read]]")
        let store = makeStore()
        store.unarchiveNote(try XCTUnwrap(store.allNotes.first { $0.isArchived }))
        XCTAssertEqual(try NoteFile.read(ref), "[[A#Part|read]]")
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(ref), "[[_archive/Work/A.md#Part|read]]")
    }

    func testMovedLinksFollowArchiveAndFolderCollisions() throws {
        let original = try writeNote("Work/A.md", content: "[[Work/A]]")
        let existing = try writeNote("_archive/Work/A.md", content: "unchanged")
        let refs = try writeNote("Refs.md", content: "![[Work/A]]")
        let store = makeStore()
        store.openWikiLink("Work/A")
        store.archiveNote(try XCTUnwrap(store.selectedNote))
        XCTAssertEqual(try NoteFile.read(refs), "![[_archive/Work/A 2.md]]")
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(original), "[[Work/A]]")
        XCTAssertEqual(try NoteFile.read(refs), "![[Work/A]]")
        store.archiveFolder("Work")
        XCTAssertEqual(try NoteFile.read(refs), "![[_archive/Work/A 2.md]]")
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(original), "[[Work/A]]")
        XCTAssertEqual(try NoteFile.read(existing), "unchanged")
        store.renameFolder("Work", to: "Projects")
        XCTAssertEqual(try NoteFile.read(refs), "![[A]]")
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(refs), "![[Work/A]]")
    }

    func testMovedLinksSkipConflictContinueAndExcludeFailedWritesFromUndo() throws {
        try writeNote("Old.md")
        let conflict = try writeNote("Conflict.md", content: "[[Old]] [link](Old.md)")
        let other = try writeNote("Other.md", content: "[link](Old.md) [[Old]]")
        var writes: [String: Int] = [:]
        let store = VaultStore(initialVaultURL: vaultRoot, defaults: testDefaults, startWatching: false,
                               exchangeNote: { staged, url, expected in
            writes[url.lastPathComponent, default: 0] += 1
            if url.lastPathComponent == "Conflict.md" {
                try "external [[New]]".write(to: url, atomically: true, encoding: .utf8)
                throw POSIXError(.ENOENT)
            }
            return try NoteFile.exchange(staged, with: url, expected: expected)
        })
        store.openWikiLink("Old")
        store.renameSelectedNote(to: "New")
        XCTAssertEqual(try NoteFile.read(conflict), "external [[New]]")
        XCTAssertEqual(try NoteFile.read(other), "[link](New.md) [[New]]")
        XCTAssertEqual(writes, ["Conflict.md": 1, "Other.md": 1])
        XCTAssertTrue(store.toast?.text.contains("2 links skipped") == true)
        try XCTUnwrap(store.toast?.undoAction)()
        XCTAssertEqual(try NoteFile.read(conflict), "external [[New]]")
        XCTAssertEqual(try NoteFile.read(other), "[link](Old.md) [[Old]]")
    }

    func testMovedLinksKeepBundledUndoWhenNothingInTheEditorChanged() async throws {
        try writeNote("A.md", content: "Text")
        try writeNote("Other.md")
        let store = makeStore()
        store.openWikiLink("A")
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        _ = try await web.callAsyncJavaScript(Self.pasteScript + """
            getSelection().collapse(editor.querySelector('p').firstChild, 2);
            document.execCommand('insertText', false, 'X');
            """, arguments: [:], in: nil, contentWorld: .page)
        store.renameNote(try XCTUnwrap(store.allNotes.first { $0.id == "Other.md" }), to: "Unrelated")
        for _ in 0..<100 where store.toast?.undoAction == nil { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(store.editorText, "TeXxt")
        let text = try await web.callAsyncJavaScript(Self.pasteScript + """
            editor.dispatchEvent(new KeyboardEvent('keydown', {key:'z', metaKey:true, bubbles:true, cancelable:true}));
            return editor.querySelector('p').textContent;
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(text as? String, "Text")
    }

    func testMovedLinksReloadBundledEditorWithoutStaleUndo() async throws {
        try writeNote("Old.md", content: "Text [[Old]] ![[Old]]\n\n![[Old]]")
        let store = makeStore()
        let generation = store.editorLoadGeneration
        let web = try await bundledEditor(for: store)
        defer { store.editorController.detach(webView: web) }
        _ = try await web.callAsyncJavaScript(Self.pasteScript + """
            getSelection().collapse(editor.querySelector('p').firstChild, 2);
            document.execCommand('insertText', false, 'X');
            """, arguments: [:], in: nil, contentWorld: .page)
        store.renameSelectedNote(to: "New")
        for _ in 0..<100 where store.selectedNoteID != "New.md" { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(store.editorLoadGeneration, generation)
        XCTAssertEqual(store.editorText, "TeXxt [[New]] ![[New]]\n\n![[New]]")
        let target = try await web.callAsyncJavaScript("""
            const editor = document.querySelector('.ProseMirror');
            const target = editor.querySelector('[data-wiki-link]').dataset.wikiLink;
            editor.dispatchEvent(new KeyboardEvent('keydown', {key:'z', metaKey:true, bubbles:true, cancelable:true}));
            window.notesBridge.flushSave('test');
            return target;
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(target as? String, "New")
        let body = try await web.evaluateJavaScript("document.querySelector('.ProseMirror p').textContent")
        XCTAssertTrue((body as? String)?.hasPrefix("TeXxt") == true)
        XCTAssertEqual(try NoteFile.read(vaultRoot.appendingPathComponent("New.md")), "TeXxt [[New]] ![[New]]\n\n![[New]]")
    }

    func testRenameUnselectedNoteFlushesAndUndoTargetsRenamedPathAfterSelectionChange() throws {
        try writeNote("Projects/First.md", content: "# First\n")
        try writeNote("Projects/Second.md", content: "# Second\n")

        let store = makeStore()
        let first = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/First.md" }))
        let second = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Second.md" }))
        store.selectNote(first)
        store.updateEditorText("# First Edited\n")

        // Rename unselected note while First is selected; pending edits on First must flush.
        store.renameNote(second, to: "Renamed")

        XCTAssertEqual(store.selectedNoteID, "Projects/First.md")
        XCTAssertEqual(
            try String(contentsOf: vaultRoot.appendingPathComponent("Projects/First.md"), encoding: .utf8),
            "# First Edited\n"
        )
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Renamed.md")))
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Second.md")))

        // Undo must restore "Renamed.md" -> "Second.md" without touching the currently selected "First.md".
        let undo = try XCTUnwrap(store.toast?.undoAction)
        undo()

        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Second.md")))
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Renamed.md")))
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/First.md")))
        XCTAssertEqual(store.selectedNoteID, "Projects/First.md")
    }

    func testRenameSelectedNoteCaseOnlyAndUndoAfterSwitchingSelection() throws {
        try writeNote("Projects/draft.md", content: "# Draft\n")
        try writeNote("Projects/Other.md", content: "# Other\n")

        let store = makeStore()
        let draft = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/draft.md" }))
        let other = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Other.md" }))
        store.selectNote(draft)

        store.renameSelectedNote(to: "Draft")

        XCTAssertEqual(store.selectedNoteID, "Projects/Draft.md")
        let entries = try FileManager.default.contentsOfDirectory(
            atPath: vaultRoot.appendingPathComponent("Projects").path
        )
        XCTAssertTrue(entries.contains("Draft.md"))
        XCTAssertFalse(entries.contains("draft.md"))

        // Switch selection to Other, then trigger Undo.
        let undo = try XCTUnwrap(store.toast?.undoAction)
        store.selectNote(other)
        undo()

        let entriesAfterUndo = try FileManager.default.contentsOfDirectory(
            atPath: vaultRoot.appendingPathComponent("Projects").path
        )
        XCTAssertTrue(entriesAfterUndo.contains("draft.md"))
        XCTAssertFalse(entriesAfterUndo.contains("Draft.md"))
        XCTAssertEqual(store.selectedNoteID, "Projects/Other.md")
    }

    func testRenameNoteCollisionSetsErrorBannerAndLeavesOriginalIntact() throws {
        try writeNote("Projects/Alpha.md", content: "# Alpha\n")
        try writeNote("Projects/Beta.md", content: "# Beta\n")

        let store = makeStore()
        let alpha = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Alpha.md" }))
        store.renameNote(alpha, to: "Beta")

        XCTAssertNotNil(store.errorBanner)
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Alpha.md")))
        XCTAssertEqual(
            try String(contentsOf: vaultRoot.appendingPathComponent("Projects/Beta.md"), encoding: .utf8),
            "# Beta\n"
        )
    }

    // MARK: - Folder Rename

    func testRenameFolderRemapsUIStatePreservesSiblingPrefixAndUndoes() throws {
        try writeNote("Foo/Sub/Note.md", content: "# Note\n")
        try writeNote("Foobar/Other.md", content: "# Other\n")

        let store = makeStore()
        store.useThreePaneLayout = true
        store.selectedFolderPath = "Foo/Sub"
        store.expandedFolders = ["Foo", "Foo/Sub", "Foobar"]
        let note = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Foo/Sub/Note.md" }))
        store.selectNote(note)
        store.updateEditorText("# Note Edited\n")

        store.renameFolder("Foo", to: "Bar")

        XCTAssertEqual(store.selectedFolderPath, "Bar/Sub")
        XCTAssertEqual(store.expandedFolders, ["Bar", "Bar/Sub", "Foobar"])
        XCTAssertEqual(store.selectedNoteID, "Bar/Sub/Note.md")
        XCTAssertEqual(
            try String(contentsOf: vaultRoot.appendingPathComponent("Bar/Sub/Note.md"), encoding: .utf8),
            "# Note Edited\n"
        )
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Foobar/Other.md")))

        let undo = try XCTUnwrap(store.toast?.undoAction)
        undo()

        XCTAssertEqual(store.selectedFolderPath, "Foo/Sub")
        XCTAssertEqual(store.expandedFolders, ["Foo", "Foo/Sub", "Foobar"])
        XCTAssertEqual(store.selectedNoteID, "Foo/Sub/Note.md")
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Foo/Sub/Note.md")))
    }

    func testRenameFolderCaseOnlyAndRejectsReservedAndDotFolders() throws {
        try writeNote("work/Doc.md", content: "# Doc\n")

        let store = makeStore()
        store.expandedFolders = ["work"]
        store.renameFolder("work", to: "Work")

        XCTAssertTrue(store.expandedFolders.contains("Work"))
        let entries = try FileManager.default.contentsOfDirectory(atPath: vaultRoot.path)
        XCTAssertTrue(entries.contains("Work"))
        XCTAssertFalse(entries.contains("work"))

        store.renameFolder("Work", to: "_archive")
        XCTAssertNotNil(store.errorBanner)
        XCTAssertTrue(FolderMover.isRealDirectory(at: vaultRoot.appendingPathComponent("Work")))
    }

    // MARK: - Note & Folder Duplication

    func testDuplicateNoteFlushesEditsSelectsCopyAndUndoesToTrash() throws {
        try writeNote("Projects/Spec.md", content: "# Spec\n\nOriginal\n")

        let store = makeStore()
        let spec = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Spec.md" }))
        store.selectNote(spec)
        store.updateEditorText("# Spec\n\nUnsaved edits\n")

        store.duplicateNote(spec)

        XCTAssertEqual(store.selectedNoteID, "Projects/Spec Copy.md")
        XCTAssertEqual(
            try String(contentsOf: vaultRoot.appendingPathComponent("Projects/Spec Copy.md"), encoding: .utf8),
            "# Spec\n\nUnsaved edits\n"
        )

        let undo = try XCTUnwrap(store.toast?.undoAction)
        undo()

        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Spec Copy.md")))
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Spec.md")))
        XCTAssertTrue(FolderMover.itemExists(at: trashRoot.appendingPathComponent("Spec Copy.md")))

        // Duplicate Undo refuses to trash a replacement file at the same path.
        let reloadedSpec = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Spec.md" }))
        store.duplicateNote(reloadedSpec)
        let copyURL = vaultRoot.appendingPathComponent("Projects/Spec Copy.md")
        let undoReplaced = try XCTUnwrap(store.toast?.undoAction)
        try FileManager.default.removeItem(at: copyURL)
        try "# Brand new unrelated note\n".write(to: copyURL, atomically: true, encoding: .utf8)
        undoReplaced()
        XCTAssertTrue(FolderMover.itemExists(at: copyURL))
        XCTAssertEqual(
            try String(contentsOf: copyURL, encoding: .utf8),
            "# Brand new unrelated note\n"
        )
    }

    func testDuplicateFolderFlushesEditsPreservesArchiveLocationAndUndoes() async throws {
        try writeNote("Projects/Alpha.md", content: "# Alpha\n")
        try writeNote("_archive/Old/Legacy.md", content: "# Legacy\n")

        let store = makeStore()
        let alpha = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Alpha.md" }))
        store.selectNote(alpha)
        store.updateEditorText("# Alpha Flushed\n")

        store.duplicateFolder("Projects")
        await store.lastFolderDuplicateTask?.value

        XCTAssertTrue(FolderMover.isRealDirectory(at: vaultRoot.appendingPathComponent("Projects Copy")))
        XCTAssertEqual(
            try String(contentsOf: vaultRoot.appendingPathComponent("Projects Copy/Alpha.md"), encoding: .utf8),
            "# Alpha Flushed\n"
        )
        // Does not steal selection from original note.
        XCTAssertEqual(store.selectedNoteID, "Projects/Alpha.md")

        let undoActive = try XCTUnwrap(store.toast?.undoAction)
        undoActive()
        await store.lastFolderDuplicateTask?.value
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects Copy")))
        XCTAssertTrue(FolderMover.isRealDirectory(at: trashRoot.appendingPathComponent("Projects Copy")))

        // Duplicating an archived folder preserves `_archive/` parent.
        store.duplicateFolder("_archive/Old")
        await store.lastFolderDuplicateTask?.value
        XCTAssertTrue(FolderMover.isRealDirectory(at: vaultRoot.appendingPathComponent("_archive/Old Copy")))
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("_archive/Old Copy/Legacy.md")))
    }

    // MARK: - Reveal in Finder & Copy Relative Path

    func testRevealInFinderResolvesExactURLsAndHandlesMissingFiles() throws {
        try writeNote("Projects/Spec.md", content: "# Spec\n")
        try writeNote("_archive/Old/Past.md", content: "# Past\n")

        let store = makeStore()
        let canonicalVault = vaultRoot.standardizedFileURL.resolvingSymlinksInPath()
        let spec = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Spec.md" }))
        let past = try XCTUnwrap(store.allNotes.first(where: { $0.id == "_archive/Old/Past.md" }))

        store.revealNote(spec)
        store.revealNote(past)
        store.revealFolder("Projects")
        store.revealFolder("_archive/Old")

        XCTAssertEqual(revealedURLs, [
            canonicalVault.appendingPathComponent("Projects/Spec.md"),
            canonicalVault.appendingPathComponent("_archive/Old/Past.md"),
            canonicalVault.appendingPathComponent("Projects"),
            canonicalVault.appendingPathComponent("_archive/Old")
        ])

        // Missing path shows toast without invoking Finder handler.
        try FileManager.default.removeItem(at: vaultRoot.appendingPathComponent("Projects/Spec.md"))
        store.revealNote(spec)
        XCTAssertEqual(revealedURLs.count, 4)
        XCTAssertNotNil(store.toast)
    }

    func testCopyRelativePathWritesToPasteboardAndShowsToast() throws {
        try writeNote("Projects/Spec.md", content: "# Spec\n")

        let store = makeStore()
        let spec = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Spec.md" }))

        store.copyRelativePath(for: spec)
        XCTAssertEqual(copiedStrings.last, "Projects/Spec.md")
        XCTAssertEqual(store.toast?.text, "Copied path \"Projects/Spec.md\"")

        store.copyRelativePath(forFolder: "Projects")
        XCTAssertEqual(copiedStrings.last, "Projects")
        XCTAssertEqual(store.toast?.text, "Copied path \"Projects\"")
    }

    // MARK: - New Note in Folder

    func testCreateNoteInExistingFolderCreatesSelectsAndRejectsInvalidParents() throws {
        try writeNote("Projects/Existing.md", content: "# Existing\n")
        try writeNote("_archive/Old/Past.md", content: "# Past\n")
        try writeNote(".hidden/Secret.md", content: "# Secret\n")

        let store = makeStore()
        store.createNote(title: "Roadmap", inExistingFolder: "Projects")

        XCTAssertEqual(store.selectedNoteID, "Projects/Roadmap.md")
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Roadmap.md")))
        XCTAssertTrue(store.expandedFolders.contains("Projects"))

        // Rejects archived, hidden, and nonexistent folders.
        store.errorBanner = nil
        store.createNote(title: "Nope", inExistingFolder: "_archive/Old")
        XCTAssertNotNil(store.errorBanner)
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("_archive/Old/Nope.md")))

        store.errorBanner = nil
        store.createNote(title: "Nope", inExistingFolder: ".hidden")
        XCTAssertNotNil(store.errorBanner)

        store.errorBanner = nil
        store.createNote(title: "Nope", inExistingFolder: "DoesNotExist")
        XCTAssertNotNil(store.errorBanner)
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("DoesNotExist")))

        // Rejects macOS package directories and subfolders inside packages.
        try writeNote("App.bundle/Sub/Inside.md", content: "# Inside\n")
        store.errorBanner = nil
        store.createNote(title: "Nope", inExistingFolder: "App.bundle")
        XCTAssertNotNil(store.errorBanner)
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("App.bundle/Nope.md")))

        store.errorBanner = nil
        store.createNote(title: "Nope", inExistingFolder: "App.bundle/Sub")
        XCTAssertNotNil(store.errorBanner)
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("App.bundle/Sub/Nope.md")))
    }

    func testCreateNoteInFolderCollisionNumberingAndDanglingSymlink() throws {
        try writeNote("Projects/Spec.md", content: "# Original\n")
        try writeNote("Projects/Spec 2.md", content: "# Second\n")
        let danglingLink = vaultRoot.appendingPathComponent("Projects/Spec 3.md")
        try FileManager.default.createSymbolicLink(
            at: danglingLink,
            withDestinationURL: tempRoot.appendingPathComponent("missing-target.md")
        )

        let store = makeStore()
        store.createNote(title: "Spec", inExistingFolder: "Projects")

        XCTAssertEqual(store.selectedNoteID, "Projects/Spec 4.md")
        XCTAssertEqual(
            try String(contentsOf: vaultRoot.appendingPathComponent("Projects/Spec.md"), encoding: .utf8),
            "# Original\n"
        )
        XCTAssertEqual(
            try String(contentsOf: vaultRoot.appendingPathComponent("Projects/Spec 2.md"), encoding: .utf8),
            "# Second\n"
        )
        XCTAssertTrue(FolderMover.isSymbolicLink(at: danglingLink))
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Spec 4.md")))
    }

    func testDuplicateFolderUndoRefusesWhenChildAddedOrEdited() async throws {
        try writeNote("Projects/A.md", content: "# A1\n")
        let store = makeStore()

        store.duplicateFolder("Projects")
        await store.lastFolderDuplicateTask?.value
        let copiedChild = vaultRoot.appendingPathComponent("Projects Copy/A.md")
        XCTAssertTrue(FolderMover.itemExists(at: copiedChild))
        let undoAction = try XCTUnwrap(store.toast?.undoAction)

        // Same-length in-place edit with restored mtime still triggers content-digest mismatch.
        let originalMtime = try FileManager.default.attributesOfItem(atPath: copiedChild.path)[.modificationDate]
        let fh = try FileHandle(forWritingTo: copiedChild)
        try fh.seek(toOffset: 0)
        try fh.write(contentsOf: Data("# A2\n".utf8))
        try fh.close()
        if let originalMtime {
            try FileManager.default.setAttributes([.modificationDate: originalMtime], ofItemAtPath: copiedChild.path)
        }
        undoAction()
        await store.lastFolderDuplicateTask?.value
        XCTAssertTrue(FolderMover.itemExists(at: copiedChild))
        XCTAssertEqual(try String(contentsOf: copiedChild, encoding: .utf8), "# A2\n")
        XCTAssertTrue(store.toast?.text.contains("modified or replaced") == true)

        // Adding a new file inside a fresh duplicate also prevents Undo from trashing it.
        store.duplicateFolder("Projects")
        await store.lastFolderDuplicateTask?.value
        let undoAction2 = try XCTUnwrap(store.toast?.undoAction)
        try writeNote("Projects Copy 2/NewWork.md", content: "# Keep me\n")
        undoAction2()
        await store.lastFolderDuplicateTask?.value

        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects Copy 2/NewWork.md")))
        XCTAssertTrue(store.toast?.text.contains("modified or replaced") == true)
    }

    func testRenameUndoRefusesExternallyReplacedItemAndAllowsOwnSave() throws {
        try writeNote("Projects/Draft.md", content: "# Draft\n")
        let store = makeStore()
        let draft = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Draft.md" }))
        store.selectNote(draft)

        store.renameNote(draft, to: "Final")
        XCTAssertEqual(store.selectedNoteID, "Projects/Final.md")
        let undoAction = try XCTUnwrap(store.toast?.undoAction)

        // Slate's own atomic save updates the file inode; Undo must still work.
        store.editorText = "# Final edited in Slate\n"
        XCTAssertTrue(store.flushPendingSave())
        undoAction()
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Draft.md")))
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Final.md")))

        // Now rename again and replace the file externally; Undo must refuse to rename the replacement.
        let restored = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Draft.md" }))
        store.renameNote(restored, to: "Replaced")
        let secondUndo = try XCTUnwrap(store.toast?.undoAction)

        let replacedURL = vaultRoot.appendingPathComponent("Projects/Replaced.md")
        try FileManager.default.removeItem(at: replacedURL)
        try "# External Replacement\n".write(to: replacedURL, atomically: true, encoding: .utf8)

        secondUndo()
        XCTAssertTrue(FolderMover.itemExists(at: replacedURL))
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Draft.md")))
        XCTAssertTrue(store.toast?.text.contains("replaced") == true)
    }

    func testPromptRenameTargetsSurviveSelectionChangeAndIgnoreVaultSwitch() throws {
        try writeNote("Projects/First.md", content: "# First\n")
        try writeNote("Projects/Second.md", content: "# Second\n")

        let store = makeStore()
        let first = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/First.md" }))
        let second = try XCTUnwrap(store.allNotes.first(where: { $0.id == "Projects/Second.md" }))

        store.selectNote(first)
        store.promptRenameNote(first)
        let capturedTarget = try XCTUnwrap(store.renameNoteTarget)

        // Switch selection before submitting the captured prompt target.
        store.selectNote(second)
        store.renameNote(
            atRelativePath: capturedTarget.relativePath,
            to: "FirstRenamed",
            inVaultRoot: capturedTarget.vaultURL
        )

        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/FirstRenamed.md")))
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects/Second.md")))
        XCTAssertEqual(store.selectedNoteID, "Projects/Second.md")

        // Prompt target captured for another vault must be ignored after vault switch.
        let otherVault = tempRoot.appendingPathComponent("OtherVault", isDirectory: true)
        try FileManager.default.createDirectory(at: otherVault, withIntermediateDirectories: true)
        store.promptRenameFolder("Projects")
        let folderTarget = try XCTUnwrap(store.renameFolderTarget)
        store.vaultURL = otherVault
        store.renameFolder(
            atRelativePath: folderTarget.folderPath,
            to: "ShouldNotRename",
            inVaultRoot: folderTarget.vaultURL
        )
        XCTAssertTrue(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("Projects")))
        XCTAssertFalse(FolderMover.itemExists(at: vaultRoot.appendingPathComponent("ShouldNotRename")))
    }
}
