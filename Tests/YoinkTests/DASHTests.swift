import Foundation
import Network
import os
import Testing
@testable import Yoink

struct DASHTests {
    @Test(arguments: ["public", "preview", "login", "redirect", "matchingRedirect"])
    func probeRequiresTheSamePublicManifest(_ name: String) async throws {
        let requests = OSAllocatedUnfairLock(initialState: Set<String>())
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
        defer { listener.cancel() }
        listener.newConnectionHandler = { connection in
            @Sendable func receive(_ prefix: Data) {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 8192 - prefix.count) { data, _, _, _ in
                    guard let data, !data.isEmpty else { return connection.cancel() }
                    let request = prefix + data
                    let headers = String(decoding: request, as: UTF8.self).lowercased()
                    guard headers.contains("\r\n\r\n") else {
                        if request.count < 8192 { receive(request) } else { connection.cancel() }
                        return
                    }
                    let isSignedIn = headers.contains("\r\ncookie: fixture=1\r\n")
                    let isRedirected = headers.hasPrefix("get /outside.mpd ")
                    let access = isSignedIn ? "browser" : "public"
                    let outside = headers.contains("\r\ncookie:") ? "outside-cookie" : "outside-public"
                    requests.withLock { _ = $0.insert(isRedirected ? outside : access) }

                    var status = "200 OK"
                    var body = Self.manifest("episode")
                    if (name == "redirect" && isRedirected) || (name == "preview" && !isSignedIn) {
                        body = Self.manifest("preview")
                    } else if name == "login" && !isSignedIn {
                        status = "403 Forbidden"
                        body = ""
                    } else if (name == "redirect" && isSignedIn) || (name == "matchingRedirect" && !isRedirected) {
                        status = "302 Found\r\nLocation: /outside.mpd"
                        body = ""
                    }
                    let response = "HTTP/1.1 \(status)\r\nContent-Type: application/dash+xml\r\nContent-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n\(body)"
                    connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
                }
            }
            connection.start(queue: .global())
            receive(Data())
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
        let url = try #require(URL(string: "http://localhost:\(port)/watch/\(name).mpd"))
        let cookie = try #require(HTTPCookie(properties: [.domain: "localhost", .path: "/watch/", .name: "fixture", .value: "1"]))
        var media = FoundMedia(url: url, kind: .dash, title: "Episode", headers: [:])
        media.replaceCookies([cookie])
        try #require(media.headers["Cookie"] == "fixture=1")

        if name == "public" || name == "matchingRedirect" {
            let result = try await Downloader.probe(media)
            #expect(result.url == url)
        } else {
            await #expect(throws: (any Error).self) { _ = try await Downloader.probe(media) }
        }
        let seen = requests.withLock { $0 }
        if name != "login" { #expect(seen.contains("browser")) }
        if name != "redirect" { #expect(seen.contains("public")) }
        if name == "matchingRedirect" { #expect(seen.contains("outside-public")) }
        #expect(!seen.contains("outside-cookie"))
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
