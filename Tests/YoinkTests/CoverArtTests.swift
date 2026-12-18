import Foundation
import Testing
@testable import Yoink

@Suite(.serialized)
struct CoverArtTests {
    @Test func originalSpanishCaptionsSurviveMP4StagingWithTwoLetterAudioLanguage() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("yoink-captions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let caption = directory.appendingPathComponent("source.srt")
        let video = directory.appendingPathComponent("source.mkv")
        let output = directory.appendingPathComponent("saved.mp4")
        try "1\n00:00:00,200 --> 00:00:00,800\nHola\n".write(to: caption, atomically: true, encoding: .utf8)
        _ = try await MediaCommand.run(Downloader.ffmpegURL, [
            "-v", "error", "-f", "lavfi", "-i", "color=s=64x64:d=1", "-f", "lavfi", "-i", "anullsrc=r=16000:cl=mono:d=1", "-i", caption.path,
            "-c:v", "mpeg4", "-c:a", "alac", "-c:s", "srt", "-metadata:s:a:0", "language=es", "-metadata:s:s:0", "language=spa", video.path
        ])

        try #require(URLProtocol.registerClass(CoverArtProtocol.self))
        defer { URLProtocol.unregisterClass(CoverArtProtocol.self) }
        let base = try #require(URL(string: "https://cover-art.invalid"))
        let media = FoundMedia(url: base.appendingPathComponent(video.path), kind: .file, title: "Fixture", headers: [:], fileLayout: .whole)
        let warning = try await Downloader.save(media, to: output, subtitleChoice: .init(languages: .original, isGenerationEnabled: false), onAcquired: {}, onSubtitles: { _, _ in }, onProgress: { _ in })
        #expect(warning == nil)
        let captions = try await MediaCommand.run(Downloader.ffmpegURL, ["-v", "error", "-i", output.path, "-map", "0:s:m:language:spa", "-f", "srt", "-"])
        let cues = try WebCaptions.cues(String(decoding: captions, as: UTF8.self), videoStart: 0, segmentStart: 0)
        #expect(cues == [SubtitleCue(start: 200, end: 800, text: "Hola")])
    }

    @Test func coverArtEmptyVideoAndIncompatibleStreamsFallBackToMP4CompatibleSibling() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("yoink-cover-art-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let audio = directory.appendingPathComponent("audio.mp4")
        let cover = directory.appendingPathComponent("cover.mp4")
        let vp8 = directory.appendingPathComponent("vp8.ivf")
        let proRes = directory.appendingPathComponent("prores.mov")
        let trueHD = directory.appendingPathComponent("truehd.mkv")
        let emptyVideo = directory.appendingPathComponent("empty-video.mkv")
        let video = directory.appendingPathComponent("video.mp4")
        let output = directory.appendingPathComponent("saved.mp4")
        _ = try await MediaCommand.run(Downloader.ffmpegURL, [
            "-v", "error", "-f", "lavfi", "-i", "anullsrc=r=16000:cl=mono:d=1", "-f", "lavfi", "-i", "color=s=64x64:r=1:d=1",
            "-map", "0:a", "-map", "1:v", "-c:a", "aac", "-c:v", "mjpeg", "-disposition:v:0", "attached_pic", audio.path,
            "-map", "1:v", "-c:v", "mjpeg", "-disposition:v:0", "attached_pic", cover.path
        ])
        let fixture = try await MediaInventory.read(audio)
        try #require(fixture.streams.compactMap(\.codec_name).sorted() == ["aac", "mjpeg"])
        let vp8Frame = try #require(Data(base64Encoded: "REtJRgAAIABWUDgwEAAQAAEAAAABAAAAAQAAAAAAAAAfAAAAAAAAAAAAAAAQAgCdASoQABAAAEcIhYWImYSIAgIADA1gAP7/q1CA"))
        try vp8Frame.write(to: vp8)
        _ = try await MediaCommand.run(Downloader.ffmpegURL, [
            "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=160x90:d=1", "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=1",
            "-an", "-c:v", "mpeg4", video.path,
            "-an", "-frames:v", "1", "-c:v", "prores", "-pix_fmt", "yuv422p10le", proRes.path,
            "-c:v", "mpeg4", "-c:a", "truehd", "-strict:a", "-2", trueHD.path,
            "-c:v", "mpeg4", "-bsf:v", "noise=drop=1", "-c:a", "aac", emptyVideo.path
        ])
        let emptyFixture = try await MediaInventory.read(emptyVideo)
        try #require(emptyFixture.streams.compactMap(\.codec_name).sorted() == ["aac", "mpeg4"])

        try #require(URLProtocol.registerClass(CoverArtProtocol.self))
        defer { URLProtocol.unregisterClass(CoverArtProtocol.self) }
        let base = try #require(URL(string: "https://cover-art.invalid"))
        func source(_ file: URL) -> FoundMedia {
            FoundMedia(url: base.appendingPathComponent(file.path), kind: .file, title: "Fixture", headers: [:], fileLayout: .whole)
        }
        func save(_ media: FoundMedia) async throws {
            _ = try await Downloader.save(media, to: output, subtitleChoice: .init(languages: []), onAcquired: {}, onSubtitles: { _, _ in }, onProgress: { _ in })
        }

        var media = source(audio)
        do {
            try await save(media)
            Issue.record("Saved the cover art as video")
        } catch YoinkError.noVideo {}
        #expect(!FileManager.default.fileExists(atPath: output.path))

        media.alternatives = [source(cover), source(vp8), source(proRes), source(trueHD), source(emptyVideo), source(video)]
        try await save(media)
        let saved = try await MediaInventory.read(output)
        #expect(saved.streams.compactMap(\.codec_name) == ["mpeg4"])
    }
}

private final class CoverArtProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "cover-art.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else { throw URLError(.badURL) }
            let data = try Data(contentsOf: URL(fileURLWithPath: url.path))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
