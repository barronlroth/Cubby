import AVFoundation
import Foundation

/// What is saved for one walk-around while it records, so nothing is lost to a crash, a kill,
/// or a failed parse. Kept until the items are saved or the user deletes it.
struct WalkRecording: Codable, Equatable, Identifiable {
    enum Status: String, Codable {
        /// Still recording, or the app stopped before recording finished.
        case recording
        /// Transcript complete; sorting may be incomplete (see `lastError`).
        case transcribed
        /// Transcribed and sorted; ready for review.
        case readyForReview
    }

    let id: UUID
    let createdAt: Date
    var homeID: UUID?
    var status: Status = .recording
    var elapsed: TimeInterval = 0
    var transcript: String = ""
    /// Rows from every sorted passage, before merging.
    var candidates: [BulkAddCandidate] = []
    var carriedPlace: [String] = []
    var lastError: String?

    var isUnfinished: Bool { status != .readyForReview || lastError != nil }
}

/// Saves recordings under Application Support/WalkAndTalk/<id>/ as `audio.pcm`
/// (16 kHz mono 16-bit, appended as it records) and `recording.json`.
final class WalkRecordingStore: @unchecked Sendable {
    static let shared = WalkRecordingStore()
    static let sampleRate: Double = 16_000

    let root: URL
    private let fileManager = FileManager.default
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let lock = NSLock()

    init(root: URL? = nil) {
        self.root = root ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WalkAndTalk", isDirectory: true)
    }

    static var audioFormat: AVAudioFormat {
        AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true)!
    }

    func directory(for id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func audioURL(for id: UUID) -> URL {
        directory(for: id).appendingPathComponent("audio.pcm")
    }

    private func metadataURL(for id: UUID) -> URL {
        directory(for: id).appendingPathComponent("recording.json")
    }

    func create(homeID: UUID?) throws -> WalkRecording {
        let recording = WalkRecording(id: UUID(), createdAt: Date(), homeID: homeID)
        try fileManager.createDirectory(at: directory(for: recording.id), withIntermediateDirectories: true)
        fileManager.createFile(
            atPath: audioURL(for: recording.id).path,
            contents: nil,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        try save(recording)
        return recording
    }

    func save(_ recording: WalkRecording) throws {
        lock.lock()
        defer { lock.unlock() }
        let data = try encoder.encode(recording)
        try data.write(to: metadataURL(for: recording.id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func load(id: UUID) -> WalkRecording? {
        guard let data = try? Data(contentsOf: metadataURL(for: id)) else { return nil }
        return try? decoder.decode(WalkRecording.self, from: data)
    }

    /// Every saved recording, newest first.
    func all() -> [WalkRecording] {
        let ids = (try? fileManager.contentsOfDirectory(atPath: root.path)) ?? []
        return ids.compactMap { UUID(uuidString: $0) }
            .compactMap(load(id:))
            .sorted { $0.createdAt > $1.createdAt }
    }

    func delete(id: UUID) {
        try? fileManager.removeItem(at: directory(for: id))
    }

    /// Recorded audio length, from the file itself (it outlives the app if it was killed).
    func audioDuration(for id: UUID) -> TimeInterval {
        let size = (try? fileManager.attributesOfItem(atPath: audioURL(for: id).path)[.size] as? NSNumber)?.doubleValue ?? 0
        return size / 2 / Self.sampleRate
    }
}

/// Appends microphone audio to the recording file as 16 kHz mono 16-bit samples and syncs it
/// to disk every few seconds, so a crash or kill keeps all but the last moment.
final class PCMRecordingWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let converter: BufferConverter
    private let queue = DispatchQueue(label: "com.barronroth.cubby.walk-writer")
    private var bytesSinceSync = 0
    private var isClosed = false
    private let syncEvery = Int(WalkRecordingStore.sampleRate) * 2 * 3

    init(url: URL, inputFormat: AVAudioFormat) throws {
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        converter = BufferConverter(from: inputFormat, to: WalkRecordingStore.audioFormat)
    }

    func write(_ buffer: AVAudioPCMBuffer) {
        guard let converted = converter.convert(buffer), let samples = converted.int16ChannelData else { return }
        let data = Data(bytes: samples[0], count: Int(converted.frameLength) * 2)
        queue.async { [self] in
            guard !isClosed else { return }
            try? handle.write(contentsOf: data)
            bytesSinceSync += data.count
            if bytesSinceSync >= syncEvery {
                try? handle.synchronize()
                bytesSinceSync = 0
            }
        }
    }

    func close() {
        queue.sync {
            guard !isClosed else { return }
            isClosed = true
            try? handle.synchronize()
            try? handle.close()
        }
    }
}

/// Reads a saved recording back as buffers for the same transcription pipeline.
enum PCMRecordingReader {
    static func stream(url: URL, speed: Double? = nil) throws -> (AsyncStream<AVAudioPCMBuffer>, AVAudioFormat) {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch { throw LiveTranscriptionError.audioUnreadable }
        let format = WalkRecordingStore.audioFormat
        let stream = AsyncStream<AVAudioPCMBuffer>(bufferingPolicy: .bufferingNewest(64)) { continuation in
            let task = Task.detached {
                let frames = 8192
                let clock = ContinuousClock()
                let start = clock.now
                var position: Double = 0
                while !Task.isCancelled {
                    guard let data = try? handle.read(upToCount: frames * 2), data.count >= 2,
                          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(data.count / 2)) else { break }
                    buffer.frameLength = AVAudioFrameCount(data.count / 2)
                    data.withUnsafeBytes { raw in
                        if let base = raw.baseAddress, let channel = buffer.int16ChannelData?[0] {
                            memcpy(channel, base, Int(buffer.frameLength) * 2)
                        }
                    }
                    position += Double(buffer.frameLength) / format.sampleRate
                    if let speed {
                        try? await Task.sleep(until: start.advanced(by: .seconds(position / speed)), clock: clock)
                    } else {
                        await Task.yield()
                    }
                    continuation.yield(buffer)
                }
                try? handle.close()
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (stream, format)
    }
}
