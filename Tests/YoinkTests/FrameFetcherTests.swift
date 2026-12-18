import Network
import os
import Testing
import WebKit
import XCTest
@testable import Yoink

@MainActor @Test(arguments: [false, true])
func frameFetcherFollowsBrowserOnlySourceRedirectsButStopsBeforeAForeignHop(isHLS: Bool) async throws {
    let sourcePath = isHLS ? "/episode.m3u8" : "/movie.mp4"
    let signedPath = isHLS ? "/signed/part.ts" : "/signed/movie.mp4"
    let dataStore = WKWebsiteDataStore.nonPersistent()
    let requests = OSAllocatedUnfairLock(initialState: [String]())
    let parameters = NWParameters.tcp
    parameters.requiredInterfaceType = .loopback
    let listener = try NWListener(using: parameters, on: .any)
    defer { listener.cancel() }
    listener.newConnectionHandler = { [weak listener] connection in
        guard let port = listener?.port?.rawValue else { return connection.cancel() }
        connection.start(queue: .global())
        connection.receive(minimumIncompleteLength: 32, maximumLength: 8192) { data, _, _, _ in
            guard let data, let path = String(decoding: data, as: UTF8.self).split(separator: " ").dropFirst().first else { return connection.cancel() }
            requests.withLock { $0.append(String(path)) }
            let response: (String, String)
            switch path {
            case "/":
                response = ("200 OK\r\nContent-Type: text/html", """
                    <video preload="none" src="\(sourcePath)"></video>
                    <script>
                    document.querySelector('video').play = async () => {};
                    const send = window.fetch.bind(window);
                    window.fetch = (url, options) => send(url + '?player', options);
                    </script>
                    """)
            case "/episode.m3u8?player": response = ("200 OK", "#EXTM3U\n#EXTINF:1,\n/part.ts\n#EXT-X-ENDLIST")
            case "/movie.mp4?player", "/part.ts?player": response = ("302 Found\r\nLocation: \(signedPath)", "")
            case "/signed/movie.mp4", "/signed/part.ts": response = ("200 OK", "episode")
            case "/stream.m3u8?player": response = ("302 Found\r\nLocation: /step", "")
            case "/step": response = ("302 Found\r\nLocation: http://127.0.0.1:\(port)/foreign", "")
            default: response = ("403 Forbidden", "")
            }
            let message = "HTTP/1.1 \(response.0)\r\nContent-Length: \(response.1.utf8.count)\r\nConnection: close\r\n\r\n\(response.1)"
            Task { @MainActor in
                if path == signedPath, let cookie = HTTPCookie(properties: [
                    .domain: "unrelated.example", .path: "/", .name: "visit", .value: UUID().uuidString
                ]) {
                    await dataStore.httpCookieStore.setCookie(cookie)
                }
                connection.send(content: Data(message.utf8), completion: .contentProcessed { _ in connection.cancel() })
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
    let sniffer = Sniffer(dataStore: dataStore)
    defer { sniffer.reset() }
    let page = try #require(URL(string: "http://localhost:\(port)/"))
    let media = try await sniffer.find(page)
    if isHLS {
        #expect(media.hlsSelection?.video.sampleURL?.path == signedPath)
    } else {
        #expect(media.fileLayout == .whole)
    }
    let fetcher = try #require(media.fetcher)
    let manifest = page.appendingPathComponent("stream.m3u8")
    await #expect(throws: YoinkError.self) {
        _ = try await fetcher.fetchResponse(manifest, requested: nil, timeout: 5, isSourceRequest: true) { _ in }
    }
    let seen = requests.withLock { $0 }
    #expect(seen.contains(sourcePath))
    #expect(media.cookies.contains { $0.name == "visit" })
    #expect(seen.filter { $0 == signedPath }.count == 1)
    #expect(seen.contains("/step"))
    #expect(!seen.contains("/foreign"))
}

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

    func testHiddenContentRangeRequiresBoundedWholeFileProbeAndNeverSuppliesPayloadBytes() async throws {
        let (webView, source) = try await loadFrame("""
            window.requests = [];
            window.fetch = async (url, options) => {
                const range = options.headers.Range;
                window.requests.push(range || 'whole');
                if (range || window.requests.length > 2) return new Response(new Uint8Array(16).fill(60), { status: 206 });
                return new Response(new ReadableStream({
                    start(controller) { controller.enqueue(new Uint8Array(16)); },
                    pull(controller) { controller.error(new Error('Read beyond sample')); },
                    cancel() { window.isCancelled = true; }
                }, { highWaterMark: 0 }));
            };
            """)
        let media = try await Downloader.probe(source)
        XCTAssertEqual(media.fileLayout, .whole)
        let isCancelled = try await webView.evaluateJavaScript("window.isCancelled")
        XCTAssertEqual(isCancelled as? Bool, true)
        do {
            _ = try await Downloader.get(media, media.url)
            XCTFail("Accepted a partial response as a whole file")
        } catch is Downloader.InvalidRange {}
        do {
            _ = try await Downloader.get(media, media.url, range: 0..<16, fileSize: 64)
            XCTFail("Accepted an unverified range")
        } catch is Downloader.InvalidRange {}
        do {
            try await Downloader.probe(source)
            XCTFail("Accepted a partial response to the non-range probe")
        } catch is Downloader.InvalidRange {}
        let requests = try await webView.evaluateJavaScript("window.requests")
        XCTAssertEqual(requests as? [String], ["bytes=0-15", "whole", "whole", "bytes=0-15", "bytes=0-15", "whole"])
    }

    func testHiddenContentRangeAllowsBoundedWholeSegmentProbeButNotHLSByteRanges() async throws {
        let (webView, source) = try await loadFrame("""
            window.requests = [];
            window.fetch = async (url, options) => {
                if (url.endsWith('.m3u8')) {
                    const range = url.endsWith('ranged.m3u8') ? '#EXT-X-BYTERANGE:4@0' : '';
                    return new Response(`#EXTM3U
            #EXTINF:1,
            ${range}
            segment.ts
            #EXTINF:1,
            partial.ts
            #EXT-X-ENDLIST`);
                }
                const range = options.headers.Range;
                window.requests.push(range || 'whole');
                if (range) return new Response(new Uint8Array(range === 'bytes=0-1' ? 2 : 4), { status: 206 });
                if (url.endsWith('partial.ts')) return new Response(new Uint8Array([1, 2]), {
                    status: 206, headers: { 'Content-Range': 'bytes 0-1/4' }
                });
                if (window.isCancelled) return new Response(new Uint8Array([1, 2, 3, 4]));
                return new Response(new ReadableStream({
                    start(controller) { controller.enqueue(new Uint8Array([1, 2])); },
                    pull(controller) { controller.error(new Error('Read beyond sample')); },
                    cancel() { window.isCancelled = true; return new Promise(() => {}); }
                }, { highWaterMark: 0 }));
            };
            """)
        let base = source.url.deletingLastPathComponent()
        let whole = FoundMedia(url: base.appendingPathComponent("whole.m3u8"), kind: .hls, title: "Video", headers: [:], fetcher: source.fetcher)
        let media = try await Downloader.probe(whole)
        let segment = try XCTUnwrap(media.hlsSelection?.video.segments.first)
        let payload = try await Downloader.get(media, segment.url, range: segment.byteRange)
        XCTAssertEqual(payload.data, Data([1, 2, 3, 4]))
        let partial = try XCTUnwrap(media.hlsSelection?.video.segments.last)
        do {
            _ = try await Downloader.get(media, partial.url, range: partial.byteRange)
            XCTFail("Accepted a partial response as a whole HLS segment")
        } catch is Downloader.InvalidRange {}

        let ranged = FoundMedia(url: base.appendingPathComponent("ranged.m3u8"), kind: .hls, title: "Video", headers: [:], fetcher: source.fetcher)
        do {
            try await Downloader.probe(ranged)
            XCTFail("Accepted a hidden HLS byte-range probe")
        } catch is Downloader.InvalidRange {}
        do {
            _ = try await Downloader.get(ranged, segment.url, range: 0..<4)
            XCTFail("Accepted a hidden HLS byte-range payload")
        } catch is Downloader.InvalidRange {}
        let requests = try await webView.evaluateJavaScript("window.requests")
        XCTAssertEqual(requests as? [String], ["bytes=0-1", "whole", "whole", "whole", "bytes=0-1", "bytes=0-3"])
    }

    func testInterruptedRangeRetriesWithoutKeepingBytesFromFailedStream() async throws {
        let (webView, media) = try await loadFrame("""
            window.requests = [];
            window.fetch = async (url, options) => {
                window.requests.push(options.headers.Range);
                const body = window.requests.length === 1 ? new ReadableStream({
                    start(controller) { controller.enqueue(new Uint8Array([9, 9])); },
                    pull(controller) { controller.error(new TypeError('Connection lost')); }
                }, { highWaterMark: 0 }) : new Uint8Array([1, 2, 3, 4]);
                return new Response(body, { status: 206, headers: { 'Content-Range': 'bytes 4-7/8' } });
            };
            """)
        let result = try await Downloader.get(media, media.url, range: 4..<8, fileSize: 8)
        XCTAssertEqual(result.data, Data([1, 2, 3, 4]))
        let requests = try await webView.evaluateJavaScript("window.requests")
        XCTAssertEqual(requests as? [String], ["bytes=4-7", "bytes=4-7"])
    }

    func testFileProbeRejectsMalformedPartialResponsesBeforeCachingLayout() async throws {
        let (webView, media) = try await loadFrame("""
            window.fetch = async () => new Response(new Uint8Array(window.lengthInBytes), {
                status: 206, headers: { 'Content-Range': window.contentRange }
            });
            """)
        for (header, length) in [("bytes 16-31/64", 16), ("bytes 0-7/64", 8), ("bytes 0-15/8", 16), ("bytes 0-15/64", 15)] {
            _ = try await webView.callAsyncJavaScript("window.contentRange = header; window.lengthInBytes = lengthInBytes;",
                arguments: ["header": header, "lengthInBytes": length], contentWorld: .page)
            do {
                try await Downloader.probe(media)
                XCTFail("Accepted \(header) with \(length) bytes")
            } catch is Downloader.InvalidRange {}
        }
    }

    func testFilePayloadRejectsIgnoredRangeAndShortOrLongBodiesAfterSuccessfulProbe() async throws {
        let (webView, source) = try await loadFrame("""
            window.fetch = async (url, options) => {
                if (options.headers.Range === 'bytes=0-15') {
                    return new Response(new Uint8Array(16), { status: 206, headers: { 'Content-Range': 'bytes 0-15/64' } });
                }
                if (window.bodySize === 64) return new Response(new Uint8Array(64));
                return new Response(new Uint8Array(window.bodySize), { status: 206, headers: { 'Content-Range': 'bytes 16-31/64' } });
            };
            """)
        let media = try await Downloader.probe(source)
        XCTAssertEqual(media.fileLayout, .ranges(64))
        for length in [64, 15, 17] {
            _ = try await webView.evaluateJavaScript("window.bodySize = \(length)")
            do {
                _ = try await Downloader.get(media, media.url, range: 16..<32, fileSize: 64)
                XCTFail("Accepted \(length) bytes for a 16-byte range")
            } catch is Downloader.InvalidRange {}
        }
    }

    func testSaveReusesFinishedPlaylistButReloadsLiveRangesAndRejectsIncorrectHLSBytes() async throws {
        let (webView, source) = try await loadFrame("""
            const revisions = {};
            window.requests = [];
            window.fetch = async (url, options) => {
                const name = new URL(url).pathname.slice(1);
                const range = options.headers.Range;
                window.requests.push(range ? `${name} ${range}` : name);
                if (name.endsWith('.m3u8')) {
                    const revision = revisions[name] = (revisions[name] || 0) + 1;
                    const part = `${name}-${name === 'same.m3u8' ? 1 : revision}.mp4`;
                    return new Response(`#EXTM3U
            #EXT-X-MAP:URI="${name === 'alias.m3u8' ? 'shared.mp4' : part}",BYTERANGE="4@0"
            #EXTINF:1,
            #EXT-X-BYTERANGE:4@4
            ${part}
            ${name === 'finished.m3u8' ? '#EXT-X-ENDLIST' : ''}`);
                }
                if (range === 'bytes=4-5') {
                    const sample = new Response(new Uint8Array(2), { status: 206, headers: { 'Content-Range': 'bytes 4-5/8', ETag: '"old"' } });
                    if (name.startsWith('alias')) Object.defineProperties(sample, {
                        url: { value: 'https://example.com/shared.mp4' }, redirected: { value: true }
                    });
                    return sample;
                }
                if (name.startsWith('finished')) return new Response(new Uint8Array(8));
                return new Response(new Uint8Array(4), { status: 206, headers: { 'Content-Range': 'bytes 0-3/8', ETag: '"new"' } });
            };
            """)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("yoink-frame-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: output) }
        for name in ["finished.m3u8", "live.m3u8", "same.m3u8", "alias.m3u8"] {
            let url = source.url.deletingLastPathComponent().appendingPathComponent(name)
            let media = try await Downloader.probe(FoundMedia(url: url, kind: .hls, title: "Video", headers: [:], fetcher: source.fetcher))
            do {
                _ = try await Downloader.save(media, to: output, subtitleChoice: .init(languages: []), onAcquired: {}, onSubtitles: { _, _ in }, onProgress: { _ in })
                XCTFail("Accepted an incorrect HLS range for \(name)")
            } catch is Downloader.InvalidRange {}
        }
        let requests = try await webView.evaluateJavaScript("window.requests")
        XCTAssertEqual(try XCTUnwrap(requests as? [String]), [
            "finished.m3u8", "finished.m3u8-1.mp4 bytes=4-5", "finished.m3u8-1.mp4 bytes=0-3",
            "live.m3u8", "live.m3u8-1.mp4 bytes=4-5", "live.m3u8", "live.m3u8-2.mp4 bytes=0-3", "live.m3u8-2.mp4 bytes=4-7",
            "same.m3u8", "same.m3u8-1.mp4 bytes=4-5", "same.m3u8", "same.m3u8-1.mp4 bytes=0-3",
            "alias.m3u8", "alias.m3u8-1.mp4 bytes=4-5", "alias.m3u8", "shared.mp4 bytes=0-3"
        ])
    }

    func testSaveRejectsConflictingHLSVersionsFromSampleMapOrSegments() async throws {
        let (webView, source) = try await loadFrame("""
            window.fetch = async (url, options) => {
                if (url.endsWith('master.m3u8')) return new Response(`#EXTM3U
            #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="Audio",URI="audio.m3u8"
            #EXT-X-STREAM-INF:BANDWIDTH=1000,AUDIO="audio"
            video.m3u8`);
                if (url.endsWith('audio.m3u8')) return new Response(`#EXTM3U
            #EXTINF:1,
            #EXT-X-BYTERANGE:4@12
            video.mp4?sig=a%23b#audio
            #EXT-X-ENDLIST`);
                if (url.endsWith('.m3u8')) return new Response(`#EXTM3U
            #EXT-X-MAP:URI="video.mp4?sig=${['sample', 'redirect'].includes(window.conflict) ? 'a%23c' : 'a%23b'}#init",BYTERANGE="4@0"
            #EXTINF:1,
            #EXT-X-BYTERANGE:4@4
            video.mp4?sig=a%23b#first
            #EXTINF:1,
            #EXT-X-BYTERANGE:4@8
            video.mp4?sig=a%23b#second
            #EXT-X-ENDLIST`);
                const [, start, end] = /^bytes=(\\d+)-(\\d+)$/.exec(options.headers.Range).map(Number);
                const total = window.conflict === 'tracks' || (window.conflict === 'total' && start === 8) ? 16 : 12;
                const headers = { 'Content-Range': `bytes ${start}-${end}/${total}` };
                if (end === 5 && window.conflict === 'sample') headers.ETag = '"old"';
                if (end === 3 && window.conflict === 'sample') headers.ETag = '"init"';
                if (end === 3 && window.conflict === 'map') headers.ETag = '"old"';
                if (window.conflict === 'redirect') {
                    if (start === 0) window.isConflictRequested = true;
                    headers.ETag = start === 0 ? '"old"' : '"new"';
                } else if (end >= 7) {
                    if (window.conflict !== 'tracks' || start === 12) window.isConflictRequested = true;
                    headers.ETag = start === 12 || (end === 7 && window.conflict === 'segment') ? '"old"' : '"new"';
                }
                const response = new Response(new Uint8Array(end - start + 1), { status: 206, headers });
                if (window.conflict === 'redirect') Object.defineProperties(response, {
                    url: { value: 'https://example.com/shared.mp4' }, redirected: { value: true }
                });
                return response;
            };
            """)
        for conflict in ["sample", "map", "segment", "total", "redirect", "tracks"] {
            let url = source.url.deletingLastPathComponent().appendingPathComponent(conflict == "tracks" ? "master.m3u8" : "video.m3u8")
            _ = try await webView.evaluateJavaScript("window.isConflictRequested = false; window.conflict = '\(conflict)'")
            let media = try await Downloader.probe(FoundMedia(url: url, kind: .hls, title: "Video", headers: [:], fetcher: source.fetcher))
            let output = FileManager.default.temporaryDirectory.appendingPathComponent("yoink-frame-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: output) }
            do {
                _ = try await Downloader.save(media, to: output, subtitleChoice: .init(languages: []), onAcquired: {}, onSubtitles: { _, _ in }, onProgress: { _ in })
                XCTFail("Saved conflicting HLS versions: \(conflict)")
            } catch is Downloader.InvalidRange {}
            let isConflictRequested = try await webView.evaluateJavaScript("window.isConflictRequested")
            XCTAssertEqual(isConflictRequested as? Bool, true, "Rejected before the conflicting range: \(conflict)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
    }

    func testSaveRejectsVersionChangeFromPrefixOrBetweenPieces() async throws {
        let (webView, source) = try await loadFrame("""
            window.fetch = async (url, options) => {
                if (!options.headers.Range) return new Response(new Uint8Array(64), { headers: { ETag: '"new"' } });
                if (window.conflict === 'whole') return new Response(new Uint8Array(64), { headers: { ETag: '"old"' } });
                const [, start, end] = /^bytes=(\\d+)-(\\d+)$/.exec(options.headers.Range).map(Number);
                const total = window.conflict === 'unknown' ? '*' : 524288;
                const headers = { 'Content-Range': `bytes ${start}-${end}/${total}` };
                if (end === 15) {
                    if (window.conflict !== 'pieces') headers.ETag = '"old"';
                } else {
                    headers.ETag = window.conflict === 'pieces' && start === 0 ? '"old"' : '"new"';
                }
                return new Response(new Uint8Array(end - start + 1).fill(headers.ETag === '"new"' ? 67 : 66), { status: 206, headers });
            };
            """)
        for conflict in ["prefix", "pieces", "whole", "unknown"] {
            _ = try await webView.evaluateJavaScript("window.conflict = '\(conflict)'")
            let media = try await Downloader.probe(source)
            let output = FileManager.default.temporaryDirectory.appendingPathComponent("yoink-frame-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: output) }
            do {
                _ = try await Downloader.save(media, to: output, subtitleChoice: .init(languages: []), onAcquired: {}, onSubtitles: { _, _ in }, onProgress: { _ in })
                XCTFail("Saved conflicting file versions: \(conflict)")
            } catch is Downloader.InvalidRange {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.appendingPathExtension("part").path))
        }
    }

    func testSaveRecoversFromEmptyHLSDataOrCorruptAES128ButRejectsUnsupportedProtection() async throws {
        let video = try await MediaCommand.run(Downloader.ffmpegURL, [
            "-v", "error", "-f", "lavfi", "-i", "color=s=160x90:d=1", "-c:v", "mpeg4", "-f", "matroska", "-"
        ])
        let (_, source) = try await loadFrame("""
            window.fetch = async url => {
                if (url.endsWith('.m3u8')) {
                    const method = url.endsWith('protected.m3u8') ? 'SAMPLE-AES' : 'AES-128';
                    const key = url.endsWith('bad-key.m3u8') ? 'short-key' : 'key';
                    if (url.includes('empty-')) return new Response(`#EXTM3U
            ${url.endsWith('empty-map.m3u8') ? '#EXT-X-MAP:URI="empty"' : ''}
            #EXTINF:1,
            video.mp4
            ${url.endsWith('empty-segment.m3u8') ? '#EXTINF:1,\\nempty' : ''}
            #EXT-X-ENDLIST`);
                    return new Response(`#EXTM3U
            #EXT-X-KEY:METHOD=${method},URI="${key}"
            #EXTINF:1,
            ${key}.ts
            #EXT-X-ENDLIST`);
                }
                if (url.endsWith('empty')) return new Response(new Uint8Array());
                if (url.endsWith('key')) return new Response(new Uint8Array(url.endsWith('short-key') ? 15 : 16));
                if (url.endsWith('key.ts')) return new Response(new Uint8Array(url.endsWith('short-key.ts') ? 16 : 15));
                return new Response(Uint8Array.from(atob('\(video.base64EncodedString())'), c => c.charCodeAt(0)));
            };
            """)
        let sibling = try await Downloader.probe(source)
        let base = source.url.deletingLastPathComponent()
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("yoink-clear-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: output) }
        var protected = FoundMedia(url: base.appendingPathComponent("protected.m3u8"), kind: .hls, title: "Video", headers: [:], fetcher: source.fetcher)
        protected.alternatives = [sibling]
        do {
            _ = try await Downloader.save(protected, to: output, subtitleChoice: .init(languages: []), onAcquired: {}, onSubtitles: { _, _ in }, onProgress: { _ in })
            XCTFail("Accepted unsupported protection")
        } catch YoinkError.downloadFailed(let reason) {
            XCTAssertEqual(reason, "This video is copy-protected")
        }
        for name in ["damaged", "bad-key", "empty-map", "empty-segment"] {
            var damaged = try await Downloader.probe(FoundMedia(url: base.appendingPathComponent("\(name).m3u8"), kind: .hls, title: "Video", headers: [:], fetcher: source.fetcher))
            damaged.alternatives = [sibling]
            var isRetrying = false
            _ = try await Downloader.save(damaged, to: output, subtitleChoice: .init(languages: []), onAcquired: {}, onSubtitles: { _, _ in }, onProgress: { if $0 == 0 { isRetrying = true } })
            XCTAssertTrue(isRetrying, "Expected a sibling after \(name)")
            let inventory = try await MediaInventory.read(output)
            XCTAssertTrue(inventory.streams.contains { $0.codec_type == "video" })
            try FileManager.default.removeItem(at: output)
        }
    }

    func testSavePreservesVideoWhenFourParallelRangesFinishInReverseOrder() async throws {
        try await verifyReverseOrder(isTagged: false)
    }

    func testSavePreservesVideoWhenStableTaggedRangesFinishInReverseOrder() async throws {
        try await verifyReverseOrder(isTagged: true)
    }

    private func verifyReverseOrder(isTagged: Bool) async throws {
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
                const tag = \(isTagged) ? { ETag: '"stable"' } : {};
                if (end === 15) return resolve(new Response(video.subarray(0, 16), {
                    status: 206, headers: { ...tag, 'Content-Range': `bytes 0-15/${video.length}` }
                }));
                const timeout = setTimeout(() => reject(new Error('Expected four concurrent ranges')), 5000);
                pending.push({ start, end, resolve, timeout });
                if (pending.length !== 4) return;
                for (const part of pending.sort((a, b) => b.start - a.start)) {
                    clearTimeout(part.timeout);
                    window.responses.push(part.start);
                    part.resolve(new Response(video.subarray(part.start, part.end + 1), {
                        status: 206,
                        headers: { ...tag, 'Content-Range': `bytes ${part.start}-${part.end}/${video.length}` }
                    }));
                }
            });
            """)
        let media = try await Downloader.probe(source)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("yoink-frame-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: output) }

        _ = try await Downloader.save(media, to: output, subtitleChoice: .init(languages: []), onAcquired: {}, onSubtitles: { _, _ in }, onProgress: { _ in })

        let responses = try await webView.evaluateJavaScript("window.responses")
        let track = try await Downloader.fileTrack(media)
        XCTAssertEqual(try XCTUnwrap(responses as? [Int]), track.segments.reversed().compactMap { $0.byteRange?.lowerBound })
        let inventory = try await MediaInventory.read(output)
        XCTAssertTrue(inventory.streams.contains { $0.codec_type == "video" })
        XCTAssertEqual(try XCTUnwrap(inventory.format.duration.flatMap(Double.init)), 2, accuracy: 0.05)
        let input = output.deletingPathExtension().appendingPathExtension("mkv")
        defer { try? FileManager.default.removeItem(at: input) }
        try video.write(to: input)
        let before = try await MediaCommand.run(Downloader.ffmpegURL, ["-v", "error", "-i", input.path, "-map", "0:v:0", "-c", "copy", "-f", "hash", "-"])
        let after = try await MediaCommand.run(Downloader.ffmpegURL, ["-v", "error", "-i", output.path, "-map", "0:v:0", "-c", "copy", "-f", "hash", "-"])
        XCTAssertEqual(after, before)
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
