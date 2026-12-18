import OSLog
import WebKit

let log = Logger(subsystem: "com.owaisquadri.yoink", category: "sniffer")

struct FoundMedia {
    enum Kind {
        case hls
        case dash
        case file
    }

    let url: URL
    let kind: Kind
    let title: String
    var headers: [String: String]
    var fetcher: FrameFetcher?
    var subtitles: [RemoteSubtitle] = []
    var cookies: [HTTPCookie] = []
    var fileLayout: Downloader.FileLayout?
    var hlsSelection: Downloader.HLSSelection?
    var alternatives: [FoundMedia] = []

    private struct CookieSnapshot: Hashable {
        let domain: String
        let path: String
        let name: String
        let value: String
        let isSecure: Bool
        let ports: [NSNumber]?
        let expires: Date?

        init(_ cookie: HTTPCookie) {
            domain = cookie.domain
            path = cookie.path
            name = cookie.name
            value = cookie.value
            isSecure = cookie.isSecure
            ports = cookie.portList
            expires = cookie.expiresDate
        }
    }

    @discardableResult
    mutating func replaceCookies(_ cookies: [HTTPCookie]) -> Bool {
        let previousHeader = headers["Cookie"]
        let previousCookies = self.cookies
        self.cookies = cookies
        headers.removeValue(forKey: "Cookie")
        headers = requestHeaders(for: url)
        let isHeaderChanged = headers["Cookie"] != previousHeader
        if isHeaderChanged { fileLayout = nil }
        if kind == .hls, isHeaderChanged || Set(previousCookies.map(CookieSnapshot.init)) != Set(cookies.map(CookieSnapshot.init)) {
            hlsSelection = nil
            return true
        }
        return isHeaderChanged
    }

    func requestHeaders(for target: URL) -> [String: String] {
        var result = headers
        if cookies.isEmpty {
            if target.host != url.host { result.removeValue(forKey: "Cookie") }
        } else {
            let storage = URLSessionConfiguration.ephemeral.httpCookieStorage!
            for cookie in cookies { storage.setCookie(cookie) }
            result["Cookie"] = HTTPCookie.requestHeaderFields(with: storage.cookies(for: target) ?? [])["Cookie"]
        }
        return result
    }
}

enum YoinkError: LocalizedError {
    case noVideo
    case unreachable(host: String?)
    case downloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .noVideo: "Couldn’t find a video on this page"
        case .unreachable(let host?): "This network can’t reach \(host), which hosts this video. Try another connection, like your phone’s hotspot."
        case .unreachable(nil): "This network can’t reach the video’s servers. Try another connection, like your phone’s hotspot."
        case .downloadFailed(let reason): reason
        }
    }
}

@MainActor
final class Sniffer: NSObject, WKScriptMessageHandler, WKNavigationDelegate, NSWindowDelegate {
    nonisolated static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    private static let adMarkers = ["doubleclick", "googlesyndication", "googleadservices", "imasdk", "dclk", "2mdn", "adservice", "/ads/", "vast", "preroll"]
    static let clickServer = """
        const pattern = /^\\s*server\\s*\\d+\\s*$/i;
        const buttons = [...document.querySelectorAll('a, button, li, div, span')]
            .filter((element) => !element.closest('a[target="_blank"]'))
            .filter((element) => pattern.test(element.textContent || ''))
            .filter((element) => ![...element.querySelectorAll('*')].some((child) => pattern.test(child.textContent || '')));
        if (index >= buttons.length) return false;
        buttons[index].click();
        return true;
        """

    private struct Candidate {
        let url: URL
        let kind: FoundMedia.Kind
        let page: String
        let documentID: String
        let videoID: String
        let videoSourceIndex: Int?
        let frame: WKFrameInfo

        func isSameVideo(as other: Candidate) -> Bool {
            !videoID.isEmpty && documentID == other.documentID && videoID == other.videoID
        }

        func isPreferred(over other: Candidate) -> Bool {
            if score != other.score { return score > other.score }
            guard isSameVideo(as: other), let videoSourceIndex else { return false }
            return videoSourceIndex > (other.videoSourceIndex ?? -1)
        }

        var score: Int {
            let rank = switch kind {
            case .hls: 3
            case .dash: 2
            case .file: 1
            }
            return rank * 2 + (videoID.isEmpty ? 0 : 1)
        }
    }

