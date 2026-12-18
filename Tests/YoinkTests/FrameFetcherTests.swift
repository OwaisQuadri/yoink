import WebKit
import XCTest
@testable import Yoink

@MainActor
final class FrameFetcherTests: XCTestCase, WKScriptMessageHandler {
    private let ready = XCTestExpectation(description: "Frame ready")
    private var frame: WKFrameInfo?

    func testFileMetadataStaysBoundedWhenZeroRangeEndMeansWholeFile() async throws {
        let size = (10 << 20) + 17
        let (webView, media) = try await loadFrame("""
            window.fetch = async (url, options) => {
                const size = \(size);
                const match = /^bytes=(\\d+)-(\\d+)$/.exec(options.headers.Range);
                const start = Number(match[1]);
                const end = Number(match[2]) || size - 1;
                window.responseSize = end - start + 1;
                return new Response(new Uint8Array(window.responseSize), {
                    status: 206,
                    headers: { 'Content-Range': `bytes ${start}-${end}/${size}` }
                });
            };
            """)

        let track = try await Downloader.fileTrack(media)

        let responseSize = try await webView.callAsyncJavaScript("return window.responseSize;", contentWorld: .page)
        XCTAssertLessThanOrEqual(try XCTUnwrap(responseSize as? Int), 16)
        XCTAssertEqual(track.segments.count, 4)
        var offset = 0
        for segment in track.segments {
            XCTAssertEqual(segment.url, media.url)
            let range = try XCTUnwrap(segment.byteRange)
            XCTAssertFalse(range.isEmpty)
            XCTAssertEqual(range.lowerBound, offset)
            offset = range.upperBound
        }
        XCTAssertEqual(offset, size)
    }

    func testSavePreservesVideoWhenFourParallelRangesFinishInReverseOrder() async throws {
        let video = try await MediaCommand.run(Downloader.ffmpegURL, [
            "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=960x540:r=30:d=2", "-c:v", "mpeg4", "-g", "1", "-q:v", "2", "-f", "matroska", "-"
        ])
        guard ((1 << 20)...(20 << 20)).contains(video.count) else { return XCTFail("Expected a four-range video fixture") }
        let (webView, source) = try await loadFrame("""
            const video = Uint8Array.from(atob('\(video.base64EncodedString())'), c => c.charCodeAt(0));
            const pending = [];
            window.responses = [];
            window.fetch = (url, options) => new Promise((resolve, reject) => {
                const [, start, end] = /^bytes=(\\d+)-(\\d+)$/.exec(options.headers.Range).map(Number);
                const timeout = setTimeout(() => reject(new Error('Expected four concurrent ranges')), 5000);
                pending.push({ start, end, resolve, timeout });
                if (pending.length !== 4) return;
                for (const part of pending.sort((a, b) => b.start - a.start)) {
                    clearTimeout(part.timeout);
                    window.responses.push(part.start);
                    part.resolve(new Response(video.subarray(part.start, part.end + 1), {
                        status: 206,
                        headers: { 'Content-Range': `bytes ${part.start}-${part.end}/${video.length}` }
                    }));
                }
            });
            """)
        var media = source
        media.fileLayout = .ranges(video.count)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("yoink-frame-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: output) }

        _ = try await Downloader.save(media, to: output, subtitleChoice: .init(languages: []), onAcquired: {}, onSubtitles: { _, _ in }, onProgress: { _ in })

        let responses = try await webView.evaluateJavaScript("window.responses")
        let track = try await Downloader.fileTrack(media)
        XCTAssertEqual(try XCTUnwrap(responses as? [Int]), track.segments.reversed().compactMap { $0.byteRange?.lowerBound })
        let inventory = try await MediaInventory.read(output)
        XCTAssertTrue(inventory.streams.contains { $0.codec_type == "video" })
        XCTAssertEqual(try XCTUnwrap(inventory.format.duration.flatMap(Double.init)), 2, accuracy: 0.05)
    }

    private func loadFrame(_ script: String) async throws -> (WKWebView, FoundMedia) {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(self, name: "ready")
        let webView = WKWebView(frame: .zero, configuration: configuration)
        defer { configuration.userContentController.removeScriptMessageHandler(forName: "ready") }
        webView.loadHTMLString("""
            <script>
            \(script)
            webkit.messageHandlers.ready.postMessage('ready');
            </script>
            """, baseURL: nil)
        await fulfillment(of: [ready], timeout: 10)
        let fetcher = FrameFetcher(webView: webView, frame: try XCTUnwrap(frame))
        let url = try XCTUnwrap(URL(string: "https://example.com/video.mp4"))
        return (webView, FoundMedia(url: url, kind: .file, title: "Video", headers: [:], fetcher: fetcher))
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        frame = message.frameInfo
        ready.fulfill()
    }
}
