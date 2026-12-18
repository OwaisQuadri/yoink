import WebKit

@MainActor
final class FrameFetcher {
    private static let script = """
        const controller = new AbortController();
        let reader;
        const abort = () => {
            reader?.cancel();
            controller.abort();
        };
        const timer = setTimeout(abort, timeout);
        window.addEventListener(requestID, abort);
        try {
            const response = await fetch(url, { headers: range ? { Range: range } : {}, signal: controller.signal });
            if (response.status !== 200 && response.status !== 206) {
                controller.abort();
                throw new Error('status ' + response.status);
            }
            const contentRange = response.headers.get('content-range') || '';
            const contentLength = response.headers.get('content-length');
            if (expectedContentRange && (response.status !== 206 || contentRange.toLowerCase() !== expectedContentRange ||
                (contentLength !== null && Number(contentLength) !== rangeLength))) {
                controller.abort();
                return { isInvalidRange: true };
            }
            const total = contentRange.split('/')[1] || '';
            let bytes;
            const limit = expectedContentRange ? rangeLength + 1 : sampleSize;
            if (limit > 0) {
                reader = response.body.getReader();
                bytes = new Uint8Array(limit);
                let count = 0;
                try {
                    while (count < limit) {
                        const { value, done } = await reader.read();
                        if (done) break;
                        const chunk = value.subarray(0, limit - count);
                        bytes.set(chunk, count);
                        count += chunk.length;
                    }
                } finally {
                    await reader.cancel();
                }
                controller.signal.throwIfAborted();
                if (expectedContentRange && count !== rangeLength) return { isInvalidRange: true };
                bytes = bytes.subarray(0, count);
            } else {
                bytes = new Uint8Array(await response.arrayBuffer());
            }
            controller.signal.throwIfAborted();
            let binary = '';
            for (let index = 0; index < bytes.length; index += 0x8000) {
                binary += String.fromCharCode.apply(null, bytes.subarray(index, index + 0x8000));
            }
            return { status: response.status, total, data: btoa(binary) };
        } finally {
            clearTimeout(timer);
            window.removeEventListener(requestID, abort);
        }
        """

    private let webView: WKWebView
    private let frame: WKFrameInfo

    init(webView: WKWebView, frame: WKFrameInfo) {
        self.webView = webView
        self.frame = frame
    }

    func fetch(_ url: URL, range: Range<Int>?, timeout: TimeInterval, sampleSize: Int? = nil, expectedContentRange: String? = nil) async throws -> (data: Data, total: Int?, isPartial: Bool) {
        let header = range.map { "bytes=\($0.lowerBound)-\($0.upperBound - 1)" } ?? ""
        let requestID = UUID().uuidString
        let arguments: [String: Any] = [
            "url": url.absoluteString, "range": header, "timeout": Int(timeout * 1000),
            "sampleSize": sampleSize ?? 0, "requestID": requestID,
            "expectedContentRange": expectedContentRange ?? "", "rangeLength": range?.count ?? 0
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
                        if (result as? [String: Any])?["isInvalidRange"] as? Bool == true { throw Downloader.InvalidRange() }
                        guard let body = result as? [String: Any], let encoded = body["data"] as? String,
                              let data = Data(base64Encoded: encoded) else { throw YoinkError.downloadFailed("The page refused the download") }
                        gate.take()?.resume(returning: (data, Int(body["total"] as? String ?? ""), (body["status"] as? Int) == 206))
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
    var pending: CheckedContinuation<(data: Data, total: Int?, isPartial: Bool), Error>?

    func take() -> CheckedContinuation<(data: Data, total: Int?, isPartial: Bool), Error>? {
        defer { pending = nil }
        return pending
    }
}
