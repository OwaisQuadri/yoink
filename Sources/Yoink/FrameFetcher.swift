import WebKit

@MainActor
final class FrameFetcher {
    private static let script = """
        const controller = new AbortController();
        const route = { urls: [], isRedirected: false };
        const recordResponse = response => {
            route.urls.push(response.url || '');
            if (response.redirected) route.isRedirected = true;
        };
        let reader;
        const abort = () => {
            reader?.cancel().catch(() => {});
            controller.abort();
        };
        const timer = setTimeout(abort, timeout);
        window.addEventListener(requestID, abort);
        try {
            const options = { signal: controller.signal, yoinkProbe: true, redirect: 'follow' };
            if (isSourceRequest || isSourcePrefix) {
                if (new URL(url).origin === location.origin) options.mode = 'same-origin';
                else options.redirect = 'error';
            }
            let response = await fetch(url, { ...options, headers: range ? { Range: range } : {} });
            recordResponse(response);
            const isPlainRetry = (isPrefixSample && response.status === 206 && !response.headers.has('content-range')) || (isSourcePrefix && response.status === 416);
            if (isPlainRetry) {
                response.body?.cancel().catch(() => {});
                response = await fetch(url, { ...options, headers: {} });
                recordResponse(response);
            }
            if ((isPlainRetry || !range) && response.ok && response.status !== 200) {
                controller.abort();
                return { ...route, isInvalidRange: true };
            }
            if (range && (response.status === 416 || (response.ok && response.status !== 206 && !(response.status === 200 && isPrefixSample)))) {
                controller.abort();
                return { ...route, isInvalidRange: true };
            }
            if (response.status !== 200 && response.status !== 206) {
                controller.abort();
                throw new Error('status ' + response.status);
            }
            const contentRange = response.headers.get('content-range');
            const contentLength = response.headers.get('content-length');
            let bytes;
            if (range) {
                if (!response.body || (response.status === 206 && (!contentRange || Number(contentLength) > rangeLength))) {
                    controller.abort();
                    return { ...route, isInvalidRange: true };
                }
                reader = response.body.getReader();
                const limit = response.status === 206 ? rangeLength + 1 : rangeLength;
                bytes = new Uint8Array(Math.min(limit, (5 << 20) + 1));
                let count = 0;
                try {
                    while (count < limit) {
                        const { value, done } = await reader.read();
                        if (done) break;
                        const chunk = value.subarray(0, limit - count);
                        if (count + chunk.length > bytes.length) {
                            const expanded = new Uint8Array(Math.min(limit, Math.max(bytes.length * 2, count + chunk.length)));
                            expanded.set(bytes);
                            bytes = expanded;
                        }
                        bytes.set(chunk, count);
                        count += chunk.length;
                    }
                } finally {
                    reader.cancel().catch(() => {});
                }
                controller.signal.throwIfAborted();
                if (!count || count > rangeLength) return { ...route, isInvalidRange: true };
                bytes = bytes.subarray(0, count);
            } else {
                bytes = new Uint8Array(await response.arrayBuffer());
            }
            controller.signal.throwIfAborted();
            let binary = '';
            for (let index = 0; index < bytes.length; index += 0x8000) {
                binary += String.fromCharCode.apply(null, bytes.subarray(index, index + 0x8000));
            }
            return { ...route, status: response.status, contentRange, contentLength, etag: response.headers.get('etag'), data: btoa(binary) };
        } catch {
            return route;
        } finally {
            clearTimeout(timer);
            window.removeEventListener(requestID, abort);
        }
        """

    private let webView: WKWebView
    private let frame: WKFrameInfo

    nonisolated let credentialOrigin: URL?
    let isDirectBackup: Bool
    let backupKind: FoundMedia.Kind?
    let isRefreshed: Bool