    let webView: WKWebView
    private var hiddenHost: NSView?
    private var pageWindow: NSWindow?
    var onPageClosed: (() -> Void)?
    private var candidates: [Candidate] = []
    private var scannedDocuments = Set<String>()
    private var pendingPlayback: [String: Set<String>] = [:]
    private var captions: [(track: RemoteSubtitle, documentID: String, videoID: String)] = []
    private var frameURLs: [URL] = []
    private var updates: AsyncStream<Void>.Continuation?
    private var startSite = ""

    override convenience init() {
        self.init(dataStore: .default())
    }

    init(dataStore: WKWebsiteDataStore) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.mediaTypesRequiringUserActionForPlayback = []
        #if YOINK_APP_BUNDLE
        let scriptURL = Bundle.main.url(forResource: "Sniffer", withExtension: "js")!
        #else
        let scriptURL = Bundle.main.url(forResource: "Sniffer", withExtension: "js") ?? Bundle.module.url(forResource: "Sniffer", withExtension: "js")!
        #endif
        let script = try! String(contentsOf: scriptURL, encoding: .utf8)
        configuration.userContentController.addUserScript(
            WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        )
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 720), configuration: configuration)
        super.init()
        configuration.userContentController.add(self, name: "yoink")
        webView.customUserAgent = Self.userAgent
        webView.navigationDelegate = self
    }

    func find(_ pageURL: URL) async throws -> FoundMedia {
        candidates = []
        scannedDocuments = []
        pendingPlayback = [:]
        captions = []
        frameURLs = []
        startSite = Self.site(pageURL.host)
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        updates = continuation
        let timer = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(500))
                continuation.yield(())
            }
        }
        defer {
            timer.cancel()
            updates = nil
            webView.evaluateJavaScript("window.__yoinkStopDiscovery?.()", completionHandler: nil)
        }
        webView.load(URLRequest(url: pageURL))

        var firstFreshCandidate = 0
        var serverIndex = 0
        var isAnyServerSeen = false
        var isOutOfServers = false
        var lastChange = Date()
        var lastClick = Date()
        var firstSeen: Date?
        let deadline = Date().addingTimeInterval(240)
        for await _ in events {
            try Task.checkCancellation()
            guard isPageVisible || (Date() < deadline && Date().timeIntervalSince(lastChange) < 60) else { break }
            if candidates.count > firstFreshCandidate { try await Task.sleep(for: .milliseconds(20)) }
            if !isPageVisible, try await isChallenged() { showPage() }
            try Task.checkCancellation()
            var isSwitchDue = Date().timeIntervalSince(lastChange) > 25
            if let chosen = best(since: firstFreshCandidate) {
                isAnyServerSeen = true
                if chosen.videoID.isEmpty, chosen.kind != .hls {
                    guard let seen = firstSeen else { firstSeen = Date(); continue }
                    guard Date().timeIntervalSince(seen) >= 4 else { continue }
                }
                if let media = try await playableMedia(chosen, since: firstFreshCandidate, deadline: deadline) { return media }
                firstFreshCandidate = candidates.count
                firstSeen = nil
                lastChange = Date()
                isSwitchDue = true
            }
            if !isOutOfServers, isSwitchDue {
                serverIndex += 1
                firstFreshCandidate = candidates.count
                let isClicked = try await webView.callAsyncJavaScript(Self.clickServer, arguments: ["index": serverIndex], contentWorld: .page) as? Bool ?? false
                log.info("server \(serverIndex) clicked: \(isClicked)")
                if isClicked {
                    lastChange = Date()
                } else {
                    isOutOfServers = true
                }
                continue
            }
            if !isPageVisible, isOutOfServers || !isAnyServerSeen, Date().timeIntervalSince(lastClick) > 5 {
                clickCenter()
                lastClick = Date()
            }
        }
        try Task.checkCancellation()
        let tested = (candidates.map(\.url) + frameURLs).filter { Self.site($0.host) != startSite && !Self.isAd($0) }
        let host = await Downloader.firstUnreachableHost(tested)
        try Task.checkCancellation()
        if let host { throw YoinkError.unreachable(host: host) }
        throw YoinkError.noVideo
    }

    private func clickCenter() {
        guard let window = webView.window else { return }
        let point = webView.convert(NSPoint(x: webView.bounds.midX, y: webView.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ) else { continue }
            if type == .leftMouseDown { webView.mouseDown(with: event) } else { webView.mouseUp(with: event) }
        }
    }

    var isPageVisible: Bool {
        pageWindow?.isVisible ?? false
    }

    func attach(to host: NSView) {
        hiddenHost = host
        if !isPageVisible { host.addSubview(webView) }
    }

    func showPage() {
        let window = pageWindow ?? {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = "Yoink"
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            pageWindow = window
            return window
        }()
        guard let content = window.contentView else { return }
        webView.frame = content.bounds
        webView.autoresizingMask = [.width, .height]
        content.addSubview(webView)
        window.makeKeyAndOrderFront(nil)
    }

    func hidePage() {
        pageWindow?.orderOut(nil)
        returnToHiddenHost()
    }

    func windowWillClose(_ notification: Notification) {
        returnToHiddenHost()
        onPageClosed?()
    }

    private func returnToHiddenHost() {
        webView.autoresizingMask = []
        webView.frame = CGRect(x: 0, y: 0, width: 1280, height: 720)
        hiddenHost?.addSubview(webView)
    }

    private func isChallenged() async throws -> Bool {
        let text = try await webView.evaluateJavaScript("(document.title + ' ' + (document.body ? document.body.innerText.slice(0, 2000) : ''))") as? String ?? ""
        return text.range(of: #"just a moment|verify you are (a )?human|security verification|checking your browser"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    func reset() {
        hidePage()
        candidates = []
        scannedDocuments = []
        pendingPlayback = [:]
        captions = []
        frameURLs = []
        webView.load(URLRequest(url: URL(string: "about:blank")!))
    }

    private func playableMedia(_ first: Candidate, since start: Int, deadline: Date) async throws -> FoundMedia? {
        let started = ContinuousClock.now
        let settle = started + .milliseconds(250)
        let scanDeadline = started + .seconds(1)
        let playbackDeadline = started + .seconds(5)
        let cookieStore = webView.configuration.websiteDataStore.httpCookieStore
        var chosen = first
        var tried = Set<URL>()
        var validated: (owner: Candidate, media: FoundMedia)?
        var displaced: [URL: FoundMedia] = [:]
        repeat {
            tried.insert(chosen.url)
            let beforeProbe = candidates.count
            var request = makeMedia(chosen, cookies: await cookieStore.allCookies())
            var media = try await probe(chosen, request: request)
            if ContinuousClock.now < settle { try await Task.sleep(until: settle, clock: .continuous) }
            while !scannedDocuments.contains(chosen.documentID), ContinuousClock.now < scanDeadline {
                try await Task.sleep(until: min(ContinuousClock.now + .milliseconds(20), scanDeadline), clock: .continuous)
            }
            if chosen.videoID.isEmpty, let owner = candidates.dropFirst(start).first(where: {
                $0.documentID == chosen.documentID && $0.url == chosen.url && !$0.videoID.isEmpty
            }) { chosen = owner }
            while pendingPlayback[chosen.documentID]?.contains(chosen.videoID) == true, ContinuousClock.now < playbackDeadline {
                try await Task.sleep(until: min(ContinuousClock.now + .milliseconds(20), playbackDeadline), clock: .continuous)
            }
            try Task.checkCancellation()
            if media == nil, Date() < deadline {
                let isAuthorizationChanged = request.replaceCookies(await cookieStore.allCookies())
                try Task.checkCancellation()
                if isAuthorizationChanged {
                    media = try await probe(chosen, request: request)
                }
            }
            if let media {
                if let validated, chosen.isSameVideo(as: validated.owner) { displaced[validated.owner.url] = validated.media }
                validated = (chosen, media)
            }
            let next: Candidate?
            if !chosen.videoID.isEmpty {
                next = best(since: start) { candidate in
                    chosen.isSameVideo(as: candidate) && (candidate.url == validated?.owner.url || !tried.contains(candidate.url))
                }
            } else if validated == nil {
                next = best(since: start, excluding: tried) {
                    $0.documentID == chosen.documentID && (!$0.videoID.isEmpty || $0.kind != .file)
                }
            } else {
                next = best(since: beforeProbe, excluding: tried) { $0.documentID == chosen.documentID }
            }
            guard let next, next.url != validated?.owner.url else { break }
            if let validated, !next.isPreferred(over: validated.owner) { break }
            chosen = next
        } while Date() < deadline
        guard var validated else { return nil }
        let cookies = await cookieStore.allCookies()
        try Task.checkCancellation()
        validated.media.replaceCookies(cookies)
        let owner = validated.owner
        validated.media.subtitles = captions.filter {
            !owner.videoID.isEmpty && $0.documentID == owner.documentID && $0.videoID == owner.videoID
        }.map(\.track)
        tried.subtract(displaced.keys)
        let alternatives = candidates.dropFirst(start).filter { owner.isSameVideo(as: $0) }
        for candidate in alternatives.sorted(by: { $0.isPreferred(over: $1) }) where tried.insert(candidate.url).inserted {
            var alternative: FoundMedia
            if let previous = displaced[candidate.url] {
                alternative = previous
                alternative.replaceCookies(cookies)
            } else {
                alternative = makeMedia(candidate, cookies: cookies)
                alternative.fetcher = FrameFetcher(webView: webView, frame: candidate.frame)
            }
            alternative.subtitles = validated.media.subtitles
            validated.media.alternatives.append(alternative)
        }
        return validated.media
    }

    private func makeMedia(_ chosen: Candidate, cookies: [HTTPCookie]) -> FoundMedia {
        var headers = ["Referer": chosen.page]
        if let page = URL(string: chosen.page), let scheme = page.scheme, let host = page.host {
            headers["Origin"] = "\(scheme)://\(host)"
        }
        var media = FoundMedia(url: chosen.url, kind: chosen.kind, title: Self.cleanTitle(webView.title ?? ""), headers: headers)
        media.replaceCookies(cookies)
        return media
    }

    private func probe(_ chosen: Candidate, request: FoundMedia) async throws -> FoundMedia? {
        try Task.checkCancellation()
        var media = request
        do { return try await Downloader.probe(media) } catch {
            try Task.checkCancellation()
            log.error("direct probe failed \(chosen.url.absoluteString, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
        guard chosen.kind != .dash else { return nil }
        media.fetcher = FrameFetcher(webView: webView, frame: chosen.frame)
        do { return try await Downloader.probe(media) } catch {
            try Task.checkCancellation()
            log.error("frame probe failed \(chosen.url.absoluteString, privacy: .public): \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    private func best(since start: Int, excluding tried: Set<URL> = [], matching: (Candidate) -> Bool = { _ in true }) -> Candidate? {
        var best: Candidate?
        for candidate in candidates.dropFirst(start) where !tried.contains(candidate.url) && matching(candidate) {
            if let best, !candidate.isPreferred(over: best) { continue }
            best = candidate
        }
        return best
    }

    private static func isAd(_ url: URL) -> Bool {
        let text = url.absoluteString.lowercased()
        return adMarkers.contains { text.contains($0) }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let documentID = body["documentID"] as? String else { return }
        let observation = body["kind"] as? String
        let videoID = body["videoID"] as? String ?? ""
        if observation == "scanned" {
            scannedDocuments.insert(documentID)
            return
        }
        if observation == "playback", !videoID.isEmpty, let isPending = body["isPending"] as? Bool {
            if isPending { pendingPlayback[documentID, default: []].insert(videoID) }
            else { pendingPlayback[documentID]?.remove(videoID) }
            return
        }
        guard let text = body["url"] as? String, let url = URL(string: text), url.scheme?.hasPrefix("http") == true else { return }
        if observation == "subtitle" {
            guard !videoID.isEmpty else { return }
            let track = RemoteSubtitle(url: url, language: SubtitleLanguage.canonical(body["language"] as? String))
            if !captions.contains(where: { $0.track.url == url && $0.documentID == documentID && $0.videoID == videoID }) { captions.append((track, documentID, videoID)) }
            return
        }
        guard !Self.isAd(url) else { return }
        let kind: FoundMedia.Kind
        let address = text.lowercased()
        if observation == "hls" || address.contains("m3u8") { kind = .hls }
        else if observation == "dash" || address.contains(".mpd") { kind = .dash }
        else { kind = .file }
        log.info("candidate \(text, privacy: .public)")
        let videoSourceIndex = observation == "video" ? candidates.count : nil
        candidates.append(Candidate(url: url, kind: kind, page: body["page"] as? String ?? "", documentID: documentID, videoID: videoID, videoSourceIndex: videoSourceIndex, frame: message.frameInfo))
        if !videoID.isEmpty || kind == .hls { updates?.yield(()) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        if action.targetFrame?.isMainFrame == false, let url = action.request.url, url.scheme?.hasPrefix("http") == true { frameURLs.append(url) }
        guard action.targetFrame?.isMainFrame == true, let host = action.request.url?.host else { return .allow }
        return Self.site(host) == startSite ? .allow : .cancel
    }

    private static func site(_ host: String?) -> String {
        (host ?? "").split(separator: ".").suffix(2).joined(separator: ".")
    }

    private static func cleanTitle(_ title: String) -> String {
        let base = title.components(separatedBy: " | ").first ?? title
        let cleaned = base.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|")).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Video" : String(cleaned.prefix(120))
    }
}
