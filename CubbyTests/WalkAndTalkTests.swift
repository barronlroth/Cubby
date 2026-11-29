import AVFoundation
import Foundation
import Speech
import Testing
@testable import Cubby

// MARK: Fakes

/// Emits a fixed script of transcript events, ignoring the audio.
private struct ScriptedTranscriber: LiveTranscribing {
    let events: [LiveTranscriptEvent]

    func run(
        input: AsyncStream<AVAudioPCMBuffer>,
        inputFormat: AVAudioFormat,
        onEvent: @escaping @Sendable (LiveTranscriptEvent) async -> Void
    ) async throws {
        for event in events { await onEvent(event) }
    }
}

/// Finds one item per passage: the first word, placed in the Garage.
private actor FakePassageParser: InventoryTranscriptParsing {
    var failuresLeft: Int
    private(set) var passages: [String] = []

    init(failures: Int = 0) { failuresLeft = failures }

    func availability() async -> BulkAddAIAvailability { .available }

    func parsePassage(text: String, context: String, carriedPlace: [String], tree: BulkAddLocationTree) async throws -> BulkAddPassageOutput {
        if failuresLeft > 0 {
            failuresLeft -= 1
            throw BulkAddParserError.modelFailed
        }
        passages.append(text)
        let name = String(text.split(separator: " ").first ?? "Thing")
        return BulkAddPassageOutput(
            candidates: [BulkAddCandidate(name: name, emoji: nil, destination: tree.destination(forPath: ["Garage"]))],
            carriedPlace: ["Garage"]
        )
    }

    func parse(transcript: String, homeName: String, tree: BulkAddLocationTree, progress: @escaping @Sendable (BulkAddParseProgress) async -> Void) async throws -> [BulkAddCandidate] {
        []
    }
}

private func temporaryStore() -> WalkRecordingStore {
    WalkRecordingStore(root: FileManager.default.temporaryDirectory
        .appendingPathComponent("WalkStoreTests-\(UUID().uuidString)", isDirectory: true))
}

private func words(_ count: Int, ending: String = ".") -> String {
    (1...count).map { "word\($0)" }.joined(separator: " ") + ending
}

// MARK: Passages

@Suite("Walk & Talk: passages")
struct PassageBuilderTests {
    @Test("Cuts at a sentence end once the target is reached, carrying context forward")
    func cutsAtSentences() throws {
        var builder = PassageBuilder(targetWords: 20, maximumWords: 40, minimumWordsAtPause: 10, pauseSeconds: 3, contextWords: 5)
        let none = builder.append(text: words(15, ending: ","), audioStart: 0, audioEnd: 5)
        #expect(none == nil)
        let firstCut = builder.append(text: words(10), audioStart: 5, audioEnd: 9)
        let first = try #require(firstCut)
        #expect(first.text.split(separator: " ").count == 25)
        #expect(first.context.isEmpty)
        #expect(first.audioEnd == 9)

        let kitchen = builder.append(text: "In the kitchen,", audioStart: 9.5, audioEnd: 10)
        #expect(kitchen == nil)
        let restCut = builder.flush()
        let rest = try #require(restCut)
        #expect(rest.text == "In the kitchen,")
        #expect(rest.context.split(separator: " ").count == 5)
        let empty = builder.flush()
        #expect(empty == nil)
    }

    @Test("A long pause ends the passage before the new speech")
    func cutsAtPauses() throws {
        var builder = PassageBuilder(targetWords: 200, maximumWords: 300, minimumWordsAtPause: 10, pauseSeconds: 3, contextWords: 5)
        let early = builder.append(text: words(12, ending: ","), audioStart: 0, audioEnd: 6)
        #expect(early == nil)
        let cut = builder.append(text: "Okay, the garage now", audioStart: 12, audioEnd: 13)
        let passage = try #require(cut)
        #expect(passage.text.split(separator: " ").count == 12)
        #expect(builder.wordsWaiting == 4)
    }

    @Test("Runaway speech without punctuation is cut at the maximum")
    func cutsAtMaximum() {
        var builder = PassageBuilder(targetWords: 20, maximumWords: 30, minimumWordsAtPause: 10, pauseSeconds: 3, contextWords: 5)
        let before = builder.append(text: words(29, ending: ""), audioStart: 0, audioEnd: 10)
        let after = builder.append(text: "and more", audioStart: 10, audioEnd: 11)
        #expect(before == nil)
        #expect(after != nil)
    }

