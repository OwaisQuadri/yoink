import Foundation

@MainActor
final class ProgressTracker {
    private let onProgress: @MainActor (Double) -> Void
    private var done = 0
    var total = 0

    init(onProgress: @escaping @MainActor (Double) -> Void) {
        self.onProgress = onProgress
    }

    func advance() {
        done += 1
        if total > 0 { onProgress(min(Double(done) / Double(total), 1)) }
    }
}

enum Downloader {
    enum FileLayout: Equatable {
        case wholeFile(strongETag: String?)
        case ranges(Int, strongETag: String? = nil)

        static let whole = FileLayout.wholeFile(strongETag: nil)
    }

    typealias Response = (data: Data, total: Int?, isPartial: Bool, url: URL, strongETag: String?)

    static func strongETag(_ header: String?) -> String? {
        guard let tag = header?.trimmingCharacters(in: CharacterSet(charactersIn: " \t")),
              tag.wholeMatch(of: #/"[\x21\x23-\x7E\x80-\xFF]*"/#) != nil else { return nil }
        return tag
    }

    struct InvalidRange: LocalizedError {
        var errorDescription: String? { "The video server returned the wrong byte range" }
    }

    private static let directRequests = 16
    private static let rangeSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.httpMaximumConnectionsPerHost = directRequests
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    struct RequestedRange: Sendable {
        enum Purpose: Sendable { case payload, sample, sourcePrefix }

        let range: Range<Int>
        let purpose: Purpose
        let fileSize: Int?
        var isSample: Bool { purpose != .payload }

        init(_ range: Range<Int>, purpose: Purpose, fileSize: Int?) throws {
            guard range.lowerBound >= 0, !range.isEmpty, purpose != .sourcePrefix || range.lowerBound == 0 else { throw InvalidRange() }
            self.range = range
            self.purpose = purpose
            self.fileSize = fileSize
        }

        var header: String { "bytes=\(range.lowerBound)-\(range.upperBound - 1)" }

        func validate(status: Int, contentRange: String?, contentLength: String?) throws -> (length: Int, total: Int?) {
            if status == 200, isSample, range.lowerBound == 0 { return (range.count, nil) }
            guard status == 206,
                  let match = contentRange?.lowercased().wholeMatch(of: #/bytes ([0-9]+)-([0-9]+)/([0-9]+|\*)/#),
                  Int(match.1) == range.lowerBound, let end = Int(match.2) else { throw InvalidRange() }
            let total = Int(match.3)
            guard match.3 == "*" || total != nil, fileSize == nil || fileSize == total else { throw InvalidRange() }
            let upperBound = isSample ? min(range.upperBound, total ?? range.upperBound) : range.upperBound
            let length = upperBound - range.lowerBound
            guard length > 0, end == upperBound - 1, upperBound <= (total ?? Int.max),
                  contentLength.map({ Int($0) == length }) ?? true else { throw InvalidRange() }
            return (length, total)
        }
    }

    static func isNetworkURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return url.host?.isEmpty == false && url.user == nil && url.password == nil
    }

    private struct NativeAccessChange: Error {
        let cookies: [HTTPCookie]
    }

    static func sameOrigin(_ url: URL, _ other: URL) -> Bool {
        url.scheme?.lowercased() == other.scheme?.lowercased() && url.host?.lowercased() == other.host?.lowercased() && url.port == other.port
    }

    private static func nativeHeaders(_ media: FoundMedia, for url: URL) -> [String: String] {
        guard sameOrigin(media.url, url), let cookies = media.probeAccess?.nativeCookieStorage?.cookies(for: url),
              !cookies.isEmpty else { return media.requestHeaders(for: url) }
        var scoped = media
        scoped.cookies += cookies
        return scoped.requestHeaders(for: url)
    }

    static func issuedCookies(_ response: HTTPURLResponse) throws -> [HTTPCookie] {
        guard let header = response.value(forHTTPHeaderField: "Set-Cookie"), let url = response.url else { return [] }
        let issued = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: url)
        guard !issued.isEmpty else { throw YoinkError.noVideo }
        return issued
    }

    enum NativeAccess { case verifyOnly, probe, save }

    static func checkAccess(_ issued: [HTTPCookie], from url: URL, for media: FoundMedia, access: NativeAccess, route: DASHAccess.Redirects, redirect: URL? = nil) throws {
        guard !issued.isEmpty else { return }
        let storage = media.probeAccess?.nativeCookieStorage
        var updated = media
        updated.cookies += (storage?.cookies ?? []) + issued
        var targets: Set<URL> = [url, media.url]
        if let probe = media.probeAccess { targets.formUnion(probe.cookieHeaders.keys) }
        if let redirect { targets.insert(redirect) }
        let isChanged = targets.contains { (updated.requestHeaders(for: $0)["Cookie"] ?? "") != (nativeHeaders(media, for: $0)["Cookie"] ?? "") }
        guard access != .verifyOnly, route.isSameOrigin(as: redirect ?? url), sameOrigin(url, media.url),
              issued.allSatisfy({ $0.domain.lowercased() == url.host?.lowercased() }) else {
            if isChanged { throw YoinkError.noVideo }
            return
        }
        if isChanged {
            guard access == .probe else { throw YoinkError.noVideo }
            throw NativeAccessChange(cookies: issued)
        }
        for cookie in issued { storage?.setCookie(cookie) }
    }

