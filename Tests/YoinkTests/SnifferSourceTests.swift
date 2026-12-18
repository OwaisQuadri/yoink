import AppKit
import Network
import Testing
import WebKit
@testable import Yoink

@Suite(.serialized)
@MainActor
struct SnifferSourceTests {
    @Test func failedSourceFallsBackWithinTheSameVideoAndKeepsOnlyItsCaptions() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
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

    @Test(arguments: [false, true])
    func delayedPlayingUpgradesTheProbedPreviewToHLSAndAddsCaptions(isInsertedBetweenPolls: Bool) async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let media = try await find(in: """
            <button id="play"></button>
            <script>
            const video = document.createElement('video');
            video.preload = 'none';
            video.src = 'preview.mp4';
            if (\(isInsertedBetweenPolls)) {
                document.querySelector('#play').onclick = () => {
                    document.body.append(video);
                    video.dispatchEvent(new Event('loadstart'));
                };
            } else document.body.append(video);
            const previewProbe = new Promise(resolve => { window.previewProbed = resolve; });
            video.play = async function () {
                await previewProbe;
                await new Promise(resolve => setTimeout(resolve, 450));
                this.dispatchEvent(new Event('playing'));
            };
            video.addEventListener('playing', () => {
                video.insertAdjacentHTML('beforeend', '<source src="main.m3u8"><track kind="captions" src="main.vtt" srclang="en">');
            }, { once: true });
            window.fetch = async url => {
                if (url.endsWith('preview.mp4')) window.previewProbed();
                if (url.endsWith('main.m3u8')) return new Response('#EXTM3U\\n#EXTINF:1,\\nmain.ts\\n#EXT-X-ENDLIST');
                return new Response(new Uint8Array(16));
            };
            </script>
            """, using: sniffer)

