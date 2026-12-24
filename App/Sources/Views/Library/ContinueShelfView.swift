import PaperModel
import SwiftUI

struct ContinueShelfItem: Identifiable {
    let id: UUID
    let paper: Paper
    let progressFraction: Double
    let lastOpened: Date
}

struct ContinueShelfView<MenuContent: View>: View {
    let items: [ContinueShelfItem]
    let coverService: CoverService
    let libraryStore: LibraryStore
    let activePlaybackPaperID: UUID?
    let isPlaybackActive: Bool
    let livePlaybackFraction: Double?
    var playbackSpeed: Double = 1
    var horizontalPadding: CGFloat? = nil
    var maxCardWidth: CGFloat? = nil
    let onOpen: (Paper) -> Void
    let onResume: (Paper) -> Void
    @ViewBuilder let contextMenu: (Paper) -> MenuContent

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private static var headerGap: CGFloat {
        #if targetEnvironment(macCatalyst)
        12
        #else
        10
        #endif
    }

    private static func cardGap(regular: Bool) -> CGFloat {
        #if targetEnvironment(macCatalyst)
        return 20
        #else
        return regular ? 18 : 14
        #endif
    }

    private var effectivePadding: CGFloat {
        horizontalPadding ?? (horizontalSizeClass == .regular ? 24 : 16)
    }

    private var cardWidth: CGFloat {
        let base: CGFloat
        if dynamicTypeSize.isAccessibilitySize {
            base = horizontalSizeClass == .regular ? 380 : 320
        } else {
            base = horizontalSizeClass == .regular ? 364 : 304
        }
        if let maxCardWidth {
            return min(base, maxCardWidth)
        }
        return base
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.headerGap) {
            HStack(alignment: .firstTextBaseline) {
                Text("Continue Reading")
                    .font(.title3.weight(.bold))
                    .accessibilityAddTraits(.isHeader)

                Spacer()
            }
            .padding(.horizontal, effectivePadding)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Self.cardGap(regular: horizontalSizeClass == .regular)) {
                    ForEach(items) { item in
                        let entry = coverService.entry(for: item.paper.id)
                        let effectiveFraction = (activePlaybackPaperID == item.paper.id)
                            ? (livePlaybackFraction ?? item.progressFraction)
                            : item.progressFraction
                        let isCurrentlyPlaying = (activePlaybackPaperID == item.paper.id) && isPlaybackActive

                        ContinueCardView(
                            paper: item.paper,
                            entry: entry,
                            progressFraction: effectiveFraction,
                            lastOpened: item.lastOpened,
                            isCurrentlyPlaying: isCurrentlyPlaying,
                            listeningSeconds: libraryStore.listeningSeconds(for: item.paper),
                            playbackSpeed: playbackSpeed,
                            cardWidth: cardWidth,
                            onOpen: { onOpen(item.paper) },
                            onResume: { onResume(item.paper) }
                        )
                        .macOpenInWindowOnDoubleClick(item.paper.id)
                        .onDrag {
                            PaperDragConstants.makeItemProvider(for: item.paper)
                        }
                        .contextMenu {
                            contextMenu(item.paper)
                        }
                        .task(id: "\(item.paper.id.uuidString)-\(item.paper.blocks.count)-\(item.paper.coverImagePath ?? "")") {
                            await coverService.ensureLoaded(
                                for: item.paper,
                                paperDirectory: libraryStore.paperDirectory(for: item.paper.id)
                            )
                        }
                    }
                }
                .padding(.horizontal, effectivePadding)
                .padding(.vertical, 4)
            }
            .scrollTargetBehavior(.viewAligned)
        }
    }
}

private struct ContinueCardView: View {
    fileprivate static var cardInset: CGFloat {
        #if targetEnvironment(macCatalyst)
        16
        #else
        14
        #endif
    }

    let paper: Paper
    let entry: CoverEntry
    let progressFraction: Double
    let lastOpened: Date
    let isCurrentlyPlaying: Bool
    let listeningSeconds: Double?
    let playbackSpeed: Double
    let cardWidth: CGFloat
    let onOpen: () -> Void
    let onResume: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var tintColor: Color {
        entry.dominantColor?.color ?? .accentColor
    }

