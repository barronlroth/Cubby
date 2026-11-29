import SwiftUI

/// Live "Walk & Talk" recording: elapsed time, pause and stop, the transcript as it arrives,
/// and the items Cubby has sorted so far, grouped by location.
struct WalkAndTalkView: View {
    @ObservedObject var session: WalkSession
    let onFinished: () -> Void
    let onCancel: () -> Void


    var body: some View {
        List {
            Section {
                statusHeader
                    .listRowBackground(Color.clear)
            }

            if session.deferredPassages > 0 {
                Section {
                    Label(
                        "Still recording. Cubby sorts what you said when you open it again (\(session.deferredPassages) part\(session.deferredPassages == 1 ? "" : "s") waiting).",
                        systemImage: "lock"
                    )
                    .font(CubbyDesign.Typography.caption)
                    .foregroundStyle(CubbyDesign.Palette.secondaryText)
                }
            }

            if let message = session.interruptionMessage {
                Section {
                    Label(message, systemImage: "pause.circle")
                        .font(CubbyDesign.Typography.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section {
                transcriptView
            } header: {
                Text("What Cubby Hears")
            }

            if session.sortsItems {
                if session.groups.isEmpty {
                    Section {
                        Text(session.passagesSorting > 0 ? "Sorting what you said…" : "Items appear here as you talk.")
                            .font(CubbyDesign.Typography.bodySmall)
                            .foregroundStyle(CubbyDesign.Palette.secondaryText)
                    } header: {
                        Text("Found So Far")
                    }
                }
                ForEach(Array(session.groups.enumerated()), id: \.offset) { index, group in
                    Section {
                        ForEach(Array(group.items.enumerated()), id: \.offset) { _, item in
                            HStack(spacing: CubbyDesign.Spacing.medium) {
                                Text(item.emoji ?? "📦")
                                    .accessibilityHidden(true)
                                Text(item.name)
                                    .font(CubbyDesign.Typography.body)
                            }
                        }
                    } header: {
                        VStack(alignment: .leading, spacing: CubbyDesign.Spacing.xSmall) {
                            if index == 0 {
                                Text("Found So Far")
                            }
                            Text(group.title)
                                .font(CubbyDesign.Typography.path)
                                .textCase(nil)
                                .foregroundStyle(CubbyDesign.Palette.primaryText)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .navigationTitle("Walk & Talk")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", action: onCancel)
            }
        }
        .safeAreaInset(edge: .bottom) {
            controls
        }
        .onChange(of: session.phase) { _, phase in
            if phase == .finished || isFailed(phase) { onFinished() }
        }
        // Sorting runs only while Cubby is on screen, so don't let auto-lock stall the live list.
        // Locking with the side button still works, and recording continues.
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }

    private var statusHeader: some View {
        VStack(spacing: CubbyDesign.Spacing.small) {
            Text(timeText)
                .font(CubbyDesign.Typography.display)
                .monospacedDigit()
                .accessibilityLabel("Recording time \(timeText)")
            Text(statusText)
                .font(CubbyDesign.Typography.bodySmall)
                .foregroundStyle(CubbyDesign.Palette.secondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private var transcriptView: some View {
        // Show only the end of a long transcript; the full text goes to review.
        let tail = String(session.transcript.suffix(600))
        return (Text(tail.isEmpty ? "" : (session.transcript.count > 600 ? "…" + tail : tail))
            + Text(session.volatileText.isEmpty ? "" : " " + session.volatileText)
                .foregroundColor(CubbyDesign.Palette.secondaryText))
            .font(CubbyDesign.Typography.bodySmall)
            .frame(maxWidth: .infinity, minHeight: 60, alignment: .topLeading)
            .accessibilityLabel(session.transcript.isEmpty ? "Nothing heard yet" : session.transcript)
    }

    private var controls: some View {
        HStack(spacing: CubbyDesign.Spacing.large) {
            if session.phase == .recording {
                Button {
                    session.pause()
                    CubbyDesign.Haptics.play(.selection)
                } label: {
                    Label("Pause", systemImage: "pause.fill")
                        .frame(maxWidth: .infinity, minHeight: CubbyDesign.Layout.minimumTapTarget)
                }
                .buttonStyle(.bordered)
            } else if session.phase == .paused {
                Button {
                    session.resume()
                    CubbyDesign.Haptics.play(.selection)
                } label: {
                    Label("Resume", systemImage: "mic.fill")
                        .frame(maxWidth: .infinity, minHeight: CubbyDesign.Layout.minimumTapTarget)
                }
                .buttonStyle(.bordered)
            }

            Button {
                session.stop()
                CubbyDesign.Haptics.play(.success)
            } label: {
                Label(stopTitle, systemImage: "stop.fill")
                    .frame(maxWidth: .infinity, minHeight: CubbyDesign.Layout.minimumTapTarget)
            }
            .buttonStyle(.borderedProminent)
            .disabled(session.phase == .finishing)
            .accessibilityIdentifier("walk-stop-button")
        }
        .padding(.horizontal, CubbyDesign.Spacing.standard)
        .padding(.vertical, CubbyDesign.Spacing.medium)
        .background(.bar)
    }

    private var stopTitle: String {
        session.phase == .finishing ? "Finishing…" : "Done"
    }

    private var timeText: String {
        let seconds = Int(session.elapsed)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private var statusText: String {
        switch session.phase {
        case .idle:
            return "Starting…"
        case .preparing(let fraction):
            if let fraction, fraction > 0 {
                return "Downloading speech recognition (\(Int(fraction * 100))%). This happens once."
            }
            return "Getting the microphone ready…"
        case .recording:
            return session.sortsItems
                ? "Listening. Walk from room to room and say what's where. Keeps going with the screen locked."
                : "Listening. Apple Intelligence is off, so you'll sort items by hand afterward."
        case .paused:
            return "Paused"
        case .finishing:
            return session.passagesSorting > 0 ? "Sorting the last part…" : "Finishing up…"
        case .finished:
            return "Done"
        case .failed(let message):
            return message
        }
    }

    private func isFailed(_ phase: WalkSession.Phase) -> Bool {
        if case .failed = phase { return true }
        return false
    }
}

/// Temporary copies of audio handed to Cubby by the Shortcuts action.
enum BulkAddAudioImport {
    static var directory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("WalkAndTalkImports", isDirectory: true)
    }

    static func store(data: Data, fileExtension: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(fileExtension.isEmpty ? "m4a" : fileExtension)
        try data.write(to: url, options: [.completeFileProtectionUntilFirstUserAuthentication])
        return url
    }
}