        #expect(media.url.lastPathComponent == "main.m3u8")
        #expect(media.subtitles.map(\.url.lastPathComponent) == ["main.vtt"])
    }

    private func interceptPageFetch(_ sniffer: Sniffer) throws {
        let controller = sniffer.webView.configuration.userContentController
        let script = try #require(controller.userScripts.first)
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(source: "window.fetch = (...args) => window.respond(...args);", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        controller.addUserScript(script)
    }

    @Test(arguments: [
        ("/episode", "", false), ("/episode?name=movie.mp4", "", false), ("/episode", "/preview.mp4", false),
        ("/episode", "/episode", false), ("/episode", "/episode", true)
    ])
    func delayedPlaylistFetchOutranksTheWorkingPreviewAfterPlaybackSettles(address: String, cookiePath: String, isFallback: Bool) async throws {
        let episode = try await videoFixture()
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        try interceptPageFetch(sniffer)
        if !cookiePath.isEmpty {
            sniffer.webView.configuration.userContentController.addScriptMessageHandler(ProbeCookie(), contentWorld: .page, name: "setCookie")
        }
        let broken = cookiePath == "/episode" && !isFallback ? "<source src='broken.m3u8'>" : ""
        let media = try await find(in: """
            <video preload="none" src="preview.mp4">\(broken)<track kind="captions" src="preview.vtt" srclang="en"></video>
            <script>
            const video = Uint8Array.from(atob('\(episode.base64EncodedString())'), c => c.charCodeAt(0));
            const previewProbe = new Promise(resolve => { window.previewProbed = resolve; });
            window.checks = 0;
            window.respond = async (url, options) => {
                if (options?.headers.Range === 'bytes=0-15' && new URL(url).pathname === '/episode') window.checks++;
                if (options && !options.headers.Range) window.savedPayload = new URL(url).pathname;
                if (url.endsWith('preview.mp4')) {
                    window.previewProbed();
                    return new Response(video);
                }
                if (url.endsWith('broken.m3u8')) return new Response(null, { status: 404 });
                if (url.endsWith('preview.ts')) {
                    await window.webkit.messageHandlers.setCookie.postMessage('/episode');
                    if (\(isFallback)) {
                        const player = document.querySelector('video');
                        player.insertAdjacentHTML('beforeend', '<source src="preview.mp4"><source src="episode">');
                        player.src = 'primary.m3u8';
                        window.__yoinkScan();
                    }
                }
                if (url.endsWith('primary.m3u8')) return new Response('#EXTM3U\\n#EXTINF:1,\\n#EXT-X-BYTERANGE:16@0\\nprimary.ts\\n#EXT-X-ENDLIST');
                if (url.endsWith('primary.ts')) {
                    if (options.headers.Range !== 'bytes=0-1') return new Response(null, { status: 416 });
                    return new Response(new Uint8Array(2), { status: 206, headers: { 'Content-Range': 'bytes 0-1/16' } });
                }
                if (url.endsWith('.ts')) return new Response(video);
                if (url === '\(address)') {
                    await previewProbe;
                    if (\(cookiePath == "/preview.mp4")) {
                        window.previewCookie ??= window.webkit.messageHandlers.setCookie.postMessage('/preview.mp4');
                        await window.previewCookie;
                    }
                    await new Promise(resolve => setTimeout(resolve, 450));
                }
                const segment = \(cookiePath == "/episode") && window.checks === 1 ? 'preview.ts' : 'episode.ts';
                return new Response(`#EXTM3U\\n#EXTINF:1,\\n${segment}\\n#EXT-X-ENDLIST`, {
                    headers: { 'Content-Type': 'application/vnd.apple.mpegurl' }
                });
            };
            document.querySelector('video').play = async function () {
                if (this.src.endsWith('preview.mp4')) void fetch('\(address)');
            };
            </script>
            """, using: sniffer)

        if isFallback {
            try #require(media.url.path == "/primary.m3u8")
            let checks = try await sniffer.webView.evaluateJavaScript("window.checks")
            #expect(checks as? Int == 1)
        } else {
            #expect(media.url.path == "/episode")
            #expect(media.hlsSelection?.video.segments.first?.url.path == "/episode.ts")
            #expect(media.subtitles.isEmpty)
        }
        try await verifySavedVideo(media)
        let checks = try await sniffer.webView.evaluateJavaScript("window.checks")
        #expect(checks as? Int == (cookiePath == "/episode" ? 2 : 1))
        let savedPayload = try await sniffer.webView.evaluateJavaScript("window.savedPayload")
        #expect(savedPayload as? String == "/episode.ts")
    }

    enum AccessResponse: CaseIterable {
        case delayedHeaders, delayedBody, stuck
    }

    @Test(arguments: AccessResponse.allCases)
    func finishedHLSPreviewWaitsForPendingAccessButNotForever(access: AccessResponse) async throws {
        let episode = try await videoFixture()
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        try interceptPageFetch(sniffer)
        let media = try await find(in: """
            <video preload="none" src="preview.m3u8"></video>
            <script>
            const previewProbe = new Promise(resolve => { window.previewProbed = resolve; });
            const video = document.querySelector('video');
            video.play = async () => {
                if (video.src.endsWith('preview.m3u8')) {
                    void fetch('/access').then(r => r.json()).then(({ source }) => { video.src = source; });
                }
            };
            window.respond = async (url, options) => {
                if (url === '/access') {
                    if (\(access == .stuck)) return new Promise(() => {});
                    const grant = previewProbe.then(() => new Promise(resolve => setTimeout(resolve, 450)));
                    if (\(access == .delayedHeaders)) await grant;
                    return new Response(new ReadableStream({
                        async start(controller) {
                            await grant;
                            controller.enqueue(new TextEncoder().encode('{"source":"episode.m3u8"}'));
                            controller.close();
                        }
                    }), { headers: { 'Content-Type': 'application/json' } });
                }
                if (url.endsWith('.m3u8')) {
                    const segment = url.endsWith('preview.m3u8') ? 'preview.ts' : 'episode.ts';
                    return new Response(`#EXTM3U\\n#EXTINF:1,\\n${segment}\\n#EXT-X-ENDLIST`);
                }
                if (url.endsWith('preview.ts')) window.previewProbed();
                if (!options.headers.Range) window.savedPayload = new URL(url).pathname;
                return new Response(Uint8Array.from(atob('\(episode.base64EncodedString())'), c => c.charCodeAt(0)));
            };
            </script>
            """, using: sniffer, timeout: .seconds(9))

        let expected = access == .stuck ? "/preview.ts" : "/episode.ts"
        #expect(media.hlsSelection?.video.segments.first?.url.path == expected)
        try await verifySavedVideo(media)
        let savedPayload = try await sniffer.webView.evaluateJavaScript("window.savedPayload")
        #expect(savedPayload as? String == expected)
    }

    @Test func concurrentHLSReportAndCookieDuringTheDASHCheckKeepTheEpisodeOverThePreview() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        sniffer.webView.configuration.userContentController.addScriptMessageHandler(ProbeCookie(), contentWorld: .page, name: "setCookie")
        var isFirstRequest = true
        let media = try await findOnLoopback("""
            <video preload="none" src="episode.mpd"><source src="preview.mp4"></video>
            """, using: sniffer) { path in
            guard path == "/episode.mpd" else { return ("200 OK", "sample") }
            if isFirstRequest {
                isFirstRequest = false
                _ = try await sniffer.webView.callAsyncJavaScript("""
                    await (await fetch('/episode.mpd')).text();
                    await window.webkit.messageHandlers.setCookie.postMessage('/episode.mpd');
                    """, contentWorld: .page)
                return ("403 Forbidden", "")
            }
            return ("200 OK\r\nContent-Type: application/vnd.apple.mpegurl", "#EXTM3U\n#EXTINF:1,\nepisode.ts\n#EXT-X-ENDLIST")
        }

        #expect(media.url.path == "/episode.mpd")
        #expect(media.headers["Cookie"]?.contains("access=") == true)
        #expect(media.hlsSelection?.video.segments.first?.url.path == "/episode.ts")
    }

    @Test func delayedHLSReportOverridesTheFailedDASHHintAtTheSameAddress() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        sniffer.webView.configuration.userContentController.addScriptMessageHandler(ProbeCookie(), contentWorld: .page, name: "setCookie")
        let media = try await find(in: """
            <video preload="none" src="preview.mp4"></video>
            <script>
            const previewProbe = new Promise(resolve => { window.previewProbed = resolve; });
            document.querySelector('video').play = async () => {
                const request = new XMLHttpRequest();
                request.open('GET', '/episode.mpd');
                await previewProbe;
                await new Promise(resolve => setTimeout(resolve, 450));
                request.getResponseHeader = () => 'application/vnd.apple.mpegurl';
                request.dispatchEvent(new Event('load'));
            };
            let isAuthorized = false;
            window.fetch = async (url, options) => {
                if (url.endsWith('preview.mp4')) window.previewProbed();
                if (url.endsWith('preview.ts')) {
                    await window.webkit.messageHandlers.setCookie.postMessage('/episode.mpd');
                    isAuthorized = true;
                }
                if (url.endsWith('episode.mpd')) {
                    if (isAuthorized) window.firstEpisodeRange ??= options.headers.Range ?? 'unbounded';
                    const segment = isAuthorized ? 'episode.ts' : 'preview.ts';
                    return new Response(`#EXTM3U\\n#EXTINF:1,\\n${segment}\\n#EXT-X-ENDLIST`);
                }
                return new Response(new Uint8Array(16));
            };
            </script>
            """, using: sniffer)

        let range = try await sniffer.webView.evaluateJavaScript("window.firstEpisodeRange")
        #expect(range as? String == "bytes=0-15")
        #expect(media.url.path == "/episode.mpd")
        #expect(media.hlsSelection?.video.segments.first?.url.path == "/episode.ts")
    }

    @Test func retiredPlayerWithAFragmentDoesNotLeaveItsNetworkPreviewBehind() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let media = try await find(in: """
            <script>new XMLHttpRequest().open('GET', '/preview.m3u8');</script>
            <video preload="none" src="/preview.m3u8#t=0"><track kind="captions" src="preview.vtt" srclang="en"></video>
            <script>
            window.__yoinkScan();
            window.fetch = async url => {
                if (new URL(url).pathname === '/preview.m3u8') return new Response('#EXTM3U\\n#EXTINF:1,\\npreview.ts\\n#EXT-X-ENDLIST');
                if (url.endsWith('preview.ts')) {
                    document.querySelector('video').outerHTML =
                        '<video preload="none" src="episode.mp4"><track kind="captions" src="episode.vtt" srclang="es"></video>';
                }
                return new Response(new Uint8Array(16));
            };
            </script>
            """, using: sniffer)

        #expect(media.url.path == "/episode.mp4")
        #expect(media.subtitles.map(\.url.lastPathComponent) == ["episode.vtt"])
        #expect(media.alternatives.isEmpty)
    }

    @Test func replacementPlayerAfterHistoryChangeRechecksTheSamePlaylistWithTheNewReferrer() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let page = try #require(URL(string: "http://localhost:9/preview"))
        let fixture = Task {
            _ = sniffer.webView.loadHTMLString("""
                <video preload="none" src="stream.m3u8"></video>
                <script>
                HTMLMediaElement.prototype.play = async () => {};
                window.fetch = async url => {
                    if (url.endsWith('stream.m3u8')) {
                        return new Response(`#EXTM3U\\n#EXTINF:1,\\n${location.pathname}.ts\\n#EXT-X-ENDLIST`);
                    }
                    if (url.endsWith('preview.ts')) {
                        history.replaceState(null, '', '/episode');
                        document.querySelector('video').outerHTML =
                            '<video preload="none" src="stream.m3u8"><track kind="captions" src="episode.vtt" srclang="en"></video>';
                    }
                    return new Response(new Uint8Array(2));
                };
                </script>
                """, baseURL: page)
        }
        defer { fixture.cancel() }
        let media = try await sniffer.find(page)

        #expect(media.headers["Referer"] == "http://localhost:9/episode")
        #expect(media.hlsSelection?.video.segments.first?.url.path == "/episode.ts")
        #expect(media.subtitles.map(\.url.lastPathComponent) == ["episode.vtt"])
    }

    @Test func secondPlayerRevealedDuringASuccessfulPreviewProbeWinsWithItsOwnCaptions() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let media = try await find(in: """
            <video preload="none" src="preview.mp4"><track kind="captions" src="preview.vtt" srclang="en"></video>
            <script>
            window.fetch = async url => {
                if (url.endsWith('preview.mp4')) {
                    document.body.insertAdjacentHTML('beforeend',
                        '<video preload="none" src="episode.m3u8"><track kind="captions" src="episode.vtt" srclang="en"></video>');
                }
                if (url.endsWith('episode.m3u8')) return new Response('#EXTM3U\\n#EXTINF:1,\\nepisode.ts\\n#EXT-X-ENDLIST');
                return new Response(new Uint8Array(16));
            };
            </script>
            """, using: sniffer)

        #expect(media.url.lastPathComponent == "episode.m3u8")
        #expect(media.subtitles.map(\.url.lastPathComponent) == ["episode.vtt"])
        #expect(media.alternatives.isEmpty)
    }

    @Test func pendingSecondPlayerUpgradesASettledPreviewWithItsOwnCaptions() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let media = try await find(in: """
            <video preload="none" src="preview.mp4"><track kind="captions" src="preview.vtt" srclang="en"></video>
            <video preload="none" id="episode"></video>
            <script>
            const previewProbe = new Promise(resolve => { window.previewProbed = resolve; });
            document.querySelector('#episode').play = async function () {
                if (this.src) return;
                await previewProbe;
                await new Promise(resolve => setTimeout(resolve, 450));
                this.src = 'episode.m3u8';
                this.insertAdjacentHTML('beforeend', '<track kind="captions" src="episode.vtt" srclang="es">');
            };
            window.fetch = async url => {
                if (url.endsWith('preview.mp4')) window.previewProbed();
                if (url.endsWith('episode.m3u8')) return new Response('#EXTM3U\\n#EXTINF:1,\\nepisode.ts\\n#EXT-X-ENDLIST');
                return new Response(new Uint8Array(16));
            };
            </script>
            """, using: sniffer)

        #expect(media.url.lastPathComponent == "episode.m3u8")
        #expect(media.subtitles.map(\.url.lastPathComponent) == ["episode.vtt"])
        #expect(media.alternatives.isEmpty)
    }

    enum PlaylistReport: CaseIterable {
        case beforeScan, afterScan, absent
    }

    @Test(arguments: PlaylistReport.allCases)
    func extensionlessPlaylistResolvesAsHLSWithPlayerCaptions(report: PlaylistReport) async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let media = try await find(in: """
            <video preload="none" src="streams/episode"><track kind="captions" src="episode.vtt" srclang="es"></video>
            <script>
            const playlist = '#EXTM3U\\n#EXTINF:1,\\nepisode.ts\\n#EXT-X-ENDLIST';
            window.fetch = async (url, options) => {
                if (url.endsWith('/episode.ts')) return new Response(new Uint8Array(2));
                if (!url.endsWith('/episode')) return new Response(null, { status: 404 });
                if (options.headers.Range === 'bytes=0-15') {
                    return new Response(playlist.slice(0, 16), {
                        status: 206, headers: { 'Content-Range': `bytes 0-15/${playlist.length}` }
                    });
                }
                return new Response(playlist);
            };
            if (\(report != .beforeScan)) window.__yoinkScan();
            if (\(report != .absent)) {
                const request = new XMLHttpRequest();
                request.open('GET', 'streams/episode');
                Object.defineProperty(request, 'responseText', { value: playlist });
                request.dispatchEvent(new Event('load'));
            }
            </script>
            """, using: sniffer)

        #expect(media.kind == .hls)
        #expect(media.hlsSelection?.video.segments.first?.url.path == "/streams/episode.ts")
        #expect(media.subtitles.map(\.url.lastPathComponent) == ["episode.vtt"])
        #expect(media.subtitles.map(\.language) == ["es"])
    }

    @Test(arguments: [false, true])
    func unownedPlaylistReplacesThePreviewWhenThePlayerSwitchesToABlob(isPreviewPlayable: Bool) async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let media = try await find(in: """
            <video preload="none" src="preview.mp4"><track kind="captions" src="preview.vtt" srclang="en"></video>
            <script>
            window.fetch = async url => {
                if (url.endsWith('preview.mp4')) {
                    document.querySelector('video').src = URL.createObjectURL(new Blob());
                    new XMLHttpRequest().open('GET', 'http://localhost:9/episode.m3u8');
                    if (!\(isPreviewPlayable)) return new Response(null, { status: 403 });
                }
                if (url.endsWith('episode.m3u8')) return new Response('#EXTM3U\\n#EXTINF:1,\\nepisode.ts\\n#EXT-X-ENDLIST');
                return new Response(new Uint8Array(16));
            };
            </script>
            """, using: sniffer)

        #expect(media.url.lastPathComponent == "episode.m3u8")
        #expect(media.subtitles.isEmpty)
        #expect(media.alternatives.isEmpty)
    }

    @Test func freshRequestForTheFormerPlayerURLSurvivesABlobSwitchWithoutItsOldCaptions() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let media = try await find(in: """
            <video preload="none" src="stream.m3u8"><track kind="captions" src="preview.vtt" srclang="en"></video>
            <script>
            const video = document.querySelector('video');
            const stream = video.src;
            window.fetch = async url => {
                if (url !== stream) return new Response(new Uint8Array(2));
                if (video.src === stream) {
                    video.src = URL.createObjectURL(new Blob());
                    window.__yoinkScan();
                    new XMLHttpRequest().open('GET', stream);
                    return new Response(null, { status: 403 });
                }
                return new Response('#EXTM3U\\n#EXTINF:1,\\nepisode.ts\\n#EXT-X-ENDLIST');
            };
            window.__yoinkScan();
            new XMLHttpRequest().open('GET', stream);
            </script>
            """, using: sniffer)

        #expect(media.url.lastPathComponent == "stream.m3u8")
        #expect(media.subtitles.isEmpty)
        #expect(media.alternatives.isEmpty)
    }

    @Test(arguments: [false, true])
    func initiallyUnownedPlaylistGetsCaptionsWhenPlaybackAssignsItToTheEmptyPlayer(isGrantRequired: Bool) async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        sniffer.webView.configuration.userContentController.addScriptMessageHandler(ProbeCookie(), contentWorld: .page, name: "setCookie")
        let media = try await find(in: """
            <video preload="none"></video>
            <script>
            const player = document.querySelector('video');
            const assign = () => {
                player.src = 'episode.m3u8';
                player.insertAdjacentHTML('beforeend', '<track kind="captions" src="episode.vtt" srclang="es">');
            };
            player.play = async () => {
                if (player.src) return;
                new XMLHttpRequest().open('GET', 'http://localhost:9/episode.m3u8');
                if (\(isGrantRequired)) return;
                await new Promise(resolve => setTimeout(resolve, 450));
                assign();
            };
            window.checks = 0;
            window.fetch = async url => {
                if (url.endsWith('episode.m3u8')) {
                    if (++window.checks === 1 && \(isGrantRequired)) {
                        await window.webkit.messageHandlers.setCookie.postMessage('/episode.m3u8');
                        return new Response(null, { status: 403 });
                    }
                    return new Response('#EXTM3U\\n#EXTINF:1,\\nepisode.ts\\n#EXT-X-ENDLIST');
                }
                if (\(isGrantRequired) && url.endsWith('episode.ts')) assign();
                return new Response(new Uint8Array(16));
            };
            </script>
            """, using: sniffer)

        let checks = try await sniffer.webView.evaluateJavaScript("window.checks")
        #expect(checks as? Int == (isGrantRequired ? 2 : 1))
        #expect(media.url.lastPathComponent == "episode.m3u8")
        #expect(media.hlsSelection?.video.segments.first?.url.path == "/episode.ts")
        #expect(media.subtitles.map(\.url.lastPathComponent) == ["episode.vtt"])
        #expect(media.subtitles.map(\.language) == ["es"])
    }

    @Test(arguments: [false, true])
    func playerAdoptionRetriesAFailedIndependentPlaylistOnlyOnce(isAccessChangedAgain: Bool) async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        sniffer.webView.configuration.userContentController.addScriptMessageHandler(ProbeCookie(), contentWorld: .page, name: "setCookie")
        let media = try await find(in: """
            <video preload="none"></video>
            <script>
            const player = document.querySelector('video');
            player.play = async () => {
                if (!player.src) new XMLHttpRequest().open('GET', '/episode.m3u8');
            };
            window.checks = 0;
            window.fetch = async url => {
                if (!url.endsWith('episode.m3u8')) return new Response(new Uint8Array(16));
                if (++window.checks === 1) {
                    player.src = 'episode.m3u8';
                    player.insertAdjacentHTML('beforeend', '<source src="backup.mp4">');
                    window.__yoinkScan();
                    return new Response(null, { status: 403 });
                }
                if (\(isAccessChangedAgain)) await window.webkit.messageHandlers.setCookie.postMessage('/episode.m3u8');
                return new Response('#EXTM3U\\n#EXTINF:1,\\nepisode.ts\\n#EXT-X-ENDLIST');
            };
            </script>
            """, using: sniffer)

        let checks = try await sniffer.webView.evaluateJavaScript("window.checks")
        #expect(checks as? Int == 2)
        #expect(media.url.path == (isAccessChangedAgain ? "/backup.mp4" : "/episode.m3u8"))
    }

    @Test func earlyPreviewProbeKeepsTheEpisodeAndCaptionsAfterAParserBlockingScript() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        var isPreviewProbed = false
        let media = try await findOnLoopback("""
            <video preload="none" src="preview.mp4">
                <script src="player.js"></script>
                <track kind="captions" src="episode.vtt" srclang="en">
            </video>
            """, using: sniffer) { path in
            if path == "/preview.mp4" { isPreviewProbed = true }
            if path == "/player.js" {
                let deadline = ContinuousClock.now + .seconds(5)
                while !isPreviewProbed {
                    try #require(ContinuousClock.now < deadline)
                    try await Task.sleep(for: .milliseconds(25))
                }
                try await Task.sleep(for: .milliseconds(1500))
                return ("200 OK\r\nContent-Type: text/javascript", "document.querySelector('video').src = 'episode.m3u8';")
            }
            if path == "/episode.m3u8" { return ("200 OK", "#EXTM3U\n#EXTINF:1,\nepisode.ts\n#EXT-X-ENDLIST") }
            return ("200 OK", "sample")
        }

        #expect(media.url.path == "/episode.m3u8")
        #expect(media.subtitles.map(\.url.path) == ["/episode.vtt"])
    }

    @Test func earlyPlaylistProbeWaitsForTheFirstVideoScanToCollectCaptions() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let controller = sniffer.webView.configuration.userContentController
        let script = try #require(controller.userScripts.first)
        try #require(script.source.contains("window.__yoinkScan"))
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(source: """
            ((setInterval) => {
                \(script.source)
            })(observe => { window.firstScan = observe; });
            """, injectionTime: script.injectionTime, forMainFrameOnly: script.isForMainFrameOnly))
        let media = try await find(in: """
            <body>
            <script>
            window.addEventListener('DOMContentLoaded', event => event.stopImmediatePropagation(), { capture: true, once: true });
            new XMLHttpRequest().open('GET', 'http://localhost:9/main.m3u8');
            window.fetch = async url => {
                if (url.endsWith('main.m3u8')) return new Response('#EXTM3U\\n#EXTINF:1,\\nmain.ts\\n#EXT-X-ENDLIST');
                if (url.endsWith('main.ts')) {
                    setTimeout(() => {
                        if (document.querySelector('video')) return;
                        document.body.insertAdjacentHTML('beforeend',
                            '<video preload="none" src="main.m3u8"><track kind="captions" src="main.vtt" srclang="en"></video>');
                        window.firstScan();
                    }, 100);
                }
                return new Response(new Uint8Array(16));
            };
            </script>
            """, using: sniffer)

        #expect(media.url.lastPathComponent == "main.m3u8")
        #expect(media.subtitles.map(\.url.lastPathComponent) == ["main.vtt"])
    }

    @Test func currentSrcWinsOverTheFirstSameRankSourceDeclaration() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let media = try await find(in: """
            <video preload="none"><source src="first.mp4"><source src="active.mp4"></video>
            <script>
            const video = document.querySelector('video');
            Object.defineProperty(video, 'currentSrc', { value: video.querySelectorAll('source')[1].src });
            window.fetch = async () => new Response(new Uint8Array(16));
            </script>
            """, using: sniffer)

        #expect(media.url.lastPathComponent == "active.mp4")
        #expect(media.alternatives.map(\.url.lastPathComponent) == ["first.mp4"])
    }

    @Test func failedUnownedPlaylistDoesNotDiscardAnAlreadyObservedVideo() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let media = try await find(in: """
            <video preload="none" src="movie.mp4"><track kind="captions" src="movie.vtt" srclang="en"></video>
            <script>
            document.querySelector('video').play = async () => {
                new XMLHttpRequest().open('GET', 'http://localhost:9/missing.m3u8');
            };
            window.requests = [];
            window.fetch = async url => {
                window.requests.push(new URL(url).pathname);
                return url.endsWith('.m3u8') ? new Response(null, { status: 404 }) : new Response(new Uint8Array(16));
            };
            </script>
            """, using: sniffer)

        let requests = try await sniffer.webView.evaluateJavaScript("window.requests")
        #expect(requests as? [String] == ["/missing.m3u8", "/movie.mp4"])
        #expect(media.url.lastPathComponent == "movie.mp4")
        #expect(media.subtitles.map(\.url.lastPathComponent) == ["movie.vtt"])
    }

    @Test func failedUpgradeInAnotherDocumentKeepsTheWorkingIndependentPlaylist() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let media = try await find(in: """
            <iframe srcdoc="<body></body>"></iframe>
            <script>
            window.addEventListener('load', () => {
                const child = document.querySelector('iframe').contentWindow;
                child.fetch = async url => {
                    if (url.endsWith('episode.m3u8')) return new Response('#EXTM3U\\n#EXTINF:1,\\nepisode.ts\\n#EXT-X-ENDLIST');
                    document.body.insertAdjacentHTML('beforeend',
                        '<video preload="none" src="missing.m3u8"><track kind="captions" src="missing.vtt" srclang="en"></video>');
                    window.__yoinkScan();
                    return new Response(new Uint8Array(2));
                };
                new child.XMLHttpRequest().open('GET', 'http://localhost:9/episode.m3u8');
            });
            window.fetch = async url => {
                if (url.endsWith('missing.m3u8')) window.isUpgradeProbed = true;
                return new Response(null, { status: 404 });
            };
            </script>
            """, using: sniffer)

        let isUpgradeProbed = try await sniffer.webView.evaluateJavaScript("window.isUpgradeProbed")
        #expect(isUpgradeProbed as? Bool == true)
        #expect(media.url.lastPathComponent == "episode.m3u8")
        #expect(media.hlsSelection?.video.segments.first?.url.path == "/episode.ts")
        #expect(media.subtitles.isEmpty)
        #expect(media.alternatives.isEmpty)
    }

    @Test func failedNetworkPlaylistKeepsItsUnownedReplacementWithoutBorrowingCaptions() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let media = try await find(in: """
            <video><track kind="captions" src="unrelated.vtt" srclang="en"></video>
            <script>
            new XMLHttpRequest().open('GET', 'http://localhost:9/missing.m3u8');
            window.fetch = async url => {
                if (url.endsWith('missing.m3u8')) {
                    new XMLHttpRequest().open('GET', 'http://localhost:9/replacement.m3u8');
                    return new Response(null, { status: 404 });
                }
                if (url.endsWith('replacement.m3u8')) return new Response('#EXTM3U\\n#EXTINF:1,\\nmain.ts\\n#EXT-X-ENDLIST');
                return new Response(new Uint8Array(16));
            };
            </script>
            """, using: sniffer)

        #expect(media.url.lastPathComponent == "replacement.m3u8")
        #expect(media.subtitles.isEmpty)
        #expect(media.alternatives.isEmpty)
    }

    @Test func successfulPreviewProbeDoesNotHideTheReplacementVideoSrc() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let media = try await find(in: """
            <video preload="none" src="preview.mp4"><track kind="captions" src="preview.vtt" srclang="en"></video>
            <script>
            window.requests = [];
            window.fetch = async url => {
                window.requests.push(new URL(url).pathname);
                if (url.endsWith('preview.mp4')) {
                    const video = document.querySelector('video');
                    video.src = 'main.mp4';
                    video.innerHTML = '<track kind="captions" src="main.vtt" srclang="en">';
                }
                return new Response(new Uint8Array(16));
            };
            </script>
            """, using: sniffer)

        let requests = try await sniffer.webView.evaluateJavaScript("window.requests")
        #expect(requests as? [String] == ["/preview.mp4", "/main.mp4"])
        #expect(media.url.lastPathComponent == "main.mp4")
        #expect(media.subtitles.map(\.url.lastPathComponent) == ["main.vtt"])
        #expect(media.alternatives.isEmpty)
    }

    @Test(arguments: [false, true])
    func failedHLSPayloadPrefersBackupHLSOverTheDeclaredSibling(isBackupAvailable: Bool) async throws {
        let video = try await videoFixture()
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let media = try await find(in: """
            <video preload="none" src="working.mkv"></video>
            <script>
            const video = Uint8Array.from(atob('\(video.base64EncodedString())'), c => c.charCodeAt(0));
            window.fetch = async (url, options) => {
                if (url.endsWith('working.mkv')) {
                    if (!options.headers.Range) window.savedPayload = 'working.mkv';
                    const player = document.querySelector('video');
                    player.src = 'main.m3u8';
                    player.insertAdjacentHTML('beforeend', '<source src="working.mkv">');
                    if (\(isBackupAvailable)) player.insertAdjacentHTML('beforeend', '<source src="backup.m3u8">');
                    return new Response(video);
                }
                if (url.endsWith('backup.m3u8')) return new Response('#EXTM3U\\n#EXTINF:1,\\nbackup.ts\\n#EXT-X-ENDLIST');
                if (url.endsWith('backup.ts')) {
                    if (!options.headers.Range) window.savedPayload = 'backup.ts';
                    return new Response(video);
                }
                if (url.endsWith('main.m3u8')) return new Response('#EXTM3U\\n#EXTINF:1,\\n#EXT-X-BYTERANGE:16@0\\nmain.ts\\n#EXT-X-ENDLIST');
                if (options.headers.Range === 'bytes=0-1') {
                    return new Response(new Uint8Array(2), { status: 206, headers: { 'Content-Range': 'bytes 0-1/16' } });
                }
                window.isPayloadRequested = true;
                return new Response(null, { status: 416 });
            };
            </script>
            """, using: sniffer)
        try #require(media.url.lastPathComponent == "main.m3u8")
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("yoink-upgrade-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: output) }
        _ = try await Downloader.save(media, to: output, subtitleChoice: .init(languages: []), onAcquired: {}, onSubtitles: { _, _ in }, onProgress: { _ in })

        let isPayloadRequested = try await sniffer.webView.evaluateJavaScript("window.isPayloadRequested === true")
        #expect(isPayloadRequested as? Bool == true)
        let savedPayload = try await sniffer.webView.evaluateJavaScript("window.savedPayload")
        #expect(savedPayload as? String == (isBackupAvailable ? "backup.ts" : "working.mkv"))
        let inventory = try await MediaInventory.read(output)
        #expect(inventory.streams.contains { $0.codec_type == "video" })
    }

    enum ServerChange: CaseIterable {
        case unchanged, fragment, replacementVideo
    }

    @Test(arguments: ServerChange.allCases)
    func unchangedFailedSourceDoesNotSkipTheDelayedReplacementOnServerTwo(change: ServerChange) async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let media = try await find(in: """
            <video preload="none" src="missing.mp4"></video>
            <button>Server 1</button><button id="second">Server 2</button><button id="third">Server 3</button>
            <script>
            window.clicks = [];
            document.querySelector('#second').onclick = () => {
                window.clicks.push(2);
                if (\(change == .fragment)) location.hash = 'server-2';
                if (\(change == .replacementVideo)) {
                    const video = document.querySelector('video');
                    video.replaceWith(video.cloneNode(true));
                }
                setTimeout(() => { document.querySelector('video').src = 'second.mp4'; }, 450);
            };
            document.querySelector('#third').onclick = () => {
                window.clicks.push(3);
                document.querySelector('video').src = 'third.mp4';
            };
            window.fetch = async url => url.endsWith('missing.mp4')
                ? new Response(null, { status: 404 }) : new Response(new Uint8Array(16));
            </script>
            """, using: sniffer)

        let clicks = try await sniffer.webView.evaluateJavaScript("window.clicks")
        #expect(clicks as? [Int] == [2])
        #expect(media.url.lastPathComponent == "second.mp4")
    }

    @Test func failedProbeRetriesTheUnchangedSourceAfterPlaybackSetsItsCookie() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let path = "/\(UUID().uuidString)"
        let media = try await discoverAfterCookie(sniffer, path: path, source: "\(path)/locked.mp4", response: """
            window.probes++;
            return window.isAuthorized ? new Response(new Uint8Array(16)) : new Response(null, { status: 403 });
            """)
        let probes = try await sniffer.webView.evaluateJavaScript("window.probes")
        #expect(probes as? Int == 2)
        #expect(media.url.path == "\(path)/locked.mp4")
        #expect(media.headers["Cookie"]?.contains("access=granted") == true)
    }

    @Test func playbackCookieInvalidatesTheSuccessfulPreviewSizeAtTheSameURL() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let path = "/\(UUID().uuidString)"
        let media = try await discoverAfterCookie(sniffer, path: path, source: "\(path)/movie.mp4", response: """
            window.probes++;
            const size = window.isAuthorized ? 131072 : 65536;
            return new Response(new Uint8Array(16), { status: 206, headers: { 'Content-Range': `bytes 0-15/${size}` } });
            """)
        #expect(media.headers["Cookie"]?.contains("access=granted") == true)
        let track = try await Downloader.fileTrack(media)
        #expect(track.segments.first?.byteRange == 0..<131_072)
    }

    @Test(arguments: [false, true])
    func playbackCookieReclassifiesAnExtensionlessHLSPreviewAsAnMP4Episode(isBrowserReported: Bool) async throws {
        let episode = try await MediaCommand.run(Downloader.ffmpegURL, [
            "-v", "error", "-f", "lavfi", "-i", "color=s=160x90:d=1", "-c:v", "mpeg4", "-movflags", "+frag_keyframe+empty_moov", "-f", "mp4", "-"
        ])
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let path = "/\(UUID().uuidString)"
        let media = try await discoverAfterCookie(sniffer, path: path, source: "\(path)/stream", isBrowserReported: isBrowserReported, response: """
            if (url.endsWith('preview.ts')) {
                window.probes++;
                return new Response(new Uint8Array(2));
            }
            if (!window.isAuthorized) return new Response('#EXTM3U\\n#EXTINF:1,\\npreview.ts\\n#EXT-X-ENDLIST');
            window.firstEpisodeRange ??= options.headers.Range ?? 'unbounded';
            return new Response(Uint8Array.from(atob('\(episode.base64EncodedString())'), c => c.charCodeAt(0)));
            """)

        let range = try await sniffer.webView.evaluateJavaScript("window.firstEpisodeRange")
        #expect(range as? String == "bytes=0-15")
        #expect(media.kind == .file)
        #expect(media.hlsSelection == nil)
        try await verifySavedVideo(media)
    }

    @Test(arguments: ["/private/", "/middle/"])
    func cookieScopedToARedirectHopInvalidatesTheFinishedPublicPreview(cookiePath: String) async throws {
        let episode = try await videoFixture()
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let media = try await discoverAfterCookie(sniffer, path: cookiePath, source: "/start.m3u8", response: """
            if (url.endsWith('/start.m3u8')) {
                const segment = window.isAuthorized ? '/episode.ts' : '/preview.ts';
                const response = new Response(`#EXTM3U\\n#EXTINF:1,\\n${segment}\\n#EXT-X-ENDLIST`);
                Object.defineProperties(response, {
                    url: { value: new URL('/private/episode.m3u8', url).href }, redirected: { value: true }
                });
                return response;
            }
            if (url.endsWith('/preview.ts')) {
                window.probes++;
                return new Response(new Uint8Array(2));
            }
            if (url.endsWith('/episode.ts')) return new Response(Uint8Array.from(atob('\(episode.base64EncodedString())'), c => c.charCodeAt(0)));
            return new Response(null, { status: 404 });
            """)

        #expect(media.headers["Cookie"]?.contains("access=granted") != true)
        #expect(media.hlsSelection?.video.segments.first?.url.path == "/episode.ts")
        try await verifySavedVideo(media)
    }

    @Test func playbackCookieSwitchesFromTheDirectPreviewToTheBrowserOnlyEpisodeAtTheSameURL() async throws {
        let episode = try await videoFixture()
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        try #require(URLProtocol.registerClass(DirectPreviewProtocol.self))
        defer {
            URLProtocol.unregisterClass(DirectPreviewProtocol.self)
            DirectPreviewProtocol.lock.withLock { DirectPreviewProtocol.statuses = [] }
        }
        let path = "/\(UUID().uuidString)"
        let source = "\(path)/direct-preview.mkv"
        let media = try await discoverAfterCookie(sniffer, path: path, source: source, response: """
            if (!window.isAuthorized || new URL(url).pathname !== '\(source)') return new Response(null, { status: 403 });
            return new Response(Uint8Array.from(atob('\(episode.base64EncodedString())'), c => c.charCodeAt(0)));
            """, isDirectPreviewServed: {
                DirectPreviewProtocol.lock.withLock { DirectPreviewProtocol.statuses.contains(200) }
            })
        let statuses = DirectPreviewProtocol.lock.withLock { DirectPreviewProtocol.statuses }
        #expect(statuses.contains(403))
        #expect(media.url.path == source)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("yoink-access-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: output) }
        _ = try await Downloader.save(media, to: output, subtitleChoice: .init(languages: []), onAcquired: {}, onSubtitles: { _, _ in }, onProgress: { _ in })
        let inventory = try await MediaInventory.read(output)
        #expect(inventory.streams.contains { $0.codec_type == "video" })
    }

    @Test func unrelatedCookieChangesOnEveryRequestDoNotRepeatTheFinishedPlaylistProbe() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        sniffer.webView.configuration.userContentController.addScriptMessageHandler(ProbeCookie(), contentWorld: .page, name: "setCookie")
        let media = try await find(in: """
            <video preload="none" src="episode.m3u8"></video>
            <script>
            window.requests = [];
            window.fetch = async url => {
                window.requests.push(new URL(url).pathname);
                await window.webkit.messageHandlers.setCookie.postMessage('/unrelated');
                if (url.endsWith('.m3u8')) return new Response('#EXTM3U\\n#EXTINF:1,\\nepisode.ts\\n#EXT-X-ENDLIST');
                return new Response(new Uint8Array(2));
            };
            </script>
            """, using: sniffer)

        let requests = try await sniffer.webView.evaluateJavaScript("window.requests")
        #expect(requests as? [String] == ["/episode.m3u8", "/episode.ts"])
        #expect(media.hlsSelection?.video.segments.first?.url.path == "/episode.ts")
    }

    enum SiteCookie: CaseIterable {
        case rotatingDenied, rotatingPreview, stableOnRetry
    }

    @Test(arguments: SiteCookie.allCases, [false, true])
    func siteCookieChangesAllowOnlyOneFreshPlaylistCheck(cookie: SiteCookie, isPageVisible: Bool) async throws {
        let episode = try await videoFixture()
        let sniffer = Sniffer(dataStore: .nonPersistent(), pageVisibility: { isPageVisible })
        defer { sniffer.reset() }
        #expect(sniffer.isPageVisible == isPageVisible)
        sniffer.webView.configuration.userContentController.addScriptMessageHandler(ProbeCookie(), contentWorld: .page, name: "setCookie")
        let media = try await find(in: """
            <video preload="none"><source src="stream.m3u8"><source src="backup.mkv"></video>
            <script>
            const episode = Uint8Array.from(atob('\(episode.base64EncodedString())'), c => c.charCodeAt(0));
            window.checks = 0;
            window.fetch = async url => {
                if (url.endsWith('backup.mkv') || url.endsWith('episode.ts')) return new Response(episode);
                const isPlaylist = url.endsWith('stream.m3u8');
                if (isPlaylist) window.checks++;
                const isAuthorized = \(cookie == .stableOnRetry) && window.checks > 1;
                if (!isAuthorized && window.checks <= 3) await window.webkit.messageHandlers.setCookie.postMessage('/');
                if (\(cookie == .rotatingDenied)) return new Response(null, { status: 403 });
                if (!isPlaylist) return new Response(new Uint8Array(2));
                const segment = isAuthorized ? 'episode.ts' : 'preview.ts';
                return new Response(`#EXTM3U\\n#EXTINF:1,\\n${segment}\\n#EXT-X-ENDLIST`);
            };
            </script>
            """, using: sniffer, timeout: .seconds(9))

        let checks = try await sniffer.webView.evaluateJavaScript("window.checks")
        #expect(checks as? Int == 2)
        if cookie == .stableOnRetry {
            #expect(media.hlsSelection?.video.segments.first?.url.path == "/episode.ts")
        } else {
            #expect(media.url.path == "/backup.mkv")
        }
        try await verifySavedVideo(media)
    }

    @Test func exhaustedPlaylistRecoversWhenOnlyTheSegmentCookieChanges() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        sniffer.webView.configuration.userContentController.addScriptMessageHandler(ProbeCookie(), contentWorld: .page, name: "setCookie")
        let media = try await find(in: """
            <video preload="none" src="public.m3u8"></video>
            <span id="server">Server 1</span>
            <script>
            Object.defineProperty(document.querySelector('#server'), 'textContent', { get() {
                window.signIn ??= window.webkit.messageHandlers.setCookie.postMessage('/locked');
                return 'Server 1';
            }});
            window.probes = 0;
            window.fetch = async url => {
                if (url.endsWith('.m3u8')) return new Response('#EXTM3U\\n#EXTINF:1,\\n/locked/episode.ts\\n#EXT-X-ENDLIST');
                window.probes++;
                if (!window.signIn) return new Response(null, { status: 403 });
                await window.signIn;
                return new Response(new Uint8Array(2));
            };
            </script>
            """, using: sniffer)

        let probes = try await sniffer.webView.evaluateJavaScript("window.probes")
        #expect(probes as? Int == 2)
        let segment = try #require(media.hlsSelection?.video.segments.first?.url)
        #expect(media.headers["Cookie"]?.contains("access=") != true)
        #expect(media.requestHeaders(for: segment)["Cookie"]?.contains("access=") == true)
    }

    @Test func failedHLSProbeRetriesWhenOnlyTheSegmentGetsThePlaybackCookie() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let path = "/\(UUID().uuidString)"
        let media = try await discoverAfterCookie(sniffer, path: path, source: "public.m3u8", response: """
            if (url.endsWith('public.m3u8')) return new Response('#EXTM3U\\n#EXTINF:1,\\n\(path)/main.ts\\n#EXT-X-ENDLIST');
            window.probes++;
            return window.isAuthorized ? new Response(new Uint8Array(2)) : new Response(null, { status: 403 });
            """)
        let probes = try await sniffer.webView.evaluateJavaScript("window.probes")
        #expect(probes as? Int == 2)
        #expect(media.headers["Cookie"]?.contains("access=granted") != true)
        let segment = try #require(URL(string: "\(path)/main.ts", relativeTo: media.url)?.absoluteURL)
        #expect(media.requestHeaders(for: segment)["Cookie"]?.contains("access=granted") == true)
    }

    private func discoverAfterCookie(_ sniffer: Sniffer, path: String, source: String, isBrowserReported: Bool = false, response: String, isDirectPreviewServed: () -> Bool = { false }) async throws -> FoundMedia {
        let store = sniffer.webView.configuration.websiteDataStore.httpCookieStore
        let cookie = try #require(HTTPCookie(properties: [.domain: "localhost", .path: path, .name: "access", .value: "granted"]))
        defer { store.delete(cookie, completionHandler: nil) }
        let discovery = Task {
            try await find(in: """
                <video preload="none" src="\(source)"></video>
                <script>
                window.probes = 0;
                document.querySelector('video').play = () => new Promise(resolve => { window.resumePlayback = resolve; });
                if (\(isBrowserReported)) {
                    window.__yoinkScan();
                    const request = new XMLHttpRequest();
                    request.open('GET', '\(source)');
                    request.responseType = 'arraybuffer';
                    request.getResponseHeader = () => 'application/vnd.apple.mpegurl';
                    Object.defineProperty(request, 'readyState', { value: XMLHttpRequest.HEADERS_RECEIVED, writable: true });
                    request.dispatchEvent(new Event('readystatechange'));
                    window.finishPreview = () => {
                        request.readyState = XMLHttpRequest.DONE;
                        request.dispatchEvent(new Event('load'));
                    };
                }
                window.fetch = async (url, options) => {
                    \(response)
                };
                </script>
                """, using: sniffer, timeout: isBrowserReported ? .seconds(9) : .seconds(20))
        }
        defer { discovery.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while (try? await sniffer.webView.evaluateJavaScript("(window.probes === 1 || \(isDirectPreviewServed())) && typeof window.resumePlayback === 'function'")) as? Bool != true {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(25))
        }
        await store.setCookie(cookie)
        _ = try await sniffer.webView.evaluateJavaScript("window.isAuthorized = true")
        if isBrowserReported {
            try await Task.sleep(for: .milliseconds(650))
            _ = try await sniffer.webView.evaluateJavaScript("window.finishPreview()")
        }
        _ = try await sniffer.webView.evaluateJavaScript("window.resumePlayback()")
        return try await discovery.value
    }

    @Test func cookieSetDuringProbeReachesTheNewCaptionAndSiblingOnly() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let store = sniffer.webView.configuration.websiteDataStore.httpCookieStore
        let path = "/\(UUID().uuidString)"
        let cookie = try #require(HTTPCookie(properties: [.domain: "localhost", .path: path, .name: "access", .value: "granted"]))
        defer { store.delete(cookie, completionHandler: nil) }
        let url = try pageURL("""
            <video preload="none" src="public.mp4"></video>
            <script>
            window.fetch = async () => {
                await new Promise(resolve => { window.resumeProbe = resolve; });
                document.querySelector('video').insertAdjacentHTML('beforeend',
                    '<track kind="captions" src="\(path)/main.vtt" srclang="en"><source src="\(path)/backup.mp4">');
                return new Response(new Uint8Array(16));
            };
            </script>
            """)
        let discovery = Task { try await sniffer.find(url) }
        defer { discovery.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while (try? await sniffer.webView.evaluateJavaScript("typeof window.resumeProbe === 'function'")) as? Bool != true {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(25))
        }
        await store.setCookie(cookie)
        _ = try await sniffer.webView.evaluateJavaScript("window.resumeProbe()")
        let media = try await discovery.value
        let caption = try #require(media.subtitles.first)
        let sibling = try #require(media.alternatives.first)
        #expect(media.headers["Cookie"]?.contains("access=granted") != true)
        #expect(media.requestHeaders(for: caption.url)["Cookie"]?.contains("access=granted") == true)
        #expect(sibling.headers["Cookie"]?.contains("access=granted") == true)
    }

    @Test func alreadyPlayingVideoIsMutedDuringDiscoveryAndPausedWithoutLosingBrowserAccess() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let media = try await find(in: """
            <video preload="none" src="episode.mp4"></video>
            <script>
            const video = document.querySelector('video');
            Object.defineProperties(video, {
                paused: { value: false, writable: true },
                readyState: { value: video.HAVE_ENOUGH_DATA }
            });
            video.pause = () => { video.paused = true; };
            window.fetch = async () => {
                window.isMutedDuringDiscovery ??= video.muted;
                return new Response('browser-only episode');
            };
            </script>
            """, using: sniffer)

        let isMuted = try await sniffer.webView.evaluateJavaScript("window.isMutedDuringDiscovery")
        let isPaused = try await sniffer.webView.evaluateJavaScript("document.querySelector('video').paused")
        #expect(isMuted as? Bool == true)
        #expect(isPaused as? Bool == true)
        let episode = try await Downloader.get(media, media.url)
        #expect(episode.data == Data("browser-only episode".utf8))
    }

    @Test func nativePreloadNonePlaybackRevealsTheSourceOnPlaying() async throws {
        let clip = FileManager.default.temporaryDirectory.appendingPathComponent("yoink-playback-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: clip) }
        _ = try await MediaCommand.run(Downloader.ffmpegURL, [
            "-v", "error", "-f", "lavfi", "-i", "color=s=160x90:d=1", "-c:v", "h264_videotoolbox", "-movflags", "+faststart", clip.path
        ])
        let video = try Data(contentsOf: clip).base64EncodedString()

        _ = NSApplication.shared
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let size = sniffer.webView.frame.size
        let leftEdge = NSScreen.screens.map { $0.frame.minX }.min() ?? 0
        let panel = NSPanel(
            contentRect: NSRect(origin: NSPoint(x: leftEdge - size.width, y: 0), size: size),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        sniffer.attach(to: try #require(panel.contentView))
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }

        let media = try await find(in: """
            <video muted preload="none" src="data:video/mp4;base64,\(video)"></video>
            <script>
            const video = document.querySelector('video');
            window.playbackEvents = [];
            window.addEventListener('error', event => window.playbackEvents.push(event.message));
            for (const name of ['play', 'playing', 'pause', 'error']) {
                video.addEventListener(name, event => window.playbackEvents.push(`${name}:${event.isTrusted}`));
            }
            video.addEventListener('playing', event => {
                if (!event.isTrusted) return;
                video.insertAdjacentHTML('beforeend', '<source src="main.mp4">');
            }, { once: true });
            window.fetch = async () => new Response(new Uint8Array(16));
            </script>
            """, using: sniffer, isNativePlayback: true)

        #expect(media.url.lastPathComponent == "main.mp4")
    }

    @Test func failedProbeKeepsTheVideoSrcReplacementMadeDuringFetch() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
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
        let sniffer = Sniffer(dataStore: .nonPersistent())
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

    @Test func failedProbeDoesNotLetTheLastAudioOnlySiblingSaveAsVideo() async throws {
        let audio = try await audioFixture()
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let media = try await find(in: """
            <video preload="none"><source src="missing.m3u8"><source src="audio.mkv"></video>
            <script>
            const audio = Uint8Array.from(atob('\(audio.base64EncodedString())'), c => c.charCodeAt(0));
            window.fetch = async url => url.endsWith('missing.m3u8') ? new Response(null, { status: 404 }) : new Response(audio);
            </script>
            """, using: sniffer)
        try #require(media.url.lastPathComponent == "audio.mkv")
        try #require(media.alternatives.isEmpty)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("yoink-audio-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: output) }
        do {
            _ = try await Downloader.save(media, to: output, subtitleChoice: .init(languages: []), onAcquired: {}, onSubtitles: { _, _ in }, onProgress: { _ in })
            Issue.record("Saved the audio-only sibling as video")
        } catch YoinkError.noVideo {}
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    @Test func rejectedPayloadAfterSuccessfulProbeSavesThePlayableSibling() async throws {
        let video = try await videoFixture()
        let audio = try await audioFixture()
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let media = try await find(in: """
            <video preload="none"><source src="broken.mkv"><source src="audio.mkv"><source src="working.mkv"></video>
            <script>
            const video = Uint8Array.from(atob('\(video.base64EncodedString())'), c => c.charCodeAt(0));
            const audio = Uint8Array.from(atob('\(audio.base64EncodedString())'), c => c.charCodeAt(0));
            window.payloads = [];
            window.fetch = async (url, options) => {
                if (options.headers.Range !== 'bytes=0-15') window.payloads.push(new URL(url).pathname);
                if (url.endsWith('working.mkv')) return new Response(video);
                if (url.endsWith('audio.mkv')) return new Response(audio);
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

        let payloads = try await sniffer.webView.evaluateJavaScript("window.payloads")
        #expect(payloads as? [String] == ["/broken.mkv", "/audio.mkv", "/working.mkv"])
        let inventory = try await MediaInventory.read(output)
        #expect(inventory.streams.contains { $0.codec_type == "video" })
    }

    @Test func cancellingAnInFlightBrowserProbeReleasesTheStreamBeforeTimeout() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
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
        let sniffer = Sniffer(dataStore: .nonPersistent())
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

    private func verifySavedVideo(_ media: FoundMedia) async throws {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("yoink-episode-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: output) }
        _ = try await Downloader.save(media, to: output, subtitleChoice: .init(languages: []), onAcquired: {}, onSubtitles: { _, _ in }, onProgress: { _ in })
        let inventory = try await MediaInventory.read(output)
        #expect(inventory.streams.contains { $0.codec_type == "video" })
    }

    private func audioFixture() async throws -> Data {
        try await MediaCommand.run(Downloader.ffmpegURL, [
            "-v", "error", "-f", "lavfi", "-i", "anullsrc=r=16000:cl=mono", "-t", "1", "-c:a", "aac", "-f", "matroska", "-"
        ])
    }

    private func videoFixture() async throws -> Data {
        try await MediaCommand.run(Downloader.ffmpegURL, [
            "-v", "error", "-f", "lavfi", "-i", "color=s=160x90:d=1", "-c:v", "mpeg4", "-f", "matroska", "-"
        ])
    }

    private func findOnLoopback(_ html: String, using sniffer: Sniffer, response: @escaping @MainActor (String) async throws -> (String, String)) async throws -> FoundMedia {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
        defer { listener.cancel() }
        let page = "<script>HTMLMediaElement.prototype.play = async () => {};</script>" + html
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 32, maximumLength: 8192) { data, _, _, _ in
                guard let data, let path = String(decoding: data, as: UTF8.self).split(separator: " ").dropFirst().first else { return connection.cancel() }
                Task { @MainActor in
                    do {
                        let (status, body) = if path == "/" { ("200 OK\r\nContent-Type: text/html", page) } else { try await response(String(path)) }
                        let message = "HTTP/1.1 \(status)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                        connection.send(content: Data(message.utf8), completion: .contentProcessed { _ in connection.cancel() })
                    } catch {
                        Issue.record(error)
                        connection.cancel()
                    }
                }
            }
        }
        let port = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: return
                }
            }
            listener.start(queue: .global())
        }
        let url = try #require(URL(string: "http://localhost:\(port)/"))
        return try await sniffer.find(url)
    }

    private func pageURL(_ html: String, isNativePlayback: Bool = false) throws -> URL {
        let page = """
            <!doctype html>
            <base href="http://localhost:9/">
            \(isNativePlayback ? "" : "<script>HTMLMediaElement.prototype.play = async () => {};</script>")
            \(html)
            """
        return try #require(URL(string: "data:text/html;base64,\(Data(page.utf8).base64EncodedString())"))
    }

    private func find(in html: String, using sniffer: Sniffer, isNativePlayback: Bool = false, timeout: Duration = .seconds(20)) async throws -> FoundMedia {
        let url = try pageURL(html, isNativePlayback: isNativePlayback)
        let discovery = Task { try await sniffer.find(url) }
        let watchdog = Task {
            try await Task.sleep(for: timeout)
            if isNativePlayback {
                let state = try? await sniffer.webView.evaluateJavaScript("""
                    JSON.stringify({ events: window.playbackEvents, paused: video.paused, readyState: video.readyState,
                        networkState: video.networkState, error: video.error?.message, width: video.videoWidth })
                    """) as? String
                Issue.record("Native playback timed out: \(state ?? "no video state available")")
            }
            discovery.cancel()
        }
        defer { watchdog.cancel() }
        return try await discovery.value
    }
}

@MainActor
private final class ProbeCookie: NSObject, WKScriptMessageHandlerWithReply {
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        guard let store = message.webView?.configuration.websiteDataStore.httpCookieStore, let path = message.body as? String,
              let cookie = HTTPCookie(properties: [.domain: "localhost", .path: path, .name: "access", .value: UUID().uuidString]) else {
            replyHandler(nil, "Invalid probe cookie")
            return
        }
        store.setCookie(cookie) { replyHandler(nil, nil) }
    }
}

private final class DirectPreviewProtocol: URLProtocol {
    static let lock = NSLock()
    static var statuses: [Int] = []

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "localhost" && request.url?.lastPathComponent == "direct-preview.mkv"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let isSignedIn = request.value(forHTTPHeaderField: "Cookie")?.contains("access=granted") == true
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: isSignedIn ? 403 : 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !isSignedIn { client?.urlProtocol(self, didLoad: Data(repeating: 0x42, count: 16)) }
        client?.urlProtocolDidFinishLoading(self)
        Self.lock.withLock { Self.statuses.append(response.statusCode) }
    }

    override func stopLoading() {}
}
