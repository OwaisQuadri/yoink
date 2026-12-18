import Foundation
import Network
import os
import Testing
import WebKit
@testable import Yoink

struct DASHTests {
    @Test(arguments: ["public", "stream", "analytics", "rangeRefused", "hlsRangeRefused", "lateNative", "lateFrame", "preview", "login",
                      "streamSharedPort", "unhintedSharedPort", "hlsSharedPort", "streamMatchingPort",
                      "dashSharedHop", "streamSharedHop", "playlistSharedPort", "variantSharedPort", "audioSharedPort",
                      "masterSharedPort", "masterSharedHop", "captionSharedPort", "playlistGrantRedirect", "segmentGrantRedirect",
                      "analyticsRedirect", "filePort", "nativeGrantRedirect", "nativePublicPort", "playlistPort", "laterGrantRedirect",
                      "redirect", "matchingRedirect", "loginRedirect", "grantRedirect", "matchingPort", "previewPort", "sharedPortCookie", "entity"])
    func probeRequiresTheSamePublicManifest(_ name: String) async throws {
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let isSharedStream = ["streamSharedPort", "unhintedSharedPort", "hlsSharedPort"].contains(name)
        let isLateReport = name == "lateNative" || name == "lateFrame"
        let isSharedHop = name == "dashSharedHop" || name == "streamSharedHop"
        let isCaptionSharedPort = name == "captionSharedPort"
        let isRedirectedMaster = name == "masterSharedPort" || name == "masterSharedHop" || isCaptionSharedPort
        let isChildPlaylist = isRedirectedMaster || name == "variantSharedPort" || name == "audioSharedPort"
        let isSegmentGrant = name == "segmentGrantRedirect"
        let isNativePlaylist = isSegmentGrant || name == "playlistGrantRedirect"
        let isGrantedPlaylist = isNativePlaylist || name == "playlistPort"
        let isPlaylist = name == "playlistSharedPort" || isChildPlaylist || isGrantedPlaylist
        let isNativeRedirect = name == "nativeGrantRedirect" || name == "nativePublicPort"
        let isFileRedirect = name == "analyticsRedirect" || name == "filePort" || isNativeRedirect
        let destinationPath = if isGrantedPlaylist || isChildPlaylist { "/outside/episode.m3u8" } else {
            isFileRedirect ? "/outside/episode.mp4" : "/outside/episode.mpd"
        }
        let isSecondPort = isSharedStream || isSharedHop || (isPlaylist && !isNativePlaylist) || (isFileRedirect && name != "nativeGrantRedirect")
            || ["matchingPort", "previewPort", "sharedPortCookie", "streamMatchingPort"].contains(name)
        let isStream = isSharedStream || isLateReport || isFileRedirect || name == "streamSharedHop"
            || ["stream", "analytics", "rangeRefused", "hlsRangeRefused", "streamMatchingPort"].contains(name)
        let isHLS = name == "hlsRangeRefused"
        func clip(seconds: Double) async throws -> Data {
            try await MediaCommand.run(Downloader.ffmpegURL, [
                "-v", "error", "-f", "lavfi", "-i", "color=s=160x90:d=\(seconds)", "-c:v", "mpeg4", "-f", "matroska", "-"
            ])
        }
        let episode = name == "grantRedirect" || isFileRedirect || isGrantedPlaylist || isCaptionSharedPort ? try await clip(seconds: 1) : nil
        let preview = name == "filePort" || isNativeRedirect || isGrantedPlaylist ? try await clip(seconds: 0.2) : nil
        let listener = try NWListener(using: parameters, on: .any)
        defer { listener.cancel() }
        @Sendable func respond(_ connection: NWConnection, location: String) {
            @Sendable func receive(_ prefix: Data) {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 8192 - prefix.count) { data, _, _, _ in
                    guard let data, !data.isEmpty else { return connection.cancel() }
                    let request = prefix + data
                    let headers = String(decoding: request, as: UTF8.self).lowercased()
                    guard headers.contains("\r\n\r\n") else {
                        if request.count < 8192 { receive(request) } else { connection.cancel() }
                        return
                    }
                    if isLateReport && headers.hasPrefix("get /watch/player ") {
                        let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(Self.player.utf8.count)\r\nConnection: close\r\n\r\n\(Self.player)"
                        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
                        return
                    }
                    let isRedirected = headers.hasPrefix("get \(destinationPath) ")
                    let isDestinationCookie = headers.contains("\r\ncookie: destination=1\r\n")
                    let isFallback = headers.hasPrefix("get /fallback.mkv ")
                    let isPreviewSegment = headers.hasPrefix("get /outside/preview.ts ")
                    let isSignedIn = headers.contains("\r\ncookie: fixture=1\r\n")
                    let isNativePreview = name == "nativePublicPort" && !isRedirected && !isSignedIn
                    if let episode, isFallback || isNativePreview || (isFileRedirect && isRedirected) || isPreviewSegment || headers.hasPrefix("get /outside/episode.ts ") {
                        requests.withLock { $0.append(isFallback ? "fallback" : headers) }
                        let isPreview = isPreviewSegment || isNativePreview || ((isFileRedirect || isNativePlaylist) && name != "nativePublicPort" && !isDestinationCookie)
                        let clip = isPreview ? (preview ?? episode) : episode
                        let tag = clip == episode ? "episode" : "preview"
                        let grant = isNativePreview ? "Set-Cookie: fixture=1; Path=/watch/\r\n" : ""
                        let response = "HTTP/1.1 200 OK\r\n\(grant)ETag: \"\(tag)\"\r\nContent-Length: \(clip.count)\r\nConnection: close\r\n\r\n"
                        connection.send(content: Data(response.utf8) + clip, completion: .contentProcessed { _ in connection.cancel() })
                        return
                    }
                    if name == "public" && (!headers.contains("\r\nreferer: https://player.example/watch\r\n") || headers.contains("private-fragment")) {
                        requests.withLock { $0.append("invalid-referrer") }
                    }
                    let access = headers.contains("\r\nrange: bytes=0-15\r\n") ? "prefix" : (isSignedIn ? "browser" : "public")
                    let isPlainRetry = requests.withLock {
                        let isRetry = name == "lateNative" && access == "browser" && $0.last == "prefix"
                        if headers.hasPrefix("get /outside/step ") && isDestinationCookie { $0.append("step") }
                        if headers.hasPrefix("get /jump ") { $0.append("jump") }
                        $0.append(isRedirected || isChildPlaylist || isNativeRedirect || isNativePlaylist ? headers : access)
                        return isRetry
                    }

                    var status = "200 OK"
                    var body = Self.manifest("episode")
                    if isLateReport && access == "prefix" && (!isSignedIn || name == "lateFrame") {
                        status = "403 Forbidden"
                        body = ""
                    } else if (name == "rangeRefused" || isHLS || isLateReport) && access == "prefix" {
                        status = "416 Range Not Satisfiable"
                        body = ""
                    } else if name == "analytics" && access == "prefix" {
                        status += "\r\nSet-Cookie: analytics=1; Path=/analytics/"
                    } else if isNativePlaylist && headers.hasPrefix(isSegmentGrant ? "get /watch/start.ts " : "get /watch/stream.m3u8 ") {
                        let next = isSegmentGrant ? "/outside/episode.ts" : "/watch/media.m3u8"
                        status = "302 Found\r\nLocation: \(next)\r\nSet-Cookie: destination=1; Path=/outside/"
                        body = ""
                    } else if isGrantedPlaylist && (isRedirected || isNativePlaylist) {
                        let segment = if isNativePlaylist { isSegmentGrant ? "start.ts" : "/outside/episode.ts" } else {
                            isDestinationCookie ? "episode.ts" : "preview.ts"
                        }
                        body = "#EXTM3U\n#EXTINF:1,\n\(segment)\n#EXT-X-ENDLIST"
                    } else if isCaptionSharedPort && isRedirected {
                        body = """
                            #EXTM3U
                            #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English",LANGUAGE="en",URI="../watch/captions.vtt"
                            #EXT-X-STREAM-INF:BANDWIDTH=1000,SUBTITLES="subs"
                            variant.m3u8
                            """
                    } else if isCaptionSharedPort && headers.hasPrefix("get /outside/variant.m3u8 ") {
                        body = "#EXTM3U\n#EXTINF:1,\nepisode.ts\n#EXT-X-ENDLIST"
                    } else if isCaptionSharedPort && headers.hasPrefix("get /watch/captions.vtt ") {
                        body = "WEBVTT\n\n00:00:00.100 --> 00:00:00.900\nEpisode\n"
                    } else if isRedirectedMaster {
                        body = ""
                        if isRedirected {
                            let variant = name == "masterSharedHop" ? "variant.m3u8" : "../watch/variant.m3u8"
                            body = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000\n\(variant)"
                        } else if headers.hasPrefix("get /watch/stream.m3u8 ") {
                            status = "302 Found\r\nLocation: \(location)"
                        } else if headers.hasPrefix("get /outside/variant.m3u8 ") {
                            status = "302 Found\r\nLocation: /watch/variant.m3u8"
                        } else {
                            status = "403 Forbidden"
                        }
                    } else if isChildPlaylist && headers.hasPrefix("get /watch/stream.m3u8 ") {
                        body = """
                            #EXTM3U
                            #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="Audio",URI="audio.m3u8"
                            #EXT-X-STREAM-INF:BANDWIDTH=1000,AUDIO="audio"
                            variant.m3u8
                            """
                    } else if isChildPlaylist && isRedirected {
                        status = "403 Forbidden"
                        body = ""
                    } else if headers.hasPrefix("get /watch/part.ts ") {
                        body = "ts"
                    } else if isHLS || (name == "audioSharedPort" && headers.hasPrefix("get /watch/variant.m3u8 ")) {
                        body = "#EXTM3U\n#EXTINF:1,\npart.ts\n#EXT-X-ENDLIST"
                    } else if (name == "redirect" && isRedirected) || (name == "preview" && !isSignedIn) {
                        body = Self.manifest("preview")
                    } else if name == "login" && !isSignedIn {
                        status = "403 Forbidden"
                        body = ""
                    } else if name == "entity" {
                        body = "<!DOCTYPE MPD [<!ENTITY video 'episode'>]>" + Self.manifest("&video;")
                    } else if name == "grantRedirect" || name == "laterGrantRedirect" {
                        if isRedirected {
                            body = Self.manifest(headers.contains("grant=1") ? "episode" : "preview")
                        } else {
                            let isSource = headers.hasPrefix("get /watch/")
                            let next = name == "laterGrantRedirect" && isSource ? "/jump" : location
                            status = "302 Found\r\nLocation: \(next)"
                            if isSignedIn && isSource { status += "\r\nSet-Cookie: grant=1; Path=/outside/; HttpOnly" }
                            body = ""
                        }
                    } else if isRedirected && name == "loginRedirect" {
                        body = "<html><body>Sign in<MPD/></body></html>"
                    } else if isRedirected && name == "previewPort" && !isDestinationCookie {
                        body = Self.manifest("preview")
                    } else if !isRedirected && ((name == "redirect" && isSignedIn) || name == "matchingRedirect" || name == "loginRedirect" || name == "nativeGrantRedirect" || isSecondPort) {
                        let next = isSharedHop && headers.hasPrefix("get /watch/") ? "/outside/step" : location
                        status = "302 Found\r\nLocation: \(next)"
                        if name == "analyticsRedirect" { status += "\r\nSet-Cookie: analytics=1; Path=/analytics/" }
                        if name == "nativeGrantRedirect" { status += "\r\nSet-Cookie: destination=1; Path=/outside/" }
                        body = ""
                    }
                    let type = isHLS || isGrantedPlaylist || isChildPlaylist ? "application/vnd.apple.mpegurl" : "application/dash+xml"
                    let response = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n\(isPlainRetry ? String(body.prefix(16)) : body)"
                    connection.send(content: Data(response.utf8), completion: .contentProcessed { error in
                        if isPlainRetry && error == nil { receive(Data()) } else { connection.cancel() }
                    })
                }
            }
            connection.start(queue: .global())
            receive(Data())
        }
        let destination = isSecondPort ? try NWListener(using: parameters, on: .any) : nil
        defer { destination?.cancel() }
        let location: String
        if let destination {
            destination.newConnectionHandler = { respond($0, location: destinationPath) }
            let port = try await Self.start(destination)
            location = "http://localhost:\(port)\(destinationPath)"
        } else {
            location = destinationPath
        }
        listener.newConnectionHandler = { respond($0, location: location) }
        let port = try await Self.start(listener)
        let address = if isPlaylist { "stream.m3u8" } else if isFileRedirect { "clip.mp4" } else { isStream ? "stream" : "\(name).mpd" }
        let url = try #require(URL(string: "http://localhost:\(port)/watch/\(address)"))
        if isLateReport {
            try await Self.checkLateReport(url, isNative: name == "lateNative")
            let seen = requests.withLock { $0 }
            #expect(seen == (name == "lateNative" ? ["prefix", "prefix", "browser", "public", "browser", "prefix"] : ["prefix", "prefix"]))
            return
        }
        let headers = name == "public" ? ["Referer": "https://player.example/watch#access_token=private-fragment"] : [:]
        var media = FoundMedia(url: url, kind: isPlaylist ? .hls : (isStream ? .file : .dash), title: "Episode", headers: headers)
        if isHLS || name == "hlsSharedPort" { media.formatHint = .hls }
        if ["analytics", "rangeRefused", "streamSharedPort"].contains(name) { media.formatHint = .dash }
        if !isNativeRedirect && !isNativePlaylist {
            let path = name == "sharedPortCookie" || isSharedStream || (isPlaylist && !isGrantedPlaylist && !isRedirectedMaster) ? "/" : "/watch/"
            let cookie = try #require(HTTPCookie(properties: [.domain: "localhost", .path: path, .name: "fixture", .value: "1"]))
            if isSecondPort && name != "analyticsRedirect" && !isChildPlaylist {
                let destinationCookie = try #require(HTTPCookie(properties: [.domain: "localhost", .path: "/outside/", .name: "destination", .value: "1"]))
                media.replaceCookies([cookie, destinationCookie])
            } else {
                media.replaceCookies([cookie])
            }
            try #require(media.headers["Cookie"] == "fixture=1")
        }