    init(webView: WKWebView, frame: WKFrameInfo, isDirectBackup: Bool = false, backupKind: FoundMedia.Kind? = nil, isRefreshed: Bool = false) {
        self.webView = webView
        self.frame = frame
        let origin = frame.securityOrigin
        credentialOrigin = URL(string: "\(origin.protocol)://\(origin.host):\(origin.port)")
        self.isDirectBackup = isDirectBackup
        self.backupKind = backupKind
        self.isRefreshed = isRefreshed
    }

    func cookies() async -> [HTTPCookie] {
        await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
    }

    func fetch(_ url: URL, range: Range<Int>?, timeout: TimeInterval, isSample: Bool = false, fileSize: Int? = nil) async throws -> (data: Data, total: Int?, isPartial: Bool) {
        let requested = try range.map { try Downloader.RequestedRange($0, purpose: isSample ? .sample : .payload, fileSize: fileSize) }
        let result = try await fetchResponse(url, requested: requested, timeout: timeout) { _ in }
        return (result.data, result.total, result.isPartial)
    }

    func fetchResponse(_ url: URL, requested: Downloader.RequestedRange?, timeout: TimeInterval, isSourceRequest: Bool = false, onRedirect: @escaping @Sendable (URL) -> Void) async throws -> Downloader.Response {
        let requestID = UUID().uuidString
        let arguments: [String: Any] = [
            "url": url.absoluteString, "range": requested?.header ?? "", "timeout": Int(timeout * 1000),
            "isPrefixSample": requested?.isSample == true && requested?.range.lowerBound == 0, "requestID": requestID,
            "isSourceRequest": isSourceRequest, "isSourcePrefix": requested?.purpose == .sourcePrefix,
            "rangeLength": requested?.range.count ?? 0
        ]
        let gate = Gate()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                gate.pending = continuation
                Task { @MainActor in
                    guard gate.pending != nil else { return }
                    do {
                        let result = try await webView.callAsyncJavaScript(Self.script, arguments: arguments, in: frame, contentWorld: .page)
                        guard gate.pending != nil else { return }
                        guard let body = result as? [String: Any], let urls = body["urls"] as? [String] else { throw YoinkError.downloadFailed("The page refused the download") }
                        var target = url
                        for value in urls {
                            guard let resolved = value.isEmpty ? url : URL(string: value), Downloader.isNetworkURL(resolved) else { throw YoinkError.noVideo }
                            target = resolved
                            if target != url || body["isRedirected"] as? Bool == true { onRedirect(target) }
                        }
                        if body["isInvalidRange"] as? Bool == true { throw Downloader.InvalidRange() }
                        guard let encoded = body["data"] as? String,
                              let data = Data(base64Encoded: encoded) else { throw YoinkError.downloadFailed("The page refused the download") }
                        let status = body["status"] as? Int ?? 0
                        let response = try requested?.validate(status: status, contentRange: body["contentRange"] as? String, contentLength: body["contentLength"] as? String)
                        if let response, status == 206, data.count != response.length { throw Downloader.InvalidRange() }
                        gate.take()?.resume(returning: (data, response?.total, status == 206, target, Downloader.strongETag(body["etag"] as? String)))
                    } catch {
                        gate.take()?.resume(throwing: error)
                    }
                }
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(timeout + 5))
                    gate.take()?.resume(throwing: YoinkError.downloadFailed("The page stopped responding"))
                }
            }
        } onCancel: {
            Task { @MainActor in
                guard let continuation = gate.take() else { return }
                continuation.resume(throwing: CancellationError())
                _ = try? await self.webView.callAsyncJavaScript("window.dispatchEvent(new Event(requestID));", arguments: ["requestID": requestID], in: self.frame, contentWorld: .page)
            }
        }
    }
}

@MainActor
private final class Gate {
    var pending: CheckedContinuation<Downloader.Response, Error>?

    func take() -> CheckedContinuation<Downloader.Response, Error>? {
        defer { pending = nil }
        return pending
    }
}