    @Test("Speech homophones for storage places are fixed")
    func homophones() {
        #expect(TranscriptCleanup.clean("On shelf too there's the red bin") == "On shelf 2 there's the red bin")
        #expect(TranscriptCleanup.clean("Drawer too has tape") == "Drawer 2 has tape")
        #expect(TranscriptCleanup.clean("I want to go too") == "I want to go too")
    }
}

// MARK: Durable recordings

@Suite("Walk & Talk: saved recordings")
struct WalkRecordingStoreTests {
    @Test("Recordings are saved, listed newest first, reloaded, and deleted")
    func lifecycle() throws {
        let store = temporaryStore()
        let homeID = UUID()
        var first = try store.create(homeID: homeID)
        first.transcript = "In the garage"
        first.candidates = [BulkAddCandidate(name: "Headlamps (2)", emoji: "🔦", destination: .new(["Garage"]))]
        first.status = .readyForReview
        try store.save(first)
        let second = try store.create(homeID: nil)

        #expect(store.all().map(\.id) == [second.id, first.id])
        #expect(store.load(id: first.id) == first)
        #expect(FileManager.default.fileExists(atPath: store.audioURL(for: first.id).path))
        store.delete(id: first.id)
        #expect(store.all().map(\.id) == [second.id])
    }

    @Test("Audio written while recording reads back after the writer is gone")
    func audioRoundTrip() async throws {
        let store = temporaryStore()
        let recording = try store.create(homeID: nil)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let writer = try PCMRecordingWriter(url: store.audioURL(for: recording.id), inputFormat: format)
        for _ in 0..<10 {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
            buffer.frameLength = 4800
            for frame in 0..<4800 { buffer.floatChannelData![0][frame] = sin(Float(frame) / 10) * 0.5 }
            writer.write(buffer)
        }
        writer.close()

        // One second of 48 kHz audio becomes about one second of 16 kHz samples.
        #expect(abs(store.audioDuration(for: recording.id) - 1.0) < 0.1)
        let (stream, readFormat) = try PCMRecordingReader.stream(url: store.audioURL(for: recording.id))
        #expect(readFormat.sampleRate == 16_000)
        var frames = 0
        for await buffer in stream { frames += Int(buffer.frameLength) }
        #expect(abs(frames - 16_000) < 1_600)
    }
}

// MARK: Session

@Suite("Walk & Talk: session", .timeLimit(.minutes(1)))
@MainActor
struct WalkSessionTests {
    private func tree() -> BulkAddLocationTree {
        BulkAddLocationTree(entries: [.init(id: UUID(), path: ["Garage"])])
    }

    private var script: [LiveTranscriptEvent] {
        [
            .ready,
            .volatile("Headlamps in the"),
            .final(text: "Headlamps " + words(24), audioStart: 0, audioEnd: 10),
            .final(text: "Stove " + words(24), audioStart: 10, audioEnd: 20),
            .final(text: "Cables and the rest.", audioStart: 20, audioEnd: 22)
        ]
    }

    @Test("Passages are sorted live and the transcript and rows are saved as they arrive")
    func sortsAndSaves() async throws {
        let store = temporaryStore()
        let saved = try store.create(homeID: nil)
        let parser = FakePassageParser()
        let session = WalkSession(tree: tree(), parser: parser, sortsItems: true, store: store, passageBuilder: PassageBuilder(targetWords: 20), appIsActive: { true })

        session.reprocess(saved, transcriber: ScriptedTranscriber(events: script))
        while session.phase != .finished { try await Task.sleep(for: .milliseconds(20)) }

        #expect(session.candidates.map(\.name) == ["Headlamps", "Stove", "Cables"])
        #expect(session.transcript.hasPrefix("Headlamps word1"))
        #expect(session.sortedPassages.count == 3)
        let reloaded = try #require(store.load(id: saved.id))
        #expect(reloaded.status == .readyForReview)
        #expect(reloaded.lastError == nil)
        #expect(reloaded.transcript == session.transcript)
        #expect(BulkAddMerger().merge(reloaded.candidates).map(\.name) == ["Headlamps", "Stove", "Cables"])
    }

