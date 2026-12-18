import Foundation

struct DASHAccess: Equatable {
    private let url: URL
    let headers: [String: String]
    private let cookie: String?

    private init(_ media: FoundMedia) throws {
        guard MediaInventory.isHTTPURL(media.url),
              media.probeAccess?.nativeCookieStorage?.cookies(for: media.url)?.isEmpty != false else { throw YoinkError.noVideo }
        url = media.url
        headers = MediaInventory.pageHeaders(media.headers)
        let scoped = media.requestHeaders(for: media.url).filter { name, value in
            name.lowercased() == "cookie" && !value.isEmpty && (name == "Cookie" || media.cookies.isEmpty)
        }
        guard scoped.count <= 1, scoped.values.first?.contains(where: \.isNewline) != true else { throw YoinkError.noVideo }
        cookie = scoped.values.first
    }

    static func verified(for media: FoundMedia, protocolClasses: [AnyClass]? = nil) async throws -> DASHAccess {
        try Task.checkCancellation()
        let access = try DASHAccess(media)
        if media.dashAccess == access { return access }
        media.probeAccess?.record(media.url, cookie: access.cookie)
        let configuration = URLSessionConfiguration.ephemeral
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: ManifestDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var target = media.url
        var cookie = access.cookie
        for _ in 0...10 {
            let (data, response) = try await access.fetch(target, session: session, cookie: nil)
            let next = try redirect(response)
            let isPublicManifest = next == nil && ManifestRoot.isMPD(data)
            if let cookie, !cookie.isEmpty {
                guard cookie.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
                      isPublicManifest || target.host?.lowercased() == media.url.host?.lowercased() else { throw YoinkError.noVideo }
                let (browserData, browserResponse) = try await access.fetch(target, session: session, cookie: cookie)
                guard browserResponse.url == response.url, browserResponse.statusCode == response.statusCode,
                      try redirect(browserResponse) == next, next != nil || browserData == data else { throw YoinkError.noVideo }
            }
            guard let next else {
                guard isPublicManifest else { throw YoinkError.noVideo }
                return access
            }
            target = next
            cookie = try access.redirectCookie(for: target, media: media)
        }
        throw YoinkError.noVideo
    }

    static func checkPrefixRedirect(_ response: HTTPURLResponse, to target: URL, for media: FoundMedia) throws {
        guard try redirect(response) == target else { throw YoinkError.noVideo }
        _ = try DASHAccess(media).redirectCookie(for: target, media: media)
    }

    private static func redirect(_ response: HTTPURLResponse) throws -> URL? {
        if response.statusCode == 200 { return nil }
        guard [301, 302, 303, 307, 308].contains(response.statusCode),
              response.value(forHTTPHeaderField: "Set-Cookie") == nil,
              let location = response.value(forHTTPHeaderField: "Location"), !location.isEmpty,
              let next = URL(string: location, relativeTo: response.url)?.absoluteURL, MediaInventory.isHTTPURL(next),
              response.url?.scheme?.lowercased() != "https" || next.scheme?.lowercased() == "https" else { throw YoinkError.noVideo }
        return next
    }

    private func redirectCookie(for target: URL, media: FoundMedia) throws -> String? {
        guard media.probeAccess?.nativeCookieStorage?.cookies(for: target)?.isEmpty != false,
              let storage = URLSessionConfiguration.ephemeral.httpCookieStorage else { throw YoinkError.noVideo }
        for cookie in media.cookies { storage.setCookie(cookie) }
        let scoped = storage.cookies(for: target) ?? []
        let header = HTTPCookie.requestHeaderFields(with: scoped)["Cookie"]
        media.probeAccess?.record(target, cookie: header)
        guard !scoped.isEmpty else { return nil }
        guard let host = target.host?.lowercased(), let header, !header.isEmpty else { throw YoinkError.noVideo }
        let defaultPort = url.scheme?.lowercased() == "https" ? 443 : 80
        if host != url.host?.lowercased() {
            guard target.scheme?.lowercased() == "https" else { throw YoinkError.noVideo }
            let path = target.path(percentEncoded: true)
            for cookie in scoped {
                let prefix = cookie.path.hasSuffix("/") ? cookie.path : cookie.path + "/"
                guard cookie.domain.lowercased() == host, cookie.path.hasPrefix("/"),
                      path == cookie.path || path.hasPrefix(prefix) else { throw YoinkError.noVideo }
            }
        } else if target.scheme?.lowercased() != url.scheme?.lowercased() {
            throw YoinkError.noVideo
        } else if (target.port ?? defaultPort) != (url.port ?? defaultPort) {
            guard var source = URLComponents(url: url, resolvingAgainstBaseURL: true) else { throw YoinkError.noVideo }
            source.port = target.port
            guard let sourceURL = source.url else { throw YoinkError.noVideo }
            let sourcePaths = Set((storage.cookies(for: sourceURL) ?? []).map(\.path))
            guard scoped.allSatisfy({ $0.path != "/" && !sourcePaths.contains($0.path) }) else { throw YoinkError.noVideo }
        }
        return header
    }

    private func fetch(_ target: URL, session: URLSession, cookie: String?) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        var request = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.allHTTPHeaderFields = headers
        request.setValue(Sniffer.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        do {
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse, http.url == target else { throw YoinkError.noVideo }
            return (data, http)
        } catch {
            try Task.checkCancellation()
            throw YoinkError.noVideo
        }
    }

    private final class ManifestRoot: NSObject, XMLParserDelegate {
        private var isManifest: Bool?

        static func isMPD(_ data: Data) -> Bool {
            guard !data.contains(0), data.range(of: Data("<!DOCTYPE".utf8)) == nil else { return false }
            let root = ManifestRoot()
            let parser = XMLParser(data: data)
            parser.shouldProcessNamespaces = true
            parser.externalEntityResolvingPolicy = .never
            parser.delegate = root
            return parser.parse() && root.isManifest == true
        }

        func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
            parser.abortParsing()
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String]) {
            guard isManifest == nil else { return }
            isManifest = elementName == "MPD" && (namespaceURI == "urn:mpeg:dash:schema:mpd:2011" || (namespaceURI ?? "").isEmpty)
        }
    }

    private final class ManifestDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
            nil
        }

        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust ? (.performDefaultHandling, nil) : (.cancelAuthenticationChallenge, nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            await urlSession(session, didReceive: challenge)
        }
    }
}
