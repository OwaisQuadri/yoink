import Testing
import WebKit
@testable import Yoink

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

    @Test func currentSrcSurvivesSourceRemovalDuringPlayback() async throws {
        let messages = try await observe("""
            <video preload="none"><source src="https://example.invalid/active.mp4"></video>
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
        #expect(player["sources"] as? [String] == [])
        #expect(player["current"] as? String == "https://example.invalid/active.mp4")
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

    private func observe(_ html: String) async throws -> [[String: Any]] {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.inactiveSchedulingPolicy = .none
        let controller = configuration.userContentController
        let recorder = Recorder()
        controller.add(recorder, name: "yoink")
        let scriptURL = try #require(Bundle.module.url(forResource: "Sniffer", withExtension: "js"))
        let script = try String(contentsOf: scriptURL, encoding: .utf8)
        controller.addUserScript(WKUserScript(source: """
            \(script)
            HTMLMediaElement.prototype.play = function () {
                window.webkit.messageHandlers.yoink.postMessage({ kind: 'play' });
                this.dispatchEvent(new Event('playing'));
                return Promise.resolve();
            };
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 720), configuration: configuration)
        defer { webView.stopLoading() }
        let page = "<!doctype html><base href=\"http://localhost:9/\">\(html)"
        let url = try #require(URL(string: "data:text/html;base64,\(Data(page.utf8).base64EncodedString())"))
        webView.load(URLRequest(url: url))
        let deadline = ContinuousClock.now + .seconds(5)
        while !recorder.messages.contains(where: { $0["kind"] as? String == "scanned" }) {
            try #require(ContinuousClock.now < deadline, "Missing scanned. Received: \(recorder.messages)")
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
