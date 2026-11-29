import AVFoundation
import Foundation
import Speech

/// A piece of the running transcript. Volatile text is the model's current guess for audio
/// it has not finalized yet; final text never changes.
enum LiveTranscriptEvent: Sendable, Equatable {
    case preparing(downloadFraction: Double?)
    case ready
    case volatile(String)
    case final(text: String, audioStart: Double, audioEnd: Double)
}

enum LiveTranscriptionError: LocalizedError, Equatable {
    case microphoneDenied
    case unsupportedLanguage
    case speechUnavailable
    case audioUnreadable

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            "Cubby needs the microphone to hear your walk-around. Turn it on in Settings > Apps > Cubby."
        case .unsupportedLanguage:
            "On-device speech recognition doesn't support this iPhone's language yet. Type or paste your list instead."
        case .speechUnavailable:
            "Speech recognition isn't available on this iPhone right now. Type or paste your list instead."
        case .audioUnreadable:
            "Cubby couldn't read that recording. Try another file, or type or paste your list."
        }
    }
}

/// Fixes the speech homophones that matter for storage places, like "shelf too".
enum TranscriptCleanup {
    private static let containerWords = "shelf|drawer|bin|box|level|row|rack|cabinet|cubby|tote|bay|section"

    static func clean(_ text: String) -> String {
        guard let pattern = try? NSRegularExpression(
            pattern: "\\b(\(containerWords))\\s+(too)\\b",
            options: [.caseInsensitive]
        ) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return pattern.stringByReplacingMatches(in: text, range: range, withTemplate: "$1 2")
    }
}

/// Streams audio buffers into Apple's on-device `SpeechAnalyzer`. The same pipeline serves
/// the microphone and recorded files, so tests can feed a sample walk-around exactly the way
/// live audio arrives. Audio is never written to disk or sent anywhere.
final class SpeechStreamTranscriber: @unchecked Sendable {
    private let locale: Locale
    private let contextualStrings: [String]

    init(locale: Locale = .current, contextualStrings: [String] = []) {
        self.locale = locale
        // Saved place names first, then everyday storage words the recognizer tends to miss
        // ("top shelf" heard as "talk shelf").
        self.contextualStrings = contextualStrings + Self.storageVocabulary.filter { !contextualStrings.contains($0) }
    }

    static let storageVocabulary = [
        "top shelf", "bottom shelf", "middle shelf", "junk drawer", "top drawer", "bin", "tote",
        "closet", "hall closet", "pantry", "garage", "basement", "attic", "mudroom", "shed",
        "nightstand", "filing cabinet", "tool wall", "under the sink", "under the bed", "cubby"
    ]

    static var isAvailable: Bool {
        SpeechTranscriber.isAvailable
    }

    /// Transcribes `input` until it finishes, reporting events as they arrive.
    /// Cancelling the calling task stops analysis immediately.
    func run(
        input: AsyncStream<AVAudioPCMBuffer>,
        inputFormat: AVAudioFormat,
        onEvent: @escaping @Sendable (LiveTranscriptEvent) async -> Void
    ) async throws {
        guard SpeechTranscriber.isAvailable else { throw LiveTranscriptionError.speechUnavailable }
        var resolved = await SpeechTranscriber.supportedLocale(equivalentTo: locale)
        if resolved == nil {
            resolved = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US"))
        }
        guard let supported = resolved else { throw LiveTranscriptionError.unsupportedLanguage }

        let transcriber = SpeechTranscriber(
            locale: supported,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults],
            attributeOptions: [.audioTimeRange]
        )

        // The language model is a system asset; download it the first time with progress.
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            await onEvent(.preparing(downloadFraction: 0))
            let progress = request.progress
            let reporter = Task {
                while !Task.isCancelled {
                    await onEvent(.preparing(downloadFraction: progress.fractionCompleted))
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
            defer { reporter.cancel() }
            try await request.downloadAndInstall()
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        if !contextualStrings.isEmpty {
            // Saved location names help the recognizer spell "Red bin" or "Mudroom" the same way.
            let context = AnalysisContext()
            context.contextualStrings[.general] = Array(contextualStrings.prefix(120))
            try? await analyzer.setContext(context)
        }
        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber],
            considering: inputFormat
        ) else { throw LiveTranscriptionError.speechUnavailable }
        try await analyzer.prepareToAnalyze(in: analyzerFormat)
        await onEvent(.ready)

        let converter = BufferConverter(from: inputFormat, to: analyzerFormat)
        let analyzerInput = AsyncStream<AnalyzerInput> { continuation in
            let feeder = Task {
                for await buffer in input {
                    if Task.isCancelled { break }
                    if let converted = converter.convert(buffer) {
                        continuation.yield(AnalyzerInput(buffer: converted))
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in feeder.cancel() }
        }

        let results = Task {
            for try await result in transcriber.results {
                let text = String(result.text.characters)
                if result.isFinal {
                    await onEvent(.final(
                        text: TranscriptCleanup.clean(text),
                        audioStart: result.range.start.seconds,
                        audioEnd: result.range.end.seconds
                    ))
                } else {
                    await onEvent(.volatile(text))
                }
            }
        }

        try await withTaskCancellationHandler {
            // Returns when the input ends (recording stopped or the file was fully read).
            if let lastSample = try await analyzer.analyzeSequence(analyzerInput) {
                try await analyzer.finalizeAndFinish(through: lastSample)
            } else {
                await analyzer.cancelAndFinishNow()
            }
            try await results.value
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
            results.cancel()
        }
    }
}

/// Converts microphone or file buffers into the format the analyzer wants.
final class BufferConverter: @unchecked Sendable {
    private let converter: AVAudioConverter?
    private let outputFormat: AVAudioFormat

