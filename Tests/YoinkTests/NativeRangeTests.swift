import Foundation
import Network
import Testing
@testable import Yoink

struct NativeRangeTests {
    @Test(arguments: [("16-31", 16), ("0-15", 15), ("0-15", 17)])
    func probeRejectsShiftedOrWrongLengthPrefix(range: String, length: Int) async throws {
        let sample = "206 Partial Content\r\nContent-Range: bytes \(range)/64\r\nContent-Length: \(length)"
        let (listener, source) = try await serve(sample: sample, length: length)
        defer { listener.cancel() }

        await #expect(throws: Downloader.InvalidRange.self) { _ = try await Downloader.probe(source) }
    }

    @Test(arguments: [("32-47", 16), ("16-31", 15), ("16-31", 17), (nil, 64)] as [(String?, Int)])
    func validProbeDoesNotExcuseShiftedTruncatedOversizedOrIgnoredRange(range: String?, length: Int) async throws {
        let payload = range.map { "206 Partial Content\r\nContent-Range: bytes \($0)/64" } ?? "200 OK"
        let (listener, source) = try await serve(sample: "206 Partial Content\r\nContent-Range: bytes 0-15/64", length: 16, payload: payload, payloadLength: length)
        defer { listener.cancel() }
        let media = try await Downloader.probe(source)
        try #require(media.fileLayout == .ranges(64))

        await #expect(throws: Downloader.InvalidRange.self) {
            _ = try await Downloader.get(media, media.url, range: 16..<32, fileSize: 64)
        }
    }

    @Test
    func validProbeDoesNotAllowUnsolicitedPartialHLSObjects() async throws {
        let (listener, source) = try await serve(sample: "206 Partial Content\r\nContent-Range: bytes 0-1/64", length: 2,
                                                 payload: "206 Partial Content\r\nContent-Range: bytes 0-15/64", payloadLength: 16)
        defer { listener.cancel() }
        let playlist = source.url.deletingLastPathComponent().appendingPathComponent("video.m3u8")
        let media = try await Downloader.probe(FoundMedia(url: playlist, kind: .hls, title: "Video", headers: [:]))
        let track = try #require(media.hlsSelection?.video)
        let initialization = try #require(track.initSegment)
        let segment = try #require(track.segments.first)
        for object in [initialization, segment] {
            await #expect(throws: Downloader.InvalidRange.self) {
                _ = try await Downloader.get(media, object.url, range: object.byteRange)
            }
        }
    }

    @Test(arguments: [true, false])
    func saveRejectsVersionChangeFromPrefixOrBetweenPieces(isPrefixTagged: Bool) async throws {
        let tag = isPrefixTagged ? "\r\nETag: \"old\"" : ""
        let (listener, source) = try await serve(sample: "206 Partial Content\r\nContent-Range: bytes 0-15/524288\(tag)", length: 16, isPrefixTagged: isPrefixTagged)
        defer { listener.cancel() }
        let media = try await Downloader.probe(source)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("yoink-native-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: output) }
        await #expect(throws: Downloader.InvalidRange.self) {
            _ = try await Downloader.save(media, to: output, subtitleChoice: .init(languages: []), onAcquired: {}, onSubtitles: { _, _ in }, onProgress: { _ in })
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(!FileManager.default.fileExists(atPath: output.appendingPathExtension("part").path))
    }

    private func serve(sample: String, length: Int, payload: String? = nil, payloadLength: Int = 0, isPrefixTagged: Bool? = nil) async throws -> (NWListener, FoundMedia) {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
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
                    let response: (String, Data)
                    if headers.hasPrefix("get /video.m3u8 ") {
                        let playlist = "#EXTM3U\n#EXT-X-MAP:URI=\"init.mp4\"\n#EXTINF:1,\nsegment.m4s\n#EXT-X-ENDLIST"
                        response = ("200 OK", Data(playlist.utf8))
                    } else if headers.contains("\r\nrange: bytes=0-15\r\n") || headers.contains("\r\nrange: bytes=0-1\r\n") {
                        response = (sample, Data(repeating: 0x42, count: length))
                    } else if let isPrefixTagged, let match = headers.firstMatch(of: #/range: bytes=([0-9]+)-([0-9]+)/#),
                              let start = Int(match.1), let end = Int(match.2), start <= end, end < 524288 {
                        let tag = !isPrefixTagged && start == 0 ? "old" : "new"
                        response = ("206 Partial Content\r\nContent-Range: bytes \(start)-\(end)/524288\r\nETag: \"\(tag)\"", Data(repeating: tag == "old" ? 0x42 : 0x43, count: end - start + 1))
                    } else if let payload, headers.contains("\r\nrange: bytes=16-31\r\n") || !headers.contains("\r\nrange:") {
                        response = (payload, Data(repeating: 0x42, count: payloadLength))
                    } else {
                        response = ("400 Bad Request", Data())
                    }
                    var bytes = Data("HTTP/1.1 \(response.0)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
                    bytes.append(response.1)
                    connection.send(content: bytes, completion: .contentProcessed { _ in connection.cancel() })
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
        let url = try #require(URL(string: "http://localhost:\(port)/video.mp4"))
        return (listener, FoundMedia(url: url, kind: .file, title: "Video", headers: [:]))
    }
}
