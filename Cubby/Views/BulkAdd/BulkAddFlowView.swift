import SwiftUI

/// "Add from a list": record a walk-around, or paste or type a ramble, review the rows Cubby
/// found, then save them. Text or audio from the Shortcuts actions skips the compose step.
struct BulkAddFlowView: View {
    let initialText: String?
    let initialHomeID: UUID?
    var initialAudioURL: URL? = nil
    /// A saved walk-around to reopen, from the launch prompt.
    var recovery: WalkRecoveryRequest? = nil
    var parser: any InventoryTranscriptParsing = FoundationModelInventoryParser()
    var onAppearHandled: () -> Void = {}

    private enum Step: Equatable {
        case compose
        case reading(BulkAddParseProgress?)
        case walking
        case review
    }

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appStore: AppStore

    @State private var text = ""
    @State private var step: Step = .compose
    @State private var availability: BulkAddAIAvailability = FoundationModelInventoryParser.currentAvailability()
    @State private var review: BulkAddReviewState?
    @State private var errorMessage: String?
    @State private var readTask: Task<Void, Never>?
    @State private var didStart = false
    @State private var walk: WalkSession?
    @State private var savedRecordings: [WalkRecording] = []
    /// The saved recording behind the current review; deleted once its items are saved.
    @State private var reviewRecordingID: UUID?
    /// Offered as Retry on the error alert.
    @State private var retryRecordingID: UUID?
    @FocusState private var editorFocused: Bool

