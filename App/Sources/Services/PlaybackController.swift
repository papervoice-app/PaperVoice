import Annotations
import AVFoundation
import NeuralTTS
import Foundation
import MediaPlayer
import Observation
import UIKit
import PaperModel
import SpeechScript

@Observable
@MainActor
final class PlaybackController {
    private(set) var paper: Paper? {
        didSet { if oldValue?.id != paper?.id { loadNowPlayingArtwork() } }
    }
    private(set) var utterances: [Utterance] = [] {
        didSet { utteranceStartSeconds = Self.estimatedTimeline(for: utterances) }
    }
    private(set) var currentUtteranceIndex: Int = 0
    /// Every change is mirrored to Now Playing, including stops the user didn't ask for (errors, end of
    /// the paper), so Control Center and the lock screen never show a stale "playing" state.
    private(set) var isPlaying: Bool = false {
        didSet { if oldValue != isPlaying { updateNowPlayingInfo() } }
    }
    private(set) var isBuildingScript: Bool = false
    private(set) var isSynthesizing: Bool = false
    private(set) var isUsingFallbackEngine: Bool = false
    var playbackError: String?

    var speed: Double = 1.0 {
        didSet {
            let clamped = min(max(speed, 0.75), 2.5)
            if clamped != speed {
                speed = clamped
                return
            }
            timePitch.rate = Float(clamped)
            engineManager?.playbackSpeed = clamped
            updateNowPlayingInfo()
        }
    }

    var currentUtterance: Utterance? {
        guard utterances.indices.contains(currentUtteranceIndex) else { return nil }
        return utterances[currentUtteranceIndex]
    }

    var currentBlockID: String? {
        currentUtterance?.blockID
    }

    var currentSectionTitle: String? {
        guard let blockID = currentBlockID, paper != nil else { return nil }
        return sectionTitleByBlockID[blockID]
    }

    /// Returns a normalized `AnnotationAnchor` for the currently spoken utterance.
    func currentSpokenAnnotationAnchor() -> AnnotationAnchor? {
        guard let paper, let utterance = currentUtterance else { return nil }
        return SentenceRangeResolver.anchor(for: utterance, in: paper)
    }

    /// Estimated speech time left at the current speed, from the same timeline the lock screen uses.
    var estimatedRemainingSeconds: Double? {
        estimatedRemainingSeconds(at: currentUtteranceIndex)
    }

    func estimatedRemainingSeconds(at utteranceIndex: Int) -> Double? {
        guard !utterances.isEmpty, let total = utteranceStartSeconds.last else { return nil }
        let index = min(max(utteranceIndex, 0), utteranceStartSeconds.count - 1)
        return max(0, total - utteranceStartSeconds[index]) / max(speed, 0.1)
    }

    // MARK: - Sleep timer

    enum SleepTimer: Equatable {
        case at(Date)
        case endOfSection
    }

    static let sleepTimerMinutes = [5, 15, 30, 45, 60]

    private(set) var sleepTimer: SleepTimer?
    @ObservationIgnored private var sleepTimerTask: Task<Void, Never>?