    init(from inputFormat: AVAudioFormat, to outputFormat: AVAudioFormat) {
        self.outputFormat = outputFormat
        self.converter = inputFormat == outputFormat ? nil : AVAudioConverter(from: inputFormat, to: outputFormat)
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let converter else { return buffer }
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        return error == nil && output.frameLength > 0 ? output : nil
    }
}

/// Live microphone input. Recording continues with the screen locked (audio background mode).
/// Pausing stops the engine; buffers are handed straight to the transcriber, never stored.
final class MicrophoneCapture: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private var continuation: AsyncStream<AVAudioPCMBuffer>.Continuation?
    private var interruptionObserver: NSObjectProtocol?
    var onInterruption: (@Sendable (_ began: Bool) -> Void)?

    static func requestPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    /// Starts the microphone and returns its buffers with their format.
    func start() throws -> (AsyncStream<AVAudioPCMBuffer>, AVAudioFormat) {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .spokenAudio, options: [.allowBluetoothHFP])
        try session.setActive(true, options: [])

        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            self?.onInterruption?(type == .began)
        }

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        let (stream, continuation) = AsyncStream<AVAudioPCMBuffer>.makeStream(bufferingPolicy: .bufferingNewest(256))
        self.continuation = continuation
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            continuation.yield(buffer)
        }
        engine.prepare()
        try engine.start()
        return (stream, format)
    }

    func pause() {
        engine.pause()
    }

    func resume() throws {
        try AVAudioSession.sharedInstance().setActive(true, options: [])
        try engine.start()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        continuation?.finish()
        continuation = nil
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
        interruptionObserver = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }
}

/// Feeds a recorded file through the live pipeline. `speed` 1 plays at real time (to measure
/// live latency); nil feeds as fast as the analyzer accepts it.
enum FileAudioFeeder {
    static func stream(url: URL, speed: Double? = nil) throws -> (AsyncStream<AVAudioPCMBuffer>, AVAudioFormat, Double) {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw LiveTranscriptionError.audioUnreadable
        }
        let format = file.processingFormat
        let duration = Double(file.length) / format.sampleRate
        let stream = AsyncStream<AVAudioPCMBuffer>(bufferingPolicy: .bufferingNewest(64)) { continuation in
            let task = Task.detached {
                let frames: AVAudioFrameCount = 8192
                let clock = ContinuousClock()
                let start = clock.now
                var position: Double = 0
                while !Task.isCancelled {
                    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { break }
                    do { try file.read(into: buffer, frameCount: frames) } catch { break }
                    if buffer.frameLength == 0 { break }
                    position += Double(buffer.frameLength) / format.sampleRate
                    if let speed {
                        let due = start.advanced(by: .seconds(position / speed))
                        try? await Task.sleep(until: due, clock: clock)
                    } else {
                        await Task.yield()
                    }
                    continuation.yield(buffer)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (stream, format, duration)
    }
}

/// Groups finalized speech into passages for the parser: about `targetWords` words, cut at
/// the end of a sentence, or earlier when the speaker pauses (they usually just moved).
struct PassageBuilder {
    struct Passage: Equatable {
        let text: String
        let context: String
        let audioEnd: Double
    }

    /// About a minute of talking, so the list keeps up without starving the model of context.
    var targetWords = 150
    var maximumWords = 260
    var minimumWordsAtPause = 40
    var pauseSeconds = 3.0
    var contextWords = 40

    private var pending: [String] = []
    private var pendingWordCount = 0
    private var lastAudioEnd: Double = 0
    private var previousTail: [String] = []

    /// Adds one finalized segment. Returns a passage when one is ready.
    mutating func append(text: String, audioStart: Double, audioEnd: Double) -> Passage? {
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return nil }
        var ready: Passage?
        if pendingWordCount >= minimumWordsAtPause, audioStart - lastAudioEnd >= pauseSeconds {
            ready = cut()
        }
        pending.append(words.joined(separator: " "))
        pendingWordCount += words.count
        lastAudioEnd = audioEnd
        if ready == nil, pendingWordCount >= maximumWords
            || (pendingWordCount >= targetWords && Self.endsSentence(words.last ?? "")) {
            ready = cut()
        }
        return ready
    }

    /// The rest of the transcript, when recording stops.
    mutating func flush() -> Passage? {
        pendingWordCount > 0 ? cut() : nil
    }

    var wordsWaiting: Int { pendingWordCount }

    private mutating func cut() -> Passage {
        let text = pending.joined(separator: " ")
        let passage = Passage(text: text, context: previousTail.joined(separator: " "), audioEnd: lastAudioEnd)
        previousTail = Array(text.split(separator: " ").suffix(contextWords).map(String.init))
        pending = []
        pendingWordCount = 0
        return passage
    }

    private static func endsSentence(_ word: String) -> Bool {
        guard let last = word.last else { return false }
        return ".!?".contains(last)
    }
}