    private enum RequestPolicy { case source, destination, file, payload }

    private struct NativeRoute {
        var policy: RequestPolicy
        var redirects = DASHAccess.Redirects()
        var destination: (url: URL, cookie: String)?

        mutating func headers(_ media: FoundMedia, for target: URL) throws -> [String: String] {
            if redirects.isSameOrigin(as: target) { return Downloader.nativeHeaders(media, for: target) }
            let allowed = try DASHAccess.redirectCookie(for: target, media: media, visited: redirects.visited)
            var headers = MediaInventory.pageHeaders(media.headers)
            switch policy {
            case .source:
                destination = allowed.map { (target, $0) }
            case .file:
                let checked = media.probeAccess?.cookieHeaders[target]
                guard checked == allowed || checked == "" else { throw YoinkError.noVideo }
                headers["Cookie"] = checked == "" ? nil : allowed
            case .payload, .destination:
                headers["Cookie"] = allowed
            }
            return headers
        }
    }

    private class RequestDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let media: FoundMedia?
        let isProbe: Bool
        private(set) var route: NativeRoute
        private var redirectError: Error?

        init(media: FoundMedia? = nil, isProbe: Bool = false, route: NativeRoute = NativeRoute(policy: .payload)) {
            self.media = media
            self.isProbe = isProbe
            self.route = route
        }

