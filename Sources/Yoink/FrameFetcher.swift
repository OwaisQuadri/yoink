import WebKit

@MainActor
final class FrameFetcher {
    private static let script = """
        const controller = new AbortController();
        let reader;
        const abort = () => {
            reader?.cancel().catch(() => {});
            controller.abort();
        };
        const timer = setTimeout(abort, timeout);
        window.addEventListener(requestID, abort);
        try {
            let response = await fetch(url, { headers: range ? { Range: range } : {}, signal: controller.signal });
            const isHiddenRange = isPrefixSample && response.status === 206 && !response.headers.has('content-range');
            if (isHiddenRange) {
                response.body?.cancel().catch(() => {});
                response = await fetch(url, { headers: {}, signal: controller.signal });
            }
            if ((isHiddenRange || (isFile && !range)) && response.ok && response.status !== 200) {
                controller.abort();
                return { isInvalidRange: true };
            }
            if (range && (response.status === 416 || (response.ok && response.status !== 206 && !(response.status === 200 && isPrefixSample)))) {
                controller.abort();
                return { isInvalidRange: true };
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
                    return { isInvalidRange: true };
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
                if (!count || count > rangeLength) return { isInvalidRange: true };
                bytes = bytes.subarray(0, count);
            } else {
                bytes = new Uint8Array(await response.arrayBuffer());
            }
            controller.signal.throwIfAborted();
            let binary = '';
            for (let index = 0; index < bytes.length; index += 0x8000) {
                binary += String.fromCharCode.apply(null, bytes.subarray(index, index + 0x8000));
            }
            return { status: response.status, contentRange, contentLength, data: btoa(binary) };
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

    func fetch(_ url: URL, range: Range<Int>?, timeout: TimeInterval, isFile: Bool, isSample: Bool = false, fileSize: Int? = nil) async throws -> (data: Data, total: Int?, isPartial: Bool) {
        let requested = try range.map { try Downloader.RequestedRange($0, isSample: isSample, fileSize: fileSize) }
        let requestID = UUID().uuidString
        let arguments: [String: Any] = [
            "url": url.absoluteString, "range": requested?.header ?? "", "timeout": Int(timeout * 1000),
            "isPrefixSample": isSample && range?.lowerBound == 0, "requestID": requestID,
            "isFile": isFile, "rangeLength": range?.count ?? 0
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
                        let status = body["status"] as? Int ?? 0
                        let response = try requested?.validate(status: status, contentRange: body["contentRange"] as? String, contentLength: body["contentLength"] as? String)
                        if let response, status == 206, data.count != response.length { throw Downloader.InvalidRange() }
                        gate.take()?.resume(returning: (data, response?.total, status == 206))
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