    func startSleepTimer(minutes: Int) {
        cancelSleepTimer()
        sleepTimer = .at(.now.addingTimeInterval(Double(minutes) * 60))
        sleepTimerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(minutes * 60))
            guard !Task.isCancelled, let self else { return }
            sleepTimer = nil
            if isPlaying { pause() }
        }
    }

    func sleepAtEndOfSection() {
        cancelSleepTimer()
        sleepTimer = .endOfSection
    }

    func cancelSleepTimer() {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimer = nil
    }

    var progressFraction: Double {
        guard utterances.count > 1 else { return utterances.isEmpty ? 0 : 1 }
        return Double(currentUtteranceIndex) / Double(utterances.count - 1)
    }

    private weak var libraryStore: LibraryStore?
    private weak var engineManager: SpeechEngineManager?

    private let audioEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private var isAudioGraphAttached = false
    private var configuredSampleRate: Double?

    private var sectionTitleByBlockID: [String: String] = [:]
    private var headingUtteranceIndices: [Int] = []

    private var activeEngine: (any SpeechEngine)?
    private var activeVoiceID: String = ""
    private var synthesisTasks: [Int: Task<SynthesizedAudio, Error>] = [:]
    private var pumpTask: Task<Void, Never>?
    private var prewarmTask: Task<Void, Never>?
    private var prewarmGeneration = UUID()
    private var nextToScheduleIndex: Int = 0
    private var cachedAIServicesPaperID: UUID?
    private var mathVerbalizer: FoundationModelsMathVerbalizer?
    private var tableSummarizer: FoundationModelsTableSummarizer?
    private var playbackGeneration = UUID()
    private var scheduledInFlightCount = 0
    private var hasQueuedSession = false
    private var slotAvailableContinuation: CheckedContinuation<Void, Never>?

    /// Estimated start time of each utterance at 1x, in seconds, plus the total at the end. Speech is
    /// synthesized sentence by sentence, so there is no real timeline; this one drives the Now Playing
    /// progress bar, scrubbing and the 15-second skip buttons.
    @ObservationIgnored private var utteranceStartSeconds: [Double] = [0]
    @ObservationIgnored private var nowPlayingArtwork: MPMediaItemArtwork?

    private var wasPlayingBeforeInterruption = false
    private var remoteCommandsConfigured = false
    @ObservationIgnored
    private nonisolated(unsafe) var observerTokens: [NSObjectProtocol] = []

    init() {
        setupAudioSessionObservers()
        setupRemoteCommands()
    }

    deinit {
        for token in observerTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - Paper Loading & Script Building

    func load(paper: Paper, libraryStore: LibraryStore, engineManager: SpeechEngineManager) async {
        let isSamePaper = self.paper?.id == paper.id && !utterances.isEmpty
        self.libraryStore = libraryStore
        self.engineManager = engineManager
        self.speed = engineManager.playbackSpeed

        if isSamePaper {
            return
        }

        stopPlaybackAndResetQueue()
        cancelPrewarm()
        // Reading order (floats after their first mention) so block indices, prewarm context and
        // the speech script all agree with what the reader shows.
        let ordered = paper.inReadingOrder()
        self.paper = ordered
        self.sectionTitleByBlockID = Self.computeSectionTitles(for: ordered)

        await buildScript(for: ordered, resumeSavedProgress: true)
    }

    func rebuildScriptForSettingsChange() async {
        guard let paper else { return }
        let previousBlockID = currentBlockID
        let previousAnchor = currentUtteranceAnchor()
        let shouldResume = isPlaying
        stopPlaybackAndResetQueue()
        cancelPrewarm()
        await buildScript(
            for: paper,
            resumeSavedProgress: false,
            preferredBlockID: previousBlockID,
            preferredAnchor: previousAnchor
        )
        if shouldResume {
            play()
        }
    }

    private func buildScript(
        for paper: Paper,
        resumeSavedProgress: Bool,
        preferredBlockID: String? = nil,
        preferredAnchor: UtteranceAnchor? = nil
    ) async {
        guard let libraryStore, let engineManager else { return }
        isBuildingScript = true
        playbackError = nil

        let settings = engineManager.speechSettings
        let services = ensureAIServices(for: paper.id, libraryStore: libraryStore)
        let built = await Self.buildSpeechScript(
            paper: paper,
            settings: settings,
            mathVerbalizer: services.math,
            tableSummarizer: services.table
        )

        self.utterances = built
        libraryStore.saveScriptLength(utterances: built.count, seconds: utteranceStartSeconds.last ?? 0, for: paper.id)
        self.headingUtteranceIndices = built.enumerated().compactMap { idx, utt in
            utt.kind == .heading ? idx : nil
        }

        var targetIndex = 0
        if let mapped = Self.mappedUtteranceIndex(in: built, anchor: preferredAnchor, preferredBlockID: preferredBlockID) {
            targetIndex = mapped
        } else if resumeSavedProgress,
                  let saved = libraryStore.progress(for: paper.id),
                  let match = built.firstIndex(where: { $0.id == saved.utteranceID }) {
            targetIndex = match
        }

        self.currentUtteranceIndex = built.isEmpty ? 0 : min(max(targetIndex, 0), built.count - 1)
        self.isBuildingScript = false
        updateNowPlayingInfo()
        schedulePrewarmAhead()
    }

    // MARK: - Playback Controls

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        guard !utterances.isEmpty else { return }
        if hasQueuedSession, !isPlaying {
            do {
                try configureAndActivateAudioSession()
                if !audioEngine.isRunning {
                    try audioEngine.start()
                }
                playerNode.play()
                isPlaying = true
                updateNowPlayingInfo()
                return
            } catch {
                // Fall through to full restart if engine cannot resume directly.
            }
        }
        startPlayback(from: currentUtteranceIndex)
    }

    func pause() {
        playerNode.pause()
        isPlaying = false
        updateNowPlayingInfo()
    }

    func stop() {
        cancelPrewarm()
        stopPlaybackAndResetQueue()
        deactivateAudioSession()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    func playFromBlock(_ blockID: String) {
        guard !utterances.isEmpty else { return }
        if let idx = utterances.firstIndex(where: { $0.blockID == blockID }) {
            jumpToUtterance(at: idx, autoPlay: true)
            return
        }
        // If clicked block itself wasn't spoken (e.g. figure with captions off), find nearest next spoken block.
        if let paper,
           let clickedBlockIdx = paper.blocks.firstIndex(where: { $0.id == blockID }) {
            let candidateIDs = Set(paper.blocks[clickedBlockIdx...].map(\.id))
            if let nextIdx = utterances.firstIndex(where: { candidateIDs.contains($0.blockID) }) {
                jumpToUtterance(at: nextIdx, autoPlay: true)
            }
        }
    }

    func nextSentence() {
        guard !utterances.isEmpty else { return }
        let next = min(currentUtteranceIndex + 1, utterances.count - 1)
        jumpToUtterance(at: next, autoPlay: isPlaying || hasQueuedSession)
    }

    func previousSentence() {
        guard !utterances.isEmpty else { return }
        let prev = max(currentUtteranceIndex - 1, 0)
        jumpToUtterance(at: prev, autoPlay: isPlaying || hasQueuedSession)
    }

    func nextSection() {
        guard !utterances.isEmpty else { return }
        if let nextHeading = headingUtteranceIndices.first(where: { $0 > currentUtteranceIndex }) {
            jumpToUtterance(at: nextHeading, autoPlay: isPlaying || hasQueuedSession)
        }
    }

    func previousSection() {
        guard !utterances.isEmpty else { return }
        if let prevHeading = headingUtteranceIndices.last(where: { $0 < currentUtteranceIndex }) {
            jumpToUtterance(at: prevHeading, autoPlay: isPlaying || hasQueuedSession)
        } else {
            jumpToUtterance(at: 0, autoPlay: isPlaying || hasQueuedSession)
        }
    }

    func jumpToUtterance(at index: Int, autoPlay: Bool) {
        guard utterances.indices.contains(index) else { return }
        currentUtteranceIndex = index
        saveCurrentProgress()
        updateNowPlayingInfo()

        if autoPlay {
            startPlayback(from: index)
        } else {
            stopPlaybackAndResetQueue(preserveTasksInRange: index ..< min(utterances.count, index + 4))
        }
        cancelPrewarm()
        schedulePrewarmAhead()
    }

    // MARK: - Internal Synthesis & Scheduling Pipeline

    private func startPlayback(from startIndex: Int) {
        guard utterances.indices.contains(startIndex), let engineManager else { return }
        playbackError = nil

        let previousEngineID = activeEngine?.id
        let previousVoiceID = activeVoiceID

        stopPlaybackAndResetQueue(
            preserveTasksInRange: startIndex ..< min(utterances.count, startIndex + 4)
        )

        let generation = UUID()
        playbackGeneration = generation
        currentUtteranceIndex = startIndex
        isPlaying = true
        isSynthesizing = true
        saveCurrentProgress()
        updateNowPlayingInfo()

        pumpTask = Task { [weak self] in
            guard let self else { return }
            let resolved = await engineManager.resolvePlaybackEngine()
            guard !Task.isCancelled, self.playbackGeneration == generation else { return }

            let engineChanged = (previousEngineID != resolved.engine.id || previousVoiceID != resolved.voiceID)
            if engineChanged {
                self.cancelAllSynthesisTasks()
            }

            self.activeEngine = resolved.engine
            self.activeVoiceID = resolved.voiceID
            self.isUsingFallbackEngine = resolved.isFallback

            do {
                try self.configureAndActivateAudioSession()
            } catch {
                self.playbackError = "Audio session error: \(error.localizedDescription)"
                self.isPlaying = false
                self.isSynthesizing = false
                return
            }

            await self.runSchedulingLoop(
                startIndex: startIndex,
                engine: resolved.engine,
                voiceID: resolved.voiceID,
                generation: generation
            )
        }
    }

    private func runSchedulingLoop(
        startIndex: Int,
        engine: any SpeechEngine,
        voiceID: String,
        generation: UUID
    ) async {
        var nextToSchedule = startIndex
        nextToScheduleIndex = startIndex

        while nextToSchedule < utterances.count {
            guard !Task.isCancelled, playbackGeneration == generation else { return }

            // Keep up to 2 buffers scheduled on AVAudioPlayerNode for gapless transitions.
            while scheduledInFlightCount >= 2 {
                guard !Task.isCancelled, playbackGeneration == generation else { return }
                await waitForBufferSlot()
            }

            guard !Task.isCancelled, playbackGeneration == generation else { return }

            // Prefetch current + next 3 utterances ahead.
            ensurePrefetch(from: max(currentUtteranceIndex, nextToSchedule), engine: engine, voiceID: voiceID)

            do {
                isSynthesizing = (scheduledInFlightCount == 0)
                let audio = try await synthesizeUtterance(
                    at: nextToSchedule,
                    engine: engine,
                    voiceID: voiceID
                )
                guard !Task.isCancelled, playbackGeneration == generation else { return }
                isSynthesizing = false

                let utterance = utterances[nextToSchedule]
                try scheduleAudio(
                    audio,
                    pauseAfter: utterance.pauseAfter,
                    utteranceIndex: nextToSchedule,
                    generation: generation
                )
                nextToSchedule += 1
                nextToScheduleIndex = nextToSchedule
            } catch is CancellationError {
                return
            } catch {
                guard playbackGeneration == generation else { return }
                isSynthesizing = false
                isPlaying = false
                playbackError = "Speech synthesis failed: \(error.localizedDescription)"
                updateNowPlayingInfo()
                return
            }
        }
    }

    private func ensurePrefetch(from baseIndex: Int, engine: any SpeechEngine, voiceID: String) {
        let upperBound = min(utterances.count, baseIndex + 4) // current + 3 ahead
        for idx in baseIndex ..< upperBound {
            if synthesisTasks[idx] != nil { continue }
            let text = utterances[idx].spokenText
            synthesisTasks[idx] = Task.detached(priority: .userInitiated) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    return SynthesizedAudio(samples: [], sampleRate: 24_000)
                }
                return try await engine.synthesize(trimmed, voiceID: voiceID, speed: 1.0)
            }
        }

        // Prune stale tasks behind current position.
        let minKeep = max(0, currentUtteranceIndex - 1)
        for key in synthesisTasks.keys where key < minKeep || key >= upperBound {
            synthesisTasks[key]?.cancel()
            synthesisTasks.removeValue(forKey: key)
        }
    }

    private func synthesizeUtterance(
        at index: Int,
        engine: any SpeechEngine,
        voiceID: String
    ) async throws -> SynthesizedAudio {
        ensurePrefetch(from: index, engine: engine, voiceID: voiceID)
        guard let task = synthesisTasks[index] else {
            return SynthesizedAudio(samples: [], sampleRate: 24_000)
        }
        return try await task.value
    }

    private func scheduleAudio(
        _ audio: SynthesizedAudio,
        pauseAfter: Double,
        utteranceIndex: Int,
        generation: UUID
    ) throws {
        let sampleRate = audio.sampleRate > 0 ? audio.sampleRate : 24_000
        try configureAudioGraphIfNeeded(sampleRate: sampleRate)

        // Drop the engine's own edge padding so only `pauseAfter` separates utterances.
        let speech = AudioTrim.trimSilence(audio.samples, sampleRate: sampleRate)
        let silenceFrames = max(0, Int(pauseAfter * sampleRate))
        let totalFrames = max(1, speech.count + silenceFrames)

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ),
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalFrames)) else {
            throw NSError(domain: "PaperVoice.Audio", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unable to allocate audio buffer."])
        }

        buffer.frameLength = AVAudioFrameCount(totalFrames)
        if let channelData = buffer.floatChannelData?[0] {
            let speechCount = speech.count
            if speechCount > 0 {
                speech.withUnsafeBufferPointer { src in
                    if let base = src.baseAddress {
                        channelData.update(from: base, count: speechCount)
                    }
                }
            }
            let remaining = totalFrames - speechCount
            if remaining > 0 {
                channelData.advanced(by: speechCount).initialize(repeating: 0, count: remaining)
            }
        }

        scheduledInFlightCount += 1
        hasQueuedSession = true

        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleBufferCompleted(utteranceIndex: utteranceIndex, generation: generation)
            }
        }

        if isPlaying, !playerNode.isPlaying {
            playerNode.play()
        }
    }

    private func handleBufferCompleted(utteranceIndex: Int, generation: UUID) {
        guard playbackGeneration == generation else { return }

        scheduledInFlightCount = max(0, scheduledInFlightCount - 1)
        synthesisTasks.removeValue(forKey: utteranceIndex)

        if let continuation = slotAvailableContinuation {
            slotAvailableContinuation = nil
            continuation.resume()
        }

        let nextIndex = utteranceIndex + 1
        if nextIndex < utterances.count {
            currentUtteranceIndex = nextIndex
            saveCurrentProgress()
            updateNowPlayingInfo()
            if sleepTimer == .endOfSection, headingUtteranceIndices.contains(nextIndex) {
                // Drop the queued audio, so playing again starts the next section from its heading.
                cancelSleepTimer()
                stopPlaybackAndResetQueue(preserveTasksInRange: nextIndex ..< min(utterances.count, nextIndex + 4))
                return
            }
            if let engine = activeEngine {
                ensurePrefetch(from: nextIndex, engine: engine, voiceID: activeVoiceID)
            }
            schedulePrewarmAhead()
        } else {
            isPlaying = false
            hasQueuedSession = false
            if sleepTimer == .endOfSection { cancelSleepTimer() }
            updateNowPlayingInfo()
        }
    }

    private func waitForBufferSlot() async {
        await withCheckedContinuation { continuation in
            slotAvailableContinuation = continuation
        }
    }

    private func stopPlaybackAndResetQueue(preserveTasksInRange: Range<Int>? = nil) {
        playbackGeneration = UUID()
        pumpTask?.cancel()
        pumpTask = nil

        if let continuation = slotAvailableContinuation {
            slotAvailableContinuation = nil
            continuation.resume()
        }

        if let keep = preserveTasksInRange {
            for (key, task) in synthesisTasks where !keep.contains(key) {
                task.cancel()
                synthesisTasks.removeValue(forKey: key)
            }
        } else {
            cancelAllSynthesisTasks()
        }

        playerNode.stop()
        scheduledInFlightCount = 0
        nextToScheduleIndex = 0
        hasQueuedSession = false
        isPlaying = false
        isSynthesizing = false
        updateNowPlayingInfo()
    }

    private func cancelAllSynthesisTasks() {
        for task in synthesisTasks.values {
            task.cancel()
        }
        synthesisTasks.removeAll()
    }

    // MARK: - AVAudioEngine & AVAudioSession

    private func configureAudioGraphIfNeeded(sampleRate: Double) throws {
        if !isAudioGraphAttached {
            audioEngine.attach(playerNode)
            audioEngine.attach(timePitch)
            isAudioGraphAttached = true
        }

        if configuredSampleRate != sampleRate {
            let wasRunning = audioEngine.isRunning
            if wasRunning {
                audioEngine.pause()
            }
            guard let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 1,
                interleaved: false
            ) else {
                throw NSError(domain: "PaperVoice.Audio", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid audio format."])
            }
            audioEngine.disconnectNodeInput(timePitch)
            audioEngine.connect(playerNode, to: timePitch, format: format)
            // Same format on both sides of the time-pitch unit: it cannot resample; the mixer does.
            audioEngine.connect(timePitch, to: audioEngine.mainMixerNode, format: format)
            configuredSampleRate = sampleRate
            timePitch.rate = Float(speed)
            timePitch.pitch = 0
        }

        if !audioEngine.isRunning {
            try audioEngine.start()
        }
    }

    private func configureAndActivateAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio, options: [])
        try session.setActive(true)
    }

    private func deactivateAudioSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func setupAudioSessionObservers() {
        let center = NotificationCenter.default

        let interruptionToken = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsRaw = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            Task { @MainActor [weak self] in
                self?.handleInterruption(typeRaw: typeRaw, optionsRaw: optionsRaw)
            }
        }

        let routeToken = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let reasonRaw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                self?.handleRouteChange(reasonRaw: reasonRaw)
            }
        }

        observerTokens = [interruptionToken, routeToken]
    }

    private func handleInterruption(typeRaw: UInt?, optionsRaw: UInt?) {
        guard let typeRaw, let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
        switch type {
        case .began:
            wasPlayingBeforeInterruption = isPlaying
            if isPlaying {
                pause()
            }
        case .ended:
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw ?? 0)
            if wasPlayingBeforeInterruption, options.contains(.shouldResume) {
                play()
            }
            wasPlayingBeforeInterruption = false
        @unknown default:
            break
        }
    }

    private func handleRouteChange(reasonRaw: UInt?) {
        guard let reasonRaw, let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) else { return }
        if reason == .oldDeviceUnavailable, isPlaying {
            pause()
        }
    }

    // MARK: - MPRemoteCommandCenter & MPNowPlayingInfoCenter

    private func setupRemoteCommands() {
        guard !remoteCommandsConfigured else { return }
        remoteCommandsConfigured = true

        let center = MPRemoteCommandCenter.shared()

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.play() }
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.pause() }
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.togglePlayPause() }
            return .success
        }

        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.nextSentence() }
            return .success
        }

        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.previousSentence() }
            return .success
        }

        center.skipForwardCommand.isEnabled = true
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipForwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            Task { @MainActor [weak self] in self?.skip(seconds: interval) }
            return .success
        }

        center.skipBackwardCommand.isEnabled = true
        center.skipBackwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            Task { @MainActor [weak self] in self?.skip(seconds: -interval) }
            return .success
        }

        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else {
                return .commandFailed
            }
            Task { @MainActor [weak self] in self?.seek(toEstimatedSeconds: position) }
            return .success
        }

        center.changePlaybackRateCommand.isEnabled = true
        center.changePlaybackRateCommand.supportedPlaybackRates = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.25, 2.5]
        center.changePlaybackRateCommand.addTarget { [weak self] event in
            guard let rateEvent = event as? MPChangePlaybackRateCommandEvent else {
                return .commandFailed
            }
            let rate = Double(rateEvent.playbackRate)
            Task { @MainActor [weak self] in
                self?.speed = rate
            }
            return .success
        }
    }

    private func updateNowPlayingInfo() {
        guard let paper, !utterances.isEmpty else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }

        let section = currentSectionTitle ?? paper.authors.first ?? "PaperVoice"
        let index = min(max(currentUtteranceIndex, 0), max(0, utteranceStartSeconds.count - 1))
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: paper.title,
            MPMediaItemPropertyArtist: section,
            MPMediaItemPropertyAlbumTitle: paper.authors.prefix(3).joined(separator: ", "),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: utteranceStartSeconds[index],
            MPMediaItemPropertyPlaybackDuration: max(1, utteranceStartSeconds.last ?? 1),
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? speed : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let nowPlayingArtwork {
            info[MPMediaItemPropertyArtwork] = nowPlayingArtwork
        }
        if let activeEngine {
            info[MPMediaItemPropertyComposer] = activeEngine.displayName
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// Characters per second of a neural voice at 1x, measured roughly on Kokoro: about 150 words a minute.
    private nonisolated static let estimatedCharactersPerSecond = 14.5

    nonisolated static func estimatedTimeline(for utterances: [Utterance]) -> [Double] {
        var starts: [Double] = [0]
        starts.reserveCapacity(utterances.count + 1)
        var t = 0.0
        for u in utterances {
            t += Double(u.spokenText.count) / estimatedCharactersPerSecond + max(0, u.pauseAfter)
            starts.append(t)
        }
        return starts
    }

    /// Moves by about `seconds` of speech (negative goes back), always by at least one sentence.
    func skip(seconds: Double) {
        guard !utterances.isEmpty else { return }
        let index = min(max(currentUtteranceIndex, 0), utterances.count - 1)
        let target = utteranceStartSeconds[index] + seconds
        var next = utteranceIndex(atEstimatedSeconds: target)
        if seconds > 0, next <= index { next = min(index + 1, utterances.count - 1) }
        if seconds < 0, next >= index { next = max(index - 1, 0) }
        jumpToUtterance(at: next, autoPlay: isPlaying || hasQueuedSession)
    }

    func seek(toEstimatedSeconds seconds: Double) {
        guard !utterances.isEmpty else { return }
        jumpToUtterance(at: utteranceIndex(atEstimatedSeconds: seconds), autoPlay: isPlaying || hasQueuedSession)
    }

    /// The utterance playing at `seconds` on the estimated timeline (binary search over start times).
    private func utteranceIndex(atEstimatedSeconds seconds: Double) -> Int {
        guard !utterances.isEmpty else { return 0 }
        var lo = 0, hi = utterances.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if utteranceStartSeconds[mid] <= seconds { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    /// The paper's cover (rendered first page or EPUB cover) as lock-screen and Control Center artwork.
    private func loadNowPlayingArtwork() {
        nowPlayingArtwork = nil
        guard let paper, let libraryStore else { return }
        let folder = libraryStore.paperDirectory(for: paper.id)
        let candidates = [paper.coverImagePath, "cover.jpg", "cover.png"].compactMap { $0 }
        guard let url = candidates.map({ folder.appendingPathComponent($0) })
                .first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let image = UIImage(contentsOfFile: url.path) else { return }
        nowPlayingArtwork = Self.makeArtwork(image)
    }

    /// MediaPlayer calls the image handler on its own background queue. Created here, outside the main
    /// actor, the closure is not main-actor isolated; one created inside a @MainActor method traps
    /// with a dispatch_assert_queue failure as soon as Now Playing asks for the image.
    private nonisolated static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
    }

    // MARK: - Persistence & Helpers

    private func saveCurrentProgress() {
        guard let paper, let currentUtterance, let libraryStore else { return }
        libraryStore.saveProgress(utteranceID: currentUtterance.id, for: paper.id)
    }

    private struct UtteranceAnchor: Sendable {
        let blockID: String
        let spokenText: String
        let offsetWithinBlock: Int
    }

    private func currentUtteranceAnchor() -> UtteranceAnchor? {
        guard let current = currentUtterance else { return nil }
        let priorInBlock = utterances[..<currentUtteranceIndex].reduce(into: 0) { count, utt in
            if utt.blockID == current.blockID { count += 1 }
        }
        return UtteranceAnchor(
            blockID: current.blockID,
            spokenText: current.spokenText,
            offsetWithinBlock: priorInBlock
        )
    }

    private static func mappedUtteranceIndex(
        in built: [Utterance],
        anchor: UtteranceAnchor?,
        preferredBlockID: String?
    ) -> Int? {
        if let anchor {
            let blockMatches = built.enumerated().compactMap { $0.element.blockID == anchor.blockID ? $0.offset : nil }
            if !blockMatches.isEmpty {
                if let exact = blockMatches.first(where: { built[$0].spokenText == anchor.spokenText }) {
                    return exact
                }
                let clampedOffset = min(max(anchor.offsetWithinBlock, 0), blockMatches.count - 1)
                return blockMatches[clampedOffset]
            }
        }
        if let preferredBlockID,
           let match = built.firstIndex(where: { $0.blockID == preferredBlockID }) {
            return match
        }
        return nil
    }

    private func ensureAIServices(
        for paperID: UUID,
        libraryStore: LibraryStore
    ) -> (math: FoundationModelsMathVerbalizer, table: FoundationModelsTableSummarizer) {
        if cachedAIServicesPaperID == paperID,
           let mathVerbalizer,
           let tableSummarizer {
            return (mathVerbalizer, tableSummarizer)
        }
        let mathCacheURL = libraryStore.mathCacheURL(for: paperID)
        let tableCacheURL = mathCacheURL.deletingLastPathComponent().appendingPathComponent("table_cache.json")
        let math = FoundationModelsMathVerbalizer(cacheFileURL: mathCacheURL)
        let table = FoundationModelsTableSummarizer(cacheFileURL: tableCacheURL)
        self.cachedAIServicesPaperID = paperID
        self.mathVerbalizer = math
        self.tableSummarizer = table
        return (math, table)
    }

    private func cancelPrewarm() {
        prewarmGeneration = UUID()
        prewarmTask?.cancel()
        prewarmTask = nil
    }

    private func schedulePrewarmAhead() {
        guard prewarmTask == nil,
              let paper,
              let libraryStore,
              let engineManager,
              FoundationModelsSupport.isAvailable else {
            return
        }
        let settings = engineManager.speechSettings
        guard settings.formulaMode == .explain || settings.tableMode == .summary else {
            return
        }

        let services = ensureAIServices(for: paper.id, libraryStore: libraryStore)
        let anchorBlockID = currentBlockID
        let startBlockIdx: Int
        if let anchorBlockID,
           let idx = paper.blocks.firstIndex(where: { $0.id == anchorBlockID }) {
            startBlockIdx = idx
        } else {
            startBlockIdx = 0
        }

        let targets = Self.upcomingPrewarmTargets(
            in: paper,
            fromBlockIndex: startBlockIdx,
            settings: settings,
            limit: 5
        )
        guard !targets.isEmpty else { return }

        let paperID = paper.id
        let generation = UUID()
        prewarmGeneration = generation
        prewarmTask = Task { [weak self] in
            defer {
                if self?.prewarmGeneration == generation {
                    self?.prewarmTask = nil
                }
            }

            for (blockIdx, block) in targets {
                guard !Task.isCancelled, self?.prewarmGeneration == generation else { return }
                let context = SpeechScriptBuilder.surroundingContext(forBlockAt: blockIdx, in: paper)

                switch block.kind {
                case .equation(let eq):
                    guard settings.formulaMode == .explain,
                          let latex = eq.latex?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !latex.isEmpty else {
                        continue
                    }
                    if await services.math.cachedExplanation(latex: latex, context: context) != nil {
                        continue
                    }
                    if await services.math.verbalize(latex: latex, context: context) != nil {
                        await self?.applyPrewarmedUpdate(forBlockID: block.id, paperID: paperID)
                    }

                case .table(let table):
                    guard settings.tableMode == .summary, !table.rows.isEmpty else {
                        continue
                    }
                    if await services.table.cachedSummary(table: table, context: context) != nil {
                        continue
                    }
                    if await services.table.summarize(table: table, context: context) != nil {
                        await self?.applyPrewarmedUpdate(forBlockID: block.id, paperID: paperID)
                    }

                default:
                    continue
                }
            }
        }
    }

    private func applyPrewarmedUpdate(forBlockID blockID: String, paperID: UUID) async {
        guard self.paper?.id == paperID,
              let paper = self.paper,
              let libraryStore,
              let engineManager,
              !isBuildingScript else {
            return
        }

        if isPlaying || hasQueuedSession {
            guard let targetFirstIdx = utterances.firstIndex(where: { $0.blockID == blockID }) else { return }
            let protectedUpperBound = max(
                currentUtteranceIndex,
                nextToScheduleIndex,
                synthesisTasks.keys.max() ?? currentUtteranceIndex
            )
            guard targetFirstIdx > protectedUpperBound else { return }
        }

        let anchor = currentUtteranceAnchor()
        let services = ensureAIServices(for: paperID, libraryStore: libraryStore)
        let built = await Self.buildSpeechScript(
            paper: paper,
            settings: engineManager.speechSettings,
            mathVerbalizer: services.math,
            tableSummarizer: services.table
        )

        guard self.paper?.id == paperID, !isBuildingScript else { return }
        if isPlaying || hasQueuedSession {
            guard let targetFirstIdx = utterances.firstIndex(where: { $0.blockID == blockID }) else { return }
            let protectedUpperBound = max(
                currentUtteranceIndex,
                nextToScheduleIndex,
                synthesisTasks.keys.max() ?? currentUtteranceIndex
            )
            guard targetFirstIdx > protectedUpperBound else { return }
        }

        self.utterances = built
        libraryStore.saveScriptLength(utterances: built.count, seconds: utteranceStartSeconds.last ?? 0, for: paperID)
        self.headingUtteranceIndices = built.enumerated().compactMap { idx, utt in
            utt.kind == .heading ? idx : nil
        }

        if let mapped = Self.mappedUtteranceIndex(in: built, anchor: anchor, preferredBlockID: anchor?.blockID) {
            self.currentUtteranceIndex = min(max(mapped, 0), max(0, built.count - 1))
        }
        updateNowPlayingInfo()
    }

    private nonisolated static func upcomingPrewarmTargets(
        in paper: Paper,
        fromBlockIndex startBlockIdx: Int,
        settings: SpeechSettings,
        limit: Int
    ) -> [(Int, Block)] {
        guard startBlockIdx < paper.blocks.count else { return [] }
        var result: [(Int, Block)] = []
        for idx in startBlockIdx ..< paper.blocks.count {
            let block = paper.blocks[idx]
            guard shouldIncludeBlock(block, settings: settings) else { continue }
            switch block.kind {
            case .equation(let eq) where settings.formulaMode == .explain:
                if let latex = eq.latex?.trimmingCharacters(in: .whitespacesAndNewlines), !latex.isEmpty {
                    result.append((idx, block))
                }
            case .table(let table) where settings.tableMode == .summary:
                if !table.rows.isEmpty {
                    result.append((idx, block))
                }
            default:
                break
            }
            if result.count >= limit {
                break
            }
        }
        return result
    }

    private nonisolated static func shouldIncludeBlock(_ block: Block, settings: SpeechSettings) -> Bool {
        switch block.role {
        case .front: return false
        case .references: return settings.readReferences
        case .appendix: return settings.readAppendix
        case .acknowledgements: return settings.readAcknowledgements
        case .abstract, .body:
            if case .reference = block.kind {
                return settings.readReferences
            }
            return true
        }
    }

    private nonisolated static func buildSpeechScript(
        paper: Paper,
        settings: SpeechSettings,
        mathVerbalizer: FoundationModelsMathVerbalizer,
        tableSummarizer: FoundationModelsTableSummarizer
    ) async -> [Utterance] {
        let cachedMath = CachedOnlyMathVerbalizer(base: mathVerbalizer)
        let cachedTable = CachedOnlyTableSummarizer(base: tableSummarizer)
        let builder = SpeechScriptBuilder(
            settings: settings,
            verbalizer: cachedMath,
            tableSummarizer: cachedTable
        )
        return await builder.build(paper: paper)
    }

    private static func computeSectionTitles(for paper: Paper) -> [String: String] {
        var result: [String: String] = [:]
        var activeHeading = "Beginning"
        for block in paper.blocks {
            if case .heading(_, let number, let text) = block.kind {
                let title = HeadingTitle.display(text)
                if let number, !number.isEmpty {
                    activeHeading = "\(number) \(title)"
                } else {
                    activeHeading = title
                }
            }
            result[block.id] = activeHeading
        }
        return result
    }
}

private struct CachedOnlyMathVerbalizer: MathVerbalizer {
    let base: FoundationModelsMathVerbalizer

    func verbalize(latex: String, context: String) async -> String? {
        await base.cachedExplanation(latex: latex, context: context)
    }
}

private struct CachedOnlyTableSummarizer: TableSummarizer {
    let base: FoundationModelsTableSummarizer

    func summarize(table: Table, context: String) async -> String? {
        await base.cachedSummary(table: table, context: context)
    }
}
