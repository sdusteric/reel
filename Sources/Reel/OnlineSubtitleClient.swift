import Foundation
import ReelCore

/// The only file in Reel permitted to use `URLSession` (enforced by `.swiftlint.yml`).
/// Runs strictly on explicit user action in the Subtitles panel: never on file open, never in
/// `ShotMode`, `reelctl`, or automated tests.
nonisolated final class OnlineSubtitleClient: OnlineSubtitleSearching, @unchecked Sendable {
    private let session: URLSession
    private let fallbackDirectory: URL
    private let onLog: @Sendable (String) -> Void

    init(fallbackDirectory: URL, onLog: @escaping @Sendable (String) -> Void) {
        self.fallbackDirectory = fallbackDirectory
        self.onLog = onLog
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 25
        config.httpCookieStorage = nil
        config.urlCache = nil
        self.session = URLSession(configuration: config)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    func search(
        query: String,
        videoURL: URL?,
        preferredLanguages: [String]
    ) async throws -> [OnlineSubtitleResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let hashInfo: (hash: String, byteSize: UInt64)? = if let videoURL, videoURL.isFileURL {
            try? OnlineSubtitles.openSubtitlesHash(for: videoURL)
        } else {
            nil
        }

        var collected: [OnlineSubtitleResult] = []
        var firstError: OnlineSubtitleError?
        var succeeded = false

        await withTaskGroup(of: Result<[OnlineSubtitleResult], OnlineSubtitleError>.self) { group in
            if let hashInfo,
               let url = OnlineSubtitles.openSubtitlesHashURL(hash: hashInfo.hash, byteSize: hashInfo.byteSize) {
                group.addTask { await self.fetchOpenSubtitles(url: url, exactHash: true) }
            }
            if let url = OnlineSubtitles.openSubtitlesQueryURL(query: trimmed) {
                group.addTask { await self.fetchOpenSubtitles(url: url, exactHash: false) }
            }
            if let url = OnlineSubtitles.subtitleCatSearchURL(query: trimmed) {
                group.addTask { await self.fetchSubtitleCat(searchURL: url) }
            }

            for await outcome in group {
                switch outcome {
                case .success(let items):
                    succeeded = true
                    collected.append(contentsOf: items)
                case .failure(let error):
                    if firstError == nil { firstError = error }
                }
            }
        }

        if !succeeded, let firstError {
            throw firstError
        }
        let ranked = OnlineSubtitles.rank(collected, preferredLanguages: preferredLanguages)
        return Array(ranked.prefix(OnlineSubtitles.maxDisplayedResults))
    }

    func download(_ result: OnlineSubtitleResult, for videoURL: URL) async throws -> URL {
        guard OnlineSubtitles.isAllowedDownloadURL(result.downloadURL) else {
            throw OnlineSubtitleError.blocked
        }
        try Task.checkCancellation()
        let raw = try await fetchBounded(
            url: result.downloadURL,
            userAgent: result.provider == .openSubtitles ? "TemporaryUserAgent" : "Reel/1.0 (macOS)",
            maxBytes: OnlineSubtitles.maxCompressedSubtitleBytes,
            allowlist: OnlineSubtitles.isAllowedDownloadURL
        )
        try Task.checkCancellation()
        let payload: Data = if result.isGzipped || (raw.count >= 2 && raw[0] == 0x1F && raw[1] == 0x8B) {
            try OnlineSubtitles.gunzip(raw, maxBytes: OnlineSubtitles.maxDecompressedSubtitleBytes)
        } else {
            raw
        }
        try Task.checkCancellation()
        let saved = try OnlineSubtitles.writeSubtitle(
            payload,
            for: videoURL,
            result: result,
            fallbackDirectory: fallbackDirectory
        )
        onLog("saved online subtitle from \(result.provider.displayName): \(saved.lastPathComponent)")
        return saved
    }

    // MARK: Providers

    private func fetchOpenSubtitles(url: URL, exactHash: Bool) async -> Result<[OnlineSubtitleResult], OnlineSubtitleError> {
        do {
            let data = try await fetchBounded(
                url: url,
                userAgent: "TemporaryUserAgent",
                maxBytes: OnlineSubtitles.maxSearchResponseBytes,
                allowlist: OnlineSubtitles.isAllowedSearchURL
            )
            return .success(OnlineSubtitles.parseOpenSubtitlesJSON(data, exactHash: exactHash))
        } catch let error as OnlineSubtitleError {
            return .failure(error)
        } catch {
            return .failure(mapError(error))
        }
    }

    private func fetchSubtitleCat(searchURL: URL) async -> Result<[OnlineSubtitleResult], OnlineSubtitleError> {
        do {
            let searchData = try await fetchBounded(
                url: searchURL,
                userAgent: "Reel/1.0 (macOS)",
                maxBytes: OnlineSubtitles.maxSearchResponseBytes,
                allowlist: OnlineSubtitles.isAllowedSearchURL
            )
            let html = String(decoding: searchData, as: UTF8.self)
            let entries = OnlineSubtitles.parseSubtitleCatSearchHTML(html)
            guard !entries.isEmpty else { return .success([]) }

            var results: [OnlineSubtitleResult] = []
            await withTaskGroup(of: [OnlineSubtitleResult].self) { group in
                for entry in entries {
                    group.addTask {
                        guard let detailData = try? await self.fetchBounded(
                            url: entry.detailURL,
                            userAgent: "Reel/1.0 (macOS)",
                            maxBytes: OnlineSubtitles.maxSearchResponseBytes,
                            allowlist: OnlineSubtitles.isAllowedSearchURL
                        ) else { return [] }
                        let detailHTML = String(decoding: detailData, as: UTF8.self)
                        return OnlineSubtitles.parseSubtitleCatDetailHTML(detailHTML, title: entry.title)
                    }
                }
                for await batch in group {
                    results.append(contentsOf: batch)
                }
            }
            return .success(results)
        } catch let error as OnlineSubtitleError {
            return .failure(error)
        } catch {
            return .failure(mapError(error))
        }
    }

    // MARK: Bounded HTTPS fetch with redirect allowlist

    private func fetchBounded(
        url: URL,
        userAgent: String,
        maxBytes: Int,
        allowlist: @escaping @Sendable (URL) -> Bool
    ) async throws -> Data {
        guard allowlist(url) else { throw OnlineSubtitleError.blocked }
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

        let delegate = AllowlistRedirectDelegate(allowlist: allowlist)
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request, delegate: delegate)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw mapError(error)
        }

        guard let http = response as? HTTPURLResponse,
              let finalURL = http.url, allowlist(finalURL) else {
            throw OnlineSubtitleError.blocked
        }
        guard (200..<300).contains(http.statusCode) else {
            throw (300..<400).contains(http.statusCode) || http.statusCode == 403 || http.statusCode == 429
                ? OnlineSubtitleError.blocked
                : OnlineSubtitleError.invalidResponse
        }
        if http.expectedContentLength > Int64(maxBytes) {
            throw OnlineSubtitleError.fileTooLarge
        }

        var data = Data()
        if http.expectedContentLength > 0 {
            data.reserveCapacity(min(Int(http.expectedContentLength), maxBytes))
        }
        do {
            for try await byte in bytes {
                if data.count >= maxBytes {
                    throw OnlineSubtitleError.fileTooLarge
                }
                data.append(byte)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as OnlineSubtitleError {
            throw error
        } catch {
            throw mapError(error)
        }
        return data
    }

    private func mapError(_ error: Error) -> OnlineSubtitleError {
        if let subError = error as? OnlineSubtitleError { return subError }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorCannotFindHost,
                 NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed:
                return .offline
            case NSURLErrorTimedOut:
                return .timedOut
            default:
                return .invalidResponse
            }
        }
        return .invalidResponse
    }
}

/// Refuses any HTTP redirect that leaves the allowed HTTPS host list.
private nonisolated final class AllowlistRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    let allowlist: @Sendable (URL) -> Bool

    init(allowlist: @escaping @Sendable (URL) -> Bool) {
        self.allowlist = allowlist
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        guard let target = request.url, allowlist(target) else {
            return nil
        }
        return request
    }
}
