import Foundation
import zlib

/// Subtitle providers queried on explicit user request.
public enum OnlineSubtitleProvider: String, Sendable, Hashable, CaseIterable {
    case openSubtitles
    case subtitleCat

    public var displayName: String {
        switch self {
        case .openSubtitles: "OpenSubtitles"
        case .subtitleCat: "SubtitleCat"
        }
    }
}

/// One downloadable subtitle result returned by online search.
public struct OnlineSubtitleResult: Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var languageCode: String
    public var languageName: String
    public var format: SubtitleFormat
    public var provider: OnlineSubtitleProvider
    public var downloadURL: URL
    public var downloads: Int
    public var isExactMatch: Bool
    public var isGzipped: Bool

    public init(
        id: String,
        title: String,
        languageCode: String,
        languageName: String,
        format: SubtitleFormat,
        provider: OnlineSubtitleProvider,
        downloadURL: URL,
        downloads: Int = 0,
        isExactMatch: Bool = false,
        isGzipped: Bool = false
    ) {
        self.id = id
        self.title = title
        self.languageCode = languageCode
        self.languageName = languageName
        self.format = format
        self.provider = provider
        self.downloadURL = downloadURL
        self.downloads = downloads
        self.isExactMatch = isExactMatch
        self.isGzipped = isGzipped
    }

    /// Short uppercase format tag matching `TrackRow`: "SRT", "ASS", "VTT".
    public var formatTag: String {
        format.rawValue.uppercased()
    }
}

/// Errors surfaced to the user during online subtitle search or download.
public enum OnlineSubtitleError: Error, LocalizedError, Equatable, Sendable {
    case offline
    case timedOut
    case blocked
    case invalidResponse
    case fileTooLarge
    case invalidSubtitle
    case saveFailed(String)

    public var errorDescription: String? {
        switch self {
        case .offline: "Could not connect. Check your internet connection."
        case .timedOut: "The subtitle search timed out. Try again."
        case .blocked: "The subtitle server refused the request. Try again later."
        case .invalidResponse: "Received an unreadable response from the subtitle server. Try again."
        case .fileTooLarge: "The subtitle file is too large to open. Pick another result."
        case .invalidSubtitle: "This file isn't a subtitle Reel can read. Pick another result."
        case .saveFailed(let reason): "Could not save subtitle: \(reason)"
        }
    }
}

/// Injected by the `Reel` executable; `ShotMode`, `reelctl`, and tests never touch the network.
public protocol OnlineSubtitleSearching: Sendable {
    func search(
        query: String,
        videoURL: URL?,
        preferredLanguages: [String]
    ) async throws -> [OnlineSubtitleResult]

    func download(_ result: OnlineSubtitleResult, for videoURL: URL) async throws -> URL
}

/// Pure parsing, query cleanup, host allowlisting, hashing, decompression, and safe sidecar saving.
public enum OnlineSubtitles {
    public static let maxSearchResponseBytes = 2 * 1024 * 1024
    public static let maxCompressedSubtitleBytes = 5 * 1024 * 1024
    public static let maxDecompressedSubtitleBytes = 10 * 1024 * 1024
    public static let maxSubtitleCatDetailPages = 3
    public static let maxDisplayedResults = 32

    public static let allowedSearchHosts: Set<String> = [
        "rest.opensubtitles.org",
        "www.subtitlecat.com",
        "subtitlecat.com",
    ]

    public static let allowedDownloadHosts: Set<String> = [
        "dl.opensubtitles.org",
        "www.subtitlecat.com",
        "subtitlecat.com",
    ]

    // MARK: Security validation

    public static func isAllowedSearchURL(_ url: URL) -> Bool {
        isAllowedHTTPS(url, hosts: allowedSearchHosts)
    }

    public static func isAllowedDownloadURL(_ url: URL) -> Bool {
        isAllowedHTTPS(url, hosts: allowedDownloadHosts)
    }

    private static func isAllowedHTTPS(_ url: URL, hosts: Set<String>) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https",
              url.user == nil, url.password == nil,
              (url.port == nil || url.port == 443),
              let host = url.host?.lowercased(), hosts.contains(host) else {
            return false
        }
        return !url.absoluteString.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    // MARK: Query suggestion

