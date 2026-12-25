import Foundation
import WebKit

/// A note converted from Apple Notes HTML.
nonisolated struct ConvertedNote: Sendable {
    /// An image from the note's HTML.
    struct Image: Sendable {
        let mimeType: String
        let data: Data
    }

    /// The text, with a placeholder link for each of `images` (`Import.imagePlaceholder`).
    let markdown: String
    /// The text without images, as imports wrote it before images were kept.
    let markdownWithoutImages: String
    let images: [Image]
    /// Images without their data in the HTML, which are removed.
    let imagesDropped: Int
    /// Other attachments (PDFs, drawings…) that weren't in the HTML at all.
    let attachments: Int
    let tables: Int
}

nonisolated enum ConversionError: LocalizedError {
    case pageMissing
    case pageFailed(String)

    var errorDescription: String? {
        switch self {
        case .pageMissing: "import.html is missing from the app bundle"
        case .pageFailed(let message): message
        }
    }
}

/// Converts Apple Notes HTML to Markdown using `Import/htmlToMarkdown.js` (built from
/// `EditorWeb/src/import.js`) in a hidden web view, which provides a real HTML parser.
@MainActor
final class HTMLToMarkdownConverter: NSObject, WKNavigationDelegate {
    /// Notes per JavaScript call. Small, as notes can hold several megabytes of images.
    private static let batchSize = 10

    private let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
    private var loading: CheckedContinuation<Void, any Error>?
    private var isLoaded = false

    override init() {
        super.init()
        webView.navigationDelegate = self
    }

    /// Converts notes in order. A note that fails to convert is `nil`.
    func convert(_ htmls: [String]) async throws -> [ConvertedNote?] {
        try await loadIfNeeded()
        var results: [ConvertedNote?] = []
        results.reserveCapacity(htmls.count)
        var start = 0
        while start < htmls.count {
            try Task.checkCancellation()
            let batch = Array(htmls[start..<min(start + Self.batchSize, htmls.count)])
            let value = try await webView.callAsyncJavaScript(
                "return breveImport.convert(htmls)",
                arguments: ["htmls": batch],
                contentWorld: .page
            )
            let rows = value as? [[String: Any]] ?? []
            guard rows.count == batch.count else {
                throw ConversionError.pageFailed("The converter returned \(rows.count) of \(batch.count) notes")
            }
            results += rows.map { row in
                guard let markdown = row["markdown"] as? String else { return nil }
                let images = (row["images"] as? [[String: Any]] ?? []).map { image in
                    ConvertedNote.Image(
                        mimeType: image["type"] as? String ?? "",
                        // Undecodable data becomes empty, which fails to attach and is reported.
                        data: (image["data"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
                    )
                }
                return ConvertedNote(
                    markdown: markdown,
                    markdownWithoutImages: row["markdownWithoutImages"] as? String ?? markdown,
                    images: images,
                    imagesDropped: (row["imagesDropped"] as? NSNumber)?.intValue ?? 0,
                    attachments: (row["attachments"] as? NSNumber)?.intValue ?? 0,
                    tables: (row["tables"] as? NSNumber)?.intValue ?? 0
                )
            }
            start += batch.count
        }
        return results
    }

    private func loadIfNeeded() async throws {
        guard !isLoaded else { return }
        guard let page = Bundle(for: Self.self).url(forResource: "import", withExtension: "html") else {
            throw ConversionError.pageMissing
        }
        try await withCheckedThrowingContinuation { continuation in
            loading = continuation
            webView.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        }
        isLoaded = true
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading?.resume()
        loading = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        loading?.resume(throwing: error)
        loading = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        loading?.resume(throwing: error)
        loading = nil
    }

    /// Only the bundled page may load.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, url.isFileURL, url.lastPathComponent == "import.html" else {
            return .cancel
        }
        return .allow
    }
}
