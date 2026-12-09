import Foundation

/// One text subtitle line with its plain text for searching.
public struct SubtitleCue: Sendable, Hashable {
    public var start: MediaTime
    public var end: MediaTime
    public var text: String

    public init(start: MediaTime, end: MediaTime, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }
}

/// Case- and diacritic-insensitive search across a subtitle track's cues.
public enum SubtitleSearch {
    public static func search(_ query: String, in cues: [SubtitleCue]) -> [SubtitleCue] {
        let terms = query
            .split(whereSeparator: \.isWhitespace)
            .map { fold(String($0)) }
            .filter { !$0.isEmpty }
        guard !terms.isEmpty else { return [] }
        return cues.filter { cue in
            let folded = fold(cue.text)
            return terms.allSatisfy { folded.contains($0) }
        }
    }

    public static func stepIndex(
        in matches: [SubtitleCue],
        currentIndex: Int?,
        position: MediaTime,
        forward: Bool
    ) -> Int? {
        guard !matches.isEmpty else { return nil }
        if let current = currentIndex, matches.indices.contains(current) {
            return (current + (forward ? 1 : matches.count - 1)) % matches.count
        }
        if forward {
            let threshold = position + MediaTime.milliseconds(10)
            return matches.firstIndex { $0.start > threshold } ?? 0
        }
        return matches.lastIndex { $0.start < position } ?? (matches.count - 1)
    }

    public static func nextMatch(
        _ query: String,
        after time: MediaTime,
        in cues: [SubtitleCue],
        wrap: Bool = true
    ) -> SubtitleCue? {
        let matches = search(query, in: cues)
        let threshold = time + MediaTime.milliseconds(10)
        return matches.first { $0.start > threshold } ?? (wrap ? matches.first : nil)
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}
