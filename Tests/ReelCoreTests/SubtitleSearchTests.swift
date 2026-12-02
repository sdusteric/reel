import Testing
@testable import ReelCore

@Suite struct SubtitleSearchTests {
    private let cues = [
        SubtitleCue(start: .seconds(1), end: .seconds(3), text: "Café meeting starts soon"),
        SubtitleCue(start: .seconds(5), end: .seconds(7), text: "Let's check the café menu"),
        SubtitleCue(start: .seconds(9), end: .seconds(11), text: "Coffee and tea"),
        SubtitleCue(start: .seconds(14), end: .seconds(16), text: "Another cafe update later"),
    ]

    @Test func searchIsCaseAndDiacriticInsensitiveAndMultiTerm() {
        let single = SubtitleSearch.search("cafe", in: cues)
        #expect(single.map(\.start) == [.seconds(1), .seconds(5), .seconds(14)])

        let multi = SubtitleSearch.search("  CAFE   MENU ", in: cues)
        #expect(multi.map(\.start) == [.seconds(5)])

        #expect(SubtitleSearch.search("   ", in: cues).isEmpty)
        #expect(SubtitleSearch.search("missing", in: cues).isEmpty)
    }

    @Test func nextMatchAdvancesAndWraps() {
        #expect(SubtitleSearch.nextMatch("cafe", after: .seconds(0), in: cues)?.start == .seconds(1))
        #expect(SubtitleSearch.nextMatch("cafe", after: .seconds(1), in: cues)?.start == .seconds(5))
        #expect(SubtitleSearch.nextMatch("cafe", after: .seconds(5), in: cues)?.start == .seconds(14))
        #expect(SubtitleSearch.nextMatch("cafe", after: .seconds(14), in: cues, wrap: true)?.start == .seconds(1))
        #expect(SubtitleSearch.nextMatch("cafe", after: .seconds(14), in: cues, wrap: false) == nil)
    }

    @Test func standardInputMapBindsSlashToSubtitleSearch() {
        #expect(InputMap.standard.action(for: KeyChord(character: "/")) == .subtitleSearch)
    }
}
