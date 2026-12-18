import Testing
import WebKit
@testable import Yoink

@Suite(.serialized)
@MainActor
struct BrowserObservationTests {
    @Test func serverClickReportsTheUnchangedPlayerAndItsCaptionsAgain() async throws {
        let messages = try await observe("""
            <button>Server 1</button><button>Server 2</button>
            <video preload="none" src="https://example.invalid/episode.mp4">
                <track kind="captions" src="https://example.invalid/episode.vtt" srclang="es">
            </video>
            <script>
            window.__yoinkScan();
            function clickServer(index) { \(Sniffer.clickServer) }
            clickServer(1);
            window.__yoinkScan();
            </script>
            """)

        let server = try #require(messages.lastIndex { $0["kind"] as? String == "server" })
        let before = try #require(messages[..<server].last { $0["kind"] as? String == "player" })
        let after = try #require(messages.dropFirst(server + 1).last { $0["kind"] as? String == "player" })
        let videoID = try #require(before["videoID"] as? String)
        #expect(after["videoID"] as? String == videoID)
        #expect(after["current"] as? String == "https://example.invalid/episode.mp4")
        #expect(after["tracks"] as? [[String: String]] == [["url": "https://example.invalid/episode.vtt", "language": "es"]])
    }

    @Test(arguments: [false, true])
    func serverClickPreservesPlaylistTypeForARequestStartedInTheChildFrame(isParentRequest: Bool) async throws {
        let messages = try await observe("""
            <button>Server 1</button><button id="next">Server 2</button>
            <iframe srcdoc="<p>Player</p>"></iframe>
            <script>
            function clickServer(index) { \(Sniffer.clickServer) }
            window.addEventListener('load', () => {
                const child = frames[0];
                document.getElementById('next').onclick = () => {
                    const url = 'http://localhost:9/episode';
                    child.fetch(\(isParentRequest) ? new Request(url) : url).then(() => {
                        window.webkit.messageHandlers.yoink.postMessage({ kind: 'response' });
                    });
                    child.postMessage('respond', '*');
                };
                clickServer(1);
            });
            </script>
            """, beforeInjection: """
            window.fetch = () => new Promise(resolve => {
                window.addEventListener('message', event => {
                    if (event.data === 'respond') {
                        resolve(new Response('#EXTM3U', { headers: { 'Content-Type': 'application/vnd.apple.mpegurl' } }));
                    }
                });
            });
            """, until: "response")

        let server = try #require(messages.lastIndex { $0["kind"] as? String == "server" })
        let playlist = try #require(messages.dropFirst(server + 1).first { $0["kind"] as? String == "hls" })
        #expect(playlist["url"] as? String == "http://localhost:9/episode")
        #expect(playlist["page"] as? String == "about:srcdoc")
    }

