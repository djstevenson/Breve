import AppKit
import BreveCore
import Quartz
import SQLiteData
import UniformTypeIdentifiers
import WebKit

extension BreveDatabases {
    /// An attachment by ID, from whichever store has it. Links refer to attachments by ID only,
    /// so a link copied into another note still works.
    func attachment(_ id: Attachment.ID) async -> Attachment? {
        for store in StoreKind.allCases {
            let found = try? await self[store].read { db in try Attachment.find(id).fetchOne(db) }
            if let found { return found }
        }
        return nil
    }
}

extension Attachment {
    /// The attachment ID in a `breve-attachment://<id>` URL.
    static func id(in url: URL) -> Attachment.ID? {
        guard url.scheme == scheme, let host = url.host() else { return nil }
        return UUID(uuidString: host)
    }
}

/// Serves `breve-attachment://<id>` URLs to the editor's web view, for images in the preview
/// and the editor's thumbnails.
final class AttachmentSchemeHandler: NSObject, WKURLSchemeHandler {
    @Dependency(\.breveDatabases) private var databases
    /// Requests WebKit has cancelled; they mustn't be answered.
    private var stopped: Set<ObjectIdentifier> = []

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let id = Attachment.id(in: url) else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        let databases = self.databases
        Task { @MainActor in
            let attachment = await databases.attachment(id)
            guard stopped.remove(ObjectIdentifier(task)) == nil else { return }
            guard let attachment else {
                task.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            let mimeType = UTType(attachment.uti)?.preferredMIMEType ?? "application/octet-stream"
            task.didReceive(URLResponse(
                url: url,
                mimeType: mimeType,
                expectedContentLength: attachment.data.count,
                textEncodingName: nil
            ))
            task.didReceive(attachment.data)
            task.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        stopped.insert(ObjectIdentifier(task))
    }
}

/// Opens attachments in the Quick Look panel, which also offers "Open with…".
@MainActor
final class AttachmentQuickLook: NSObject, @preconcurrency QLPreviewPanelDataSource {
    static let shared = AttachmentQuickLook()
    private var fileURL: URL?

    /// Writes the attachment to a temporary file (Quick Look needs one) and shows it.
    func show(_ attachment: Attachment) {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "Attachments/\(attachment.id.uuidString)", directoryHint: .isDirectory)
        // A file name can't contain "/" or start with "."; fall back to a generic name.
        var name = attachment.filename.replacingOccurrences(of: "/", with: "-")
        if name.isEmpty || name.hasPrefix(".") { name = "Attachment" + name }
        let file = folder.appending(path: name)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try attachment.data.write(to: file, options: .atomic)
        } catch {
            reportIssue(error)
            return
        }
        fileURL = file
        guard let panel = QLPreviewPanel.shared() else {
            NSWorkspace.shared.open(file)
            return
        }
        panel.dataSource = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        fileURL == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        fileURL as NSURL?
    }
}
