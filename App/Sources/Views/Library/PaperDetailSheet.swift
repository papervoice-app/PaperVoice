import PaperModel
import SwiftUI

struct PaperDetailSheet: View {
    let paper: Paper
    @Bindable var libraryStore: LibraryStore
    @Bindable var coverService: CoverService
    @Bindable var playback: PlaybackController
    /// Read and Listen are left out when the sheet is opened from the reader itself.
    var onRead: (() -> Void)? = nil
    var onListen: (() -> Void)? = nil
    let onManageCollections: () -> Void
    var onOpenInNewWindow: (() -> Void)? = nil
    /// Delete is left out when the sheet is opened from the reader.
    var onDelete: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows

    private var entry: CoverEntry {
        coverService.entry(for: paper.id)
    }

    private var progressFraction: Double {
        if playback.paper?.id == paper.id && !playback.utterances.isEmpty {
            return playback.progressFraction
        }
        return libraryStore.progressFraction(for: paper)
    }

    private var tintColor: Color {
        entry.dominantColor?.color ?? .accentColor
    }

    private var paperCollections: [PaperCollection] {
        libraryStore.collections(for: paper.id)
    }

    private var hasOriginalPDF: Bool {
        FileManager.default.fileExists(atPath: libraryStore.originalPDFURL(for: paper.id).path)
    }