        func checkAccess(_ response: HTTPURLResponse) throws {
            if let redirectError { throw redirectError }
            guard let media, let url = response.url, !(300..<400).contains(response.statusCode) else { return }
            try Downloader.checkAccess(Downloader.issuedCookies(response), from: url, for: media, access: isProbe ? .probe : .save, route: route.redirects)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
            guard let target = request.url, Downloader.isNetworkURL(target) else { return nil }
            var request = request
            request.httpShouldHandleCookies = false
            request.setValue(nil, forHTTPHeaderField: "Cookie")
            guard let media else { return request }
            let cookie: String?
            do {
                guard route.policy != .destination,
                      try route.redirects.next(response, for: media, access: isProbe ? .probe : .save) == target else { return nil }
                cookie = try route.headers(media, for: target)["Cookie"]
            } catch {
                redirectError = error
                return nil
            }
            if isProbe || route.policy == .source { media.probeAccess?.record(target, cookie: cookie) }
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
            return request
        }
    }

    private final class RangeReceiver: RequestDelegate, URLSessionDataDelegate, @unchecked Sendable {
        struct RefusedPrefix: Error {}
        let chunks = AsyncThrowingStream<Data, Error>.makeStream()
        private let requested: RequestedRange
        private var remaining = 0

        init(_ requested: RequestedRange, media: FoundMedia, isProbe: Bool, route: NativeRoute) {
            self.requested = requested
            super.init(media: media, isProbe: isProbe, route: route)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            do {
                guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                try checkAccess(http)
                if http.statusCode == 416 {
                    if requested.purpose == .sourcePrefix { throw RefusedPrefix() }
                    throw InvalidRange()
                }
                if http.statusCode == 206, dataTask.originalRequest?.value(forHTTPHeaderField: "Range") == nil { throw InvalidRange() }
                guard (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
                remaining = try requested.validate(
                    status: http.statusCode,
                    contentRange: http.value(forHTTPHeaderField: "Content-Range"),
                    contentLength: http.value(forHTTPHeaderField: "Content-Length")
                ).length
                completionHandler(.allow)
            } catch {
                chunks.continuation.finish(throwing: error)
                completionHandler(.cancel)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            if data.count >= remaining, (dataTask.response as? HTTPURLResponse)?.statusCode == 200 {
                chunks.continuation.yield(data.prefix(remaining))
                chunks.continuation.finish()
                dataTask.cancel()
                return
            }
            guard data.count <= remaining else {
                chunks.continuation.finish(throwing: InvalidRange())
                dataTask.cancel()
                return
            }
            remaining -= data.count
            chunks.continuation.yield(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if error == nil, remaining != 0, (task.response as? HTTPURLResponse)?.statusCode == 206 {
                chunks.continuation.finish(throwing: InvalidRange())
            } else {
                chunks.continuation.finish(throwing: error)
            }
        }
    }

    private static func parallelRequests(_ media: FoundMedia) -> Int {
        guard media.fetcher == nil else { return 4 }
        return media.kind == .file ? directRequests : 8
    }

    static var ffmpegURL: URL {
        MediaCommand.tool("ffmpeg")
    }

    private static func fetch(_ media: FoundMedia, _ url: URL, headers: [String: String], requested: RequestedRange?, isProbe: Bool, route: NativeRoute) async throws -> (data: Data, response: HTTPURLResponse, route: NativeRoute) {
        func validated(_ response: URLResponse, delegate: RequestDelegate? = nil) throws -> HTTPURLResponse {
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            try delegate?.checkAccess(http)
            guard (200..<300).contains(http.statusCode) else {
                throw YoinkError.downloadFailed("The video server refused the request")
            }
            if requested == nil, http.statusCode != 200 { throw InvalidRange() }
            return http
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: isProbe ? 10 : 30)
        request.httpShouldHandleCookies = false
        request.setValue(Sniffer.userAgent, forHTTPHeaderField: "User-Agent")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let requested { request.setValue(requested.header, forHTTPHeaderField: "Range") }
        var lastError: Error = YoinkError.downloadFailed("Download failed")
        for attempt in 0..<(isProbe ? 2 : 3) {
            try Task.checkCancellation()
            if !isProbe, attempt > 0 { try await Task.sleep(for: .seconds(attempt)) }
            do {
                if let requested {
                    let receiver = RangeReceiver(requested, media: media, isProbe: isProbe, route: route)
                    let session = requested.isSample ? URLSession.shared : rangeSession
                    let task = session.dataTask(with: request)
                    task.delegate = receiver
                    task.resume()
                    defer { task.cancel() }
                    var data = Data(capacity: min(requested.range.count, 5 << 20))
                    for try await chunk in receiver.chunks.stream { data.append(chunk) }
                    try Task.checkCancellation()
                    guard !data.isEmpty else { throw InvalidRange() }
                    guard let response = task.response else { throw URLError(.badServerResponse) }
                    return (data, try validated(response), receiver.route)
                }
                let delegate = RequestDelegate(media: media, isProbe: isProbe, route: route)
                let (data, response) = try await URLSession.shared.data(for: request, delegate: delegate)
                try Task.checkCancellation()
                return (data, try validated(response, delegate: delegate), delegate.route)
            } catch is RangeReceiver.RefusedPrefix {
                guard attempt == 0 else { throw InvalidRange() }
                request.setValue(nil, forHTTPHeaderField: "Range")
            } catch YoinkError.noVideo {
                throw YoinkError.noVideo
            } catch let error as InvalidRange {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                if isProbe { throw error }
                lastError = error
            }
        }
        throw lastError
    }

    static func firstUnreachableHost(_ urls: [URL]) async -> String? {
        var hosts = Set<String>()
        let tested = urls.filter { hosts.insert($0.host ?? "").inserted }
        let failed = await withTaskGroup(of: (index: Int, host: String?)?.self) { group in
            for (index, url) in tested.enumerated() {
                group.addTask {
                    var request = URLRequest(url: url, timeoutInterval: 8)
                    request.httpMethod = "HEAD"
                    request.httpShouldHandleCookies = false
                    request.setValue(Sniffer.userAgent, forHTTPHeaderField: "User-Agent")
                    do {
                        _ = try await URLSession.shared.data(for: request, delegate: RequestDelegate())
                        return nil
                    } catch let error as URLError where error.code == .appTransportSecurityRequiresSecureConnection {
                        return nil
                    } catch {
                        return (index, (error as? URLError)?.failingURL?.host ?? url.host)
                    }
                }
            }
            return await group.compactMap { $0 }.min { $0.index < $1.index }
        }
        return failed?.host
    }

    static func get(_ media: FoundMedia, _ url: URL, range: Range<Int>? = nil, isProbe: Bool = false, isSample: Bool = false, fileSize: Int? = nil, route: [URL] = []) async throws -> (data: Data, total: Int?, isPartial: Bool) {
        let result = try await getResponse(media, url, range: range, isProbe: isProbe, purpose: isSample ? .sample : .payload, fileSize: fileSize, route: route)
        return (result.data, result.total, result.isPartial)
    }

    private static func getResponse(_ media: FoundMedia, _ url: URL, range: Range<Int>? = nil, isProbe: Bool = false, purpose: RequestedRange.Purpose = .payload, fileSize: Int? = nil, route: [URL] = []) async throws -> Response {
        var route = route
        return try await getResponse(media, url, range: range, isProbe: isProbe, purpose: purpose, fileSize: fileSize, isSourceRequest: false, route: &route)
    }

    private static func getResponse(_ media: FoundMedia, _ url: URL, range: Range<Int>? = nil, isProbe: Bool = false, purpose: RequestedRange.Purpose = .payload, fileSize: Int? = nil, isSourceRequest: Bool, route: inout [URL]) async throws -> Response {
        guard isNetworkURL(url) else { throw YoinkError.noVideo }
        let requested = try range.map { try RequestedRange($0, purpose: purpose, fileSize: fileSize) }
        if let fetcher = media.fetcher {
            if isProbe { media.probeAccess?.record(url, cookie: media.requestHeaders(for: url)["Cookie"]) }
            var lastError: Error = YoinkError.downloadFailed("Download failed")
            for attempt in 0..<(isProbe ? 1 : 3) {
                try Task.checkCancellation()
                if attempt > 0 { try await Task.sleep(for: .seconds(attempt)) }
                do {
                    let result = try await fetcher.fetchResponse(url, requested: requested, timeout: isProbe ? 10 : 120, isSourceRequest: isSourceRequest) { target in
                        guard isProbe else { return }
                        media.probeAccess?.recordBrowserRedirect(sameOrigin: (isSourceRequest || purpose == .sourcePrefix) ? url : fetcher.credentialOrigin)
                        if target != url { media.probeAccess?.record(target, cookie: media.requestHeaders(for: target)["Cookie"]) }
                    }
                    try Task.checkCancellation()
                    return result
                } catch let error as InvalidRange {
                    try Task.checkCancellation()
                    throw error
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    lastError = error
                }
            }
            throw lastError
        }
        let policy: RequestPolicy = if isSourceRequest || purpose == .sourcePrefix { .source }
            else if media.kind == .file && url == media.url { .file }
            else { .payload }
        var request = NativeRoute(policy: policy, redirects: .init(visited: route))
        let directHeaders = try request.headers(media, for: url)
        if isProbe { media.probeAccess?.record(url, cookie: directHeaders["Cookie"]) }
        var result = try await fetch(media, url, headers: directHeaders, requested: requested, isProbe: isProbe, route: request)
        if let destination = result.route.destination, try prefixKind(result.data) == (requested == nil ? .hls : .file) {
            guard result.response.url == destination.url else { throw YoinkError.noVideo }
            var headers = MediaInventory.pageHeaders(media.headers)
            headers["Cookie"] = destination.cookie
            media.probeAccess?.record(destination.url, cookie: destination.cookie)
            result.route.policy = .destination
            result = try await fetch(media, destination.url, headers: headers, requested: requested, isProbe: isProbe, route: result.route)
            guard result.response.url == destination.url else { throw YoinkError.noVideo }
        }
        let (data, response, _) = result
        let target = response.url ?? url
        guard isNetworkURL(target) else { throw YoinkError.noVideo }
        if isSourceRequest { route = result.route.redirects.visited + [target] }
        let total = (response.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last).flatMap { Int($0) }
        return (data, total, response.statusCode == 206, target, strongETag(response.value(forHTTPHeaderField: "ETag")))
    }

    @discardableResult
    static func probe(_ media: FoundMedia) async throws -> FoundMedia {
        var media = media
        let access = media.probeAccess ?? ProbeAccess()
        guard media.fetcher == nil || !access.isNativeAccessChanged else { throw YoinkError.noVideo }
        media.probeAccess = access
        do {
            return try await probeCurrentAccess(media)
        } catch let change as NativeAccessChange {
            try Task.checkCancellation()
            guard access.beginNativeRefresh(), let storage = access.nativeCookieStorage else { throw YoinkError.noVideo }
            let previous = nativeHeaders(media, for: media.url)["Cookie"]
            for cookie in change.cookies { storage.setCookie(cookie) }
            if previous != nativeHeaders(media, for: media.url)["Cookie"] { media.kind = .file }
            do { return try await probeCurrentAccess(media) }
            catch is NativeAccessChange { throw YoinkError.noVideo }
        }
    }

    private static func probeCurrentAccess(_ media: FoundMedia) async throws -> FoundMedia {
        var media = media
        if let hint = media.formatHint, hint != media.kind { media.kind = .file }
        if media.kind == .file {
            switch try await fileSample(media, isProbe: true) {
            case .file(let layout): media.fileLayout = layout
            case .hls: media.kind = .hls
            case .dash: media.kind = .dash
            }
        }
        switch media.kind {
        case .file: return media
        case .hls:
            var selection = try await resolveHLS(media, isProbe: true)
            guard let first = selection.video.segments.first else { throw YoinkError.noVideo }
            let range = first.byteRange?.prefix(2) ?? 0..<2
            guard !range.isEmpty else { throw YoinkError.noVideo }
            let sample = try await getResponse(media, first.url, range: range, isProbe: true, purpose: first.byteRange == nil ? .sample : .payload, route: selection.videoRoute)
            selection.video.fileETag = sample.strongETag
            selection.video.sampleURL = sample.url
            selection.video.sampleTotal = sample.total
            selection.video.sampleEnd = range.lowerBound + sample.data.count
            media.hlsSelection = selection
        case .dash:
            media.dashAccess = try await DASHAccess.verified(for: media)
        }
        return media
    }

    static func save(
        _ media: FoundMedia,
        to output: URL,
        subtitleChoice: SubtitleChoice = .default,
        work: URL = FileManager.default.temporaryDirectory.appendingPathComponent("yoink-\(UUID().uuidString)"),
        onAcquired: @escaping @MainActor () -> Void,
        onSubtitles: @escaping @MainActor (SubtitlePhase, [SubtitleTrack]) -> Void,
        onProgress: @escaping @MainActor (Double) -> Void
    ) async throws -> String? {
        defer { try? FileManager.default.removeItem(at: work) }

        let staged: URL
        let sourceTracks: [SubtitleTrack]
        let selectedAudioLanguage: String?
        do {
            (staged, sourceTracks, selectedAudioLanguage) = try await acquire(media, work: work, subtitleChoice: subtitleChoice, onProgress: onProgress)
            await onAcquired()
        } catch {
            await onAcquired()
            throw error
        }
        let outcome = try await SubtitlePipeline.complete(video: staged, work: work, sourceTracks: sourceTracks, selectedAudioLanguage: selectedAudioLanguage, subtitleChoice: subtitleChoice, onUpdate: onSubtitles)
        var warning = outcome.warning
        let partial = output.appendingPathExtension("part")
        defer { try? FileManager.default.removeItem(at: partial) }
        do {
            try await SubtitlePipeline.mux(video: staged, tracks: outcome.readyTracks, to: partial)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard !outcome.readyTracks.isEmpty else { throw error }
            try await SubtitlePipeline.mux(video: staged, tracks: [], to: partial)
            var tracks = outcome.tracks
            for index in tracks.indices where tracks[index].isReady { tracks[index].state = .failed("Couldn’t embed the subtitle track") }
            warning = SubtitleOutcome(tracks: tracks, notices: outcome.notices).warning
            await onSubtitles(.muxing, tracks)
        }
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: partial, to: output)
        return warning
    }

    private static func acquire(_ media: FoundMedia, work: URL, subtitleChoice: SubtitleChoice, onProgress: @escaping @MainActor (Double) -> Void) async throws -> (URL, [SubtitleTrack], String?) {
        var alternatives = media.alternatives.map { (request: $0, checked: FoundMedia?.none) }
        func preferredAlternative() -> Int? {
            for kind in [FoundMedia.Kind.hls, .dash, .file] {
                if let index = alternatives.firstIndex(where: { item in
                    let request = item.request
                    let hint = request.probeAccess == nil ? request.formatHint : nil
                    return (item.checked?.kind ?? hint ?? request.kind) == kind
                }) { return index }
            }
            return nil
        }

        var attempt = 0
        while true {
            try Task.checkCancellation()
            let index = attempt == 0 ? nil : preferredAlternative()
            let directory = media.alternatives.isEmpty ? work : work.appendingPathComponent("source-\(attempt)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            do {
                var source = media
                if let index {
                    let backup = alternatives[index]
                    source = try await checkedAlternative(backup.request, cached: backup.checked)
                    alternatives[index].checked = source
                    if preferredAlternative() != index { continue }
                }
                let tracker = await ProgressTracker(onProgress: onProgress)
                return try await acquireSource(source, work: directory, tracker: tracker, subtitleChoice: subtitleChoice)
            } catch {
                try Task.checkCancellation()
                if let index { alternatives.remove(at: index) }
                guard !alternatives.isEmpty, isSourceFailure(error) else { throw error }
                try FileManager.default.removeItem(at: directory)
                attempt += 1
                await onProgress(0)
            }
        }
    }

    @MainActor
    private static func checkedAlternative(_ request: FoundMedia, cached: FoundMedia?) async throws -> FoundMedia {
        guard let cached else { return try await probeAlternative(request) }
        guard let fetcher = request.fetcher else { return cached }
        var updated = cached
        let cookies = await fetcher.cookies()
        try Task.checkCancellation()
        guard updated.replaceCookies(cookies) else { return updated }
        guard cached.probeAccess?.isRefreshed != true else { throw YoinkError.noVideo }
        var retry = cached
        retry.fetcher = fetcher
        var checked = try await probeAlternative(retry)
        if checked.probeAccess === cached.probeAccess { checked.fetcher = cached.fetcher }
        return checked
    }

    @MainActor
    private static func probeAlternative(_ media: FoundMedia) async throws -> FoundMedia {
        var request = media
        let fetcher = media.fetcher
        let isChecked = media.probeAccess != nil || media.fileLayout != nil || media.hlsSelection != nil || media.dashAccess != nil
        var isRefreshed = media.probeAccess?.isRefreshed == true || fetcher?.isRefreshed == true
        if let fetcher {
            let cookies = await fetcher.cookies()
            try Task.checkCancellation()
            if request.replaceCookies(cookies) {
                if isChecked {
                    guard !isRefreshed else { throw YoinkError.noVideo }
                    isRefreshed = true
                }
                request.kind = fetcher.backupKind ?? media.kind
            } else if isChecked {
                if fetcher.isDirectBackup || media.kind == .dash { request.fetcher = nil }
                return request
            }
        } else if isChecked {
            return request
        }

        while true {
            try Task.checkCancellation()
            let access = ProbeAccess(isRefreshed: isRefreshed)
            request.probeAccess = access
            let result: Result<FoundMedia, Error>
            do {
                result = .success(try await probeDirectFirst(request))
            } catch {
                try Task.checkCancellation()
                guard isSourceFailure(error) else { throw error }
                result = .failure(error)
            }
            guard let fetcher else { return try result.get() }
            let cookies = await fetcher.cookies()
            try Task.checkCancellation()
            if request.replaceCookies(cookies) {
                guard !access.isRefreshed else { throw YoinkError.noVideo }
                isRefreshed = true
                request.kind = fetcher.backupKind ?? media.kind
                continue
            }
            var checked = try result.get()
            checked.replaceCookies(cookies)
            return checked
        }
    }

    private static func probeDirectFirst(_ media: FoundMedia) async throws -> FoundMedia {
        var direct = media
        direct.fetcher = nil
        do {
            return try await probe(direct)
        } catch {
            try Task.checkCancellation()
            guard media.kind != .dash, media.fetcher != nil, isSourceFailure(error) else { throw error }
            return try await probe(media)
        }
    }

    private static func isSourceFailure(_ error: Error) -> Bool {
        switch error {
        case is InvalidRange, is HLS.CorruptSegment, YoinkError.noVideo:
            return true
        case let error as URLError:
            return error.code != .cancelled
        case YoinkError.downloadFailed(let reason):
            return reason == "The video server refused the request" || reason == "The page refused the download"
                || reason == "The page stopped responding" || reason.hasPrefix("Error opening input")
                || reason.contains("Invalid data found when processing input")
        default:
            return (error as NSError).domain == "WKErrorDomain"
        }
    }

    private static func acquireSource(_ media: FoundMedia, work: URL, tracker: ProgressTracker, subtitleChoice: SubtitleChoice) async throws -> (URL, [SubtitleTrack], String?) {
        let inputs: [String]
        var headers: [String: String] = [:]
        var selectedAudioLanguage: String?
        var subtitles = media.subtitles
        var subtitleRoutes: [URL: [URL]] = [:]
        var timeline = TransportTimeline.available([])
        var versions: [Substring: FileVersion] = [:]
        switch media.kind {
        case .hls:
            let (tracks, selection) = try await hlsTracks(media)
            selectedAudioLanguage = selection.selectedAudioLanguage
            subtitles += selection.subtitles
            for rendition in selection.subtitles { subtitleRoutes[rendition.url] = selection.masterRoute }
            await MainActor.run { tracker.total = tracks.reduce(0) { $0 + $1.track.segments.count } }
            var files: [String] = []
            for (index, input) in tracks.enumerated() {
                let file = work.appendingPathComponent("track\(index)")
                let downloadedTimeline = try await download(input.track, media: media, route: input.route, to: file, tracker: tracker, versions: &versions, isVideo: index == 0 && !subtitleChoice.languages.isEmpty)
                if index == 0 { timeline = downloadedTimeline }
                files.append(file.path)
            }
            inputs = files
        case .file:
            var media = media
            if media.probeAccess == nil { media.probeAccess = ProbeAccess() }
            let track = try await fileTrack(media)
            await MainActor.run { tracker.total = track.segments.count }
            let file = work.appendingPathComponent("file")
            _ = try await download(track, media: media, to: file, tracker: tracker, versions: &versions)
            inputs = [file.path]
        case .dash:
            headers = try await DASHAccess.verified(for: media).headers
            inputs = [media.url.absoluteString]
        }
        var sourceTracks: [SubtitleTrack] = []
        if !subtitleChoice.languages.isEmpty {
            for input in inputs {
                do {
                    let source = try await SubtitlePipeline.extractSources(input: input, headers: headers, work: work)
                    sourceTracks += source.tracks
                    if input == inputs.last, !SubtitleLanguage.isIdentified(selectedAudioLanguage ?? "und") {
                        selectedAudioLanguage = SubtitleLanguage.canonical(source.inventory.firstAudio?.tags?["language"])
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    sourceTracks.append(SubtitleTrack(language: "und", source: .embedded, state: .failed("Couldn’t inspect source captions")))
                }
            }
        }
        let staged = work.appendingPathComponent("video.mp4")
        _ = try await MediaCommand.run(ffmpegURL, remuxArguments(inputs, headers: headers, to: staged))
        let stagedInventory = try await MediaInventory.read(staged)
        guard let video = stagedInventory.streams.first(where: { $0.codec_type == "video" }) else { throw YoinkError.noVideo }
        guard !subtitleChoice.languages.isEmpty else { return (staged, [], selectedAudioLanguage) }
        let videoStart = video.start_time.flatMap(Double.init) ?? 0
        let formatStart = stagedInventory.format.start_time.flatMap(Double.init) ?? 0
        let presentationShift: Int
        do {
            presentationShift = try SubtitleTime.milliseconds(videoStart - formatStart)
        } catch {
            timeline = .unavailable(error.localizedDescription)
            presentationShift = 0
        }
        var seen = Set<URL>()
        for remote in subtitles where seen.insert(remote.url).inserted {
            do {
                sourceTracks.append(try await WebCaptions.download(remote, media: media, route: subtitleRoutes[remote.url] ?? [], work: work, timeline: timeline, presentationShift: presentationShift))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                sourceTracks.append(SubtitleTrack(language: remote.language, source: .web, state: .failed("Couldn’t download source captions")))
            }
        }
        return (staged, sourceTracks, selectedAudioLanguage)
    }

    struct HLSSelection {
        var video: HLSTrack
        let videoRoute: [URL]
        let masterRoute: [URL]
        let audio: URL?
        let subtitles: [RemoteSubtitle]
        let selectedAudioLanguage: String?
        let isFinished: Bool
    }

    private static func resolveHLS(_ media: FoundMedia, isProbe: Bool) async throws -> HLSSelection {
        if !isProbe, let selection = media.hlsSelection, selection.isFinished { return selection }
        var route: [URL] = []
        var playlist = try await getResponse(media, media.url, isProbe: isProbe, isSourceRequest: true, route: &route)
        let masterRoute = route
        var text = String(decoding: playlist.data, as: UTF8.self)
        if isProbe, !text.hasPrefix("#EXTM3U") { throw YoinkError.noVideo }
        let variant = HLS.isMaster(text) ? HLS.pickVariant(text, base: playlist.url) : nil
        if let variant {
            if isProbe { _ = try HLS.parseTrack(text, base: playlist.url) }
            playlist = try await getResponse(media, variant.video, isProbe: isProbe, isSourceRequest: true, route: &route)
            text = String(decoding: playlist.data, as: UTF8.self)
        }
        return HLSSelection(
            video: try HLS.parseTrack(text, base: playlist.url),
            videoRoute: route,
            masterRoute: masterRoute,
            audio: variant?.audio,
            subtitles: variant?.subtitles ?? [],
            selectedAudioLanguage: variant?.selectedAudioLanguage,
            isFinished: HLS.lines(text).contains("#EXT-X-ENDLIST")
        )
    }

    private static func hlsTracks(_ media: FoundMedia) async throws -> ([(track: HLSTrack, route: [URL])], HLSSelection) {
        let selection = try await resolveHLS(media, isProbe: false)
        var tracks = [(track: selection.video, route: selection.videoRoute)]
        if let url = selection.audio {
            var route = selection.masterRoute
            let playlist = try await getResponse(media, url, isSourceRequest: true, route: &route)
            tracks.append((try HLS.parseTrack(String(decoding: playlist.data, as: UTF8.self), base: playlist.url), route))
        }
        return (tracks, selection)
    }

    private enum FileSample {
        case file(FileLayout)
        case hls
        case dash
    }

    private static func prefixKind(_ data: Data) throws -> FoundMedia.Kind {
        if data.starts(with: "#EXTM3U".utf8) { return .hls }
        let prefix = String(decoding: data, as: UTF8.self).drop { $0.isWhitespace || $0 == "\u{FEFF}" }
        guard !data.isEmpty, prefix.first != "{", prefix.first != "[" else { throw YoinkError.noVideo }
        return prefix.first == "<" ? .dash : .file
    }

    private static func fileSample(_ media: FoundMedia, isProbe: Bool) async throws -> FileSample {
        let sample = try await getResponse(media, media.url, range: 0..<16, isProbe: isProbe, purpose: .sourcePrefix)
        switch try prefixKind(sample.data) {
        case .hls: return .hls
        case .dash:
            guard media.fetcher == nil else { throw YoinkError.noVideo }
            return .dash
        case .file: break
        }
        guard sample.isPartial, let size = sample.total else { return .file(.wholeFile(strongETag: sample.strongETag)) }
        guard size <= 1 << 40 else { throw InvalidRange() }
        return .file(.ranges(size, strongETag: sample.strongETag))
    }

    static func fileTrack(_ media: FoundMedia) async throws -> HLSTrack {
        let sample = if let layout = media.fileLayout { FileSample.file(layout) } else { try await fileSample(media, isProbe: false) }
        guard case .file(let layout) = sample else { throw YoinkError.noVideo }
        switch layout {
        case .wholeFile(let strongETag):
            let segment = HLSSegment(url: media.url, duration: 0, byteRange: nil, keyURL: nil, iv: nil)
            return HLSTrack(segments: [segment], fileETag: strongETag)
        case .ranges(let size, let strongETag):
            let minimumRangeSize = media.fetcher == nil && media.kind == .file ? 128 << 10 : 256 << 10
            let slots = size < 512 << 10 ? 1 : min(parallelRequests(media), size / minimumRangeSize)
            let count = max(slots, 1 + (size - 1) / (5 << 20))
            let (length, extra) = size.quotientAndRemainder(dividingBy: count)
            let segments = (0..<count).map { index in
                let start = index * length + min(index, extra)
                let end = start + length + (index < extra ? 1 : 0)
                return HLSSegment(url: media.url, duration: 0, byteRange: start..<end, keyURL: nil, iv: nil)
            }
            return HLSTrack(segments: segments, fileETag: strongETag)
        }
    }

    private final class FileVersion {
        var aliases: [Substring] = []
        var strongETag: String?
        var total: Int?
        var end = 0

        func check(strongETag: String?, total: Int?, end: Int) throws {
            if let tag = self.strongETag, let strongETag, tag != strongETag { throw InvalidRange() }
            if let size = self.total, let total, size != total { throw InvalidRange() }
            self.strongETag = strongETag ?? self.strongETag
            self.total = total ?? self.total
            self.end = max(self.end, end)
            if let size = self.total, self.end > size { throw InvalidRange() }
        }
    }

    private static func download(_ track: HLSTrack, media: FoundMedia, route: [URL] = [], to file: URL, tracker: ProgressTracker, versions: inout [Substring: FileVersion], isVideo: Bool = false) async throws -> TransportTimeline {
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        func resource(_ url: URL) -> Substring {
            url.absoluteString.prefix { $0 != "#" }
        }
        func checkVersion(_ segment: HLSSegment, resolved: URL? = nil, strongETag: String?, total: Int?, sampleEnd: Int? = nil) throws {
            let key = resource(segment.url)
            let target = resolved.map(resource) ?? key
            var version = versions[key] ?? versions[target] ?? FileVersion()
            if var other = versions[target], other !== version {
                if other.aliases.count > version.aliases.count { swap(&other, &version) }
                try version.check(strongETag: other.strongETag, total: other.total, end: other.end)
                for alias in other.aliases { versions[alias] = version }
                version.aliases += other.aliases
            }
            for alias in [key, target] where versions[alias] == nil {
                versions[alias] = version
                version.aliases.append(alias)
            }
            try version.check(strongETag: strongETag, total: total, end: sampleEnd ?? segment.byteRange?.upperBound ?? 0)
        }
        let sample = media.hlsSelection?.video ?? track
        if versions.isEmpty, let first = sample.segments.first {
            try checkVersion(first, resolved: sample.sampleURL, strongETag: sample.fileETag, total: sample.sampleTotal, sampleEnd: sample.sampleEnd)
        }
        if media.kind == .hls {
            for segment in track.segments where segment.byteRange != nil {
                try checkVersion(segment, strongETag: nil, total: nil)
            }
        }
        var initialization = Data()
        if let initSegment = track.initSegment {
            let result = try await getResponse(media, initSegment.url, range: initSegment.byteRange, route: route)
            guard !result.data.isEmpty else { throw YoinkError.noVideo }
            try checkVersion(initSegment, resolved: result.url, strongETag: result.strongETag, total: result.isPartial ? result.total : result.data.count)
            initialization = result.data
            try handle.write(contentsOf: initialization)
        }
        var timeline = TransportTimeline.available([])
        var elapsed = 0
        var keys: [URL: Data] = [:]
        for url in Set(track.segments.compactMap(\.keyURL)) {
            keys[url] = try await getResponse(media, url, route: route).data
        }
        let keyTable = keys
        let segments = track.segments
        let fileSize = media.kind == .file ? segments.last?.byteRange?.upperBound : nil

        try await withThrowingTaskGroup(of: (Int, Data, URL, String?, Int?).self) { group in
            var nextStart = 0
            var nextWrite = 0
            var pending: [Int: Data] = [:]
            let slots = parallelRequests(media)
            var active = 0
            func start(_ index: Int) {
                let segment = segments[index]
                group.addTask {
                    let result = try await getResponse(media, segment.url, range: segment.byteRange, fileSize: fileSize, route: route)
                    if let fileSize, let range = segment.byteRange {
                        guard result.isPartial, result.total == fileSize, result.data.count == range.count else { throw InvalidRange() }
                    }
                    var data = result.data
                    if let keyURL = segment.keyURL, let key = keyTable[keyURL], let iv = segment.iv {
                        data = try HLS.decrypt(data, key: key, iv: iv)
                    }
                    guard !data.isEmpty else { throw YoinkError.noVideo }
                    return (index, data, result.url, result.strongETag, result.isPartial ? result.total : result.data.count)
                }
            }
            func refill() {
                while active < slots, nextStart < segments.count, nextStart - nextWrite < min(2 * slots, 16) {
                    start(nextStart)
                    active += 1
                    nextStart += 1
                }
            }
            refill()
            for try await (index, data, resolved, strongETag, total) in group {
                try Task.checkCancellation()
                try checkVersion(segments[index], resolved: resolved, strongETag: strongETag, total: total)
                active -= 1
                pending[index] = data
                while let ready = pending.removeValue(forKey: nextWrite) {
                    if isVideo, case .available(var epochs) = timeline {
                        do {
                            let duration = try SubtitleTime.duration(segments[nextWrite].duration)
                            let nextElapsed = try SubtitleTime.add(elapsed, duration)
                            if nextWrite == 0 || segments[nextWrite].isDiscontinuity {
                                let probe = file.appendingPathExtension("epoch")
                                defer { try? FileManager.default.removeItem(at: probe) }
                                try (initialization + ready).write(to: probe)
                                let inventory = try await MediaInventory.read(probe)
                                guard let start = inventory.streams.first(where: { $0.codec_type == "video" })?.start_time.flatMap(Double.init) else {
                                    throw YoinkError.downloadFailed("Couldn’t align HLS subtitle timestamps")
                                }
                                epochs.append(TransportEpoch(start: elapsed, transportStart: try SubtitleTime.milliseconds(start)))
                            }
                            timeline = .available(epochs)
                            elapsed = nextElapsed
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            timeline = .unavailable(error.localizedDescription)
                        }
                    }
                    try handle.write(contentsOf: ready)
                    nextWrite += 1
                }
                refill()
                await tracker.advance()
            }
        }
        return timeline
    }

    static func remuxArguments(_ inputs: [String], headers: [String: String], to output: URL) -> [String] {
        var arguments = ["-hide_banner", "-nostdin", "-y", "-loglevel", "error"]
        for input in inputs {
            arguments += MediaInventory.headerArguments(headers, for: input) + ["-i", input]
        }
        let audioInput = inputs.count > 1 ? 1 : 0
        arguments += ["-map", "0:V:0", "-map", "\(audioInput):a:0?"]
        arguments += ["-c", "copy", "-f", "mp4", output.path]
        return arguments
    }
}
