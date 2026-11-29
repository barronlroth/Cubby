import AVFoundation
import Combine
import Foundation
import UIKit

protocol LiveTranscribing: Sendable {
    func run(
        input: AsyncStream<AVAudioPCMBuffer>,
        inputFormat: AVAudioFormat,
        onEvent: @escaping @Sendable (LiveTranscriptEvent) async -> Void
    ) async throws
}

extension SpeechStreamTranscriber: LiveTranscribing {}

/// One "Walk & Talk" recording: live transcript in, items sorted by location out.
///
/// Finalized speech is grouped into passages (`PassageBuilder`) and each passage is sorted by
/// the on-device parser while the speaker keeps talking, one at a time and in order, so the
/// room the speaker is in carries from one passage to the next. Only text is kept; audio
/// buffers go straight to the recognizer. Nothing is saved until the user confirms review.
@MainActor
final class WalkSession: ObservableObject {
    enum Phase: Equatable {
        case idle
        case preparing(downloadFraction: Double?)
        case recording
        case paused
        case finishing
        case finished
        case failed(String)
    }

    struct SortedPassage: Equatable {
        let audioEnd: Double
        let sortedAt: Double
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var transcript = ""
    @Published private(set) var volatileText = ""
    @Published private(set) var candidates: [BulkAddCandidate] = []
    @Published private(set) var passagesSorting = 0
    @Published private(set) var interruptionMessage: String?
    /// Passages waiting to be sorted because the app was in the background (Apple's on-device
    /// model rate-limits background apps). They are sorted when Cubby is opened again.
    @Published private(set) var deferredPassages = 0

    let tree: BulkAddLocationTree
    let sortsItems: Bool
    /// Wall-clock offsets (seconds since start) at which each passage's items appeared.
    private(set) var sortedPassages: [SortedPassage] = []

    private let parser: any InventoryTranscriptParsing
    private var builder = PassageBuilder()
    private var rawCandidates: [BulkAddCandidate] = []
    private var carriedPlace: [String] = []
    private var parseChain: Task<Void, Never>?
    private var unsortedPassages: [PassageBuilder.Passage] = []
    private var transcription: Task<Void, Never>?
    private var clock: Task<Void, Never>?
    private var microphone: MicrophoneCapture?
    private var startedAt = Date()
    private let store: WalkRecordingStore?
    private(set) var recording: WalkRecording?
    private var writer: PCMRecordingWriter?
    private var lastElapsedSave = Date.distantPast
    private let inputStop = StopFlag()
    private let appIsActive: @MainActor () -> Bool
    private var activeObserver: NSObjectProtocol?

