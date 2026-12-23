import ReelCore
import SwiftUI

/// In-player subtitle search (`/`): finds lines in the active text track and jumps to any match.
struct SubtitleSearchBar: View {
    static let width: CGFloat = 380
    static let cornerRadius: CGFloat = 14
    static let maxListHeight: CGFloat = 180

    @Bindable var model: PlayerModel
    @FocusState private var fieldFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            searchRow
            if !model.subtitleSearchMatches.isEmpty {
                PanelSeparator()
                matchList
            }
        }
        .padding(6)
        .frame(width: Self.width)
        .continuousSurface(radius: Self.cornerRadius)
        .onAppear { fieldFocused = true }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Subtitle Search")
    }

    private var searchRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(ChromeStyle.secondaryText(colorScheme))
            TextField("Search subtitles", text: $model.subtitleSearchQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($fieldFocused)
                .onSubmit {
                    let shift = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
                    model.stepSubtitleSearch(forward: !shift)
                }
                .onExitCommand { model.closeSubtitleSearch() }
            if let status = statusText {
                Text(status)
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(ChromeStyle.secondaryText(colorScheme))
            }
            HStack(spacing: 2) {
                Button { model.stepSubtitleSearch(forward: false) } label: {
                    Image(systemName: "chevron.up").font(.system(size: 11, weight: .semibold))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .disabled(model.subtitleSearchMatches.isEmpty)
                .help("Previous match")
                .accessibilityLabel("Previous match")
                Button { model.stepSubtitleSearch(forward: true) } label: {
                    Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .disabled(model.subtitleSearchMatches.isEmpty)
                .help("Next match")
                .accessibilityLabel("Next match")
                Button { model.closeSubtitleSearch() } label: {
                    Image(systemName: "xmark").font(.system(size: 10.5, weight: .semibold))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("Close (Esc)")
                .accessibilityLabel("Close subtitle search")
            }
            .foregroundStyle(Color.primary.opacity(0.85))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }

    private var matchList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(model.subtitleSearchMatches.enumerated()), id: \.offset) { index, cue in
                        let selected = model.subtitleSearchIndex == index
                        Button {
                            model.jumpToSubtitleMatch(at: index)
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(TimeFormat.clock(cue.start, duration: model.duration))
                                    .font(.system(size: 11.5).monospacedDigit())
                                    .foregroundStyle(ChromeStyle.secondaryText(colorScheme))
                                    .frame(width: 48, alignment: .leading)
                                Text(cue.text.replacingOccurrences(of: "\n", with: " "))
                                    .font(.system(size: 12))
                                    .foregroundStyle(Color.primary.opacity(0.9))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: PanelMetrics.rowRadius, style: .continuous)
                                    .fill(selected ? Color.primary.opacity(0.12) : .clear)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: PanelMetrics.rowRadius, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .id(index)
                    }
                }
            }
            .onChange(of: model.subtitleSearchIndex) { _, target in
                if let target { proxy.scrollTo(target, anchor: .center) }
            }
        }
        .frame(maxHeight: Self.maxListHeight)
    }

    private var statusText: String? {
        let trimmed = model.subtitleSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if model.subtitleSearchCues.isEmpty {
            return "No text subtitles in this track"
        }
        guard !trimmed.isEmpty else { return nil }
        let count = model.subtitleSearchMatches.count
        guard count > 0 else { return "No matches" }
        if let index = model.subtitleSearchIndex {
            return "\(index + 1) of \(count)"
        }
        return count == 1 ? "1 match" : "\(count) matches"
    }
}
