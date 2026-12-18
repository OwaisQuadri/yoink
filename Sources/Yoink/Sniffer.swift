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
        window.__yoinkNextServer?.();
        buttons[index].click();
        return true;
        """

    private struct Candidate {
        let url: URL
        let kind: FoundMedia.Kind
        let page: String
        let documentID: String
        let videoID: String
        let isCurrent: Bool
        let frame: WKFrameInfo

        func isSameVideo(as other: Candidate) -> Bool {
            !videoID.isEmpty && documentID == other.documentID && videoID == other.videoID
        }

        func isPreferred(over other: Candidate) -> Bool {
            if score != other.score { return score > other.score }
            return isSameVideo(as: other) && isCurrent && !other.isCurrent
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

    private struct PlayerReport {
        let documentID: String
        let videoID: String
        let sources: [Candidate]
        let captions: [RemoteSubtitle]
        let isPending: Bool
    }

    private struct Check {
        let candidate: Candidate
        let request: FoundMedia
        let media: FoundMedia?

        func matches(_ source: Candidate, cookies: [HTTPCookie]) -> Bool {
            guard candidate.documentID == source.documentID, candidate.videoID == source.videoID,
                  candidate.page == source.page, candidate.kind == source.kind, candidate.url == source.url else { return false }
            var access = request
            return !access.replaceCookies(cookies)
        }
    }

    let webView: WKWebView
    private var hiddenHost: NSView?
    private var pageWindow: NSWindow?
    var onPageClosed: (() -> Void)?
    private var players: [PlayerReport] = []
    private var network: [Candidate] = []
    private var playerURLs: [String: Set<URL>] = [:]
    private var scannedDocuments = Set<String>()
    private var exhaustedDocuments = Set<String>()
    private var isPlaybackSuspended = false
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
        try Task.checkCancellation()
        setPlaybackSuspended(false)
        clearSources()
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
            if !isPageVisible { setPlaybackSuspended(true) }
        }
        webView.load(URLRequest(url: pageURL))

        var serverIndex = 0
        var isAnyServerSeen = false
        var isOutOfServers = false
        var lastChange = Date()
        var lastClick = Date()
        let deadline = Date().addingTimeInterval(240)
        for await _ in events {
            try Task.checkCancellation()
            guard isPageVisible || (Date() < deadline && Date().timeIntervalSince(lastChange) < 60) else { break }
            if !isPageVisible, try await isChallenged() { showPage() }
            try Task.checkCancellation()
            var isSwitchDue = Date().timeIntervalSince(lastChange) > 25
            if let chosen = choices().first {
                isAnyServerSeen = true
                if let media = try await playableMedia(chosen, events: events, deadline: deadline) { return media }
                exhaustedDocuments.insert(chosen.documentID)
                if !choices().isEmpty {
                    continuation.yield(())
                    continue
                }
                isSwitchDue = true
            }
            if !isOutOfServers, isSwitchDue {
                serverIndex += 1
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
        let tested = (network.map(\.url) + playerURLs.values.flatMap { $0 } + frameURLs).filter { Self.site($0.host) != startSite && !Self.isAd($0) }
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
        setPlaybackSuspended(false)
        webView.evaluateJavaScript("window.__yoinkShowPage?.()", completionHandler: nil)
    }

    func hidePage() {
        pageWindow?.orderOut(nil)
        returnToHiddenHost()
    }

    func windowWillClose(_ notification: Notification) {
        if updates == nil { setPlaybackSuspended(true) }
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
        clearSources()
        frameURLs = []
        webView.load(URLRequest(url: URL(string: "about:blank")!))
    }

    private func setPlaybackSuspended(_ isSuspended: Bool) {
        guard isPlaybackSuspended != isSuspended else { return }
        isPlaybackSuspended = isSuspended
        webView.setAllMediaPlaybackSuspended(isSuspended, completionHandler: nil)
    }

    private func playableMedia(_ first: Candidate, events: AsyncStream<Void>, deadline: Date) async throws -> FoundMedia? {
        let started = ContinuousClock.now
        let cookieStore = webView.configuration.websiteDataStore.httpCookieStore
        var iterator = events.makeAsyncIterator()
        var owner = first.videoID
        var checks: [URL: Check] = [:]
        var isFinalScan = false
        while isPageVisible || Date() < deadline {
            try Task.checkCancellation()
            let cookies = await cookieStore.allCookies()
            try Task.checkCancellation()
            if !owner.isEmpty, !players.contains(where: { $0.documentID == first.documentID && $0.videoID == owner }) {
                owner = ""
            }
            let ranked = choices(documentID: first.documentID, videoID: owner)
            let eligible = ranked.filter { source in
                guard let check = checks[source.url] else { return true }
                if check.matches(source, cookies: cookies) { return check.media != nil }
                checks[source.url] = nil
                return true
            }
            let chosen = eligible.first
            if let chosen, !chosen.videoID.isEmpty { owner = chosen.videoID }
            if let chosen, checks[chosen.url] == nil {
                let request = makeMedia(chosen, cookies: cookies)
                let media = try await probe(chosen, request: request)
                checks[chosen.url] = Check(candidate: chosen, request: request, media: media)
                isFinalScan = false
                continue
            }
            let isPending = players.contains { player in
                player.documentID == first.documentID && player.isPending &&
                    (chosen?.videoID.isEmpty != false || player.videoID == owner)
            }
            let elapsed = started.duration(to: ContinuousClock.now)
            let isWaitingForScan = !scannedDocuments.contains(first.documentID) && elapsed < .seconds(1)
            let isNetworkFile = chosen?.videoID.isEmpty == true && chosen?.kind != .hls
            if isWaitingForScan || (isPending && elapsed < .seconds(5)) || (isNetworkFile && elapsed < .seconds(4)) {
                _ = await iterator.next()
                isFinalScan = false
                continue
            }
            if !isFinalScan {
                _ = try? await webView.callAsyncJavaScript("window.__yoinkScan?.()", arguments: [:], in: first.frame, contentWorld: .page)
                isFinalScan = true
                continue
            }
            guard let chosen, var media = checks[chosen.url]?.media else { return nil }
            media.replaceCookies(cookies)
            guard let player = players.first(where: { $0.documentID == chosen.documentID && $0.videoID == chosen.videoID }) else { return media }
            media.subtitles = player.captions
            for sibling in eligible.dropFirst() where chosen.isSameVideo(as: sibling) {
                var backup: FoundMedia
                if let previous = checks[sibling.url]?.media {
                    backup = previous
                    backup.replaceCookies(cookies)
                } else {
                    backup = makeMedia(sibling, cookies: cookies)
                    if sibling.kind != .dash { backup.fetcher = FrameFetcher(webView: webView, frame: sibling.frame) }
                }
                backup.subtitles = player.captions
                media.alternatives.append(backup)
            }
            return media
        }
        return nil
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

    private func clearSources() {
        players.removeAll()
        network.removeAll()
        playerURLs.removeAll()
        exhaustedDocuments.removeAll()
        scannedDocuments.removeAll()
    }

    private func choices(documentID: String? = nil, videoID: String = "") -> [Candidate] {
        func isEligible(_ id: String) -> Bool {
            !exhaustedDocuments.contains(id) && (documentID == nil || documentID == id)
        }
        let owned = players.filter { isEligible($0.documentID) && (videoID.isEmpty || $0.videoID == videoID) }.flatMap(\.sources)
        let independent = network.filter {
            isEligible($0.documentID) && playerURLs[$0.documentID]?.contains($0.url) != true && (videoID.isEmpty || $0.kind != .file)
        }
        return (owned + independent).sorted { $0.isPreferred(over: $1) }
    }

    private static func isAd(_ url: URL) -> Bool {
        let text = url.absoluteString.lowercased()
        return adMarkers.contains { text.contains($0) }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let updates, let body = message.body as? [String: Any], let observation = body["kind"] as? String,
              let documentID = body["documentID"] as? String, let page = body["page"] as? String else { return }
        let videoID = body["videoID"] as? String ?? ""
        func candidate(_ text: String, isCurrent: Bool) -> Candidate? {
            guard let url = URL(string: text), url.scheme == "http" || url.scheme == "https", !Self.isAd(url) else { return nil }
            let kind: FoundMedia.Kind
            let address = text.lowercased()
            if observation == "hls" || address.contains("m3u8") { kind = .hls }
            else if observation == "dash" || address.contains(".mpd") { kind = .dash }
            else { kind = .file }
            return Candidate(url: url, kind: kind, page: page, documentID: documentID, videoID: videoID, isCurrent: isCurrent, frame: message.frameInfo)
        }
        switch observation {
        case "document":
            if message.frameInfo.isMainFrame { clearSources() }
            if isPageVisible {
                webView.evaluateJavaScript("window.__yoinkShowPage?.()", in: message.frameInfo, in: .page, completionHandler: nil)
            }
            return
        case "gone":
            players.removeAll { $0.documentID == documentID }
            network.removeAll { $0.documentID == documentID }
            playerURLs[documentID] = nil
            scannedDocuments.remove(documentID)
        case "server":
            guard message.frameInfo.isMainFrame else { return }
            clearSources()
            scannedDocuments.insert(documentID)
        case "scanned":
            scannedDocuments.insert(documentID)
        case "removed":
            players.removeAll { $0.documentID == documentID && $0.videoID == videoID }
        case "player":
            guard !videoID.isEmpty, let current = body["current"] as? String, let declared = body["sources"] as? [String],
                  let tracks = body["tracks"] as? [[String: String]], let isPending = body["isPending"] as? Bool else { return }
            var seen = Set<URL>()
            let sources = ([current] + declared).compactMap { text -> Candidate? in
                guard let source = candidate(text, isCurrent: text == current), seen.insert(source.url).inserted else { return nil }
                return source
            }
            playerURLs[documentID, default: []].formUnion(seen)
            var captions: [RemoteSubtitle] = []
            for track in tracks {
                guard let text = track["url"], let url = URL(string: text), url.scheme == "http" || url.scheme == "https",
                      !captions.contains(where: { $0.url == url }) else { continue }
                captions.append(RemoteSubtitle(url: url, language: SubtitleLanguage.canonical(track["language"])))
            }
            let player = PlayerReport(documentID: documentID, videoID: videoID, sources: sources, captions: captions, isPending: isPending)
            if let index = players.firstIndex(where: { $0.documentID == documentID && $0.videoID == videoID }) {
                players[index] = player
            } else {
                players.append(player)
            }
        case "net", "hls", "dash":
            guard let text = body["url"] as? String, let source = candidate(text, isCurrent: false) else { return }
            if let index = network.firstIndex(where: { $0.documentID == documentID && $0.url == source.url }) {
                guard source.isPreferred(over: network[index]) else { return }
                network[index] = source
            } else {
                network.append(source)
            }
        default: return
        }
        exhaustedDocuments.remove(documentID)
        updates.yield(())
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