        if isFileRedirect || isGrantedPlaylist || isCaptionSharedPort {
            media = try await Downloader.probe(media)
            #expect(media.kind == (isPlaylist ? .hls : .file))
            if isCaptionSharedPort {
                let caption = try #require(media.hlsSelection?.subtitles.first?.url)
                #expect(caption.path == "/watch/captions.vtt")
                #expect(caption.port == URL(string: location)?.port)
            }
            if isNativePlaylist {
                #expect(requests.withLock { $0.contains { $0.hasPrefix("get /outside/episode.ts ") } })
            }
        } else if name == "audioSharedPort" {
            let checked = try await Downloader.probe(media)
            let output = FileManager.default.temporaryDirectory.appendingPathComponent("yoink-dash-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: output) }
            await #expect(throws: (any Error).self) {
                _ = try await Downloader.save(checked, to: output, subtitleChoice: .init(languages: []), onAcquired: {}, onSubtitles: { _, _ in }, onProgress: { _ in })
            }
        } else if isHLS {
            let result = try await Downloader.probe(media)
            #expect(result.kind == .hls)
            #expect(result.hlsSelection?.video.segments.first?.url.lastPathComponent == "part.ts")
        } else if ["public", "stream", "analytics", "rangeRefused", "matchingRedirect", "matchingPort", "streamMatchingPort"].contains(name) {
            let result = try await Downloader.probe(media)
            #expect(result.url == url)
            #expect(result.kind == .dash)
            let access = try #require(result.dashAccess)
            #expect(access.headers["Cookie"] == nil)
        } else {
            await #expect(throws: (any Error).self) { _ = try await Downloader.probe(media) }
        }
        if name == "grantRedirect" || name == "filePort" || isNativeRedirect || isGrantedPlaylist || isCaptionSharedPort {
            let output = FileManager.default.temporaryDirectory.appendingPathComponent("yoink-dash-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: output) }
            if name == "grantRedirect" {
                let sibling = try #require(URL(string: "/fallback.mkv", relativeTo: url)?.absoluteURL)
                media.alternatives = [FoundMedia(url: sibling, kind: .file, title: "Episode", headers: [:])]
            }
            let choice = isCaptionSharedPort ? SubtitleChoice(languages: .english, isGenerationEnabled: false) : .init(languages: [])
            let warning = try await Downloader.save(media, to: output, subtitleChoice: choice, onAcquired: {}, onSubtitles: { _, _ in }, onProgress: { _ in })
            if isCaptionSharedPort { #expect(warning?.contains(SubtitleTrack.Source.web.rawValue) == true) }
            let inventory = try await MediaInventory.read(output)
            #expect(inventory.streams.contains { $0.codec_type == "video" })
            if name == "grantRedirect" {
                #expect(requests.withLock { $0.contains("fallback") })
            } else {
                let duration = try #require(inventory.format.duration.flatMap(Double.init))
                #expect(abs(duration - 1) < 0.05)
            }
        }
        let seen = requests.withLock { $0 }
        func cookie(_ headers: String) -> String {
            headers.components(separatedBy: "\r\n").filter { $0.hasPrefix("cookie:") }.joined(separator: ", ")
        }
        if isNativeRedirect {
            let source = seen.filter { $0.hasPrefix("get /watch/") }
            #expect(source.map { $0.contains("\r\nrange: bytes=0-15\r\n") } == [true, true, false])
            #expect(source.map(cookie) == (name == "nativePublicPort" ? ["", "cookie: fixture=1", "cookie: fixture=1"] : ["", "", ""]))
        } else if isStream {
            #expect(seen.contains("prefix"))
        }
        if isSharedStream {
            #expect(seen == ["prefix"])
        } else if isSharedHop {
            #expect(seen.contains("step"))
        } else if isRedirectedMaster {
            let source = seen.filter { $0.hasPrefix("get /watch/stream.m3u8 ") }
            let children = seen.filter { !$0.hasPrefix("get /watch/stream.m3u8 ") }
            #expect(Set(source.map(cookie)) == ["cookie: fixture=1"])
            #expect(children.contains { $0.hasPrefix("get \(destinationPath) ") })
            if name == "masterSharedHop" { #expect(children.contains { $0.hasPrefix("get /outside/variant.m3u8 ") }) }
            #expect(children.allSatisfy { cookie($0).isEmpty })
        } else if isChildPlaylist {
            let child = name == "audioSharedPort" ? "audio" : "variant"
            #expect(seen.contains { $0.hasPrefix("get /watch/\(child).m3u8 ") && $0.contains("\r\ncookie: fixture=1\r\n") })
        } else if name == "playlistSharedPort" {
            #expect(seen == ["browser"])
        } else if !isFileRedirect && !isGrantedPlaylist {
            if name == "laterGrantRedirect" { #expect(seen.contains("jump")) }
            if name != "login" { #expect(seen.contains("browser")) }
            if name != "redirect" && !isHLS { #expect(seen.contains("public")) }
        }
        let cookies = seen.filter { $0.hasPrefix("get /outside/") }.map(cookie)
        if isNativeRedirect {
            #expect(cookies == (name == "nativePublicPort" ? ["", ""] : ["cookie: destination=1", "cookie: destination=1"]))
        } else if name == "streamSharedHop" {
            #expect(cookies.isEmpty)
        } else if isNativePlaylist {
            #expect(seen.filter { $0.hasPrefix("get /watch/") }.allSatisfy { cookie($0).isEmpty })
            #expect(Set(cookies) == ["cookie: destination=1"])
        } else if isGrantedPlaylist {
            #expect(Set(cookies) == ["", "cookie: destination=1"])
        } else if name == "analyticsRedirect" {
            #expect(cookies == [""])
        } else if name == "filePort" {
            #expect(cookies == ["", "cookie: destination=1", "cookie: destination=1"])
        } else if name == "streamMatchingPort" {
            #expect(cookies == ["", "", "cookie: destination=1"])
        } else if name == "matchingPort" || name == "previewPort" {
            #expect(cookies == ["", "cookie: destination=1"])
        } else {
            if name == "matchingRedirect" || name == "loginRedirect" { #expect(!cookies.isEmpty) }
            #expect(cookies.allSatisfy { $0.isEmpty })
        }
        #expect(!seen.contains("invalid-referrer"))
    }

    private static let player = #"""
        <video preload="none" src="stream"></video>
        <script>
        const video = document.querySelector('video');
        video.play = async () => {};
        const invalidate = window.__yoinkAccessChanged;
        window.__yoinkAccessChanged = urls => {
            invalidate(urls);
            if (urls.includes(video.src)) window.releaseHeaders();
        };
        const playlist = '#EXTM3U\n#EXTINF:1,\npart.ts\n#EXT-X-ENDLIST';
        window.requests = [];
        window.respond = async (url, options) => {
            if (!options) {
                await new Promise(resolve => window.releaseHeaders = resolve);
                window.requests.push('headers');
                return new Response('', { headers: { 'Content-Type': 'application/dash+xml' } });
            }
            if (url.endsWith('part.ts')) return new Response('ts');
            window.requests.push(`${options.headers.Range || 'plain'}:${options.redirect}:${options.mode}`);
            if (window.requests.length === 1) {
                document.cookie = 'fixture=1; Path=/watch/';
                void fetch(url);
                return new Response(null, { status: 403 });
            }
            if (options.headers.Range) return new Response(null, { status: 416 });
            if (window.requests.includes('cancel')) return new Response(playlist);
            return new Response(new ReadableStream({
                start(controller) { controller.enqueue(new TextEncoder().encode(playlist.slice(0, 16))); },
                cancel() { window.requests.push('cancel'); }
            }));
        };
        </script>
        """#

    @MainActor private static func checkLateReport(_ url: URL, isNative: Bool) async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let controller = sniffer.webView.configuration.userContentController
        let script = try #require(controller.userScripts.first)
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(source: "window.fetch = (...args) => window.respond(...args);", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        controller.addUserScript(script)
        let result = try await sniffer.find(url.deletingLastPathComponent().appendingPathComponent("player"))
        #expect(result.url == url)
        #expect(result.headers["Cookie"] == "fixture=1")
        #expect(result.kind == (isNative ? .dash : .hls))
        let requests = try await sniffer.webView.evaluateJavaScript("window.requests")
        let prefix = "bytes=0-15:follow:same-origin"
        let retry = [prefix, "plain:follow:same-origin", "cancel", "plain:follow:same-origin"]
        #expect(requests as? [String] == [prefix, "headers"] + (isNative ? [] : retry))
        await #expect(throws: Downloader.InvalidRange.self) {
            _ = try await Downloader.get(result, url, range: 0..<16)
        }
    }

    @MainActor @Test func frameRechecksARefusedDASHPrefixWithoutFollowingRedirects() async throws {
        let sniffer = Sniffer(dataStore: .nonPersistent())
        defer { sniffer.reset() }
        let page = """
            <base href="http://localhost:9/">
            <script>
            const hint = new XMLHttpRequest();
            hint.open('GET', '/stream');
            hint.getResponseHeader = () => 'application/dash+xml';
            hint.dispatchEvent(new Event('load'));
            window.requests = [];
            window.fetch = async (url, options) => {
                if (url.endsWith('part.ts')) return new Response('ts');
                window.requests.push([options.headers.Range || 'plain', options.redirect]);
                if (options.headers.Range) return new Response(null, { status: 416 });
                return new Response('#EXTM3U\\n#EXTINF:1,\\npart.ts\\n#EXT-X-ENDLIST');
            };
            </script>
            """
        let url = try #require(URL(string: "data:text/html;base64,\(Data(page.utf8).base64EncodedString())"))
        let result = try await sniffer.find(url)
        #expect(result.kind == .hls)
        let requests = try await sniffer.webView.evaluateJavaScript("window.requests.slice(0, 2)")
        #expect(requests as? [[String]] == [["bytes=0-15", "error"], ["plain", "error"]])
    }

    @Test func crossHostRedirectComparesOnlyTheDestinationsOwnCookie() async throws {
        try #require(URLProtocol.registerClass(ManifestProtocol.self))
        defer {
            URLProtocol.unregisterClass(ManifestProtocol.self)
            ManifestProtocol.requests.withLock { $0.removeAll() }
        }
        for name in ["preview", "shared", "downgrade", "matching", "stream", "streamShared", "streamHLS"] {
            ManifestProtocol.requests.withLock { $0.removeAll() }
            let isStream = name.hasPrefix("stream")
            let isShared = isStream && name != "stream"
            let address = isStream ? name : "\(name).mpd"
            let url = try #require(URL(string: "https://player.dash.invalid/watch/\(address)"))
            let source = try #require(HTTPCookie(properties: [.domain: isShared ? ".dash.invalid" : "player.dash.invalid", .path: "/", .name: "source", .value: "1", .secure: "TRUE"]))
            let domain = name == "shared" ? ".dash.invalid" : "cdn.dash.invalid"
            let destination = try #require(HTTPCookie(properties: [.domain: domain, .path: "/media/", .name: "destination", .value: "1", .secure: "TRUE"]))
            var media = FoundMedia(url: url, kind: isStream ? .file : .dash, title: "Episode", headers: [:])
            if name == "streamHLS" { media.formatHint = .hls }
            media.replaceCookies([source, destination])
            if isShared {
                await #expect(throws: (any Error).self) { _ = try await Downloader.probe(media) }
            } else if isStream {
                let result = try await Downloader.probe(media)
                #expect(result.kind == .file)
            } else if name == "matching" {
                _ = try await DASHAccess.verified(for: media, protocolClasses: [ManifestProtocol.self])
            } else {
                await #expect(throws: YoinkError.self) {
                    _ = try await DASHAccess.verified(for: media, protocolClasses: [ManifestProtocol.self])
                }
            }
            let requests = ManifestProtocol.requests.withLock { $0 }
            let sourceRequests = requests.filter { $0.url == url }
            #expect(!sourceRequests.isEmpty)
            #expect(sourceRequests.compactMap { $0.value(forHTTPHeaderField: "Cookie") }.allSatisfy { $0 == "source=1" })
            let cookies = requests.filter { $0.url?.host == "cdn.dash.invalid" }.map { $0.value(forHTTPHeaderField: "Cookie") ?? "" }
            if isStream {
                #expect(sourceRequests.first?.value(forHTTPHeaderField: "Cookie") == "source=1")
                #expect(sourceRequests.first?.value(forHTTPHeaderField: "Range") == "bytes=0-15")
                #expect(cookies == (isShared ? [] : ["", "destination=1"]))
            } else if name == "matching" || name == "preview" {
                #expect(Set(cookies) == ["", "destination=1"])
            } else {
                #expect(cookies.allSatisfy { $0.isEmpty })
            }
        }
    }

    private final class ManifestProtocol: URLProtocol {
        static let requests = OSAllocatedUnfairLock(initialState: [URLRequest]())

        override class func canInit(with request: URLRequest) -> Bool {
            request.url?.host == "player.dash.invalid" || request.url?.host == "cdn.dash.invalid"
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let observed = request
            Self.requests.withLock { $0.append(observed) }
            let isSource = url.host == "player.dash.invalid"
            let scheme = url.lastPathComponent == "downgrade.mpd" ? "http" : "https"
            let fields = isSource ? ["Location": "\(scheme)://cdn.dash.invalid/media/\(url.lastPathComponent)"] : [:]
            guard let response = HTTPURLResponse(url: url, statusCode: isSource ? 302 : 200, httpVersion: nil, headerFields: fields) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            if url.pathExtension.isEmpty, let location = fields["Location"], let target = URL(string: location) {
                client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if url.lastPathComponent == "stream" {
                client?.urlProtocol(self, didLoad: Data(repeating: 0x42, count: 16))
            } else if !isSource {
                let isPreview = url.lastPathComponent == "preview.mpd" && request.value(forHTTPHeaderField: "Cookie") == nil
                client?.urlProtocol(self, didLoad: Data(DASHTests.manifest(isPreview ? "preview" : "episode").utf8))
            }
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private static func start(_ listener: NWListener) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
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
    }

    private static func manifest(_ video: String) -> String {
        """
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT5S">
          <Period><AdaptationSet mimeType="video/mp4"><Representation id="1" bandwidth="1000000">
            <BaseURL>\(video).mp4</BaseURL>
          </Representation></AdaptationSet></Period>
        </MPD>
        """
    }
}