    /// Builds a clean search query from a video's filename:
    /// - Extracts release codes like `SNOS-461` or `SSIS-123` when present.
    /// - Otherwise strips codec, resolution, source, and release group noise while keeping title,
    ///   season/episode (`S02E05`), and year (`2010`).
    public static func suggestedQuery(for videoURL: URL) -> String {
        let stem = videoURL.deletingPathExtension().lastPathComponent
        if let code = extractReleaseCode(from: stem) {
            return code
        }
        let cleaned = stripBrackets(stem)
        let rawTokens = cleaned
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: ".", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        var kept: [String] = []
        for token in rawTokens {
            let trimmed = token.trimmingCharacters(in: CharacterSet(charactersIn: "-[](){}"))
            guard !trimmed.isEmpty else { continue }
            if isNoiseToken(trimmed) {
                if !kept.isEmpty { break }
                continue
            }
            // Split trailing release group tag like "x265-RLS" or "10bit-GRP".
            if let hyphen = trimmed.firstIndex(of: "-") {
                let left = String(trimmed[..<hyphen])
                if isNoiseToken(left) {
                    if !kept.isEmpty { break }
                    continue
                }
            }
            kept.append(trimmed)
        }
        let result = kept.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? stem : result
    }

    private static func extractReleaseCode(from stem: String) -> String? {
        // Match codes like SNOS-461, SSIS-123, ABP-987, FC2-PPV-1234567 (not S02E05 or 1080p).
        guard let regex = try? NSRegularExpression(
            pattern: #"(?:^|[^A-Za-z0-9])([A-Za-z]{2,6}-\d{2,5})(?:$|[^A-Za-z0-9])"#
        ) else { return nil }
        let range = NSRange(stem.startIndex..<stem.endIndex, in: stem)
        for match in regex.matches(in: stem, range: range) {
            guard match.numberOfRanges > 1, let r = Range(match.range(at: 1), in: stem) else { continue }
            let candidate = String(stem[r]).uppercased()
            let prefix = candidate.split(separator: "-").first.map(String.init) ?? ""
            if ["WEB", "H", "X", "HD", "UHD", "AAC", "DDP", "DTS", "HDR", "BD", "DVD", "MP", "AV"].contains(prefix) {
                continue
            }
            return candidate
        }
        return nil
    }

    private static func stripBrackets(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"\[[^\]]*\]|\([^)]*\)"#) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
    }

    private static let noiseTokens: Set<String> = [
        "2160p", "1080p", "720p", "480p", "4k", "uhd", "hdrip", "bdrip", "brrip", "bluray",
        "web", "webrip", "webdl", "web-dl", "hdtv", "dvdrip", "cam", "remux", "proper", "repack",
        "x264", "x265", "h264", "h265", "hevc", "av1", "vp9", "10bit", "8bit", "hdr", "hdr10",
        "hdr10plus", "dv", "dovi", "sdr", "aac", "ac3", "eac3", "ddp", "dd5", "dts", "atmos",
        "truehd", "flac", "mp3", "dual", "multi", "uncensored", "leak", "subbed", "dubbed",
    ]

    private static func isNoiseToken(_ token: String) -> Bool {
        let lower = token.lowercased()
        if noiseTokens.contains(lower) { return true }
        if lower.hasPrefix("ddp") || lower.hasPrefix("aac") || lower.hasPrefix("h26") || lower.hasPrefix("x26") {
            return true
        }
        return false
    }

    // MARK: OpenSubtitles 64-bit hash

    /// Standard OpenSubtitles hash: file size + little-endian UInt64 sum of first and last 64 KB.
    /// Returns nil for files smaller than 64 KB.
    public static func openSubtitlesHash(for url: URL) throws -> (hash: String, byteSize: UInt64)? {
        let chunkSize = 65_536
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        guard fileSize >= UInt64(chunkSize) else { return nil }
        try handle.seek(toOffset: 0)
        guard let head = try handle.read(upToCount: chunkSize), head.count == chunkSize else { return nil }
        try handle.seek(toOffset: fileSize - UInt64(chunkSize))
        guard let tail = try handle.read(upToCount: chunkSize), tail.count == chunkSize else { return nil }

        var sum = fileSize
        sum = sum &+ sumLittleEndianUInt64(head)
        sum = sum &+ sumLittleEndianUInt64(tail)
        return (String(format: "%016llx", sum), fileSize)
    }

