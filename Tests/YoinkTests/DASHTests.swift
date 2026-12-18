import Foundation
import Network
import os
import Testing
import WebKit
@testable import Yoink

struct DASHTests {
    @Test(arguments: ["public", "stream", "analytics", "rangeRefused", "hlsRangeRefused", "streamSharedPort", "preview", "login",
                      "redirect", "matchingRedirect", "loginRedirect", "grantRedirect", "matchingPort", "previewPort", "sharedPortCookie", "entity"])
    func probeRequiresTheSamePublicManifest(_ name: String) async throws {
        let requests = OSAllocatedUnfairLock(initialState: Set<String>())
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let isSecondPort = ["matchingPort", "previewPort", "sharedPortCookie", "streamSharedPort"].contains(name)
        let isStream = ["stream", "analytics", "rangeRefused", "hlsRangeRefused", "streamSharedPort"].contains(name)
        let isHLS = name == "hlsRangeRefused"
        let fallback = name == "grantRedirect" ? try await MediaCommand.run(Downloader.ffmpegURL, [
            "-v", "error", "-f", "lavfi", "-i", "color=s=160x90:d=1", "-c:v", "mpeg4", "-f", "matroska", "-"
        ]) : nil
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
                    if let fallback, headers.hasPrefix("get /fallback.mkv ") {
                        requests.withLock { _ = $0.insert("fallback") }
                        let response = "HTTP/1.1 200 OK\r\nContent-Length: \(fallback.count)\r\nConnection: close\r\n\r\n"
                        connection.send(content: Data(response.utf8) + fallback, completion: .contentProcessed { _ in connection.cancel() })
                        return
                    }
                    if name == "public" && (!headers.contains("\r\nreferer: https://player.example/watch\r\n") || headers.contains("private-fragment")) {
                        requests.withLock { _ = $0.insert("invalid-referrer") }
                    }
                    let isSignedIn = headers.contains("\r\ncookie: fixture=1\r\n")
                    let isRedirected = headers.hasPrefix("get /outside/episode.mpd ")
                    let isDestinationCookie = headers.contains("\r\ncookie: destination=1\r\n")
                    let access = headers.contains("\r\nrange: bytes=0-15\r\n") ? "prefix" : (isSignedIn ? "browser" : "public")
                    let outside = isDestinationCookie ? "destination" : (headers.contains("\r\ncookie:") ? "outside-cookie" : "outside-public")
                    requests.withLock { _ = $0.insert(isRedirected ? outside : access) }

                    var status = "200 OK"
                    var body = Self.manifest("episode")
                    if (name == "rangeRefused" || isHLS) && access == "prefix" {
                        status = "416 Range Not Satisfiable"
                        body = ""
                    } else if name == "analytics" && access == "prefix" {
                        status += "\r\nSet-Cookie: analytics=1; Path=/analytics/"
                    } else if isHLS {
                        body = headers.hasPrefix("get /watch/part.ts ") ? "ts" : "#EXTM3U\n#EXTINF:1,\npart.ts\n#EXT-X-ENDLIST"
                    } else if (name == "redirect" && isRedirected) || (name == "preview" && !isSignedIn) {
                        body = Self.manifest("preview")
                    } else if name == "login" && !isSignedIn {
                        status = "403 Forbidden"
                        body = ""
                    } else if name == "entity" {
                        body = "<!DOCTYPE MPD [<!ENTITY video 'episode'>]>" + Self.manifest("&video;")
                    } else if name == "grantRedirect" {
                        if isRedirected {
                            body = Self.manifest(headers.contains("grant=1") ? "episode" : "preview")
                        } else {
                            status = "302 Found\r\nLocation: \(location)"
                            if isSignedIn { status += "\r\nSet-Cookie: grant=1; Path=/outside/; HttpOnly" }
                            body = ""
                        }
                    } else if isRedirected && name == "loginRedirect" {
                        body = "<html><body>Sign in<MPD/></body></html>"
                    } else if isRedirected && name == "previewPort" && !isDestinationCookie {
                        body = Self.manifest("preview")
                    } else if !isRedirected && ((name == "redirect" && isSignedIn) || name == "matchingRedirect" || name == "loginRedirect" || isSecondPort) {
                        status = "302 Found\r\nLocation: \(location)"
                        body = ""
                    }
                    let type = isHLS ? "application/vnd.apple.mpegurl" : "application/dash+xml"
                    let response = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n\(body)"
                    connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
                }
            }
            connection.start(queue: .global())
            receive(Data())
        }
        let destination = isSecondPort ? try NWListener(using: parameters, on: .any) : nil
        defer { destination?.cancel() }
        let location: String
        if let destination {
            destination.newConnectionHandler = { respond($0, location: "/outside/episode.mpd") }
            let port = try await Self.start(destination)
            location = "http://localhost:\(port)/outside/episode.mpd"
        } else {
            location = "/outside/episode.mpd"
        }
        listener.newConnectionHandler = { respond($0, location: location) }
        let port = try await Self.start(listener)
        let address = isStream ? "stream" : "\(name).mpd"
        let url = try #require(URL(string: "http://localhost:\(port)/watch/\(address)"))
        let path = name == "sharedPortCookie" || name == "streamSharedPort" ? "/" : "/watch/"
        let cookie = try #require(HTTPCookie(properties: [.domain: "localhost", .path: path, .name: "fixture", .value: "1"]))
        let headers = name == "public" ? ["Referer": "https://player.example/watch#access_token=private-fragment"] : [:]
        var media = FoundMedia(url: url, kind: isStream ? .file : .dash, title: "Episode", headers: headers)
        if isStream && name != "stream" { media.formatHint = isHLS ? .hls : .dash }
        if isSecondPort {
            let destinationCookie = try #require(HTTPCookie(properties: [.domain: "localhost", .path: "/outside/", .name: "destination", .value: "1"]))
            media.replaceCookies([cookie, destinationCookie])
        } else {
            media.replaceCookies([cookie])
        }
        try #require(media.headers["Cookie"] == "fixture=1")

        if isHLS {
            let result = try await Downloader.probe(media)
            #expect(result.kind == .hls)
            #expect(result.hlsSelection?.video.segments.first?.url.lastPathComponent == "part.ts")
        } else if ["public", "stream", "analytics", "rangeRefused", "matchingRedirect", "matchingPort"].contains(name) {
            let result = try await Downloader.probe(media)
            #expect(result.url == url)
            #expect(result.kind == .dash)
            let access = try #require(result.dashAccess)
            #expect(access.headers["Cookie"] == nil)
        } else {
            await #expect(throws: (any Error).self) { _ = try await Downloader.probe(media) }
        }
        if name == "grantRedirect" {
            let output = FileManager.default.temporaryDirectory.appendingPathComponent("yoink-dash-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: output) }
            let sibling = try #require(URL(string: "/fallback.mkv", relativeTo: url)?.absoluteURL)
            media.alternatives = [FoundMedia(url: sibling, kind: .file, title: "Episode", headers: [:])]
            _ = try await Downloader.save(media, to: output, subtitleChoice: .init(languages: []), onAcquired: {}, onSubtitles: { _, _ in }, onProgress: { _ in })
            let inventory = try await MediaInventory.read(output)
            #expect(inventory.streams.contains { $0.codec_type == "video" })
            #expect(requests.withLock { $0.contains("fallback") })
        }
        let seen = requests.withLock { $0 }
        if isStream { #expect(seen.contains("prefix")) }
        if name == "streamSharedPort" {
            #expect(seen == ["prefix"])
        } else {
            if name != "login" { #expect(seen.contains("browser")) }
            if name != "redirect" && !isHLS { #expect(seen.contains("public")) }
        }
        if ["matchingRedirect", "loginRedirect", "matchingPort", "previewPort"].contains(name) { #expect(seen.contains("outside-public")) }
        #expect(seen.contains("destination") == (name == "matchingPort" || name == "previewPort"))
        #expect(!seen.contains("outside-cookie"))
        #expect(!seen.contains("invalid-referrer"))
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
        defer { ManifestProtocol.requests.withLock { $0.removeAll() } }
        for name in ["preview", "shared", "downgrade", "matching"] {
            ManifestProtocol.requests.withLock { $0.removeAll() }
            let url = try #require(URL(string: "https://player.dash.invalid/watch/\(name).mpd"))
            let source = try #require(HTTPCookie(properties: [.domain: "player.dash.invalid", .path: "/", .name: "source", .value: "1", .secure: "TRUE"]))
            let domain = name == "shared" ? ".dash.invalid" : "cdn.dash.invalid"
            let destination = try #require(HTTPCookie(properties: [.domain: domain, .path: "/media/", .name: "destination", .value: "1", .secure: "TRUE"]))
            var media = FoundMedia(url: url, kind: .dash, title: "Episode", headers: [:])
            media.replaceCookies([source, destination])
            if name == "matching" {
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
            if name == "matching" || name == "preview" {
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
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !isSource {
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
