import Testing
import WebKit
@testable import Yoink

@MainActor
struct BackupAccessTests {
    @Test func unprobedBackupRechecksItsFinishedPreviewWhenTheBrowserCookieChanges() async throws {
        let episode = try await MediaCommand.run(Downloader.ffmpegURL, [
            "-v", "error", "-f", "lavfi", "-i", "color=s=160x90:d=1", "-c:v", "mpeg4", "-f", "matroska", "-"
        ])
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        sniffer.webView.configuration.userContentController.addScriptMessageHandler(BackupCookie(), contentWorld: .page, name: "grantAccess")
        let page = """
            <!doctype html>
            <base href="http://localhost:9/">
            <video preload="none"><source src="primary.m3u8"><source src="backup.m3u8"></video>
            <script>
            document.querySelector('video').play = async () => {};
            window.requests = [];
            window.fetch = async (url, options) => {
                const path = new URL(url).pathname;
                if (path === '/primary.m3u8') return new Response('#EXTM3U\\n#EXTINF:1,\\n#EXT-X-BYTERANGE:16@0\\nprimary.ts\\n#EXT-X-ENDLIST');
                if (path === '/primary.ts' && options.headers.Range === 'bytes=0-1') {
                    return new Response(new Uint8Array(2), { status: 206, headers: { 'Content-Range': 'bytes 0-1/16' } });
                }
                if (path === '/episode.ts' && options.headers.Range) window.requests.push('episode sample');
                else if (path === '/primary.ts' || !options.headers.Range) window.requests.push(path);
                if (path === '/backup.m3u8') {
                    const segment = window.isAuthorized ? 'episode.ts' : 'preview.ts';
                    if (!window.isAuthorized) window.isAuthorized = await window.webkit.messageHandlers.grantAccess.postMessage(null);
                    return new Response(`#EXTM3U\\n#EXTINF:1,\\n${segment}\\n#EXT-X-ENDLIST`);
                }
                if (path === '/preview.ts' && options.headers.Range) return new Response(new Uint8Array(2));
                if (path === '/episode.ts') return new Response(Uint8Array.from(atob('\(episode.base64EncodedString())'), c => c.charCodeAt(0)));
                return new Response(null, { status: 416 });
            };
            </script>
            """
        let url = try #require(URL(string: "data:text/html;base64,\(Data(page.utf8).base64EncodedString())"))
        let media = try await sniffer.find(url)
        try #require(media.url.path == "/primary.m3u8")
        let backup = try #require(media.alternatives.first)
        try #require(backup.url.path == "/backup.m3u8" && backup.probeAccess == nil)

        let output = FileManager.default.temporaryDirectory.appendingPathComponent("yoink-backup-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: output) }
        _ = try await Downloader.save(media, to: output, subtitleChoice: .init(languages: []), onAcquired: {}, onSubtitles: { _, _ in }, onProgress: { _ in })

        let requests = try await sniffer.webView.evaluateJavaScript("window.requests")
        #expect(requests as? [String] == ["/primary.ts", "/backup.m3u8", "/backup.m3u8", "episode sample", "/episode.ts"])
        let inventory = try await MediaInventory.read(output)
        #expect(inventory.streams.contains { $0.codec_type == "video" })
    }

    @Test func nativeProbeRechecksThePreviewWithAnIsolatedAccessCookie() async throws {
        try #require(URLProtocol.registerClass(NativeCookieProtocol.self))
        defer { URLProtocol.unregisterClass(NativeCookieProtocol.self) }
        let url = try #require(URL(string: "http://localhost:9/native-cookie/episode.mkv"))
        var source = FoundMedia(url: url, kind: .file, title: "Episode", headers: [:])
        let refreshed = try await Downloader.probe(source)
        #expect(refreshed.fileLayout == .ranges(64))
        #expect(refreshed.cookies.isEmpty)
        #expect(refreshed.nativeCookies.map(\.name) == ["access"])
        let payload = try await Downloader.get(refreshed, url, range: 0..<16, isSample: true)
        #expect(payload.total == 64)

        source.replaceCookies(HTTPCookie.cookies(withResponseHeaderFields: NativeCookieProtocol.headers, for: url))
        let checked = try await Downloader.probe(source)
        #expect(checked.fileLayout == .ranges(64))
    }
}

private final class NativeCookieProtocol: URLProtocol {
    static let headers = ["Set-Cookie": "access=granted; Path=/native-cookie/", "Content-Range": "bytes 0-15/64"]

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "localhost" && request.url?.path == "/native-cookie/episode.mkv"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var headers = Self.headers
        if request.value(forHTTPHeaderField: "Cookie") != "access=granted" { headers["Content-Range"] = "bytes 0-15/32" }
        guard !request.httpShouldHandleCookies, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(repeating: 0x42, count: 16))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
private final class BackupCookie: NSObject, WKScriptMessageHandlerWithReply {
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        guard let store = message.webView?.configuration.websiteDataStore.httpCookieStore,
              let cookie = HTTPCookie(properties: [.domain: "localhost", .path: "/", .name: "access", .value: "granted"]) else {
            replyHandler(nil, "Cannot grant backup access")
            return
        }
        store.setCookie(cookie) { replyHandler(true, nil) }
    }
}
