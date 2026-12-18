import Testing
import WebKit
@testable import Yoink

@MainActor
struct BackupAccessTests {
    enum CookieChange: CaseIterable {
        case duringBackupProbe, afterPlaylistHint, afterPlaylistHintWithSibling, afterPlaylistHintWithCurrentFile, afterDASHHint, duringLastRefresh
    }

    @Test(arguments: CookieChange.allCases)
    func backupDiscardsStalePlaylistHintsAndRefreshesOnlyOnce(change: CookieChange) async throws {
        func clip(seconds: Double) async throws -> Data {
            try await MediaCommand.run(Downloader.ffmpegURL, [
                "-v", "error", "-f", "lavfi", "-i", "color=s=160x90:d=\(seconds)", "-c:v", "mpeg4", "-movflags", "+frag_keyframe+empty_moov", "-f", "mp4", "-"
            ])
        }
        let isCurrentFile = change == .afterPlaylistHintWithCurrentFile
        let episode = try await clip(seconds: 1)
        let backupFile = isCurrentFile ? try await clip(seconds: 0.2) : episode
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        sniffer.webView.configuration.userContentController.addScriptMessageHandler(BackupCookie(), contentWorld: .page, name: "grantAccess")
        let primary = change == .duringLastRefresh ? "" : "<source src=\"primary.m3u8\">"
        let backupPath = switch change {
        case .duringBackupProbe: "/backup.m3u8"
        case .afterDASHHint: "/backup/stream.m3u8"
        default: "/backup"
        }
        let sibling = change == .afterPlaylistHintWithSibling ? "<source src=\"real.m3u8\">" : ""
        let current = isCurrentFile ? " src=\"episode.mp4\"" : ""
        let isHinted = change != .duringBackupProbe && change != .duringLastRefresh
        let page = """
            <!doctype html>
            <base href="http://localhost:9/">
            <video preload="none"\(current)>\(primary)<source src="\(backupPath)">\(sibling)</video>
            <script>
            const video = document.querySelector('video');
            video.play = async () => {};
            if (\(isHinted)) {
                window.__yoinkScan();
                const preview = new XMLHttpRequest();
                preview.open('GET', '\(backupPath)');
                preview.getResponseHeader = () => '\(change == .afterDASHHint ? "application/dash+xml" : "application/vnd.apple.mpegurl")';
                preview.dispatchEvent(new Event('load'));
            }
            const bytes = data => Uint8Array.from(atob(data), c => c.charCodeAt(0));
            const episode = bytes('\(episode.base64EncodedString())');
            window.requests = [];
            window.fetch = async (url, options) => {
                const path = new URL(url).pathname;
                if (path === '/primary.m3u8') {
                    if (\(isHinted)) window.isAuthorized = await window.webkit.messageHandlers.grantAccess.postMessage('granted');
                    return new Response('#EXTM3U\\n#EXTINF:1,\\n#EXT-X-BYTERANGE:16@0\\nprimary.ts\\n#EXT-X-ENDLIST');
                }
                if (path === '/backup') {
                    window.requests.push(options.headers.Range ?? 'whole backup');
                    if (\(change == .duringLastRefresh)) {
                        if (!window.isAuthorized) {
                            video.insertAdjacentHTML('afterbegin', '<source src="primary.m3u8">');
                            window.__yoinkScan();
                        }
                        window.isAuthorized = await window.webkit.messageHandlers.grantAccess.postMessage(window.isAuthorized ? 'changed' : 'granted');
                    }
                    return new Response(bytes('\(backupFile.base64EncodedString())'));
                }
                if (path === '/primary.ts' && options.headers.Range === 'bytes=0-1') {
                    return new Response(new Uint8Array(2), { status: 206, headers: { 'Content-Range': 'bytes 0-1/16' } });
                }
                if (path === '/episode.ts' && options.headers.Range) window.requests.push('episode sample');
                else if (path === '/primary.ts' || !options.headers.Range) window.requests.push(path);
                if (path === '/real.m3u8' || (path === '/backup/stream.m3u8' && window.isAuthorized)) {
                    return new Response('#EXTM3U\\n#EXTINF:1,\\n/episode.ts\\n#EXT-X-ENDLIST');
                }
                if (path === '/backup.m3u8') {
                    const segment = window.isAuthorized ? 'episode.ts' : 'preview.ts';
                    if (!window.isAuthorized) window.isAuthorized = await window.webkit.messageHandlers.grantAccess.postMessage(null);
                    return new Response(`#EXTM3U\\n#EXTINF:1,\\n${segment}\\n#EXT-X-ENDLIST`);
                }
                if (path === '/preview.ts' && options.headers.Range) return new Response(new Uint8Array(2));
                if (path === '/episode.ts' || path === '/episode.mp4') return new Response(episode);
                return new Response(null, { status: 416 });
            };
            </script>
            """
        let url = try #require(URL(string: "data:text/html;base64,\(Data(page.utf8).base64EncodedString())"))
        let media = try await sniffer.find(url)
        try #require(media.url.path == "/primary.m3u8")
        let backup = try #require(media.alternatives.first { $0.url.path == backupPath })
        try #require(backup.probeAccess == nil)
        if change != .duringBackupProbe { try #require(backup.headers["Cookie"] == "access=granted") }

        let output = FileManager.default.temporaryDirectory.appendingPathComponent("yoink-backup-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: output) }
        do {
            _ = try await Downloader.save(media, to: output, subtitleChoice: .init(languages: []), onAcquired: {}, onSubtitles: { _, _ in }, onProgress: { _ in })
        } catch YoinkError.noVideo where change == .duringLastRefresh {
            let requests = try await sniffer.webView.evaluateJavaScript("window.requests")
            #expect(requests as? [String] == ["bytes=0-15", "/primary.ts", "bytes=0-15"])
            #expect(!FileManager.default.fileExists(atPath: output.path))
            return
        }

        try #require(change != .duringLastRefresh)
        let requests = try await sniffer.webView.evaluateJavaScript("window.requests")
        if change == .afterPlaylistHint {
            #expect(requests as? [String] == ["/primary.ts", "bytes=0-15", "whole backup"])
        } else if isCurrentFile {
            #expect(requests as? [String] == ["/primary.ts", "bytes=0-15", "/episode.mp4"])
        } else if isHinted {
            let playlist = change == .afterPlaylistHintWithSibling ? "/real.m3u8" : backupPath
            #expect((requests as? [String])?.filter { $0 != "bytes=0-15" } == ["/primary.ts", playlist, "episode sample", "/episode.ts"])
        } else {
            #expect(requests as? [String] == ["/primary.ts", "/backup.m3u8", "/backup.m3u8", "episode sample", "/episode.ts"])
        }
        let inventory = try await MediaInventory.read(output)
        #expect(inventory.streams.contains { $0.codec_type == "video" })
        if isCurrentFile {
            let duration = try #require(inventory.format.duration.flatMap(Double.init))
            #expect(abs(duration - 1) < 0.05)
        }
    }

    @Test func nativeProbeRechecksThePreviewWithAnIsolatedAccessCookie() async throws {
        try #require(URLProtocol.registerClass(NativeCookieProtocol.self))
        defer { URLProtocol.unregisterClass(NativeCookieProtocol.self) }
        let url = try #require(URL(string: "http://localhost:9/native-cookie/episode.mkv"))
        var source = FoundMedia(url: url, kind: .file, title: "Episode", headers: [:])
        let refreshed = try await Downloader.probe(source)
        #expect(refreshed.fileLayout == .ranges(64))
        #expect(refreshed.cookies.isEmpty)
        let payload = try await Downloader.get(refreshed, url, range: 0..<16, isSample: true)
        #expect(payload.total == 64)

        source.replaceCookies(HTTPCookie.cookies(withResponseHeaderFields: NativeCookieProtocol.headers, for: url))
        let checked = try await Downloader.probe(source)
        #expect(checked.fileLayout == .ranges(64))

        let playlist = url.deletingLastPathComponent().appendingPathComponent("playlist.m3u8")
        let playlistSource = FoundMedia(url: playlist, kind: .hls, title: "Episode", headers: [:])
        let stream = try await Downloader.probe(playlistSource)
        #expect(stream.hlsSelection?.video.sampleTotal == 64)
        let part = try #require(stream.hlsSelection?.video.segments.first?.url)
        let segment = try await Downloader.get(stream, part, range: 0..<16, isSample: true)
        #expect(segment.total == 64)
        let isolated = try await Downloader.get(playlistSource, part, range: 0..<16, isSample: true)
        #expect(isolated.total == 32)
        let otherOrigin = try #require(URL(string: "http://localhost:10/native-cookie/parts/episode.ts"))
        for target in [otherOrigin, url.deletingLastPathComponent().appendingPathComponent("other.ts")] {
            let unrelated = try await Downloader.get(stream, target, range: 0..<16, isSample: true)
            #expect(unrelated.total == 32)
        }

        let master = url.deletingLastPathComponent().appendingPathComponent("master.m3u8")
        let reloaded = try await Downloader.probe(FoundMedia(url: master, kind: .hls, title: "Episode", headers: [:]))
        #expect(reloaded.hlsSelection?.video.segments.first?.url.path == "/native-cookie/parts/episode.ts")
        #expect(reloaded.hlsSelection?.video.sampleTotal == 32)

        try await checkPlaybackGrant("granted", expectedPath: "/native-cookie/retry.mkv")
        try await checkPlaybackGrant("playback", expectedPath: "/fallback.mkv")
    }

    private func checkPlaybackGrant(_ grant: String, expectedPath: String) async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let cookie = BackupCookie(grantPath: "/native-cookie/")
        sniffer.webView.configuration.userContentController.addScriptMessageHandler(cookie, contentWorld: .page, name: "grantAccess")
        var probes: [Bool] = []
        NativeCookieProtocol.onProbe = { isAuthorized in
            probes.append(isAuthorized)
            if isAuthorized { sniffer.webView.evaluateJavaScript("window.finishPlayback()", completionHandler: nil) }
        }
        defer { NativeCookieProtocol.onProbe = nil }
        let page = """
            <base href="http://localhost:9/">
            <video preload="none" src="/native-cookie/retry.mkv"><source src="/fallback.mkv"></video>
            <script>
            document.querySelector('video').play = async () => {
                await new Promise(resolve => window.finishPlayback = resolve);
                await window.webkit.messageHandlers.grantAccess.postMessage('\(grant)');
            };
            window.fetch = async url => {
                if (new URL(url).pathname === '/native-cookie/retry.mkv') window.isBrowserRetry = true;
                return new Response(new Uint8Array(16));
            };
            </script>
            """
        let pageURL = try #require(URL(string: "data:text/html;base64,\(Data(page.utf8).base64EncodedString())"))
        let media = try await sniffer.find(pageURL)
        #expect(probes == [false, true])
        let isBrowserRetry = try await sniffer.webView.evaluateJavaScript("window.isBrowserRetry === true")
        #expect(isBrowserRetry as? Bool == false)
        #expect(media.url.path == expectedPath)
        #expect(media.headers["Cookie"] == "access=\(grant)")
    }
}

private final class NativeCookieProtocol: URLProtocol {
    static let headers = ["Set-Cookie": "access=granted; Path=/native-cookie/"]
    @MainActor static var onProbe: ((Bool) -> Void)?

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "localhost" && request.url?.path.hasPrefix("/native-cookie/") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let isPlaylist = request.url?.pathExtension == "m3u8"
        let isAuthorized = request.value(forHTTPHeaderField: "Cookie") == "access=granted"
        if request.url?.lastPathComponent == "retry.mkv" {
            DispatchQueue.main.async { Self.onProbe?(isAuthorized) }
        }
        let count = request.value(forHTTPHeaderField: "Range") == "bytes=0-1" ? 2 : 16
        var headers: [String: String] = [:]
        let data: Data
        switch request.url?.lastPathComponent {
        case "master.m3u8":
            data = Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000\nvariants/video.m3u8".utf8)
        case "video.m3u8":
            data = Data("#EXTM3U\n#EXTINF:1,\n../parts/\(isAuthorized ? "episode" : "preview").ts\n#EXT-X-ENDLIST".utf8)
        case "playlist.m3u8":
            data = Data("#EXTM3U\n#EXTINF:1,\nparts/episode.ts\n#EXT-X-ENDLIST".utf8)
            headers["Set-Cookie"] = "access=granted; Path=/native-cookie/parts/"
        default:
            data = Data(repeating: 0x42, count: count)
            headers["Content-Range"] = "bytes 0-\(count - 1)/\(isAuthorized ? 64 : 32)"
            if request.url?.pathExtension == "mkv" { headers["Set-Cookie"] = Self.headers["Set-Cookie"] }
            if request.url?.lastPathComponent == "preview.ts" { headers["Set-Cookie"] = "access=granted; Path=/native-cookie/variants/" }
        }
        guard !request.httpShouldHandleCookies, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: isPlaylist ? 200 : 206, httpVersion: nil, headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
private final class BackupCookie: NSObject, WKScriptMessageHandlerWithReply {
    private let grantPath: String

    init(grantPath: String = "/backup") {
        self.grantPath = grantPath
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        let value = message.body as? String
        let path = value == nil || value == "playback" ? "/" : grantPath
        guard let store = message.webView?.configuration.websiteDataStore.httpCookieStore,
              let cookie = HTTPCookie(properties: [.domain: "localhost", .path: path, .name: "access", .value: value ?? "granted"]) else {
            replyHandler(nil, "Cannot grant backup access")
            return
        }
        store.setCookie(cookie) { replyHandler(true, nil) }
    }
}