    var body: some View {
        NavigationStack {
            Group {
                switch step {
                case .compose:
                    composeView
                case .reading(let progress):
                    ReadingProgressView(progress: progress)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Cancel") {
                                    readTask?.cancel()
                                    step = .compose
                                }
                            }
                        }
                case .walking:
                    if let walk {
                        WalkAndTalkView(
                            session: walk,
                            onFinished: { finishWalk(walk) },
                            onCancel: cancelWalk
                        )
                    }
                case .review:
                    if let review = Binding($review) {
                        BulkAddReviewView(review: review, onSaved: {
                            if let reviewRecordingID { WalkRecordingStore.shared.delete(id: reviewRecordingID) }
                            dismiss()
                        })
                    }
                }
            }
            .background(CubbyDesign.Palette.canvas)
        }
        .onAppear(perform: startIfNeeded)
        .onDisappear {
            readTask?.cancel()
            walk?.cancel()
            removeImportedAudio()
        }
        .alert(
            "Couldn't Read That",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )
        ) {
            if let retryRecordingID {
                Button("Retry") { reprocess(id: retryRecordingID) }
                Button("Later", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: Compose

    private var composeView: some View {
        Form {
            Section {
                Button(action: startWalk) {
                    HStack(spacing: CubbyDesign.Spacing.medium) {
                        Image(systemName: "mic.circle.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(CubbyDesign.Palette.accent)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: CubbyDesign.Spacing.xSmall) {
                            Text("Record a Walk-Around")
                                .font(CubbyDesign.Typography.bodyEmphasized)
                                .foregroundStyle(CubbyDesign.Palette.primaryText)
                            Text("Talk as you walk. Cubby sorts items by location as you go.")
                                .font(CubbyDesign.Typography.caption)
                                .foregroundStyle(CubbyDesign.Palette.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, CubbyDesign.Spacing.xSmall)
                }
                .accessibilityIdentifier("bulk-add-record-button")
            }

            if !savedRecordings.isEmpty {
                Section {
                    ForEach(savedRecordings) { recording in
                        SavedRecordingRow(
                            recording: recording,
                            onReview: { openReview(recording) },
                            onReprocess: { reprocess(id: recording.id) },
                            onDelete: {
                                WalkRecordingStore.shared.delete(id: recording.id)
                                reloadRecordings()
                            }
                        )
                    }
                } header: {
                    Text("Unfinished Walk-Arounds")
                } footer: {
                    Text("Recordings stay on this iPhone until you save their items or delete them.")
                }
            }

            Section {
                TextEditor(text: $text)
                    .font(CubbyDesign.Typography.body)
                    .frame(minHeight: 220)
                    .focused($editorFocused)
                    .accessibilityLabel("Items to add")
                    .accessibilityIdentifier("bulk-add-text-editor")
                    .overlay(alignment: .topLeading) {
                        if text.isEmpty {
                            Text(placeholder)
                                .font(CubbyDesign.Typography.body)
                                .foregroundStyle(CubbyDesign.Palette.secondaryText)
                                .padding(.top, 8)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
            } footer: {
                Label(availability.message, systemImage: availability.isAvailable ? "apple.intelligence" : "info.circle")
                    .font(CubbyDesign.Typography.caption)
                    .foregroundStyle(CubbyDesign.Palette.secondaryText)
            }

            if UIPasteboard.general.hasStrings {
                Section {
                    Button {
                        if let pasted = UIPasteboard.general.string { text = pasted }
                    } label: {
                        Label("Paste", systemImage: "doc.on.clipboard")
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .onAppear(perform: reloadRecordings)
        .navigationTitle("Add from a List")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Next") { read(text) }
                    .disabled(BulkAddText.clean(text).isEmpty)
                    .accessibilityIdentifier("bulk-add-next-button")
            }
        }
    }

    private var placeholder: String {
        availability.isAvailable
            ? "Walk around and describe what's where. \"In the garage, on shelf two, there's a red bin with two headlamps and the camping stove…\""
            : "One item per line\nHeadlamps (2)\nCamping Stove"
    }

    // MARK: Reading

    private func startIfNeeded() {
        guard !didStart else { return }
        didStart = true
        onAppearHandled()
        if let recovery {
            switch recovery.action {
            case .review:
                if let saved = WalkRecordingStore.shared.load(id: recovery.recordingID) { openReview(saved) }
            case .reprocess:
                reprocess(id: recovery.recordingID)
            }
            return
        }
        #if DEBUG
        if WalkDebugOptions.autostart {
            startWalk()
            return
        }
        #endif
        if let initialAudioURL {
            startWalk(fileURL: initialAudioURL)
            return
        }
        if let initialText, !BulkAddText.clean(initialText).isEmpty {
            text = initialText
            read(initialText)
        }
    }

    private var targetHomeID: UUID? {
        let mutableHomes = appStore.homes.filter(\.permission.canMutate)
        if let initialHomeID, mutableHomes.contains(where: { $0.id == initialHomeID }) {
            return initialHomeID
        }
        let lastUsed = UserDefaults.standard.string(forKey: "lastUsedHomeId")
        if let preferred = appStore.preferredHomeForLaunch(lastUsedHomeId: lastUsed),
           preferred.permission.canMutate {
            return preferred.id
        }
        return mutableHomes.first?.id
    }

    private func read(_ input: String) {
        guard let homeID = targetHomeID else {
            errorMessage = "Create a home you can edit before adding items."
            return
        }
        editorFocused = false
        let tree = BulkAddLocationTree(homeID: homeID, locations: appStore.locations)
        let homeName = appStore.home(id: homeID)?.name ?? "this home"
        availability = FoundationModelInventoryParser.currentAvailability()

        switch BulkAddInputInterpreter.route(for: input, availability: availability) {
        case .json:
            do {
                showReview(candidates: try BulkAddJSONInput.parse(input, tree: tree), homeID: homeID)
            } catch BulkAddJSONInput.ParseError.invalidItem(let index) {
                errorMessage = "Item \(index + 1) in the JSON has no name."
            } catch {
                errorMessage = "That looks like JSON but isn't a list of items. Use [{\"name\": \"Headlamps\", \"location\": \"Garage > Shelf 2\"}]."
            }
        case .plainList:
            showReview(candidates: BulkAddPlainListInput.parse(input), homeID: homeID)
        case .model:
            step = .reading(nil)
            readTask?.cancel()
            readTask = Task {
                do {
                    let candidates = try await parser.parse(
                        transcript: input,
                        homeName: homeName,
                        tree: tree,
                        progress: { progress in
                            await MainActor.run { step = .reading(progress) }
                        }
                    )
                    guard !Task.isCancelled else { return }
                    showReview(candidates: candidates, homeID: homeID)
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    step = .compose
                    errorMessage = (error as? LocalizedError)?.errorDescription
                        ?? BulkAddParserError.modelFailed.errorDescription
                }
            }
        }
    }

    // MARK: Walk & Talk

    private func startWalk() {
        startWalk(fileURL: nil)
    }

    private func startWalk(fileURL: URL?) {
        guard let homeID = targetHomeID else {
            errorMessage = "Create a home you can edit before adding items."
            return
        }
        editorFocused = false
        availability = FoundationModelInventoryParser.currentAvailability()
        let tree = BulkAddLocationTree(homeID: homeID, locations: appStore.locations)
        let session = WalkSession(tree: tree, parser: activeParser, sortsItems: availability.isAvailable)
        walk = session
        step = .walking
        if let fileURL {
            session.startFile(url: fileURL, transcriber: transcriber(for: tree))
        } else {
            Task { await session.startMicrophone(transcriber: transcriber(for: tree), homeID: homeID) }
        }
    }

    private var activeParser: any InventoryTranscriptParsing {
        #if DEBUG
        if WalkDebugOptions.failsParser { return FailingInventoryParser() }
        #endif
        return parser
    }

    private func transcriber(for tree: BulkAddLocationTree) -> SpeechStreamTranscriber {
        SpeechStreamTranscriber(contextualStrings: Array(Set(tree.entries.flatMap(\.path))))
    }

    private func reloadRecordings() {
        savedRecordings = WalkRecordingStore.shared.all()
    }

    private func homeID(for recording: WalkRecording) -> UUID? {
        if let id = recording.homeID, appStore.homes.contains(where: { $0.id == id && $0.permission.canMutate }) {
            return id
        }
        return targetHomeID
    }

    /// Opens a saved walk-around's sorted rows, or re-processes it if it was never sorted.
    private func openReview(_ recording: WalkRecording) {
        guard !recording.candidates.isEmpty, recording.lastError == nil, let homeID = homeID(for: recording) else {
            reprocess(id: recording.id)
            return
        }
        text = recording.transcript
        reviewRecordingID = recording.id
        showReview(candidates: BulkAddMerger().merge(recording.candidates), homeID: homeID)
    }

    /// Runs a saved recording through transcription and sorting again from its audio.
    private func reprocess(id: UUID) {
        guard let saved = WalkRecordingStore.shared.load(id: id), let homeID = homeID(for: saved) else {
            errorMessage = "That recording is no longer on this iPhone."
            reloadRecordings()
            return
        }
        retryRecordingID = nil
        availability = FoundationModelInventoryParser.currentAvailability()
        let tree = BulkAddLocationTree(homeID: homeID, locations: appStore.locations)
        let session = WalkSession(tree: tree, parser: activeParser, sortsItems: availability.isAvailable)
        walk = session
        step = .walking
        session.reprocess(saved, transcriber: transcriber(for: tree))
    }

    private func finishWalk(_ session: WalkSession) {
        let heard = session.transcript
        let recordingID = session.recording?.id
        reloadRecordings()
        if case .failed(let message) = session.phase {
            text = heard
            step = .compose
            retryRecordingID = recordingID
            errorMessage = message + (recordingID == nil ? "" : " Your recording is saved.")
        } else if session.hasUnsortedPassages, let recordingID {
            text = heard
            step = .compose
            retryRecordingID = recordingID
            errorMessage = "Cubby couldn't sort part of this walk-around. Your recording is saved. Retry now, or reopen it later from Unfinished Walk-Arounds."
        } else if session.sortsItems, !session.candidates.isEmpty, let homeID = targetHomeID {
            text = heard
            reviewRecordingID = recordingID
            showReview(candidates: session.candidates, homeID: homeID)
        } else {
            // No Apple Intelligence, or nothing recognized as an item: keep what was heard to edit.
            text = heard
            step = .compose
            if heard.isEmpty {
                errorMessage = "Cubby didn't hear anything. Check the microphone and try again."
            } else if !session.sortsItems {
                errorMessage = "Here's what Cubby heard. \(availability.message)"
            } else {
                errorMessage = "Cubby didn't find items in what it heard. You can edit the text and tap Next."
            }
        }
        removeImportedAudio()
    }

    private func cancelWalk() {
        let heard = walk?.transcript ?? ""
        walk?.cancel()
        walk = nil
        if !heard.isEmpty { text = heard }
        step = .compose
        removeImportedAudio()
        reloadRecordings()
    }

    /// Audio from the Shortcuts action is a temporary copy; delete it once it has been read.
    private func removeImportedAudio() {
        guard let initialAudioURL, initialAudioURL.path.hasPrefix(BulkAddAudioImport.directory.path) else { return }
        try? FileManager.default.removeItem(at: initialAudioURL)
    }

    private func showReview(candidates: [BulkAddCandidate], homeID: UUID) {
        review = BulkAddReviewState(
            candidates: candidates,
            homeID: homeID,
            locations: appStore.locations,
            items: appStore.items
        )
        step = .review
    }
}

private struct ReadingProgressView: View {
    let progress: BulkAddParseProgress?

    var body: some View {
        VStack(spacing: CubbyDesign.Spacing.standard) {
            ProgressView()
                .controlSize(.large)

            Text("Reading Your List")
                .font(CubbyDesign.Typography.sectionTitle)

            Text(detail)
                .font(CubbyDesign.Typography.bodySmall)
                .foregroundStyle(CubbyDesign.Palette.secondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(CubbyDesign.Spacing.xLarge)
        .accessibilityElement(children: .combine)
        .navigationTitle("Add from a List")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var detail: String {
        guard let progress, progress.totalPassages > 1 else {
            return "Apple Intelligence is sorting items by location on this iPhone."
        }
        let current = min(progress.completedPassages + 1, progress.totalPassages)
        return "Reading part \(current) of \(progress.totalPassages) on this iPhone."
    }
}

struct WalkRecoveryRequest: Identifiable, Equatable {
    enum Action: Equatable { case review, reprocess }
    let recordingID: UUID
    let action: Action
    var id: String { "\(recordingID.uuidString)-\(action)" }
}

private struct SavedRecordingRow: View {
    let recording: WalkRecording
    let onReview: () -> Void
    let onReprocess: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: CubbyDesign.Spacing.xSmall) {
                Text(recording.createdAt.formatted(date: .abbreviated, time: .shortened))
                    .font(CubbyDesign.Typography.body)
                Text(detail)
                    .font(CubbyDesign.Typography.caption)
                    .foregroundStyle(CubbyDesign.Palette.secondaryText)
            }
            Spacer()
            Menu {
                Button("Review Items", systemImage: "list.bullet", action: onReview)
                Button("Re-process Recording", systemImage: "arrow.clockwise", action: onReprocess)
                Button("Delete Recording", systemImage: "trash", role: .destructive, action: onDelete)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .frame(minWidth: CubbyDesign.Layout.minimumTapTarget, minHeight: CubbyDesign.Layout.minimumTapTarget)
            }
            .accessibilityLabel("Actions for recording")
        }
        .contentShape(.rect)
        .onTapGesture(perform: onReview)
    }

    private var detail: String {
        let seconds = Int(max(recording.elapsed, WalkRecordingStore.shared.audioDuration(for: recording.id)))
        let length = String(format: "%d:%02d", seconds / 60, seconds % 60)
        let items = BulkAddMerger().merge(recording.candidates).count
        switch recording.status {
        case .recording:
            return "\(length) · stopped before it finished"
        case .transcribed:
            return "\(length) · not sorted yet"
        case .readyForReview:
            return "\(length) · \(items) item\(items == 1 ? "" : "s") to review"
        }
    }
}