    private var isCurrentlyPlaying: Bool {
        playback.paper?.id == paper.id && playback.isPlaying
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    heroHeader

                    if onRead != nil || onListen != nil {
                        actionButtons
                    }

                    if progressFraction > 0 || (entry.metrics?.estimatedMinutes ?? 0) > 0 {
                        progressSection
                    }

                    if let metrics = entry.metrics {
                        statsGrid(metrics: metrics)
                    }

                    if let abstract = entry.metrics?.abstractExcerpt {
                        abstractSection(abstract)
                    }

                    if let heroImage = entry.heroFigureImage {
                        heroFigureSection(image: heroImage, caption: entry.heroFigureCaption)
                    }

                    if !paperCollections.isEmpty {
                        collectionsSection
                    }

                    secondaryActionsSection
                }
                .padding(.bottom, 28)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: paper.id) {
                await coverService.ensureLoaded(
                    for: paper,
                    paperDirectory: libraryStore.paperDirectory(for: paper.id)
                )
            }
        }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
    }

    private var heroHeader: some View {
        VStack(spacing: 16) {
            PaperCoverArtView(
                paper: paper,
                entry: entry,
                cornerRadius: 12,
                isPlaying: isCurrentlyPlaying,
                showShadow: true
            )
            .frame(width: 168, height: 226)
            .padding(.top, 8)

            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    SourceBadgeView(source: paper.source)

                    if let arxivID = paper.arxivID, !arxivID.isEmpty {
                        Text("arXiv:\(arxivID)")
                            .font(.caption2.monospaced())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.secondary.opacity(0.14)))
                    }
                }

                Text(paper.title)
                    .font(.title3.weight(.bold))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)

                if paper.topics != nil {
                    TopicChipsView(topics: paper.topics, limit: 2)
                }

                if !paper.authors.isEmpty {
                    Text(paper.authors.joined(separator: ", "))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .padding(.horizontal, 20)
                }

                if let date = paper.documentDate {
                    Text(date.labelledText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    Text("Opened \(libraryStore.lastOpenedDate(for: paper), style: .relative)")
                    Text("•")
                    Text("Added \(paper.importedAt.formatted(date: .abbreviated, time: .omitted))")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
        .background(
            LinearGradient(
                colors: [
                    tintColor.opacity(colorScheme == .dark ? 0.24 : 0.14),
                    Color(.systemGroupedBackground)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    private var actionButtons: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                if onRead != nil { readButton }
                if onListen != nil { listenButton }
            }
            VStack(spacing: 10) {
                if onRead != nil { readButton }
                if onListen != nil { listenButton }
            }
        }
        .padding(.horizontal, 16)
    }

    private var readButton: some View {
        Button {
            dismiss()
            onRead?()
        } label: {
            Label("Read", systemImage: "book.pages")
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
        }
        .buttonStyle(.borderedProminent)
        .tint(tintColor)
        .hoverEffect(.highlight)
    }

    private var listenButton: some View {
        Button {
            dismiss()
            onListen?()
        } label: {
            Label(
                isCurrentlyPlaying ? "Pause" : (progressFraction > 0 ? "Resume" : "Listen"),
                systemImage: isCurrentlyPlaying ? "pause.fill" : "play.fill"
            )
            .font(.headline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
        }
        .buttonStyle(.bordered)
        .tint(tintColor)
        .hoverEffect(.highlight)
    }

    private var progressSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Progress")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Spacer()
                Text("\(Int((progressFraction * 100).rounded()))%")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            ProgressView(value: progressFraction)
                .tint(tintColor)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
        .padding(.horizontal, 16)
    }

    private func statsGrid(metrics: PaperMetrics) -> some View {
        let seconds = libraryStore.listeningSeconds(for: paper) ?? Double(metrics.estimatedMinutes) * 60
        let items: [(String, String, String)] = [
            ("Pages", metrics.pageCount.map { "\($0)" } ?? "—", "doc.on.doc"),
            ("Sections", "\(metrics.sectionCount)", "list.bullet.indent"),
            ("Figures", "\(metrics.figureCount)", "photo.on.rectangle"),
            ("Audio", seconds > 0 ? ListeningTime.text(seconds: seconds) : "—", "headphones")
        ]

        return LazyVGrid(
            columns: [GridItem(.adaptive(minimum: dynamicTypeSize.isAccessibilitySize ? 130 : 82), spacing: 10)],
            spacing: 10
        ) {
            ForEach(items, id: \.0) { label, value, icon in
                VStack(spacing: 4) {
                    Image(systemName: icon)
                        .font(.caption)
                        .foregroundStyle(tintColor)
                    Text(value)
                        .font(.headline.monospacedDigit())
                    Text(label)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color(.secondarySystemGroupedBackground))
                )
            }
        }
        .padding(.horizontal, 16)
    }

    private func abstractSection(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Abstract")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            Text(text)
                .font(.subheadline)
                .foregroundStyle(.primary.opacity(0.9))
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
        .padding(.horizontal, 16)
    }

    private func heroFigureSection(image: UIImage, caption: String?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Featured Figure")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: 240)
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.white)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                )

            if let caption, !caption.isEmpty {
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
        .padding(.horizontal, 16)
    }

    private var collectionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Collections")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Spacer()
                Button("Edit", action: onManageCollections)
                    .font(.caption.weight(.semibold))
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(paperCollections) { col in
                        Text(col.name)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(tintColor.opacity(0.14)))
                            .foregroundStyle(tintColor)
                    }
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
        .padding(.horizontal, 16)
    }

    private var secondaryActionsSection: some View {
        VStack(spacing: 0) {
            if supportsMultipleWindows, let onOpenInNewWindow {
                Button {
                    dismiss()
                    onOpenInNewWindow()
                } label: {
                    Label("Open in New Window", systemImage: "macwindow.badge.plus")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .contentShape(Rectangle())
                }
                .hoverEffect(.highlight)

                Divider().padding(.leading, 44)
            }

            Button {
                onManageCollections()
            } label: {
                Label("Manage Collections…", systemImage: "folder")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .contentShape(Rectangle())
            }
            .hoverEffect(.highlight)

            Divider().padding(.leading, 44)

            ShareLink(
                item: PaperPackageTransferable(
                    paper: paper,
                    paperDirectory: libraryStore.paperDirectory(for: paper.id)
                ),
                preview: SharePreview(paper.title, icon: Image(systemName: "doc.richtext"))
            ) {
                Label("Share .papervoice", systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .contentShape(Rectangle())
            }
            .hoverEffect(.highlight)

            if hasOriginalPDF {
                Divider().padding(.leading, 44)
                let altSource: ImportSource = (paper.source == .arxivHTML) ? .pdfOnDevice : .arxivHTML
                let altLabel = (altSource == .arxivHTML)
                    ? "Re-import via arXiv HTML"
                    : "Re-import via On-Device PDF"
                Button {
                    dismiss()
                    Task { await libraryStore.reimport(paper: paper, using: altSource) }
                } label: {
                    Label(altLabel, systemImage: "arrow.triangle.2.circlepath")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .contentShape(Rectangle())
                }
                .disabled(libraryStore.isImporting)
                .hoverEffect(.highlight)
            }

            if let onDelete {
                Divider().padding(.leading, 44)

                Button(role: .destructive) {
                    dismiss()
                    onDelete()
                } label: {
                    Label("Delete Paper…", systemImage: "trash")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .contentShape(Rectangle())
                }
                .hoverEffect(.highlight)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
        .padding(.horizontal, 16)
    }
}

struct PaperContextPreview: View {
    let paper: Paper
    let entry: CoverEntry
    let progressFraction: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                PaperCoverArtView(
                    paper: paper,
                    entry: entry,
                    cornerRadius: 8,
                    showShadow: true
                )
                .frame(width: 82, height: 112)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        SourceBadgeView(source: paper.source, compact: true)
                        if let arxivID = paper.arxivID, !arxivID.isEmpty {
                            Text("arXiv:\(arxivID)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }

                    Text(paper.title)
                        .font(.headline)
                        .lineLimit(3)

                    if !paper.authors.isEmpty {
                        Text(paper.authors.prefix(3).joined(separator: ", "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    if let metrics = entry.metrics {
                        HStack(spacing: 8) {
                            if let pages = metrics.pageCount {
                                Text("\(pages)p")
                            }
                            if metrics.sectionCount > 0 {
                                Text("\(metrics.sectionCount) sections")
                            }
                            if progressFraction > 0 {
                                Text("\(Int((progressFraction * 100).rounded()))%")
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                }
            }

            if let abstract = entry.metrics?.abstractExcerpt {
                Text(abstract)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
            }
        }
        .padding(16)
        .frame(width: 320, alignment: .leading)
    }
}
