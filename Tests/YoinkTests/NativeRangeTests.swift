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

    private func serve(sample: String, length: Int, payload: String? = nil, payloadLength: Int = 0) async throws -> (NWListener, FoundMedia) {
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
                    let response: (String, Int)
                    if headers.contains("\r\nrange: bytes=0-15\r\n") {
                        response = (sample, length)
                    } else if let payload, headers.contains("\r\nrange: bytes=16-31\r\n") {
                        response = (payload, payloadLength)
                    } else {
                        response = ("400 Bad Request", 0)
                    }
                    var bytes = Data("HTTP/1.1 \(response.0)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
                    bytes.append(Data(repeating: 0x42, count: response.1))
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
