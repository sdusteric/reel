import Foundation
import ReelCore
import Testing
@testable import ReelUI

private final class FakeOnlineSearcher: OnlineSubtitleSearching, @unchecked Sendable {
    var results: [OnlineSubtitleResult]
    var savedURL: URL?
    var searchError: Error?
    var downloadError: Error?
    var lastQuery: String?

    init(results: [OnlineSubtitleResult] = [], savedURL: URL? = nil) {
        self.results = results
        self.savedURL = savedURL
    }

    func search(
        query: String,
        videoURL: URL?,
        preferredLanguages: [String]
    ) async throws -> [OnlineSubtitleResult] {
        lastQuery = query
        if let searchError { throw searchError }
        return results
    }

    func download(_ result: OnlineSubtitleResult, for videoURL: URL) async throws -> URL {
        if let downloadError { throw downloadError }
        return savedURL ?? videoURL.deletingPathExtension().appendingPathExtension("srt")
    }
}

@MainActor
@Suite struct OnlineSubtitlePanelTests {
    @Test func openSearchFiltersDownloadsAndSelectsSubtitle() async throws {
        let scratch = try UIScratch()
        defer { scratch.remove() }
        let video = try scratch.makeMediaFile("SNOS-461 demo.mp4")
        let saved = video.deletingLastPathComponent().appending(path: "SNOS-461 demo.zh-Hant.srt")
        let items = [
            OnlineSubtitleResult(
                id: "1",
                title: "SNOS-461.zh-TW.srt",
                languageCode: "zh-Hant",
                languageName: "Chinese (Traditional)",
                format: .srt,
                provider: .subtitleCat,
                downloadURL: URL(string: "https://www.subtitlecat.com/subs/1/a.srt")!
            ),
            OnlineSubtitleResult(
                id: "2",
                title: "SNOS-461.en.srt",
                languageCode: "en",
                languageName: "English",
                format: .srt,
                provider: .openSubtitles,
                downloadURL: URL(string: "https://dl.opensubtitles.org/1.gz")!,
                isExactMatch: true,
                isGzipped: true
            ),
        ]
        let searcher = FakeOnlineSearcher(results: items, savedURL: saved)
        let engine = FakeEngine()
        let (model, _, _) = makeModel(engine: engine, scratch: scratch)
        model.onlineSubtitleSearcher = searcher
        await openAndSettle(model, video)

        #expect(model.canSearchSubtitlesOnline)
        model.openOnlineSubtitles()
        await model.waitForOnlineSubtitleTasksForTest()
        #expect(model.onlineSubtitlesOpen)
        #expect(model.onlineSubtitleQuery == "SNOS-461")
        #expect(searcher.lastQuery == "SNOS-461")
        #expect(model.filteredOnlineSubtitles.count == 2)
        #expect(model.onlineSubtitleLanguages.map(\.code) == ["zh-Hant", "en"])

        model.setOnlineSubtitleLanguage("zh-Hant")
        #expect(model.filteredOnlineSubtitles.map(\.id) == ["1"])

        model.downloadOnlineSubtitle(items[0])
        await model.waitForOnlineSubtitleTasksForTest()
        await model.waitForEngineCommands()
        #expect(model.activePanel == nil)
        #expect(!model.onlineSubtitlesOpen)
        #expect(engine.calls.contains(.subtitle(.external(saved))))
    }

    @Test func errorsSurfaceAndModeExitsCleanly() async throws {
        let scratch = try UIScratch()
        defer { scratch.remove() }
        let video = try scratch.makeMediaFile("movie.mkv")
        let searcher = FakeOnlineSearcher()
        searcher.searchError = OnlineSubtitleError.offline
        let engine = FakeEngine()
        let (model, _, _) = makeModel(engine: engine, scratch: scratch)
        model.onlineSubtitleSearcher = searcher
        await openAndSettle(model, video)

        model.openOnlineSubtitles()
        await model.waitForOnlineSubtitleTasksForTest()
        #expect(model.onlineSubtitleState == .failed(OnlineSubtitleError.offline.errorDescription!))

        model.closeOnlineSubtitles()
        #expect(!model.onlineSubtitlesOpen)
        #expect(model.activePanel == .subtitles)

        model.openOnlineSubtitles()
        model.closePanel()
        #expect(!model.onlineSubtitlesOpen)
        #expect(model.activePanel == nil)

        // Closing mid-search resets `.searching` back to `.idle` so reopening restarts cleanly.
        model.openOnlineSubtitles()
        model.onlineSubtitleState = .searching
        model.closeOnlineSubtitles()
        #expect(model.onlineSubtitleState == .idle)
    }

    @Test func onlineSubtitlePanelRendersInLightAndDark() throws {
        let outDir = ProcessInfo.processInfo.environment["REEL_ONLINE_SHOT_DIR"]
        for appearance in [ShotAppearance.light, .dark] {
            let image = try #require(ShotRenderer.renderOnlineSubtitles(appearance: appearance))
            #expect(image.width == 2560)
            #expect(image.height == 1440)
            if let outDir {
                let dirURL = URL(filePath: outDir, directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                try ShotRenderer.writePNG(image, to: dirURL.appending(path: "subtitle-online-\(appearance.rawValue).png"))
            }
        }
    }
}
