import Testing
import WebKit
@testable import Yoink

@MainActor
struct SnifferSourceTests {
    @Test func failedSourceFallsBackWithinTheSameVideoAndKeepsOnlyItsCaptions() async throws {
        let sniffer = Sniffer()
        defer { sniffer.reset() }
        let media = try await find(in: """
            <video preload="none">
                <source src="missing.m3u8">
                <source src="selected.mp4">
                <track kind="subtitles" src="selected.vtt" srclang="es">
            </video>
            <video preload="none">
                <source src="unrelated.m3u8">
                <track kind="subtitles" src="unrelated.vtt" srclang="en">
            </video>
            <script>
            window.requests = [];
            window.fetch = async url => {
                const path = new URL(url).pathname;
                window.requests.push(path);
                if (path === '/missing.m3u8') return new Response(null, { status: 404 });
                if (path === '/unrelated.m3u8') return new Response('#EXTM3U\\n#EXTINF:1,\\nother.ts\\n#EXT-X-ENDLIST');
                return new Response(new Uint8Array(16));
            };
            </script>
            """, using: sniffer)

        let requests = try await sniffer.webView.evaluateJavaScript("window.requests")
        let paths = try #require(requests as? [String])
        #expect(paths.contains("/missing.m3u8"))
        #expect(!paths.contains("/unrelated.m3u8"))
        #expect(media.url.lastPathComponent == "selected.mp4")
        #expect(media.subtitles.map(\.url.lastPathComponent) == ["selected.vtt"])
        #expect(media.subtitles.map(\.language) == ["es"])
    }

    @Test func cancellingAnInFlightBrowserProbeReleasesTheStreamBeforeTimeout() async throws {
        let sniffer = Sniffer()
        defer { sniffer.reset() }
        let url = try pageURL("""
            <video preload="none" src="video.mp4"></video>
            <script>
            window.fetch = async () => new Response(new ReadableStream({
                pull() { window.isReading = true; },
                cancel() { window.isCancelled = true; }
            }, { highWaterMark: 0 }));
            </script>
            """)
        var isFinished = false
        let discovery = Task {
            defer { isFinished = true }
            return try await sniffer.find(url)
        }
        defer { discovery.cancel() }
        let startDeadline = ContinuousClock.now + .seconds(5)
        while (try? await sniffer.webView.evaluateJavaScript("window.isReading === true")) as? Bool != true {
            try #require(ContinuousClock.now < startDeadline)
            try await Task.sleep(for: .milliseconds(25))
        }

        discovery.cancel()
        let deadline = ContinuousClock.now + .seconds(2)
        while try await sniffer.webView.evaluateJavaScript("window.isCancelled === true") as? Bool != true || !isFinished {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(25))
        }
        await #expect(throws: CancellationError.self) { _ = try await discovery.value }
    }

    @Test func ignoredRangesDoNotTransferTheWholeFileAgainDuringDiscoveryAndSave() async throws {
        let video = try await MediaCommand.run(Downloader.ffmpegURL, [
            "-v", "error", "-f", "lavfi", "-i", "color=s=160x90:d=1", "-c:v", "mpeg4", "-f", "matroska", "-"
        ])
        let chunkSize = 256
        let sniffer = Sniffer()
        defer { sniffer.reset() }
        let media = try await find(in: """
            <video preload="none" src="video.mkv"></video>
            <script>
            const video = Uint8Array.from(atob('\(video.base64EncodedString())'), c => c.charCodeAt(0));
            window.bytesSent = 0;
            window.fetch = async () => {
                let offset = 0;
                return new Response(new ReadableStream({
                    pull(controller) {
                        const chunk = video.subarray(offset, offset + \(chunkSize));
                        controller.enqueue(chunk);
                        window.bytesSent += chunk.length;
                        offset += chunk.length;
                        if (offset === video.length) controller.close();
                    }
                }, { highWaterMark: 0 }));
            };
            </script>
            """, using: sniffer)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("yoink-ignored-range-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: output) }
        _ = try await Downloader.save(media, to: output, subtitleChoice: .init(languages: []), onAcquired: {}, onSubtitles: { _, _ in }, onProgress: { _ in })

        let bytesSent = try await sniffer.webView.evaluateJavaScript("window.bytesSent")
        let overhead = try #require(bytesSent as? Int) - video.count
        #expect((0...chunkSize).contains(overhead))
        let inventory = try await MediaInventory.read(output)
        #expect(inventory.streams.contains { $0.codec_type == "video" })
    }

    private func pageURL(_ html: String) throws -> URL {
        let page = """
            <!doctype html>
            <base href="http://localhost:9/">
            <script>HTMLMediaElement.prototype.play = async () => {};</script>
            \(html)
            """
        return try #require(URL(string: "data:text/html;base64,\(Data(page.utf8).base64EncodedString())"))
    }

    private func find(in html: String, using sniffer: Sniffer) async throws -> FoundMedia {
        let url = try pageURL(html)
        let discovery = Task { try await sniffer.find(url) }
        let timeout = Task {
            try await Task.sleep(for: .seconds(20))
            discovery.cancel()
        }
        defer { timeout.cancel() }
        return try await discovery.value
    }
}
