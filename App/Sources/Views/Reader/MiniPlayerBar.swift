import PaperModel
import SwiftUI

struct MiniPlayerBar: View {
    @Bindable var playback: PlaybackController
    var onJumpToCurrent: (() -> Void)? = nil

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @ScaledMetric(relativeTo: .title) private var playButtonSize: CGFloat = 34
    @State private var scrubFraction: Double?

    private let speedPresets: [Double] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.25, 2.5]

    private var displayedFraction: Double {
        min(1, max(0, scrubFraction ?? playback.progressFraction))
    }

    var body: some View {
        VStack(spacing: 8) {
            progressTrack

            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    statusText
                    controlsRow
                }
            } else {
                HStack(spacing: 8) {
                    statusText
                    Spacer(minLength: 4)
                    controlsRow
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        // A thick material under the glass keeps text that scrolls beneath from showing through.
        .background(.thickMaterial, in: .rect(cornerRadius: 24, style: .continuous))
        .glassEffect(.regular, in: .rect(cornerRadius: 24, style: .continuous))
        .frame(maxWidth: horizontalSizeClass == .regular ? 680 : .infinity)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }

    /// Slim scrubbable progress track with a draggable thumb (avoids the oversized non-interactive linear
    /// ProgressView inside Liquid Glass on iOS 26 / Catalyst).
    private var progressTrack: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let isScrubbing = scrubFraction != nil
            let trackHeight: CGFloat = isScrubbing ? 6 : 4
            let thumbSize: CGFloat = isScrubbing ? 14 : 10
            let thumbCenterX = min(max(thumbSize / 2, width * displayedFraction), width - thumbSize / 2)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.14))
                    .frame(height: trackHeight)
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: max(trackHeight, width * displayedFraction), height: trackHeight)
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: thumbSize, height: thumbSize)
                    .shadow(color: .black.opacity(0.22), radius: 2, y: 1)
                    .position(x: thumbCenterX, y: geo.size.height / 2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard !playback.utterances.isEmpty else { return }
                        scrubFraction = min(1, max(0, value.location.x / width))
                    }
                    .onEnded { value in
                        defer { scrubFraction = nil }
                        guard !playback.utterances.isEmpty else { return }
                        let fraction = min(1, max(0, value.location.x / width))
                        let target = Int((fraction * Double(max(playback.utterances.count - 1, 0))).rounded())
                        playback.jumpToUtterance(at: target, autoPlay: playback.isPlaying)
                        onJumpToCurrent?()
                    }
            )
            .animation(.easeOut(duration: 0.12), value: isScrubbing)
        }
        .frame(height: 24)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Playback progress")
        .accessibilityValue("\(Int((displayedFraction * 100).rounded())) percent, \(remainingText(at: playback.currentUtteranceIndex))")
        .accessibilityAdjustableAction { direction in
            let count = playback.utterances.count
            guard count > 0 else { return }
            let step = max(1, count / 20)
            let target = playback.currentUtteranceIndex + (direction == .increment ? step : -step)
            playback.jumpToUtterance(at: min(count - 1, max(0, target)), autoPlay: playback.isPlaying)
        }
    }

    private var statusText: some View {
        let index = scrubFraction.map { Int(($0 * Double(max(playback.utterances.count - 1, 0))).rounded()) }
            ?? playback.currentUtteranceIndex
        let content = VStack(alignment: .leading, spacing: 2) {
            Text(playback.currentSectionTitle ?? playback.paper?.title ?? "Ready")
                .font(.caption.weight(.semibold))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)

            HStack(spacing: 6) {
                if playback.isBuildingScript {
                    Text("Preparing speech...")
                } else if playback.utterances.isEmpty {
                    Text("No speakable text")
                } else {
                    Text(remainingText(at: index))
                        .monospacedDigit()
                        .lineLimit(1)
                    sleepTimerStatus
                }
                if playback.isSynthesizing {
                    ProgressView()
                        .controlSize(.mini)
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())

        return Group {
            if let onJumpToCurrent, !playback.utterances.isEmpty {
                Button(action: onJumpToCurrent) { content }
                    .buttonStyle(.plain)
                    .accessibilityHint("Scrolls to the current sentence")
            } else {
                content
            }
        }
    }

    private var controlsRow: some View {
        HStack(spacing: 4) {
            Menu {
                Button("Previous Section", systemImage: "backward.end") {
                    playback.previousSection()
                }
                Button("Next Section", systemImage: "forward.end") {
                    playback.nextSection()
                }
                Divider()
                SleepTimerMenu(playback: playback)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.body)
                    .frame(minWidth: 38, minHeight: 38)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .hoverEffect(.highlight)
            .accessibilityLabel("Sections and sleep timer")

            Button {
                playback.previousSentence()
            } label: {
                Image(systemName: "backward.fill")
                    .font(.body)
                    .frame(minWidth: 38, minHeight: 38)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(playback.utterances.isEmpty)
            .hoverEffect(.highlight)
            .accessibilityLabel("Previous sentence")

            Button {
                playback.togglePlayPause()
            } label: {
                Image(systemName: playback.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: min(playButtonSize, 42)))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.accentColor)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(playback.utterances.isEmpty || playback.isBuildingScript)
            .hoverEffect(.highlight)
            .accessibilityLabel(playback.isPlaying ? "Pause" : "Play")

            Button {
                playback.nextSentence()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.body)
                    .frame(minWidth: 38, minHeight: 38)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(playback.utterances.isEmpty)
            .hoverEffect(.highlight)
            .accessibilityLabel("Next sentence")

            Menu {
                ForEach(speedPresets, id: \.self) { rate in
                    Button {
                        playback.speed = rate
                    } label: {
                        HStack {
                            Text(formatSpeed(rate))
                            if abs(playback.speed - rate) < 0.01 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Text(formatSpeed(playback.speed))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.secondary.opacity(0.18)))
                    .frame(minWidth: 44, minHeight: 38)
                    .contentShape(Capsule())
            }
            .menuStyle(.borderlessButton)
            .hoverEffect(.highlight)
            .accessibilityLabel("Playback speed")
            .accessibilityValue(formatSpeed(playback.speed))
        }
    }

    private func remainingText(at index: Int) -> String {
        guard let seconds = playback.estimatedRemainingSeconds(at: index) else { return "" }
        let time = ListeningTime.text(seconds: seconds)
        // Next to the sleep timer there is no room for the word on iPhone.
        return playback.sleepTimer != nil && horizontalSizeClass != .regular ? time : "\(time) left"
    }

    @ViewBuilder
    private var sleepTimerStatus: some View {
        switch playback.sleepTimer {
        case .at(let date):
            HStack(spacing: 3) {
                Image(systemName: "moon.fill")
                Text(timerInterval: Date.now ... max(date, .now), countsDown: true)
                    .monospacedDigit()
            }
            .foregroundStyle(.tint)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Sleep timer")
        case .endOfSection:
            Image(systemName: "moon.fill")
                .foregroundStyle(.tint)
                .accessibilityLabel("Pauses at the end of this section")
        case nil:
            EmptyView()
        }
    }

    private func formatSpeed(_ value: Double) -> String {
        if value.truncatingRemainder(dividingBy: 1) == 0 {
            return String(format: "%.0fx", value)
        } else if (value * 10).truncatingRemainder(dividingBy: 1) == 0 {
            return String(format: "%.1fx", value)
        } else {
            return String(format: "%.2fx", value)
        }
    }
}

/// Pauses playback after a while, or when the current section ends. Used by the player and the Playback menu.
struct SleepTimerMenu: View {
    let playback: PlaybackController

    var body: some View {
        Menu("Sleep Timer", systemImage: playback.sleepTimer == nil ? "moon" : "moon.fill") {
            if playback.sleepTimer != nil {
                Button("Turn Off", systemImage: "xmark") { playback.cancelSleepTimer() }
                Divider()
            }
            ForEach(PlaybackController.sleepTimerMinutes, id: \.self) { minutes in
                Button(minutes == 60 ? "1 Hour" : "\(minutes) Minutes") { playback.startSleepTimer(minutes: minutes) }
            }
            Button("End of Section") { playback.sleepAtEndOfSection() }
        }
        .disabled(playback.utterances.isEmpty)
    }
}

/// iPhone mini player: lives in the tab bar's bottom accessory. Tapping it opens the reader.
struct MiniPlayerAccessoryView: View {
    @Bindable var playback: PlaybackController
    let onOpen: () -> Void

    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    private var isInline: Bool { placement == .inline }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onOpen) {
                HStack(spacing: 10) {
                    Image(systemName: "doc.text.fill")
                        .font(.body)
                        .foregroundStyle(.tint)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(playback.paper?.title ?? "Not Playing")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if !isInline {
                            Text(playback.isBuildingScript ? "Preparing speech..." : (playback.currentSectionTitle ?? "Ready"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Now playing: \(playback.paper?.title ?? "paper")")
            .accessibilityHint("Opens the reader")

            Button {
                playback.togglePlayPause()
            } label: {
                Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(playback.utterances.isEmpty || playback.isBuildingScript)
            .accessibilityLabel(playback.isPlaying ? "Pause" : "Play")

            Button {
                playback.nextSection()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(playback.utterances.isEmpty)
            .accessibilityLabel("Next section")
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
    }
}