    @Test(arguments: [false, true])
    func browserOnlyPlaybackRetiresAWorkingDeclaredPreviewPlaylist(isUsingSourceObject: Bool) async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let page = """
            <!doctype html><base href="http://localhost:9/">
            <video preload="none"><source src="preview.m3u8"></video>
            <script>
            HTMLMediaElement.prototype.play = async () => {};
            const video = document.querySelector('video');
            window.fetch = async url => {
                if (url.endsWith('preview.m3u8')) return new Response('#EXTM3U\\n#EXTINF:1,\\npreview.ts\\n#EXT-X-ENDLIST');
                if (url.endsWith('preview.ts')) {
                    if (\(isUsingSourceObject)) Object.defineProperty(video, 'srcObject', { value: new Blob() });
                    else video.src = URL.createObjectURL(new Blob());
                    window.__yoinkScan();
                    new XMLHttpRequest().open('GET', 'http://localhost:9/episode.m3u8');
                }
                if (url.endsWith('episode.m3u8')) return new Response('#EXTM3U\\n#EXTINF:1,\\nepisode.ts\\n#EXT-X-ENDLIST');
                return new Response(new Uint8Array(16));
            };
            </script>
            """
        let url = try #require(URL(string: "data:text/html;base64,\(Data(page.utf8).base64EncodedString())"))
        let media = try await sniffer.find(url)
        #expect(media.url.lastPathComponent == "episode.m3u8")
        #expect(media.alternatives.isEmpty)
    }

    @Test(arguments: [false, true])
    func currentSrcSurvivesSourceRemovalDuringPlayback(isSiblingPresent: Bool) async throws {
        let sibling = isSiblingPresent ? "<source src=\"http://localhost:9/other.mp4\">" : ""
        let messages = try await observe("""
            <video preload="none"><source src="http://localhost:9/active.mp4">\(sibling)</video>
            <script>
            const video = document.querySelector('video');
            const source = video.querySelector('source');
            Object.defineProperties(video, {
                currentSrc: { value: source.src },
                paused: { value: false },
                readyState: { value: video.HAVE_ENOUGH_DATA }
            });
            window.__yoinkScan();
            source.remove();
            window.__yoinkScan();
            </script>
            """)

        let player = try #require(messages.last { $0["kind"] as? String == "player" })
        #expect(player["sources"] as? [String] == (isSiblingPresent ? ["http://localhost:9/other.mp4"] : []))
        #expect(player["current"] as? String == "http://localhost:9/active.mp4")
    }

    @Test func scanFindsAnEarlierRequestThatFinishedAfterThePreviousScan() async throws {
        let messages = try await observe("""
            <script>
            const entries = [{ name: 'https://example.invalid/icon.png', startTime: 20, responseEnd: 30 }];
            performance.getEntriesByType = () => entries.slice();
            window.__yoinkScan();
            entries.unshift({ name: 'https://example.invalid/episode.m3u8', startTime: 10, responseEnd: 40 });
            window.__yoinkScan();
            </script>
            """)

        let resources = messages.filter { $0["kind"] as? String == "net" }
        #expect(resources.compactMap { $0["url"] as? String } == ["https://example.invalid/episode.m3u8"])
    }

    @Test func singleDeclarativeVideoReportsItsAddressWithoutStartingPlayback() async throws {
        let messages = try await observe("""
            <video preload="none" src="https://example.invalid/episode.mp4"></video>
            """)

        let player = try #require(messages.last { $0["kind"] as? String == "player" })
        #expect(player["current"] as? String == "https://example.invalid/episode.mp4")
        #expect(player["isPending"] as? Bool == false)
        #expect(!messages.contains { $0["kind"] as? String == "play" })
        #expect(!messages.contains { $0["kind"] as? String == "net" })
    }

    private func observe(_ html: String, beforeInjection: String = "", until kind: String = "scanned") async throws -> [[String: Any]] {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.inactiveSchedulingPolicy = .none
        let controller = configuration.userContentController
        let recorder = Recorder()
        controller.add(recorder, name: "yoink")
        let scriptURL = try #require(Bundle.module.url(forResource: "Sniffer", withExtension: "js"))
        let script = try String(contentsOf: scriptURL, encoding: .utf8)
        controller.addUserScript(WKUserScript(source: """
            \(beforeInjection)
            \(script)
            HTMLMediaElement.prototype.play = function () {
                window.webkit.messageHandlers.yoink.postMessage({ kind: 'play' });
                this.dispatchEvent(new Event('playing'));
                return Promise.resolve();
            };
            """, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 720), configuration: configuration)
        defer { webView.stopLoading() }
        let page = "<!doctype html><base href=\"http://localhost:9/\">\(html)"
        let url = try #require(URL(string: "data:text/html;base64,\(Data(page.utf8).base64EncodedString())"))
        webView.load(URLRequest(url: url))
        let deadline = ContinuousClock.now + .seconds(5)
        while !recorder.messages.contains(where: { $0["kind"] as? String == kind }) {
            try #require(ContinuousClock.now < deadline, "Missing \(kind). Received: \(recorder.messages)")
            try await Task.sleep(for: .milliseconds(10))
        }
        return recorder.messages
    }

    @MainActor
    private final class Recorder: NSObject, WKScriptMessageHandler {
        var messages: [[String: Any]] = []

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if let body = message.body as? [String: Any] { messages.append(body) }
        }
    }
}
