import Foundation
import ReelCore
import Testing
import zlib

@Suite
struct OnlineSubtitlesTests {
    @Test
    func suggestedQueryExtractsReleaseCodesAndCleansSceneNames() {
        #expect(OnlineSubtitles.suggestedQuery(for: URL(filePath: "/Downloads/SNOS-461 最強女主角遭遇遊擊性愛伏擊.mp4")) == "SNOS-461")
        #expect(OnlineSubtitles.suggestedQuery(for: URL(filePath: "/Downloads/snos-461-uncensored-leak.mp4")) == "SNOS-461")
        #expect(OnlineSubtitles.suggestedQuery(for: URL(filePath: "/TV/Northern.Line.S02E05.1080p.BluRay.x265.10bit-RLS.mkv")) == "Northern Line S02E05")
        #expect(OnlineSubtitles.suggestedQuery(for: URL(filePath: "/Movies/Inception.2010.1080p.BluRay.DTS.x264-CtrlHD.mkv")) == "Inception 2010")
        #expect(OnlineSubtitles.suggestedQuery(for: URL(filePath: "/Anime/[SubsPlease] Frieren - 01 (1080p).mkv")) == "Frieren 01")
    }

    @Test
    func openSubtitlesHashMatchesSpecAndRejectsTinyFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "reel-oshash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let tiny = dir.appending(path: "tiny.mp4")
        try Data(repeating: 0x01, count: 1024).write(to: tiny)
        #expect(try OnlineSubtitles.openSubtitlesHash(for: tiny) == nil)

        // 131_072 bytes: first 64 KB of 0x01 (each UInt64 = 0x0101010101010101, 8192 words),
        // last 64 KB of 0x02 (each UInt64 = 0x0202020202020202, 8192 words).
        var payload = Data(repeating: 0x01, count: 65_536)
        payload.append(Data(repeating: 0x02, count: 65_536))
        let file = dir.appending(path: "movie.mkv")
        try payload.write(to: file)