    /// The reading script's own length once the paper has been opened, as in the player; before that, a word count.
    private var totalSeconds: Double? {
        if let listeningSeconds { return listeningSeconds }
        guard let minutes = entry.metrics?.estimatedMinutes, minutes > 0 else { return nil }
        return Double(minutes) * 60
    }

    private var statusSummaryText: String {
        let pct = Int((progressFraction * 100).rounded())
        var parts: [String] = []
        if pct > 0 {
            parts.append("\(pct)%")
        } else {
            parts.append("Not started")
        }

        if progressFraction >= 0.99 {
            parts.append("Finished")
        } else if let totalSeconds {
            parts.append("\(ListeningTime.text(seconds: totalSeconds * (1 - progressFraction) / max(playbackSpeed, 0.1))) left")
        }
        return parts.joined(separator: " • ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            artworkHeader
                .frame(height: 118)
                .frame(maxWidth: .infinity)
                .clipped()

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(paper.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        if !paper.authors.isEmpty {
                            Text(paper.authors.prefix(2).joined(separator: ", "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)

                    Button(action: onResume) {
                        Image(systemName: isCurrentlyPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 36))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, tintColor)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .accessibilityLabel(isCurrentlyPlaying ? "Pause \(paper.title)" : "Resume listening to \(paper.title)")
                }

                VStack(alignment: .leading, spacing: 5) {
                    ProgressView(value: progressFraction)
                        .tint(tintColor)

                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(statusSummaryText)
                                .lineLimit(2)
                            SourceBadgeView(source: paper.source, compact: true)
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    } else {
                        HStack(spacing: 6) {
                            Text(statusSummaryText)
                                .lineLimit(1)

                            Spacer(minLength: 4)

                            SourceBadgeView(source: paper.source, compact: true)
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(Self.cardInset)
        }
        .frame(width: cardWidth, alignment: .topLeading)
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08),
                    lineWidth: 0.75
                )
        )
        .shadow(
            color: .black.opacity(colorScheme == .dark ? 0.35 : 0.08),
            radius: 10,
            x: 0,
            y: 4
        )
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .hoverEffect(.lift)
        .onTapGesture(perform: onOpen)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(paper.title), \(statusSummaryText)")
        .accessibilityHint("Opens paper reader")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: isCurrentlyPlaying ? "Pause" : "Resume Listening") {
            onResume()
        }
    }

    @ViewBuilder
    private var artworkHeader: some View {
        ZStack(alignment: .bottomLeading) {
            // Soft ambient tinted backdrop
            LinearGradient(
                colors: [
                    tintColor.opacity(colorScheme == .dark ? 0.30 : 0.18),
                    tintColor.opacity(colorScheme == .dark ? 0.12 : 0.06)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            if let hero = entry.heroFigureImage {
                HStack(spacing: 12) {
                    PaperCoverArtView(
                        paper: paper,
                        entry: entry,
                        cornerRadius: 6,
                        isPlaying: isCurrentlyPlaying,
                        showShadow: true
                    )
                    .frame(width: 62, height: 86)

                    Image(uiImage: hero)
                        .resizable()
                        .scaledToFit()
                        .padding(6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.white.opacity(colorScheme == .dark ? 0.94 : 0.98))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                        )
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 10)
            } else {
                HStack(spacing: 14) {
                    PaperCoverArtView(
                        paper: paper,
                        entry: entry,
                        cornerRadius: 7,
                        isPlaying: isCurrentlyPlaying,
                        showShadow: true
                    )
                    .frame(width: 68, height: 94)

                    VStack(alignment: .leading, spacing: 5) {
                        if let arxivID = paper.arxivID, !arxivID.isEmpty {
                            Text("arXiv:\(arxivID)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        if let abstract = entry.metrics?.abstractExcerpt {
                            Text(abstract)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(4)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.top, 2)
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 10)
            }
        }
    }

    private var cardBackground: some View {
        ZStack {
            Color(.secondarySystemGroupedBackground)
            LinearGradient(
                colors: [
                    tintColor.opacity(colorScheme == .dark ? 0.14 : 0.08),
                    Color.clear
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }
}