    init(
        tree: BulkAddLocationTree,
        parser: any InventoryTranscriptParsing,
        sortsItems: Bool,
        store: WalkRecordingStore? = .shared,
        passageBuilder: PassageBuilder = PassageBuilder(),
        appIsActive: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState != .background }
    ) {
        self.builder = passageBuilder
        self.appIsActive = appIsActive
        self.tree = tree
        self.parser = parser
        self.sortsItems = sortsItems
        self.store = store
        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.sortDeferredPassages() }
        }
    }

    deinit {
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
    }

    /// Sorts passages that were held while the app was in the background, in spoken order.
    func sortDeferredPassages() {
        guard sortsItems, !unsortedPassages.isEmpty, appIsActive() else { return }
        let waiting = unsortedPassages
        unsortedPassages = []
        deferredPassages = 0
        for passage in waiting { enqueue(passage) }
    }

    var isActive: Bool {
        switch phase {
        case .preparing, .recording, .paused, .finishing: true
        default: false
        }
    }

    /// Items grouped by location for the live list, in the order places were first heard.
    var groups: [(title: String, items: [BulkAddCandidate])] {
        var order: [String] = []
        var byTitle: [String: [BulkAddCandidate]] = [:]
        for candidate in candidates {
            let title = candidate.destination.map(tree.displayPath(for:)) ?? "No location yet"
            if byTitle[title] == nil { order.append(title) }
            byTitle[title, default: []].append(candidate)
        }
        return order.map { ($0, byTitle[$0] ?? []) }
    }

    // MARK: Driving

    /// Records from the microphone. Audio is appended to a saved recording as it arrives, so
    /// the walk-around survives a crash, a kill, or a failed sort.
    func startMicrophone(transcriber: any LiveTranscribing, homeID: UUID?) async {
        guard phase == .idle else { return }
        phase = .preparing(downloadFraction: nil)
        do {
            let (input, format) = try await openLiveInput()
            if let store {
                let recording = try store.create(homeID: homeID)
                self.recording = recording
                let writer = try PCMRecordingWriter(url: store.audioURL(for: recording.id), inputFormat: format)
                self.writer = writer
                run(transcriber: transcriber, input: Self.tee(input, into: writer, stop: inputStop), format: format)
            } else {
                run(transcriber: transcriber, input: Self.tee(input, into: nil, stop: inputStop), format: format)
            }
        } catch {
            microphone?.stop()
            microphone = nil
            phase = .failed((error as? LocalizedError)?.errorDescription
                ?? "Cubby couldn't start the microphone. \(error.localizedDescription)")
        }
    }

    private func openLiveInput() async throws -> (AsyncStream<AVAudioPCMBuffer>, AVAudioFormat) {
        #if DEBUG
        // Device tests replay a sample walk-around in real time instead of the microphone.
        if let url = WalkDebugOptions.microphoneFileURL {
            let (input, format, _) = try FileAudioFeeder.stream(url: url, speed: 1)
            return (input, format)
        }
        #endif
        guard await MicrophoneCapture.requestPermission() else { throw LiveTranscriptionError.microphoneDenied }
        let microphone = MicrophoneCapture()
        microphone.onInterruption = { [weak self] began in
            Task { @MainActor in self?.handleInterruption(began: began) }
        }
        let live = try microphone.start()
        self.microphone = microphone
        return live
    }

    /// Passes live audio to the recognizer and appends it to the saved recording. Ends when
    /// the input ends or Stop is tapped.
    private static func tee(
        _ input: AsyncStream<AVAudioPCMBuffer>,
        into writer: PCMRecordingWriter?,
        stop: StopFlag
    ) -> AsyncStream<AVAudioPCMBuffer> {
        AsyncStream(bufferingPolicy: .bufferingNewest(256)) { continuation in
            let task = Task {
                for await buffer in input {
                    if stop.isSet { break }
                    writer?.write(buffer)
                    continuation.yield(buffer)
                }
                writer?.close()
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
                writer?.close()
            }
        }
    }

    /// Runs a saved recording through transcription and sorting again, from its audio file.
    func reprocess(_ saved: WalkRecording, transcriber: any LiveTranscribing) {
        guard phase == .idle, let store else { return }
        var reset = saved
        reset.transcript = ""
        reset.candidates = []
        reset.carriedPlace = []
        reset.lastError = nil
        recording = reset
        try? store.save(reset)
        elapsed = saved.elapsed
        phase = .preparing(downloadFraction: nil)
        do {
            let (input, format) = try PCMRecordingReader.stream(url: store.audioURL(for: saved.id))
            run(transcriber: transcriber, input: input, format: format)
        } catch {
            phase = .failed((error as? LocalizedError)?.errorDescription ?? "Cubby couldn't read the saved recording.")
        }
    }

    var hasUnsortedPassages: Bool { !unsortedPassages.isEmpty }

    /// Sends a recorded file through the same pipeline (the Shortcuts action, and tests).
    func startFile(url: URL, speed: Double? = nil, transcriber: any LiveTranscribing) {
        guard phase == .idle else { return }
        phase = .preparing(downloadFraction: nil)
        do {
            let (input, format, _) = try FileAudioFeeder.stream(url: url, speed: speed)
            run(transcriber: transcriber, input: input, format: format)
        } catch {
            phase = .failed((error as? LocalizedError)?.errorDescription ?? "Cubby couldn't read that recording.")
        }
    }

    func pause() {
        guard phase == .recording else { return }
        microphone?.pause()
        phase = .paused
    }

    func resume() {
        guard phase == .paused else { return }
        do {
            try microphone?.resume()
            interruptionMessage = nil
            phase = .recording
        } catch {
            interruptionMessage = "Cubby couldn't resume the microphone. Try again in a moment."
        }
    }

    /// Ends recording. The transcript finishes, the last passage is sorted, then `.finished`.
    func stop() {
        guard isActive, phase != .finishing else { return }
        phase = .finishing
        inputStop.set()
        microphone?.stop()
        microphone = nil
    }

    /// Leaves the screen without reviewing. The saved recording stays for later.
    func cancel() {
        inputStop.set()
        writer?.close()
        let elapsed = self.elapsed
        if isActive { updateRecording { $0.elapsed = max($0.elapsed, elapsed) } }
        transcription?.cancel()
        parseChain?.cancel()
        clock?.cancel()
        microphone?.stop()
        microphone = nil
        phase = .idle
    }

    private func run(transcriber: any LiveTranscribing, input: AsyncStream<AVAudioPCMBuffer>, format: AVAudioFormat) {
        startedAt = Date()
        transcription = Task { [weak self] in
            do {
                try await transcriber.run(input: input, inputFormat: format) { event in
                    await self?.handle(event)
                }
                await self?.finishTranscript()
            } catch is CancellationError {
                return
            } catch {
                await self?.fail(error)
            }
        }
    }

    private func fail(_ error: Error) {
        microphone?.stop()
        microphone = nil
        writer?.close()
        writer = nil
        clock?.cancel()
        let message = (error as? LocalizedError)?.errorDescription ?? "Recording stopped unexpectedly."
        updateRecording { $0.lastError = message }
        phase = .failed(message)
    }

    private func updateRecording(_ change: (inout WalkRecording) -> Void) {
        guard var recording, let store else { return }
        change(&recording)
        self.recording = recording
        do {
            try store.save(recording)
        } catch {
            DebugLogger.warning("[WalkAndTalk] Couldn't save recording state type=\(type(of: error))")
        }
    }

    private func handleInterruption(began: Bool) {
        if began, phase == .recording {
            microphone?.pause()
            phase = .paused
            interruptionMessage = "Recording paused for a call or another app. Tap Resume to keep going."
        }
    }

    private func startClock() {
        clock?.cancel()
        clock = Task { [weak self] in
            var last = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                let now = Date()
                if self.phase == .recording { self.elapsed += now.timeIntervalSince(last) }
                last = now
                if now.timeIntervalSince(self.lastElapsedSave) >= 5 {
                    self.lastElapsedSave = now
                    let elapsed = self.elapsed
                    self.updateRecording { $0.elapsed = elapsed }
                }
            }
        }
    }

    // MARK: Transcript and sorting

    func handle(_ event: LiveTranscriptEvent) {
        switch event {
        case .preparing(let fraction):
            if case .preparing = phase { phase = .preparing(downloadFraction: fraction) }
        case .ready:
            if case .preparing = phase {
                phase = .recording
                startClock()
            }
        case .volatile(let text):
            volatileText = text
        case .final(let text, let audioStart, let audioEnd):
            volatileText = ""
            let cleaned = BulkAddText.clean(text)
            guard !cleaned.isEmpty else { return }
            transcript = transcript.isEmpty ? cleaned : transcript + " " + cleaned
            let saved = transcript
            updateRecording { $0.transcript = saved }
            if let passage = builder.append(text: cleaned, audioStart: audioStart, audioEnd: audioEnd) {
                enqueue(passage)
            }
        }
    }

    /// Called when the input ends: sort the remainder and anything that failed while the
    /// app was in the background, then finish.
    func finishTranscript() async {
        clock?.cancel()
        if phase != .finishing, phase != .finished { phase = .finishing }
        if let passage = builder.flush() { enqueue(passage) }
        await parseChain?.value
        if sortsItems, !unsortedPassages.isEmpty {
            let retry = unsortedPassages
            unsortedPassages = []
            deferredPassages = 0
            for passage in retry { enqueue(passage) }
            await parseChain?.value
        }
        let elapsed = self.elapsed
        let failed = !unsortedPassages.isEmpty
        updateRecording { recording in
            recording.elapsed = max(recording.elapsed, elapsed)
            recording.status = sortsItems && !failed ? .readyForReview : .transcribed
            recording.lastError = failed ? "Cubby couldn't sort part of this walk-around. Tap Retry to try again." : nil
        }
        phase = .finished
    }

    private func enqueue(_ passage: PassageBuilder.Passage) {
        guard sortsItems else { return }
        let previous = parseChain
        passagesSorting += 1
        parseChain = Task { [weak self] in
            await previous?.value
            await self?.sort(passage)
        }
    }

    private func sort(_ passage: PassageBuilder.Passage) async {
        defer { passagesSorting -= 1 }
        guard appIsActive() else {
            // Don't spend the model's background budget; sort when Cubby is opened again.
            unsortedPassages.append(passage)
            deferredPassages = unsortedPassages.count
            return
        }
        do {
            let output = try await parser.parsePassage(
                text: passage.text,
                context: passage.context,
                carriedPlace: carriedPlace,
                tree: tree
            )
            carriedPlace = output.carriedPlace
            rawCandidates += output.candidates
            candidates = BulkAddMerger().merge(rawCandidates)
            let raw = rawCandidates
            let carried = carriedPlace
            let caughtUp = phase == .finished && unsortedPassages.isEmpty
            updateRecording {
                $0.candidates = raw
                $0.carriedPlace = carried
                if caughtUp {
                    $0.status = .readyForReview
                    $0.lastError = nil
                }
            }
            sortedPassages.append(SortedPassage(audioEnd: passage.audioEnd, sortedAt: Date().timeIntervalSince(startedAt)))
        } catch is CancellationError {
            return
        } catch {
            // Usually the model refusing work while the app is in the background. Retry at the end.
            unsortedPassages.append(passage)
            deferredPassages = unsortedPassages.count
            DebugLogger.warning("[WalkAndTalk] Passage deferred type=\(type(of: error))")
        }
    }
}