        let expected: UInt64 = 131_072
            &+ (UInt64(8192) &* 0x0101_0101_0101_0101)
            &+ (UInt64(8192) &* 0x0202_0202_0202_0202)
        let result = try #require(try OnlineSubtitles.openSubtitlesHash(for: file))
        #expect(result.byteSize == 131_072)
        #expect(result.hash == String(format: "%016llx", expected))
    }

    @Test
    func allowlistRejectsNonHTTPSCredentialsAndForeignHosts() {
        #expect(OnlineSubtitles.isAllowedSearchURL(URL(string: "https://rest.opensubtitles.org/search/query-test")!))
        #expect(OnlineSubtitles.isAllowedSearchURL(URL(string: "https://www.subtitlecat.com/index.php?search=SNOS-461")!))
        #expect(OnlineSubtitles.isAllowedDownloadURL(URL(string: "https://dl.opensubtitles.org/en/download/file/1.gz")!))
        #expect(OnlineSubtitles.isAllowedDownloadURL(URL(string: "https://dl.opensubtitles.org:443/en/download/file/1.gz")!))
        #expect(OnlineSubtitles.isAllowedDownloadURL(URL(string: "https://www.subtitlecat.com/subs/1/a.srt")!))

        // Default-deny rejections
        #expect(!OnlineSubtitles.isAllowedDownloadURL(URL(string: "http://dl.opensubtitles.org/en/download/file/1.gz")!))
        #expect(!OnlineSubtitles.isAllowedDownloadURL(URL(string: "https://dl.opensubtitles.org:8443/en/download/file/1.gz")!))
        #expect(!OnlineSubtitles.isAllowedSearchURL(URL(string: "https://www.subtitlecat.com:22/index.php?search=a")!))
        #expect(!OnlineSubtitles.isAllowedDownloadURL(URL(string: "file:///etc/passwd")!))
        #expect(!OnlineSubtitles.isAllowedDownloadURL(URL(string: "https://user:pass@dl.opensubtitles.org/file/1.gz")!))
        #expect(!OnlineSubtitles.isAllowedDownloadURL(URL(string: "https://dl.opensubtitles.org.evil.example/file/1.gz")!))
        #expect(!OnlineSubtitles.isAllowedSearchURL(URL(string: "https://evil.example/search")!))
    }

    @Test
    func parseOpenSubtitlesFiltersHostsAndFormats() throws {
        let json = """
        [
          {
            "MatchedBy": "moviehash",
            "SubFileName": "Movie.2024.en.srt",
            "LanguageName": "English",
            "ISO639": "en",
            "SubFormat": "srt",
            "SubDownloadsCnt": "1200",
            "SubDownloadLink": "https://dl.opensubtitles.org/en/download/file/1.gz"
          },
          {
            "MatchedBy": "fulltext",
            "SubFileName": "Evil.srt",
            "LanguageName": "English",
            "ISO639": "en",
            "SubFormat": "srt",
            "SubDownloadsCnt": "99999",
            "SubDownloadLink": "https://evil.example/evil.srt"
          },
          {
            "MatchedBy": "fulltext",
            "SubFileName": "MicroDVD.sub",
            "LanguageName": "English",
            "ISO639": "en",
            "SubFormat": "sub",
            "SubDownloadsCnt": "500",
            "SubDownloadLink": "https://dl.opensubtitles.org/en/download/file/2.gz"
          }
        ]
        """
        let results = OnlineSubtitles.parseOpenSubtitlesJSON(Data(json.utf8))
        #expect(results.count == 1)
        let first = try #require(results.first)
        #expect(first.title == "Movie.2024.en.srt")
        #expect(first.isExactMatch)
        #expect(first.isGzipped)
        #expect(first.languageCode == "en")
        #expect(first.format == .srt)
    }

    @Test
    func parseSubtitleCatExtractsOnlyDirectSafeDownloads() throws {
        let searchHTML = """
        <table>
          <tr><td><a href="subs/1795/SNOS-461.html">SNOS-461.whisper</a></td></tr>
          <tr><td><a href="https://evil.example/subs/bad.html">Evil</a></td></tr>
        </table>
        """
        let entries = OnlineSubtitles.parseSubtitleCatSearchHTML(searchHTML)
        #expect(entries.count == 1)
        #expect(entries[0].title == "SNOS-461.whisper")
        #expect(entries[0].detailURL.absoluteString == "https://www.subtitlecat.com/subs/1795/SNOS-461.html")

        let detailHTML = """
        <title>İstanbul İİİ</title>
        <div class="sub-single"><span><img src="/assets/flags/tw.png"></span><span>Chinese (Traditional)</span><span><a id="download_zh-TW" href="/subs/1795/SNOS-461-zh-TW.srt" class="green-link">Download</a></span></div>
        <div class="sub-single"><span><img src="/assets/flags/fr.png"></span><span>French</span><span><button id="fr" onclick="translate_from_server_folder()">Translate</button></span></div>
        <div class="sub-single"><span><img src="/assets/flags/us.png"></span><span>English</span><span><a id="download_en" href="https://evil.example/bad.srt">Download</a></span></div>
        """
        let results = OnlineSubtitles.parseSubtitleCatDetailHTML(detailHTML, title: "SNOS-461.whisper")
        #expect(results.count == 1)
        #expect(results[0].languageCode == "zh-Hant")
        #expect(results[0].languageName == "Chinese (Traditional)")
        #expect(results[0].downloadURL.absoluteString == "https://www.subtitlecat.com/subs/1795/SNOS-461-zh-TW.srt")
    }

    @Test
    func rankPrioritizesPreferredLanguageThenExactHashThenDownloads() {
        let enHash = OnlineSubtitleResult(
            id: "1", title: "A", languageCode: "en", languageName: "English", format: .srt,
            provider: .openSubtitles, downloadURL: URL(string: "https://dl.opensubtitles.org/1.gz")!,
            downloads: 10, isExactMatch: true
        )
        let enPopular = OnlineSubtitleResult(
            id: "2", title: "B", languageCode: "en", languageName: "English", format: .srt,
            provider: .openSubtitles, downloadURL: URL(string: "https://dl.opensubtitles.org/2.gz")!,
            downloads: 5000, isExactMatch: false
        )
        let zhTW = OnlineSubtitleResult(
            id: "3", title: "C", languageCode: "zh-Hant", languageName: "Chinese (Traditional)", format: .srt,
            provider: .subtitleCat, downloadURL: URL(string: "https://www.subtitlecat.com/subs/1/c.srt")!,
            downloads: 0, isExactMatch: false
        )
        let ranked = OnlineSubtitles.rank([enPopular, enHash, zhTW, zhTW], preferredLanguages: ["zh-Hant", "en"])
        #expect(ranked.map(\.id) == ["3", "1", "2"])
    }

    @Test
    func gunzipDecompressesAndEnforcesMaxBytesCap() throws {
        let original = Data("1\r\n00:00:01,000 --> 00:00:02,000\r\nHello world\r\n".utf8)
        let compressed = try makeGzip(original)
        let roundtripped = try OnlineSubtitles.gunzip(compressed, maxBytes: 1024)
        #expect(roundtripped == original)

        let big = Data(repeating: UInt8(ascii: "A"), count: 4096)
        let bigCompressed = try makeGzip(big)
        #expect(throws: OnlineSubtitleError.fileTooLarge) {
            _ = try OnlineSubtitles.gunzip(bigCompressed, maxBytes: 512)
        }

        let truncated = compressed.dropLast(4)
        #expect(throws: OnlineSubtitleError.invalidSubtitle) {
            _ = try OnlineSubtitles.gunzip(Data(truncated), maxBytes: 1024)
        }
    }

    @Test
    func parseSubtitleCatDetailStaysLinearOnHostileHTML() {
        let row = #"<div class="sub-single"><span>English</span><span><button>Translate</button></span></div>"#
        let hostile = String(repeating: row, count: 10_000)
        let results = OnlineSubtitles.parseSubtitleCatDetailHTML(hostile, title: "Test")
        #expect(results.isEmpty)
    }

    @Test
    func validateSubtitleDataRejectsHTMLAndBinaries() {
        #expect(OnlineSubtitles.validateSubtitleData(Data("1\n00:00:01,000 --> 00:00:02,000\nHi\n".utf8)))
        #expect(!OnlineSubtitles.validateSubtitleData(Data("<!DOCTYPE html><html><body>Error</body></html>".utf8)))
        #expect(!OnlineSubtitles.validateSubtitleData(Data("\u{FEFF}<html><body>Error</body></html>".utf8)))
        #expect(!OnlineSubtitles.validateSubtitleData(Data("<!-- blocked --><html></html>".utf8)))
        #expect(!OnlineSubtitles.validateSubtitleData(Data([0xCF, 0xFA, 0xED, 0xFE, 0x00, 0x00])))
        #expect(!OnlineSubtitles.validateSubtitleData(Data([0x50, 0x4B, 0x03, 0x04, 0x14, 0x00])))
        #expect(!OnlineSubtitles.validateSubtitleData(Data()))
    }

    @Test
    func sidecarURLAvoidsTraversalAndCollisions() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "reel-sidecar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let video = dir.appending(path: "SNOS-461.mp4")
        let first = OnlineSubtitles.sidecarURL(for: video, languageCode: "../../zh-Hant", format: .srt)
        #expect(first.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL)
        #expect(first.lastPathComponent == "SNOS-461.zh-Hant.srt")

        // Dangling symlink at primary path must not be overwritten or followed by writeSubtitle.
        let target = dir.appending(path: "victim.txt")
        try FileManager.default.createSymbolicLink(at: first, withDestinationURL: target)
        let item = OnlineSubtitleResult(
            id: "1", title: "SNOS-461", languageCode: "zh-Hant", languageName: "Chinese (Traditional)",
            format: .srt, provider: .subtitleCat, downloadURL: URL(string: "https://www.subtitlecat.com/subs/1/a.srt")!
        )
        let saved = try OnlineSubtitles.writeSubtitle(
            Data("1\n00:00:01,000 --> 00:00:02,000\nHello\n".utf8),
            for: video,
            result: item
        )
        #expect(saved.lastPathComponent == "SNOS-461.zh-Hant.2.srt")
        #expect(!FileManager.default.fileExists(atPath: target.path(percentEncoded: false)))
    }

    private func makeGzip(_ data: Data) throws -> Data {
        var stream = z_stream()
        let status = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            16 + MAX_WBITS,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        #expect(status == Z_OK)
        defer { deflateEnd(&stream) }

        var output = Data()
        let chunkSize = 4096
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        data.withUnsafeBytes { raw in
            stream.next_in = UnsafeMutablePointer(mutating: raw.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(data.count)
            while true {
                let step: Int32 = buffer.withUnsafeMutableBytes { outRaw in
                    stream.next_out = outRaw.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(chunkSize)
                    return deflate(&stream, Z_FINISH)
                }
                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 { output.append(contentsOf: buffer[0..<produced]) }
                if step == Z_STREAM_END || step != Z_OK { break }
            }
        }
        return output
    }
}
