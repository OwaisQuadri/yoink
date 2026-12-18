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

    @Test func playbackUpgradesThePreviewToHLSAndAddsCaptions() async throws {
        let sniffer = Sniffer()
        defer { sniffer.reset() }
        let media = try await find(in: """
            <video preload="none" src="preview.mp4"></video>
            <script>
            document.querySelector('video').play = async function () {
                await new Promise(resolve => setTimeout(resolve, 60));
                this.insertAdjacentHTML('beforeend', '<source src="main.m3u8"><track kind="captions" src="main.vtt" srclang="en">');
            };
            window.fetch = async url => url.endsWith('main.m3u8')
                ? new Response('#EXTM3U\\n#EXTINF:1,\\nmain.ts\\n#EXT-X-ENDLIST')
                : new Response(new Uint8Array(16));
            </script>
            """, using: sniffer)

        #expect(media.url.lastPathComponent == "main.m3u8")
        #expect(media.subtitles.map(\.url.lastPathComponent) == ["main.vtt"])
    }

    @Test func failedProbeKeepsTheVideoSrcReplacementMadeDuringFetch() async throws {
        let sniffer = Sniffer()
        defer { sniffer.reset() }
        let media = try await find(in: """
            <video preload="none" src="expired.mp4"></video>
            <script>
            window.fetch = async url => {
                if (url.endsWith('replacement.mp4')) return new Response(new Uint8Array(16));
                document.querySelector('video').src = 'replacement.mp4';
                await new Promise(resolve => setTimeout(resolve, 50));
                return new Response(null, { status: 403 });
            };
            </script>
            """, using: sniffer)

        #expect(media.url.lastPathComponent == "replacement.mp4")
    }

    @Test func fourFailedSourcesAndBrowserOnlyDASHDoNotHideThePlayableFile() async throws {
        let sniffer = Sniffer()
        defer { sniffer.reset() }
        let media = try await find(in: """
            <video preload="none">
                <source src="1.m3u8"><source src="2.m3u8"><source src="3.m3u8"><source src="4.m3u8">
                <source src="browser.mpd"><source src="selected.mp4">
            </video>
            <script>
            window.fetch = async url => {
                if (url.endsWith('.m3u8')) return new Response(null, { status: 404 });
                if (url.endsWith('.mpd')) return new Response('<MPD/>');
                return new Response(new Uint8Array(16));
            };
            </script>
            """, using: sniffer)

        #expect(media.url.lastPathComponent == "selected.mp4")
    }

    @Test func rejectedPayloadAfterSuccessfulProbeSavesThePlayableSibling() async throws {
        let video = try await videoFixture()
        let sniffer = Sniffer()
        defer { sniffer.reset() }
        let media = try await find(in: """
            <video preload="none"><source src="broken.mkv"><source src="working.mkv"></video>
            <script>
            const video = Uint8Array.from(atob('\(video.base64EncodedString())'), c => c.charCodeAt(0));
            window.fetch = async (url, options) => {
                if (url.endsWith('working.mkv')) return new Response(video);
                if (options.headers.Range !== 'bytes=0-15') window.isPayloadRequested = true;
                return new Response(video.slice(0, 16), {
                    status: 206, headers: { 'Content-Range': `bytes 0-15/${video.length}` }
                });
            };
            </script>
            """, using: sniffer)
        try #require(media.url.lastPathComponent == "broken.mkv")
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("yoink-sibling-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: output) }
        _ = try await Downloader.save(media, to: output, subtitleChoice: .init(languages: []), onAcquired: {}, onSubtitles: { _, _ in }, onProgress: { _ in })

        let isPayloadRequested = try await sniffer.webView.evaluateJavaScript("window.isPayloadRequested === true")
        #expect(isPayloadRequested as? Bool == true)
        let inventory = try await MediaInventory.read(output)
        #expect(inventory.streams.contains { $0.codec_type == "video" })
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
        let video = try await videoFixture()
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

    private func videoFixture() async throws -> Data {
        try await MediaCommand.run(Downloader.ffmpegURL, [
            "-v", "error", "-f", "lavfi", "-i", "color=s=160x90:d=1", "-c:v", "mpeg4", "-f", "matroska", "-"
        ])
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
