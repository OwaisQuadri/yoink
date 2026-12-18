import Foundation

struct DASHAccess: Equatable {
    private let url: URL
    let headers: [String: String]
    private let cookie: String?

    private init(_ media: FoundMedia) throws {
        guard Self.isPublicURL(media.url) else { throw YoinkError.noVideo }
        url = media.url
        headers = media.headers.filter { name, value in
            (name == "Origin" || name == "Referer") && !value.contains(where: \.isNewline)
                && URL(string: value).map(Self.isPublicURL) == true
        }
        let scoped = media.requestHeaders(for: media.url).filter { name, value in
            name.lowercased() == "cookie" && !value.isEmpty && (name == "Cookie" || media.cookies.isEmpty)
        }
        guard scoped.count <= 1, scoped.values.first?.contains(where: \.isNewline) != true else { throw YoinkError.noVideo }
        cookie = scoped.values.first
    }

    static func verified(for media: FoundMedia) async throws -> DASHAccess {
        try Task.checkCancellation()
        let access = try DASHAccess(media)
        if media.dashAccess == access { return access }
        media.probeAccess?.record(media.url, cookie: access.cookie)
        let configuration = URLSessionConfiguration.ephemeral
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
            if let cookie, !cookie.isEmpty {
                guard access.isSameOrigin(target), !cookie.contains(where: \.isNewline) else { throw YoinkError.noVideo }
                let (browserData, browserResponse) = try await access.fetch(target, session: session, cookie: cookie)
                guard browserResponse.url == response.url, browserResponse.statusCode == response.statusCode,
                      try redirect(browserResponse) == next, next != nil || browserData == data else { throw YoinkError.noVideo }
            }
            guard let next else {
                guard !data.isEmpty else { throw YoinkError.noVideo }
                return access
            }
            target = next
            cookie = media.cookies.isEmpty ? nil : media.requestHeaders(for: target)["Cookie"]
            media.probeAccess?.record(target, cookie: cookie)
        }
        throw YoinkError.noVideo
    }

    private static func redirect(_ response: HTTPURLResponse) throws -> URL? {
        if response.statusCode == 200 { return nil }
        guard [301, 302, 303, 307, 308].contains(response.statusCode),
              let location = response.value(forHTTPHeaderField: "Location"), !location.isEmpty,
              let next = URL(string: location, relativeTo: response.url)?.absoluteURL, isPublicURL(next) else { throw YoinkError.noVideo }
        return next
    }

    private func isSameOrigin(_ target: URL) -> Bool {
        let defaultPort = url.scheme?.lowercased() == "https" ? 443 : 80
        return target.scheme?.lowercased() == url.scheme?.lowercased() && target.host?.lowercased() == url.host?.lowercased()
            && (target.port ?? defaultPort) == (url.port ?? defaultPort)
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

    private static func isPublicURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return false }
        return (1...65535).contains(url.port ?? 80)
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