    private static func sumLittleEndianUInt64(_ data: Data) -> UInt64 {
        var total: UInt64 = 0
        let count = data.count / 8
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for i in 0..<count {
                var value: UInt64 = 0
                memcpy(&value, base.advanced(by: i * 8), 8)
                total = total &+ UInt64(littleEndian: value)
            }
        }
        return total
    }

    // MARK: Search URL builders

    public static func openSubtitlesHashURL(hash: String, byteSize: UInt64) -> URL? {
        guard hash.count == 16, hash.allSatisfy(\.isHexDigit) else { return nil }
        let url = URL(string: "https://rest.opensubtitles.org/search/moviebytesize-\(byteSize)/moviehash-\(hash)")
        return url.flatMap { isAllowedSearchURL($0) ? $0 : nil }
    }

    public static func openSubtitlesQueryURL(query: String) -> URL? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        guard let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        let url = URL(string: "https://rest.opensubtitles.org/search/query-\(encoded)")
        return url.flatMap { isAllowedSearchURL($0) ? $0 : nil }
    }

    public static func subtitleCatSearchURL(query: String) -> URL? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var components = URLComponents(string: "https://www.subtitlecat.com/index.php")
        components?.queryItems = [URLQueryItem(name: "search", value: trimmed)]
        return components?.url.flatMap { isAllowedSearchURL($0) ? $0 : nil }
    }

    // MARK: Response parsing

    private struct OpenSubtitlesItem: Decodable {
        var SubFileName: String?
        var LanguageName: String?
        var ISO639: String?
        var SubFormat: String?
        var SubDownloadLink: String?
        var SubDownloadsCnt: String?
        var MatchedBy: String?
    }

    public static func parseOpenSubtitlesJSON(_ data: Data, exactHash: Bool = false) -> [OnlineSubtitleResult] {
        guard let items = try? JSONDecoder().decode([OpenSubtitlesItem].self, from: data) else { return [] }
        var out: [OnlineSubtitleResult] = []
        for item in items {
            guard let link = item.SubDownloadLink,
                  let url = URL(string: link),
                  isAllowedDownloadURL(url),
                  let rawFormat = item.SubFormat?.lowercased(),
                  ExternalSubtitles.supportedExtensions.contains(rawFormat),
                  let format = SubtitleFormat(fileExtension: rawFormat) else {
                continue
            }
            let title = (item.SubFileName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            let rawLang = (item.ISO639 ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedCode = normalizeLanguageCode(rawLang, fallbackName: item.LanguageName)
            let displayName = languageDisplayName(code: normalizedCode, fallback: item.LanguageName)
            let downloads = Int(item.SubDownloadsCnt ?? "") ?? 0
            let isExact = exactHash || item.MatchedBy?.lowercased() == "moviehash"
            let isGzipped = url.pathExtension.lowercased() == "gz"
            out.append(OnlineSubtitleResult(
                id: "os:\(url.absoluteString)",
                title: title,
                languageCode: normalizedCode,
                languageName: displayName,
                format: format,
                provider: .openSubtitles,
                downloadURL: url,
                downloads: downloads,
                isExactMatch: isExact,
                isGzipped: isGzipped
            ))
        }
        return out
    }

    public struct SubtitleCatEntry: Sendable, Hashable {
        public var title: String
        public var detailURL: URL

        public init(title: String, detailURL: URL) {
            self.title = title
            self.detailURL = detailURL
        }
    }

    public static func parseSubtitleCatSearchHTML(_ html: String, limit: Int = maxSubtitleCatDetailPages) -> [SubtitleCatEntry] {
        guard let regex = try? NSRegularExpression(
            pattern: #"<a\s+href="(subs/[^"]+)"[^>]*>([^<]+)</a>"#,
            options: [.caseInsensitive]
        ) else { return [] }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        var seen = Set<URL>()
        var results: [SubtitleCatEntry] = []
        for match in regex.matches(in: html, range: range) {
            guard match.numberOfRanges > 2,
                  let hrefRange = Range(match.range(at: 1), in: html),
                  let titleRange = Range(match.range(at: 2), in: html) else { continue }
            let href = String(html[hrefRange])
            guard let url = resolveSubtitleCatURL(href), isAllowedSearchURL(url) else { continue }
            guard seen.insert(url).inserted else { continue }
            let title = decodeHTMLEntities(String(html[titleRange])).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            results.append(SubtitleCatEntry(title: title, detailURL: url))
            if results.count >= limit { break }
        }
        return results
    }

    public static func parseSubtitleCatDetailHTML(_ html: String, title: String) -> [OnlineSubtitleResult] {
        // Bound each scan to a single `<div class="sub-single">...</div>` row in linear time so
        // hostile HTML with thousands of non-matching rows cannot trigger quadratic regex backtracking.
        guard let rowLinkRegex = try? NSRegularExpression(
            pattern: #"<span>([^<]+)</span>\s*<span>\s*<a\s+id="download_([A-Za-z0-9_-]+)"[^>]*href="([^"]+\.(?:srt|ass|ssa|vtt))"[^>]*>"#,
            options: [.caseInsensitive]
        ) else { return [] }
        let marker = #"<div class="sub-single""#
        var out: [OnlineSubtitleResult] = []
        var searchStart = html.startIndex
        while let startRange = html.range(of: marker, options: .caseInsensitive, range: searchStart..<html.endIndex) {
            let afterOpen = startRange.upperBound
            let rowEnd = html.range(of: "</div>", options: .caseInsensitive, range: afterOpen..<html.endIndex)?.upperBound ?? html.endIndex
            searchStart = rowEnd
            let slice = String(html[startRange.lowerBound..<rowEnd])
            let nsRange = NSRange(slice.startIndex..<slice.endIndex, in: slice)
            guard let match = rowLinkRegex.firstMatch(in: slice, range: nsRange),
                  match.numberOfRanges > 3,
                  let nameRange = Range(match.range(at: 1), in: slice),
                  let langRange = Range(match.range(at: 2), in: slice),
                  let hrefRange = Range(match.range(at: 3), in: slice) else { continue }
            let rawName = decodeHTMLEntities(String(slice[nameRange])).trimmingCharacters(in: .whitespacesAndNewlines)
            let rawCode = String(slice[langRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            let href = String(slice[hrefRange])
            guard let url = resolveSubtitleCatURL(href), isAllowedDownloadURL(url) else { continue }
            let ext = url.pathExtension.lowercased()
            guard ExternalSubtitles.supportedExtensions.contains(ext),
                  let format = SubtitleFormat(fileExtension: ext) else { continue }
            let code = normalizeLanguageCode(rawCode, fallbackName: rawName)
            let displayName = languageDisplayName(code: code, fallback: rawName)
            out.append(OnlineSubtitleResult(
                id: "sc:\(url.absoluteString)",
                title: title,
                languageCode: code,
                languageName: displayName,
                format: format,
                provider: .subtitleCat,
                downloadURL: url,
                downloads: 0,
                isExactMatch: false,
                isGzipped: false
            ))
        }
        return out
    }

    private static func resolveSubtitleCatURL(_ href: String) -> URL? {
        let trimmed = decodeHTMLEntities(href).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("://") else { return nil }
        let path = trimmed.hasPrefix("/") ? trimmed : "/" + trimmed
        // SubtitleCat links sometimes include raw `@` or spaces in paths; encode only unsafe chars
        // while preserving already-percent-encoded sequences.
        let escaped = path.replacingOccurrences(of: " ", with: "%20")
        return URL(string: "https://www.subtitlecat.com" + escaped)
    }

    private static func decodeHTMLEntities(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&#x27;", with: "'")
    }

    // MARK: Language normalization & ranking

    public static func preferredLanguages(from localeLanguages: [String] = Locale.preferredLanguages) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for raw in localeLanguages {
            let norm = normalizeLanguageCode(raw, fallbackName: nil)
            if !norm.isEmpty, seen.insert(norm).inserted {
                result.append(norm)
            }
        }
        for fallback in ["en", "zh-Hant", "zh-Hans", "ja"] where seen.insert(fallback).inserted {
            result.append(fallback)
        }
        return result
    }

    public static func normalizeLanguageCode(_ raw: String, fallbackName: String?) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "zh-tw", "zh_tw", "zh-hk", "zh_hk", "zh-hant", "cht", "big5":
            return "zh-Hant"
        case "zh-cn", "zh_cn", "zh-sg", "zh_sg", "zh-hans", "chs", "gb":
            return "zh-Hans"
        case "pb", "pt-br", "pt_br":
            return "pt-BR"
        default:
            break
        }
        if let name = fallbackName?.lowercased() {
            if name.contains("chinese") && (name.contains("traditional") || name.contains("taiwan") || name.contains("hk")) {
                return "zh-Hant"
            }
            if name.contains("chinese") && (name.contains("simplified") || name.contains("china")) {
                return "zh-Hans"
            }
        }
        if let tag = LanguageTag(raw) {
            if tag.isChinese {
                switch tag.chineseScript {
                case .traditional?: return "zh-Hant"
                case .simplified?: return "zh-Hans"
                case nil: return "zh"
                }
            }
            if let region = tag.region {
                return "\(tag.code)-\(region)"
            }
            return tag.code
        }
        return lower
    }

    public static func languageDisplayName(code: String, fallback: String?) -> String {
        if let tag = LanguageTag(code) {
            return tag.displayName()
        }
        if let fallback, !fallback.isEmpty {
            return fallback
        }
        return code.isEmpty ? "Unknown" : code.uppercased()
    }

    /// Deduplicates by download URL and ranks by preferred language, exact file-hash match,
    /// download count, and stable name order.
    public static func rank(
        _ results: [OnlineSubtitleResult],
        preferredLanguages: [String]
    ) -> [OnlineSubtitleResult] {
        var seen = Set<URL>()
        let unique = results.filter { seen.insert($0.downloadURL).inserted }
        let langOrder = preferredLanguages
        func languageRank(_ code: String) -> Int {
            if let exact = langOrder.firstIndex(of: code) { return exact }
            let base = code.split(separator: "-").first.map(String.init) ?? code
            if let baseMatch = langOrder.firstIndex(where: { ($0.split(separator: "-").first.map(String.init) ?? $0) == base }) {
                return baseMatch + langOrder.count
            }
            return langOrder.count * 2 + 1
        }
        return unique.sorted { a, b in
            let la = languageRank(a.languageCode)
            let lb = languageRank(b.languageCode)
            if la != lb { return la < lb }
            if a.isExactMatch != b.isExactMatch { return a.isExactMatch }
            if a.downloads != b.downloads { return a.downloads > b.downloads }
            if a.languageName != b.languageName { return a.languageName < b.languageName }
            return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
        }
    }

    /// Distinct language filters present in `results` (in ranked order, up to `limit`).
    public static func availableLanguages(in results: [OnlineSubtitleResult], limit: Int = 5) -> [(code: String, name: String)] {
        var seen = Set<String>()
        var out: [(code: String, name: String)] = []
        for item in results where !item.languageCode.isEmpty {
            if seen.insert(item.languageCode).inserted {
                out.append((item.languageCode, shortFilterName(code: item.languageCode, fallback: item.languageName)))
                if out.count >= limit { break }
            }
        }
        return out
    }

    private static func shortFilterName(code: String, fallback: String) -> String {
        switch code {
        case "zh-Hant": "繁體中文"
        case "zh-Hans": "简体中文"
        case "en": "English"
        case "ja": "日本語"
        case "ko": "한국어"
        default: fallback
        }
    }

    // MARK: Bounded gunzip & payload validation

    /// Decompresses gzip data with a strict output cap to guard against decompression bombs.
    public static func gunzip(_ data: Data, maxBytes: Int = maxDecompressedSubtitleBytes) throws -> Data {
        guard !data.isEmpty else { throw OnlineSubtitleError.invalidSubtitle }
        guard maxBytes > 0, data.count <= Int(UInt32.max) else { throw OnlineSubtitleError.fileTooLarge }
        var stream = z_stream()
        // 16 + MAX_WBITS enables gzip header decoding in zlib.
        let initStatus = inflateInit2_(&stream, 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else { throw OnlineSubtitleError.invalidSubtitle }
        defer { inflateEnd(&stream) }

        var output = Data()
        var exceededLimit = false
        let chunkSize = 32 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        let status: Int32 = data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return Z_DATA_ERROR }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(data.count)

            while true {
                let step: Int32 = buffer.withUnsafeMutableBytes { outRaw in
                    guard let outBase = outRaw.bindMemory(to: Bytef.self).baseAddress else { return Z_MEM_ERROR }
                    stream.next_out = outBase
                    stream.avail_out = uInt(chunkSize)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    if produced > maxBytes - output.count {
                        exceededLimit = true
                        return Z_BUF_ERROR
                    }
                    output.append(contentsOf: buffer[0..<produced])
                }
                if step == Z_STREAM_END { return Z_OK }
                if step != Z_OK { return step }
                if stream.avail_in == 0 && produced == 0 { return Z_DATA_ERROR }
            }
        }

        if exceededLimit { throw OnlineSubtitleError.fileTooLarge }
        guard status == Z_OK else { throw OnlineSubtitleError.invalidSubtitle }
        return output
    }

    /// Rejects empty payloads, HTML error pages, binaries, and oversized data.
    public static func validateSubtitleData(_ data: Data) -> Bool {
        guard !data.isEmpty, data.count <= maxDecompressedSubtitleBytes else { return false }
        let prefix = data.prefix(512)
        // Reject common binary formats (Mach-O, ELF, ZIP, PDF, PNG, JPEG, GZIP).
        let bytes = Array(prefix)
        if bytes.count >= 4 {
            let head4 = (bytes[0], bytes[1], bytes[2], bytes[3])
            switch head4 {
            case (0xCF, 0xFA, 0xED, 0xFE), (0xFE, 0xED, 0xFA, 0xCF), (0xCA, 0xFE, 0xBA, 0xBE),
                 (0x7F, 0x45, 0x4C, 0x46), (0x50, 0x4B, 0x03, 0x04), (0x25, 0x50, 0x44, 0x46),
                 (0x89, 0x50, 0x4E, 0x47), (0xFF, 0xD8, 0xFF, _), (0x1F, 0x8B, _, _):
                return false
            default:
                break
            }
        }
        let isUTF16 = bytes.count >= 2 && ((bytes[0] == 0xFF && bytes[1] == 0xFE) || (bytes[0] == 0xFE && bytes[1] == 0xFF))
        if !isUTF16 && bytes.contains(0) {
            return false
        }
        var sample = String(decoding: prefix, as: UTF8.self)
        if sample.hasPrefix("\u{FEFF}") {
            sample.removeFirst()
        }
        let lowered = sample
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if lowered.hasPrefix("<!doctype") || lowered.hasPrefix("<html")
            || lowered.hasPrefix("<head") || lowered.hasPrefix("<script")
            || lowered.hasPrefix("<!--") {
            return false
        }
        return true
    }

    // MARK: Safe sidecar saving

    /// Builds a traversal-proof sidecar path next to `videoURL` using only the local video stem,
    /// a strict ASCII language token, and a validated subtitle extension.
    public static func sidecarURL(
        for videoURL: URL,
        languageCode: String?,
        format: SubtitleFormat,
        directoryOverride: URL? = nil,
        fileManager: FileManager = .default
    ) -> URL {
        for candidate in sidecarCandidates(
            for: videoURL,
            languageCode: languageCode,
            format: format,
            directoryOverride: directoryOverride
        ) {
            let path = candidate.path(percentEncoded: false)
            if !fileManager.fileExists(atPath: path) && (try? fileManager.destinationOfSymbolicLink(atPath: path)) == nil {
                return candidate
            }
        }
        return uniqueFallbackSidecarURL(
            for: videoURL,
            languageCode: languageCode,
            format: format,
            directoryOverride: directoryOverride
        )
    }

    public static func writeSubtitle(
        _ data: Data,
        for videoURL: URL,
        result: OnlineSubtitleResult,
        fallbackDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> URL {
        guard validateSubtitleData(data) else {
            throw OnlineSubtitleError.invalidSubtitle
        }
        do {
            return try writeExclusively(
                data,
                for: videoURL,
                languageCode: result.languageCode,
                format: result.format,
                directoryOverride: nil
            )
        } catch {
            guard let fallbackDirectory else {
                throw OnlineSubtitleError.saveFailed(error.localizedDescription)
            }
            do {
                try fileManager.createDirectory(at: fallbackDirectory, withIntermediateDirectories: true)
                return try writeExclusively(
                    data,
                    for: videoURL,
                    languageCode: result.languageCode,
                    format: result.format,
                    directoryOverride: fallbackDirectory
                )
            } catch {
                throw OnlineSubtitleError.saveFailed(error.localizedDescription)
            }
        }
    }

    /// Writes with `.withoutOverwriting` (`O_CREAT | O_EXCL`) so existing files and symlinks
    /// (including dangling symlinks) are never overwritten or followed, closing TOCTOU races.
    private static func writeExclusively(
        _ data: Data,
        for videoURL: URL,
        languageCode: String?,
        format: SubtitleFormat,
        directoryOverride: URL?
    ) throws -> URL {
        var candidates = sidecarCandidates(
            for: videoURL,
            languageCode: languageCode,
            format: format,
            directoryOverride: directoryOverride
        )
        candidates.append(uniqueFallbackSidecarURL(
            for: videoURL,
            languageCode: languageCode,
            format: format,
            directoryOverride: directoryOverride
        ))
        for candidate in candidates {
            do {
                try data.write(to: candidate, options: .withoutOverwriting)
                return candidate
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                continue
            } catch let error as POSIXError where error.code == .EEXIST {
                continue
            } catch {
                throw error
            }
        }
        throw OnlineSubtitleError.saveFailed("Could not pick an unused subtitle filename.")
    }

    private static func sidecarCandidates(
        for videoURL: URL,
        languageCode: String?,
        format: SubtitleFormat,
        directoryOverride: URL?
    ) -> [URL] {
        let (dir, base, safeExt) = sidecarComponents(
            for: videoURL,
            languageCode: languageCode,
            format: format,
            directoryOverride: directoryOverride
        )
        return (1...99).map { attempt in
            let name = attempt == 1 ? "\(base).\(safeExt)" : "\(base).\(attempt).\(safeExt)"
            return dir.appending(path: name, directoryHint: .notDirectory)
        }
    }

    private static func uniqueFallbackSidecarURL(
        for videoURL: URL,
        languageCode: String?,
        format: SubtitleFormat,
        directoryOverride: URL?
    ) -> URL {
        let (dir, base, safeExt) = sidecarComponents(
            for: videoURL,
            languageCode: languageCode,
            format: format,
            directoryOverride: directoryOverride
        )
        return dir.appending(path: "\(base).\(UUID().uuidString.prefix(8)).\(safeExt)", directoryHint: .notDirectory)
    }

    private static func sidecarComponents(
        for videoURL: URL,
        languageCode: String?,
        format: SubtitleFormat,
        directoryOverride: URL?
    ) -> (dir: URL, base: String, ext: String) {
        let dir = (directoryOverride ?? videoURL.deletingLastPathComponent()).standardizedFileURL
        let stem = videoURL.deletingPathExtension().lastPathComponent
        let ext = format.rawValue.lowercased()
        let safeExt = ExternalSubtitles.supportedExtensions.contains(ext) ? ext : "srt"
        let safeLang = sanitizeLanguageToken(languageCode)
        let base = safeLang.map { "\(stem).\($0)" } ?? stem
        return (dir, base, safeExt)
    }

    private static func sanitizeLanguageToken(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let allowed = raw.unicodeScalars.filter {
            ($0.value >= 0x41 && $0.value <= 0x5A)
                || ($0.value >= 0x61 && $0.value <= 0x7A)
                || ($0.value >= 0x30 && $0.value <= 0x39)
                || $0 == "-"
        }
        let token = String(String.UnicodeScalarView(allowed)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        guard !token.isEmpty, token.count <= 12 else { return nil }
        return token
    }
}
