import XCTest
@testable import AgentSessions

/// A session log only grows, so the image browser re-scans just the appended
/// lines. These pin that a resumed scan reports exactly what a scan from the top
/// would, including when the previous scan saw a line still being written.
final class ImageBrowserIncrementalScanTests: XCTestCase {
    private let payload = String(repeating: "QUJD", count: 40)

    private func claudeImageLine(_ text: String) -> String {
        #"{"type":"message","role":"user","content":[{"type":"text","text":"\#(text)"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"\#(payload)"}}]}"#
    }

    private func codexImageLine(_ text: String) -> String {
        #"{"type":"message","role":"user","content":[{"type":"text","text":"\#(text)"},{"type":"image_url","image_url":{"url":"data:image/png;base64,\#(payload)"}}]}"#
    }

    private let textLine = #"{"type":"message","role":"assistant","content":[{"type":"text","text":"ok"}]}"#

    private func tempFile(_ contents: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AgentSessionsTests", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(UUID().uuidString).appendingPathExtension("jsonl")
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    private func key(_ spans: [Base64ImageDataURLScanner.LocatedSpan]) -> [String] {
        spans.map { "\($0.span.startOffset)-\($0.span.endOffset)@\($0.lineIndex)" }
    }

    func testClaudeScanResumedAfterAppendMatchesAFullScan() throws {
        let url = try tempFile([claudeImageLine("one"), textLine, ""].joined(separator: "\n"))
        defer { try? FileManager.default.removeItem(at: url) }

        let first = try ClaudeBase64ImageScanner.scanLinesWithLineIndexes(at: url, from: .start, maxMatches: 50)
        XCTAssertEqual(first.spans.count, 1)
        try append([textLine, claudeImageLine("two"), ""].joined(separator: "\n"), to: url)

        let resumed = try ClaudeBase64ImageScanner.scanLinesWithLineIndexes(at: url, from: first.end, maxMatches: 50)
        let full = try ClaudeBase64ImageScanner.scanFileWithLineIndexes(at: url, maxMatches: 50)
        XCTAssertEqual(key(first.spans + resumed.spans), key(full))
        XCTAssertEqual(full.count, 2)
    }

    func testDataURLScanResumedAfterAppendMatchesAFullScan() throws {
        let url = try tempFile([codexImageLine("one"), textLine, ""].joined(separator: "\n"))
        defer { try? FileManager.default.removeItem(at: url) }

        let first = try Base64ImageDataURLScanner.scanLinesWithLineIndexes(at: url, from: .start, maxMatches: 50)
        XCTAssertEqual(first.spans.count, 1)
        try append([codexImageLine("two"), textLine, codexImageLine("three"), ""].joined(separator: "\n"), to: url)

        let resumed = try Base64ImageDataURLScanner.scanLinesWithLineIndexes(at: url, from: first.end, maxMatches: 50)
        let full = try Base64ImageDataURLScanner.scanFileWithLineIndexes(at: url, maxMatches: 50)
        XCTAssertEqual(key(first.spans + resumed.spans), key(full))
        XCTAssertEqual(full.count, 3)
    }

    /// The previous scan read a line the agent was still writing; the grown file
    /// must neither repeat nor lose that line's image.
    func testIndexCacheReindexOfAGrownSessionEqualsAFreshIndex() async throws {
        let url = try tempFile([claudeImageLine("one"), textLine, claudeImageLine("partial")].joined(separator: "\n"))
        defer { try? FileManager.default.removeItem(at: url) }
        let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent("image-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let session = Session(id: "s", source: .claude, startTime: nil, endTime: nil, model: nil,
                              filePath: url.path, eventCount: 0, events: [])

        let cache = ImageBrowserIndexCache(cacheRootOverride: cacheRoot)
        let before = await cache.getOrBuildIndex(for: session, maxMatches: 400)
        XCTAssertNotNil(before.scannedThrough)

        try append("\n" + [textLine, claudeImageLine("three"), ""].joined(separator: "\n"), to: url)
        // The signature has one-second mtime resolution; size alone changes here.
        let grown = await cache.getOrBuildIndex(for: session, maxMatches: 400)

        let freshRoot = FileManager.default.temporaryDirectory.appendingPathComponent("image-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: freshRoot) }
        let fresh = await ImageBrowserIndexCache(cacheRootOverride: freshRoot).getOrBuildIndex(for: session, maxMatches: 400)

        XCTAssertEqual(grown.spans, fresh.spans)
        XCTAssertEqual(fresh.spans.count, 3)
    }

    /// An image the agent adds while the browser is open shows up on refresh,
    /// even before the session list itself has caught up with the file.
    @MainActor
    func testRefreshShowsAnImageAddedAfterOpening() async throws {
        let url = try tempFile([claudeImageLine("one"), ""].joined(separator: "\n"))
        defer { try? FileManager.default.removeItem(at: url) }
        let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent("image-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let session = Session(id: "s", source: .claude, startTime: nil, endTime: nil, model: nil,
                              filePath: url.path, eventCount: 0, events: [])

        let viewModel = ImageBrowserViewModel(indexCache: ImageBrowserIndexCache(cacheRootOverride: cacheRoot))
        viewModel.updateSessions(allSessions: [session], seedSession: session)
        try await waitUntil { viewModel.state == .loaded && viewModel.items.count == 1 }

        try append([textLine, claudeImageLine("two"), ""].joined(separator: "\n"), to: url)
        viewModel.refresh()
        try await waitUntil { viewModel.items.count == 2 }
        XCTAssertEqual(viewModel.state, .loaded)
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("Timed out waiting for the image browser") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
