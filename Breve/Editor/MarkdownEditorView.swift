import BreveCore
import SQLiteData
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// The CodeMirror editor (`Editor/editor.html` + `editor.js`) in a `WKWebView`.
///
/// One web view per window; switching notes reloads the editor's document, not the page.
struct MarkdownEditorView: NSViewRepresentable {
    let model: NoteEditorModel
    var mode: EditorMode

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // The handler is wrapped weakly: WKUserContentController retains its handlers.
        configuration.userContentController.add(WeakMessageHandler(context.coordinator), name: "breve")
        // Images in notes: `breve-attachment://<id>` is served from the databases.
        configuration.setURLSchemeHandler(AttachmentSchemeHandler(), forURLScheme: Attachment.scheme)
        // Pasted or dropped files, which the page sends here to store, getting their links back.
        configuration.userContentController.addScriptMessageHandler(
            WeakReplyHandler(context.coordinator),
            contentWorld: .page,
            name: "attach"
        )
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        #if DEBUG
            webView.isInspectable = true
        #endif
        context.coordinator.webView = webView

        // Bundle(for:) rather than Bundle.main, which is Xcode's agent in previews.
        if let page = Bundle(for: Coordinator.self).url(forResource: "editor", withExtension: "html") {
            webView.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        } else {
            reportIssue("editor.html is missing from the app bundle")
        }
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.setMode(mode)
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "breve")
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "attach", contentWorld: .page)
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, WKScriptMessageHandler, WKScriptMessageHandlerWithReply, WKNavigationDelegate, EditorBridge {
        let model: NoteEditorModel
        weak var webView: WKWebView?
        private var isReady = false
        private var pendingLoad: (key: String, text: String)?
        /// The mode the page should show; applied when the page is ready.
        private var mode: EditorMode = .edit
        private var appliedMode: EditorMode?

        init(model: NoteEditorModel) {
            self.model = model
        }

        // MARK: Swift → JS

        func load(key: String, text: String) {
            guard isReady, let webView else {
                pendingLoad = (key, text)
                return
            }
            // Arguments are passed as values, never spliced into the script source.
            webView.callAsyncJavaScript(
                "breve.load(noteID, text); breve.focus();",
                arguments: ["noteID": key, "text": text],
                in: nil,
                in: .page
            ) { result in
                if case .failure(let error) = result { reportIssue(error) }
            }
        }

        func replace(key: String, expected: String, text: String) async -> Bool {
            guard isReady, let webView else {
                // The page loads `text` when it's ready.
                pendingLoad = (key, text)
                return true
            }
            do {
                let accepted = try await webView.callAsyncJavaScript(
                    "return breve.replace(noteID, expected, text)",
                    arguments: ["noteID": key, "expected": expected, "text": text],
                    contentWorld: .page
                )
                return accepted as? Bool ?? false
            } catch {
                reportIssue(error)
                return false
            }
        }

        func tableCommand(_ command: TableCommand) async -> Bool {
            guard isReady, let webView else { return false }
            do {
                let applied = try await webView.callAsyncJavaScript(
                    "return breve.table(command)",
                    arguments: ["command": command.rawValue],
                    contentWorld: .page
                )
                return applied as? Bool ?? false
            } catch {
                reportIssue(error)
                return false
            }
        }

        func tableCSV() async -> String? {
            guard isReady, let webView else { return nil }
            do {
                return try await webView.callAsyncJavaScript(
                    "return breve.tableCSV()",
                    arguments: [:],
                    contentWorld: .page
                ) as? String
            } catch {
                reportIssue(error)
                return nil
            }
        }

        func insertCSV(key: String, text: String) async -> Bool {
            guard isReady, let webView else { return false }
            do {
                let inserted = try await webView.callAsyncJavaScript(
                    "return breve.insertCSV(noteID, text)",
                    arguments: ["noteID": key, "text": text],
                    contentWorld: .page
                )
                return inserted as? Bool ?? false
            } catch {
                reportIssue(error)
                return false
            }
        }

        func insertLinks(key: String, links: [String]) {
            guard isReady, let webView else { return }
            webView.callAsyncJavaScript(
                "breve.insertLinks(noteID, links)",
                arguments: ["noteID": key, "links": links],
                in: nil,
                in: .page
            ) { result in
                if case .failure(let error) = result { reportIssue(error) }
            }
        }

        /// `attach` messages: `{ noteID, files: [{ name, type, data (base64) }] }`, answered with
        /// the new attachments' Markdown links.
        func userContentController(
            _ controller: WKUserContentController,
            didReceive message: WKScriptMessage
        ) async -> (Any?, String?) {
            guard
                let body = message.body as? [String: Any],
                let key = body["noteID"] as? String,
                let files = body["files"] as? [[String: Any]]
            else { return ([String](), nil) }
            let incoming = files.compactMap { file -> NoteEditorModel.IncomingFile? in
                guard let base64 = file["data"] as? String, let data = Data(base64Encoded: base64) else { return nil }
                let name = (file["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Attachment"
                let uti = (file["type"] as? String).flatMap { UTType(mimeType: $0)?.identifier }
                return NoteEditorModel.IncomingFile(name: name, uti: uti, data: data)
            }
            return (await model.attach(incoming, toNoteWithKey: key), nil)
        }

        func showRevision(key: String, text: String, current: String, showChanges: Bool) {
            // Once the page is ready, the model sends whatever it's showing again.
            pendingLoad = nil
            guard isReady, let webView else { return }
            webView.callAsyncJavaScript(
                "breve.showRevision(noteID, text, current, showChanges)",
                arguments: ["noteID": key, "text": text, "current": current, "showChanges": showChanges],
                in: nil,
                in: .page
            ) { result in
                if case .failure(let error) = result { reportIssue(error) }
            }
        }

        func reveal(key: String, line: Int, columns: Range<Int>) {
            guard isReady, let webView else { return }
            webView.callAsyncJavaScript(
                "breve.reveal(noteID, line, from, to)",
                arguments: ["noteID": key, "line": line, "from": columns.lowerBound, "to": columns.upperBound],
                in: nil,
                in: .page
            ) { result in
                if case .failure(let error) = result { reportIssue(error) }
            }
        }

        func setMode(_ mode: EditorMode) {
            self.mode = mode
            guard isReady, let webView, appliedMode != mode else { return }
            appliedMode = mode
            webView.callAsyncJavaScript(
                "breve.setMode(mode)",
                arguments: ["mode": mode.rawValue],
                in: nil,
                in: .page
            ) { result in
                if case .failure(let error) = result { reportIssue(error) }
            }
        }

        // MARK: JS → Swift

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            switch type {
            case "ready":
                isReady = true
                appliedMode = nil
                setMode(mode)
                // Attaching the bridge makes the model send its current note.
                model.bridge = self
                if let pendingLoad {
                    self.pendingLoad = nil
                    load(key: pendingLoad.key, text: pendingLoad.text)
                }
            case "changed":
                if let key = body["noteID"] as? String, let text = body["text"] as? String {
                    model.editorDidChange(key: key, text: text)
                }
            case "selection":
                model.editorSelectionDidChange(
                    .init(
                        line: body["line"] as? Int ?? 1,
                        column: body["column"] as? Int ?? 1,
                        words: body["words"] as? Int ?? 0,
                        inTable: body["inTable"] as? Bool ?? false
                    )
                )
            case "openAttachment":
                if let id = (body["id"] as? String).flatMap(UUID.init(uuidString:)) {
                    openAttachment(id)
                }
            case "log":
                print("[editor] \(body["level"] ?? "log"): \(body["message"] ?? "")")
            default:
                break
            }
        }

        // MARK: Navigation

        /// Only the bundled editor page may load in the web view; anything else (e.g. a link
        /// dropped into the editor) opens in the default browser.
        func webView(
            _ webView: WKWebView,
            decidePolicyFor action: WKNavigationAction
        ) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .cancel }
            if url.isFileURL, url.lastPathComponent == "editor.html" { return .allow }
            if let id = Attachment.id(in: url) {
                openAttachment(id)
                return .cancel
            }
            if ["http", "https", "mailto"].contains(url.scheme) {
                NSWorkspace.shared.open(url)
            }
            return .cancel
        }

        /// Opens an attachment in Quick Look.
        private func openAttachment(_ id: Attachment.ID) {
            @Dependency(\.breveDatabases) var databases
            Task { @MainActor in
                guard let attachment = await databases.attachment(id) else { return }
                AttachmentQuickLook.shared.show(attachment)
            }
        }

        /// If the web content process crashes, reload the page; "ready" then restores the note.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            isReady = false
            webView.reload()
        }
    }
}

/// Forwards script messages that expect a reply to a handler without retaining it.
private final class WeakReplyHandler: NSObject, WKScriptMessageHandlerWithReply {
    weak var target: (any WKScriptMessageHandlerWithReply)?

    init(_ target: any WKScriptMessageHandlerWithReply) {
        self.target = target
    }

    func userContentController(
        _ controller: WKUserContentController,
        didReceive message: WKScriptMessage
    ) async -> (Any?, String?) {
        await target?.userContentController(controller, didReceive: message) ?? (nil, nil)
    }
}

/// Forwards script messages to a handler without retaining it.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: (any WKScriptMessageHandler)?

    init(_ target: any WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}
