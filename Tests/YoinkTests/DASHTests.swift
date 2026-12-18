import Foundation
import Network
import os
import Testing
@testable import Yoink

struct DASHTests {
    @Test(arguments: ["public", "preview", "login", "redirect", "matchingRedirect", "loginRedirect", "matchingPort", "previewPort", "sharedPortCookie", "entity"])
    func probeRequiresTheSamePublicManifest(_ name: String) async throws {
        let requests = OSAllocatedUnfairLock(initialState: Set<String>())
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let isSecondPort = ["matchingPort", "previewPort", "sharedPortCookie"].contains(name)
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
                    let isSignedIn = headers.contains("\r\ncookie: fixture=1\r\n")
                    let isRedirected = headers.hasPrefix("get /outside/episode.mpd ")
                    let isDestinationCookie = headers.contains("\r\ncookie: destination=1\r\n")
                    let access = isSignedIn ? "browser" : "public"
                    let outside = isDestinationCookie ? "destination" : (headers.contains("\r\ncookie:") ? "outside-cookie" : "outside-public")
                    requests.withLock { _ = $0.insert(isRedirected ? outside : access) }

                    var status = "200 OK"
                    var body = Self.manifest("episode")
                    if (name == "redirect" && isRedirected) || (name == "preview" && !isSignedIn) {
                        body = Self.manifest("preview")
                    } else if name == "login" && !isSignedIn {
                        status = "403 Forbidden"
                        body = ""
                    } else if name == "entity" {
                        body = "<!DOCTYPE MPD [<!ENTITY video 'episode'>]>" + Self.manifest("&video;")
                    } else if isRedirected && name == "loginRedirect" {
                        body = "<html><body>Sign in<MPD/></body></html>"
                    } else if isRedirected && name == "previewPort" && !isDestinationCookie {
                        body = Self.manifest("preview")
                    } else if !isRedirected && ((name == "redirect" && isSignedIn) || name == "matchingRedirect" || name == "loginRedirect" || isSecondPort) {
                        status = "302 Found\r\nLocation: \(location)"
                        body = ""
                    }
                    let response = "HTTP/1.1 \(status)\r\nContent-Type: application/dash+xml\r\nContent-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n\(body)"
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
        let url = try #require(URL(string: "http://localhost:\(port)/watch/\(name).mpd"))
        let path = name == "sharedPortCookie" ? "/" : "/watch/"
        let cookie = try #require(HTTPCookie(properties: [.domain: "localhost", .path: path, .name: "fixture", .value: "1"]))
        var media = FoundMedia(url: url, kind: .dash, title: "Episode", headers: [:])
        if isSecondPort {
            let destinationCookie = try #require(HTTPCookie(properties: [.domain: "localhost", .path: "/outside/", .name: "destination", .value: "1"]))
            media.replaceCookies([cookie, destinationCookie])
        } else {
            media.replaceCookies([cookie])
        }
        try #require(media.headers["Cookie"] == "fixture=1")

        if name == "public" || name == "matchingRedirect" || name == "matchingPort" {
            let result = try await Downloader.probe(media)
            #expect(result.url == url)
        } else {
            await #expect(throws: (any Error).self) { _ = try await Downloader.probe(media) }
        }
        let seen = requests.withLock { $0 }
        if name != "login" { #expect(seen.contains("browser")) }
        if name != "redirect" { #expect(seen.contains("public")) }
        if ["matchingRedirect", "loginRedirect", "matchingPort", "previewPort"].contains(name) { #expect(seen.contains("outside-public")) }
        #expect(seen.contains("destination") == (name == "matchingPort" || name == "previewPort"))
        #expect(!seen.contains("outside-cookie"))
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
