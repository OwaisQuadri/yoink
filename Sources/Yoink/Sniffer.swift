import OSLog
import WebKit

let log = Logger(subsystem: "com.owaisquadri.yoink", category: "sniffer")

final class ProbeAccess: @unchecked Sendable {
    let nativeCookieStorage = URLSessionConfiguration.ephemeral.httpCookieStorage
    private let lock = NSLock()
    private var cookiesByURL: [URL: String] = [:]
    private var browserRedirectOrigins = Set<URL?>()
    private let isBrowserRefresh: Bool
    private var isNativeChanged = false

    init(isRefreshed: Bool = false) {
        isBrowserRefresh = isRefreshed
    }

    var isRefreshed: Bool { isBrowserRefresh || isNativeAccessChanged }
    var isNativeAccessChanged: Bool { lock.withLock { isNativeChanged } }

    func beginNativeRefresh() -> Bool {
        lock.withLock {
            let isAllowed = !isBrowserRefresh && !isNativeChanged
            if isAllowed { cookiesByURL.removeAll() }
            isNativeChanged = true
            return isAllowed
        }
    }

    func recordBrowserRedirect(sameOrigin: URL? = nil) {
        _ = lock.withLock { browserRedirectOrigins.insert(sameOrigin) }
    }

    fileprivate func changedHiddenRoute(from previous: [HTTPCookie], to current: [HTTPCookie]) -> Bool {
        let origins = lock.withLock { browserRedirectOrigins }
        guard !origins.isEmpty else { return false }
        func isRelevant(_ cookie: HTTPCookie) -> Bool {
            let domain = cookie.domain.lowercased()
            return origins.contains { origin in
                guard let origin, let host = origin.host?.lowercased() else { return true }
                if cookie.isSecure && origin.scheme?.lowercased() != "https" { return false }
                return host == domain || (domain.hasPrefix(".") && ".\(host)".hasSuffix(domain))
            }
        }
        func snapshot(_ cookies: [HTTPCookie]) -> Set<[String]> {
            Set(cookies.lazy.filter(isRelevant).map { [$0.domain, $0.path, $0.name, $0.value, String($0.isSecure)] })
        }
        return snapshot(previous) != snapshot(current)
    }

    func record(_ url: URL, cookie: String?) {
        lock.withLock { cookiesByURL[url] = cookie ?? "" }
    }

    var cookieHeaders: [URL: String] {
        lock.withLock { cookiesByURL }
    }
}

struct FoundMedia {
    enum Kind {
        case hls
        case dash
        case file
    }

    let url: URL
    var kind: Kind
    let title: String
    var headers: [String: String]
    var fetcher: FrameFetcher?
    var formatHint: Kind?
    var subtitles: [RemoteSubtitle] = []
    var cookies: [HTTPCookie] = []
    var probeAccess: ProbeAccess?
    var dashAccess: DASHAccess?
    var fileLayout: Downloader.FileLayout?
    var hlsSelection: Downloader.HLSSelection?
    var alternatives: [FoundMedia] = []