#if DEBUG
/// Launch arguments for device testing of failure paths. DEBUG builds only.
enum WalkDebugOptions {
    /// `WALK_DEBUG_MIC_FILE <path>`: replay this file in real time instead of the microphone.
    static var microphoneFileURL: URL? {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "WALK_DEBUG_MIC_FILE"), index + 1 < args.count else { return nil }
        let path = args[index + 1]
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(path)
    }

    /// `WALK_DEBUG_FAIL_PARSER`: every passage fails to sort, to exercise retry.
    static var failsParser: Bool {
        ProcessInfo.processInfo.arguments.contains("WALK_DEBUG_FAIL_PARSER")
    }

    /// `WALK_DEBUG_REPROCESS_LATEST`: at launch, re-process the newest saved walk-around
    /// (what tapping Re-process on the recovery prompt does).
    static var reprocessesLatest: Bool {
        ProcessInfo.processInfo.arguments.contains("WALK_DEBUG_REPROCESS_LATEST")
    }

    /// `WALK_DEBUG_AUTOSTART`: open Add from a List and start recording at launch.
    static var autostart: Bool {
        ProcessInfo.processInfo.arguments.contains("WALK_DEBUG_AUTOSTART")
    }
}

struct FailingInventoryParser: InventoryTranscriptParsing {
    func availability() async -> BulkAddAIAvailability { .available }
    func parsePassage(text: String, context: String, carriedPlace: [String], tree: BulkAddLocationTree) async throws -> BulkAddPassageOutput {
        throw BulkAddParserError.modelFailed
    }
    func parse(transcript: String, homeName: String, tree: BulkAddLocationTree, progress: @escaping @Sendable (BulkAddParseProgress) async -> Void) async throws -> [BulkAddCandidate] {
        throw BulkAddParserError.modelFailed
    }
}
#endif

final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