    @Test("A passage that fails to sort is retried once at the end")
    func retriesAtEnd() async throws {
        let store = temporaryStore()
        let saved = try store.create(homeID: nil)
        let session = WalkSession(tree: tree(), parser: FakePassageParser(failures: 1), sortsItems: true, store: store, passageBuilder: PassageBuilder(targetWords: 20), appIsActive: { true })

        session.reprocess(saved, transcriber: ScriptedTranscriber(events: script))
        while session.phase != .finished { try await Task.sleep(for: .milliseconds(20)) }

        #expect(Set(session.candidates.map(\.name)) == ["Headlamps", "Stove", "Cables"])
        #expect(!session.hasUnsortedPassages)
        #expect(store.load(id: saved.id)?.status == .readyForReview)
    }

    @Test("When sorting keeps failing, the recording is kept with an error to retry later")
    func keepsRecordingOnFailure() async throws {
        let store = temporaryStore()
        let saved = try store.create(homeID: nil)
        let session = WalkSession(tree: tree(), parser: FakePassageParser(failures: 100), sortsItems: true, store: store, passageBuilder: PassageBuilder(targetWords: 20), appIsActive: { true })

        session.reprocess(saved, transcriber: ScriptedTranscriber(events: script))
        while session.phase != .finished { try await Task.sleep(for: .milliseconds(20)) }

        #expect(session.hasUnsortedPassages)
        let reloaded = try #require(store.load(id: saved.id))
        #expect(reloaded.status == .transcribed)
        #expect(reloaded.lastError != nil)
        #expect(!reloaded.transcript.isEmpty)
        #expect(reloaded.isUnfinished)
    }

    @Test("In the background, passages wait and are sorted when the app is active again")
    func defersInBackground() async throws {
        let store = temporaryStore()
        let saved = try store.create(homeID: nil)
        let state = ActiveFlag()
        let session = WalkSession(
            tree: tree(), parser: FakePassageParser(), sortsItems: true, store: store,
            passageBuilder: PassageBuilder(targetWords: 20), appIsActive: { state.isActive }
        )
        let streamed = Array(script.dropLast())
        session.reprocess(saved, transcriber: ScriptedTranscriber(events: streamed + [.final(text: "Cables and the rest.", audioStart: 20, audioEnd: 22)]))
        state.isActive = false
        while session.phase != .finished { try await Task.sleep(for: .milliseconds(20)) }
        #expect(session.candidates.isEmpty)
        #expect(session.deferredPassages > 0 || session.hasUnsortedPassages)

        state.isActive = true
        session.sortDeferredPassages()
        while session.passagesSorting > 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(Set(session.candidates.map(\.name)) == ["Headlamps", "Stove", "Cables"])
    }

    @Test("Without Apple Intelligence, only the transcript is kept")
    func transcriptOnly() async throws {
        let store = temporaryStore()
        let saved = try store.create(homeID: nil)
        let session = WalkSession(tree: tree(), parser: FakePassageParser(), sortsItems: false, store: store, passageBuilder: PassageBuilder(targetWords: 20), appIsActive: { true })

        session.reprocess(saved, transcriber: ScriptedTranscriber(events: script))
        while session.phase != .finished { try await Task.sleep(for: .milliseconds(20)) }

        #expect(session.candidates.isEmpty)
        #expect(store.load(id: saved.id)?.status == .transcribed)
    }
}

// MARK: Real speech recognition

@Suite(
    "Walk & Talk: on-device speech",
    .timeLimit(.minutes(5)),
    .enabled(if: SpeechTranscriber.isAvailable)
)
struct WalkSpeechTests {
    @Test("A recorded walk-around streams through the same pipeline as the microphone")
    func transcribesSample() async throws {
        let url = try #require(Bundle(for: BundleToken.self).url(forResource: "walk-short", withExtension: "m4a"))
        let (input, format, duration) = try FileAudioFeeder.stream(url: url)
        #expect(duration > 10)
        let collector = TranscriptCollector()
        try await SpeechStreamTranscriber(locale: Locale(identifier: "en-US"), contextualStrings: ["Red bin"])
            .run(input: input, inputFormat: format) { event in
                if case .final(let text, _, _) = event { await collector.add(text) }
            }
        let transcript = await collector.text.lowercased()
        #expect(transcript.contains("garage"))
        #expect(transcript.contains("headlamps"))
        #expect(transcript.contains("shelf 2"))
        #expect(transcript.contains("guitar case"))
    }
}

private final class BundleToken {}

private actor TranscriptCollector {
    private(set) var text = ""
    func add(_ piece: String) { text += " " + piece }
}

@MainActor
private final class ActiveFlag {
    var isActive = true
}