    @discardableResult
    mutating func replaceCookies(_ cookies: [HTTPCookie]) -> Bool {
        let probed = probeAccess?.cookieHeaders ?? [:]
        let previous = self
        let isRouteChanged = probeAccess?.changedHiddenRoute(from: self.cookies, to: cookies) == true
        self.cookies = cookies
        headers.removeValue(forKey: "Cookie")
        headers = requestHeaders(for: url)
        let current = headers["Cookie"] ?? ""
        let isHeaderChanged = current != (previous.headers["Cookie"] ?? "") && current != probed[url]
        let isChildChanged = probed.contains { target, cookie in
            guard target != url else { return false }
            let current = requestHeaders(for: target)["Cookie"] ?? ""
            return current != cookie && current != (previous.requestHeaders(for: target)["Cookie"] ?? "")
        }
        guard isHeaderChanged || isChildChanged || isRouteChanged else { return false }
        probeAccess = nil
        dashAccess = nil
        fileLayout = nil
        hlsSelection = nil
        return true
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
        struct Key: Hashable {
            let documentID: String
            let address: Substring
        }

        var id = UUID()
        let url: URL
        let addressKind: FoundMedia.Kind
        var responseKind: FoundMedia.Kind?
        let documentID: String
        let videoID: String
        let isCurrent: Bool
        let frame: WKFrameInfo

        var kind: FoundMedia.Kind { responseKind ?? addressKind }
        var probeKind: FoundMedia.Kind { addressKind == kind ? addressKind : .file }

        var key: Key {
            Key(documentID: documentID, address: url.absoluteString.prefix { $0 != "#" })
        }

        func isSameVideo(as other: Candidate) -> Bool {
            !videoID.isEmpty && documentID == other.documentID && videoID == other.videoID
        }

        func isPreferred(over other: Candidate, attempt: Attempt? = nil) -> Bool {
            let score = self.score(in: attempt)
            let otherScore = other.score(in: attempt)
            if score != otherScore { return score > otherScore }
            return isSameVideo(as: other) && isCurrent && !other.isCurrent
        }

        func schedulingKind(in attempt: Attempt?) -> FoundMedia.Kind {
            attempt?.checks[id]?.media?.kind ?? responseKind ?? attempt?.refreshRanks[id] ?? addressKind
        }

        private func score(in attempt: Attempt?) -> Int {
            let rank = switch schedulingKind(in: attempt) {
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
        let source: Candidate
        let request: FoundMedia
        let media: FoundMedia?

        func matches(headers: [String: String], cookies: [HTTPCookie]) -> Bool {
            var access = request
            return !access.replaceCookies(cookies) && request.headers.filter { $0.key != "Cookie" } == headers
        }
    }

    private struct Attempt {
        let started = ContinuousClock.now
        var checks: [UUID: Check] = [:]
        var refreshKinds: [Candidate.Key: FoundMedia.Kind] = [:]
        var refreshRanks: [UUID: FoundMedia.Kind] = [:]
        var refreshed = Set<Candidate.Key>()
        var exhausted = Set<Candidate.Key>()
    }

    let webView: WKWebView
    private var hiddenHost: NSView?
    private var pageWindow: NSWindow?
    private let pageVisibility: (() -> Bool)?
    private var pageHeaders: [String: [String: String]] = [:]
    var onPageClosed: (() -> Void)?
    private var players: [PlayerReport] = []
    private var network: [Candidate] = []
    private var documents = Set<String>()
    private var observedURLs = Set<URL>()
    private var responseKinds: [Candidate.Key: FoundMedia.Kind] = [:]
    private var playerURLs: [String: Set<Candidate.Key>] = [:]
    private var scannedDocuments = Set<String>()
    private static let settlementLimit = Duration.seconds(5)
    private var pendingDocuments = Set<String>()
    private var isPlaybackSuspended = false
    private var frameURLs: [URL] = []
    private var updates: AsyncStream<Void>.Continuation?
    private var startSite = ""

    override convenience init() {
        self.init(dataStore: .default())
    }

    init(dataStore: WKWebsiteDataStore, pageVisibility: (() -> Bool)? = nil) {
        self.pageVisibility = pageVisibility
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

        var attempt: Attempt?
        var previousFailures = Set<Substring>()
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
            if let chosen = choices().max(by: { $1.isPreferred(over: $0) }) {
                isAnyServerSeen = true
                var current = attempt ?? Attempt()
                if let media = try await playableMedia(chosen, attempt: &current, events: events, deadline: deadline) { return media }
                attempt = current
                isSwitchDue = isSwitchDue || !previousFailures.contains(chosen.key.address)
            }
            if let attempt, !attempt.exhausted.isEmpty {
                if isOutOfServers { break }
                isSwitchDue = true
            }
            if !isOutOfServers, isSwitchDue {
                try Task.checkCancellation()
                guard isPageVisible || Date() < deadline else { break }
                serverIndex += 1
                let isClicked = try await webView.callAsyncJavaScript(Self.clickServer, arguments: ["index": serverIndex], contentWorld: .page) as? Bool ?? false
                log.info("server \(serverIndex) clicked: \(isClicked)")
                if isClicked {
                    previousFailures = Set(attempt?.checks.values.compactMap { $0.media == nil ? $0.source.key.address : nil } ?? [])
                    attempt = nil
                    lastChange = Date()
                } else {
                    if attempt?.exhausted.isEmpty == false { break }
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
        let tested = (Array(observedURLs) + frameURLs).filter { Self.site($0.host) != startSite && !Self.isAd($0) }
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
        pageVisibility?() ?? pageWindow?.isVisible ?? false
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

    private func playableMedia(_ first: Candidate, attempt: inout Attempt, events: AsyncStream<Void>, deadline: Date) async throws -> FoundMedia? {
        let cookieStore = webView.configuration.websiteDataStore.httpCookieStore
        var iterator = events.makeAsyncIterator()
        var owner = first.videoID.isEmpty ? nil : first
        var finalScan: String?
        var isProbed = false
        while isPageVisible || Date() < deadline {
            try Task.checkCancellation()
            let cookies = await cookieStore.allCookies()
            try Task.checkCancellation()
            let elapsed = attempt.started.duration(to: ContinuousClock.now)
            let isPending = elapsed < Self.settlementLimit && (!pendingDocuments.isEmpty || players.contains { $0.isPending })
            var expired = Set<Candidate.Key>()
            var frames: [String: WKFrameInfo] = [:]
            for check in attempt.checks.values {
                let key = check.source.key
                guard let headers = pageHeaders[key.documentID], !check.matches(headers: headers, cookies: cookies) else { continue }
                expired.insert(key)
                let reportedKind = responseKinds.removeValue(forKey: key)
                frames[key.documentID] = check.source.frame
                if attempt.refreshed.contains(key) {
                    attempt.exhausted.insert(key)
                } else {
                    let isContradicted = reportedKind != nil && reportedKind != check.source.addressKind
                    attempt.refreshKinds[key] = isContradicted ? .file : check.request.kind
                    attempt.refreshRanks[check.source.id] = check.media?.kind ?? reportedKind ?? check.source.kind
                }
            }
            if !expired.isEmpty {
                attempt.checks = attempt.checks.filter { !expired.contains($0.value.source.key) }
                for (documentID, keys) in Dictionary(grouping: expired, by: \.documentID) {
                    guard let frame = frames[documentID] else { continue }
                    let addresses = keys.map { String($0.address) }
                    _ = try? await webView.callAsyncJavaScript("window.__yoinkAccessChanged?.(addresses)", arguments: ["addresses": addresses], in: frame, contentWorld: .page)
                }
                finalScan = nil
                continue
            }
            let sources = choices()
            let active = Set(sources.map(\.id))
            for (id, check) in attempt.checks where !active.contains(id) {
                attempt.checks[id] = nil
                if attempt.refreshed.contains(check.source.key) {
                    attempt.exhausted.insert(check.source.key)
                } else if !check.source.videoID.isEmpty {
                    attempt.refreshKinds[check.source.key] = check.request.kind
                }
            }
            for source in sources {
                guard !attempt.refreshed.contains(source.key), let check = attempt.checks[source.id] else { continue }
                if check.media == nil, check.source.videoID.isEmpty, !source.videoID.isEmpty {
                    attempt.refreshKinds[source.key] = check.request.kind
                    attempt.checks[source.id] = nil
                } else if source.kind != check.source.kind, source.kind != check.media?.kind,
                          source.kind == .hls || (source.kind == .dash && check.source.kind == .file) {
                    attempt.checks[source.id] = nil
                }
            }
            let checks = attempt.checks
            func isEligible(_ source: Candidate) -> Bool {
                guard !attempt.exhausted.contains(source.key) else { return false }
                guard let check = checks[source.id] else { return !attempt.refreshed.contains(source.key) }
                return check.media != nil
            }
            let ranked = sources.sorted { $0.isPreferred(over: $1, attempt: attempt) }
            if let previous = owner {
                if players.contains(where: { $0.documentID == previous.documentID && $0.videoID == previous.videoID }) {
                    owner = ranked.first { $0.isSameVideo(as: previous) } ?? previous
                } else {
                    owner = nil
                }
            }
            let chosen = ranked.first { source in
                guard isEligible(source) else { return false }
                guard let owner, checks[source.id]?.media == nil else { return true }
                return source.isSameVideo(as: owner) || source.isPreferred(over: owner, attempt: attempt) ||
                    (source.documentID == owner.documentID && source.videoID.isEmpty && (source.schedulingKind(in: attempt) != .file || source.key == owner.key))
            }
            if let chosen, owner == nil, !chosen.videoID.isEmpty,
               checks[chosen.id] != nil || ranked.allSatisfy({ checks[$0.id]?.media == nil }) {
                owner = chosen
            }
            if let chosen, checks[chosen.id] == nil {
                if isPending, attempt.refreshKinds[chosen.key] != nil {
                    _ = await iterator.next()
                    continue
                }
                attempt.refreshRanks[chosen.id] = nil
                let refreshKind = attempt.refreshKinds.removeValue(forKey: chosen.key)
                var request = makeMedia(chosen, cookies: cookies, refreshKind: refreshKind)
                let access = ProbeAccess(isRefreshed: refreshKind != nil)
                request.probeAccess = access
                let media = try await probe(chosen, request: request)
                if access.isRefreshed {
                    attempt.refreshed.insert(chosen.key)
                    if media == nil { attempt.exhausted.insert(chosen.key) }
                }
                attempt.checks[chosen.id] = Check(source: chosen, request: request, media: media)
                isProbed = true
                finalScan = nil
                continue
            }
            let checkedKind = chosen.flatMap { checks[$0.id]?.media?.kind }
            guard isProbed || chosen != nil || isPending else { return nil }
            let target = chosen ?? first
            guard documents.contains(target.documentID) || isPending else { return nil }
            let isWaitingForScan = !scannedDocuments.contains(target.documentID) && elapsed < Self.settlementLimit
            let isNetworkFile = chosen?.videoID.isEmpty == true && checkedKind != .hls
            if isWaitingForScan || isPending || (isNetworkFile && elapsed < .seconds(4)) {
                _ = await iterator.next()
                finalScan = nil
                continue
            }
            guard documents.contains(target.documentID) else { return nil }
            if finalScan != target.documentID {
                _ = try? await webView.callAsyncJavaScript("window.__yoinkScan?.()", arguments: [:], in: target.frame, contentWorld: .page)
                finalScan = target.documentID
                continue
            }
            guard let chosen, var media = checks[chosen.id]?.media else { return nil }
            media.replaceCookies(cookies)
            guard let player = players.first(where: { $0.documentID == chosen.documentID && $0.videoID == chosen.videoID }) else { return media }
            media.subtitles = player.captions
            for sibling in sources where chosen.isSameVideo(as: sibling) && chosen.key != sibling.key && isEligible(sibling) {
                let refreshKind = attempt.refreshKinds[sibling.key]
                let isRefreshed = attempt.refreshed.contains(sibling.key) || refreshKind != nil
                let check = checks[sibling.id]
                var backup = check?.media ?? makeMedia(sibling, cookies: cookies, refreshKind: refreshKind)
                if check != nil {
                    backup.replaceCookies(cookies)
                } else {
                    backup.formatHint = sibling.schedulingKind(in: attempt)
                }
                backup.fetcher = FrameFetcher(webView: webView, frame: sibling.frame, isDirectBackup: backup.fetcher == nil,
                                              backupKind: check?.request.kind ?? backup.kind, isRefreshed: isRefreshed)
                backup.subtitles = player.captions
                media.alternatives.append(backup)
            }
            return media
        }
        return nil
    }

    private func makeMedia(_ chosen: Candidate, cookies: [HTTPCookie], refreshKind: FoundMedia.Kind?) -> FoundMedia {
        let headers = pageHeaders[chosen.documentID] ?? [:]
        let kind: FoundMedia.Kind = refreshKind == .file ? .file : chosen.probeKind
        var media = FoundMedia(url: chosen.url, kind: kind, title: Self.cleanTitle(webView.title ?? ""), headers: headers, formatHint: chosen.kind)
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
        guard request.kind != .dash else { return nil }
        media.fetcher = FrameFetcher(webView: webView, frame: chosen.frame)
        do { return try await Downloader.probe(media) } catch {
            try Task.checkCancellation()
            log.error("frame probe failed \(chosen.url.absoluteString, privacy: .public): \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    private func clearSources(isKeepingDocuments: Bool = false) {
        players.removeAll()
        network.removeAll()
        playerURLs.removeAll()
        if !isKeepingDocuments {
            documents.removeAll()
            scannedDocuments.removeAll()
            pageHeaders.removeAll()
        }
        observedURLs.removeAll()
        responseKinds.removeAll()
        pendingDocuments.removeAll()
    }

    private func choices() -> [Candidate] {
        (players.flatMap(\.sources) + network).map { source in
            var source = source
            source.responseKind = responseKinds[source.key]
            return source
        }
    }

    private static func isAd(_ url: URL) -> Bool {
        let text = url.absoluteString.lowercased()
        return adMarkers.contains { text.contains($0) }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let updates, let body = message.body as? [String: Any], let observation = body["kind"] as? String,
              let documentID = body["documentID"] as? String, let page = body["page"] as? String else { return }
        guard observation == "document" || documents.contains(documentID) else { return }
        let videoID = body["videoID"] as? String ?? ""
        func candidate(_ text: String, isCurrent: Bool) -> Candidate? {
            guard let url = URL(string: String(text.prefix { $0 != "#" })), url.scheme == "http" || url.scheme == "https", !Self.isAd(url) else { return nil }
            let kind: FoundMedia.Kind
            let address = url.absoluteString.lowercased()
            if address.contains("m3u8") { kind = .hls }
            else if address.contains(".mpd") { kind = .dash }
            else { kind = .file }
            observedURLs.insert(url)
            return Candidate(url: url, addressKind: kind, documentID: documentID, videoID: videoID, isCurrent: isCurrent, frame: message.frameInfo)
        }
        if observation == "document", message.frameInfo.isMainFrame { clearSources() }
        var headers = MediaInventory.pageHeaders(["Referer": page])
        if let referer = headers["Referer"], let url = URL(string: referer), let scheme = url.scheme, let host = url.host {
            headers["Origin"] = "\(scheme)://\(host)"
        }
        pageHeaders[documentID] = headers
        switch observation {
        case "document":
            documents.insert(documentID)
            if isPageVisible {
                webView.evaluateJavaScript("window.__yoinkShowPage?.()", in: message.frameInfo, in: .page, completionHandler: nil)
            }
            return
        case "gone":
            players.removeAll { $0.documentID == documentID }
            network.removeAll { $0.documentID == documentID }
            playerURLs[documentID] = nil
            pageHeaders[documentID] = nil
            documents.remove(documentID)
            responseKinds = responseKinds.filter { $0.key.documentID != documentID }
            scannedDocuments.remove(documentID)
            pendingDocuments.remove(documentID)
        case "pending":
            guard let isPending = body["isPending"] as? Bool else { return }
            if isPending { pendingDocuments.insert(documentID) } else { pendingDocuments.remove(documentID) }
        case "server":
            guard message.frameInfo.isMainFrame else { return }
            clearSources(isKeepingDocuments: true)
        case "scanned":
            scannedDocuments.insert(documentID)
        case "removed":
            if let index = players.firstIndex(where: { $0.documentID == documentID && $0.videoID == videoID }) {
                for source in players.remove(at: index).sources { responseKinds[source.key] = nil }
            }
        case "player":
            guard !videoID.isEmpty, let current = body["current"] as? String, let declared = body["sources"] as? [String],
                  let tracks = body["tracks"] as? [[String: String]], let isPending = body["isPending"] as? Bool else { return }
            let index = players.firstIndex { $0.documentID == documentID && $0.videoID == videoID }
            let previous = index.map { players[$0].sources } ?? []
            let ids = Dictionary(uniqueKeysWithValues: (previous + network).lazy.map { ($0.key, $0.id) })
            var seen = Set<Candidate.Key>()
            let sources = ([current] + declared).compactMap { text -> Candidate? in
                guard var source = candidate(text, isCurrent: text == current), seen.insert(source.key).inserted else { return nil }
                if let id = ids[source.key] { source.id = id }
                return source
            }
            for source in previous where !seen.contains(source.key) { responseKinds[source.key] = nil }
            network.removeAll { seen.contains($0.key) }
            playerURLs[documentID, default: []].formUnion(seen)
            var captions: [RemoteSubtitle] = []
            for track in tracks {
                guard let text = track["url"], let url = URL(string: text), url.scheme == "http" || url.scheme == "https",
                      !captions.contains(where: { $0.url == url }) else { continue }
                captions.append(RemoteSubtitle(url: url, language: SubtitleLanguage.canonical(track["language"])))
            }
            let player = PlayerReport(documentID: documentID, videoID: videoID, sources: sources, captions: captions, isPending: isPending)
            if let index {
                players[index] = player
            } else {
                players.append(player)
            }
        case "net", "hls", "dash":
            guard let text = body["url"] as? String, let source = candidate(text, isCurrent: false) else { return }
            let isOwned = players.contains { $0.sources.contains { $0.key == source.key } }
            if !isOwned, playerURLs[documentID]?.contains(source.key) == true, body["isFresh"] as? Bool != true { return }
            if observation == "hls" { responseKinds[source.key] = .hls }
            if observation == "dash", responseKinds[source.key] != .hls { responseKinds[source.key] = .dash }
            if !isOwned, !network.contains(where: { $0.key == source.key }) { network.append(source) }
        default: return
        }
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
