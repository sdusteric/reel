import Foundation
import ReelCore
import Testing
@testable import ReelUI

@MainActor
@Suite struct SubtitleSearchBarTests {
    @Test func openSearchFiltersMatchesStepsAndDismisses() async throws {
        let scratch = try UIScratch()
        defer { scratch.remove() }
        let cues = [
            SubtitleCue(start: .seconds(10), end: .seconds(12), text: "Check the invoice total"),
            SubtitleCue(start: .seconds(25), end: .seconds(28), text: "Unrelated line"),
            SubtitleCue(start: .seconds(40), end: .seconds(43), text: "Another invoice line"),
        ]
        let engine = FakeEngine(options: FakeEngine.Options(subtitleCues: cues))
        let (model, _, _) = makeModel(engine: engine, scratch: scratch)
        await openAndSettle(model, try scratch.makeMediaFile("movie.mkv"))

        model.openSubtitleSearch()
        await model.waitForSubtitleSearchForTest()
        #expect(model.subtitleSearchVisible)
        #expect(model.subtitleSearchCues == cues)

        model.subtitleSearchQuery = "invoice"
        #expect(model.subtitleSearchMatches.map(\.start) == [.seconds(10), .seconds(40)])
        #expect(model.subtitleSearchIndex == nil)

        model.stepSubtitleSearch(forward: true)
        await model.waitForEngineCommands()
        #expect(model.subtitleSearchIndex == 0)
        #expect(engine.seeks.last == .exact(.seconds(10)))

        model.stepSubtitleSearch(forward: true)
        await model.waitForEngineCommands()
        #expect(model.subtitleSearchIndex == 1)
        #expect(engine.seeks.last == .exact(.seconds(40)))

        // Wrapping forward and backward.
        model.stepSubtitleSearch(forward: true)
        await model.waitForEngineCommands()
        #expect(model.subtitleSearchIndex == 0)
        model.stepSubtitleSearch(forward: false)
        await model.waitForEngineCommands()
        #expect(model.subtitleSearchIndex == 1)
        #expect(engine.seeks.last == .exact(.seconds(40)))

        #expect(model.dismissTransient())
        #expect(!model.subtitleSearchVisible)
        #expect(model.subtitleSearchQuery.isEmpty)
        #expect(model.subtitleSearchMatches.isEmpty)
    }
}
