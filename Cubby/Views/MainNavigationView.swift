import SwiftUI

struct MainNavigationView: View {
    @Binding var searchText: String
    @Binding var showingAddItem: Bool
    @Binding var canAddItem: Bool
    let initialSelectedHomeID: UUID?

    @State private var selectedHome: AppHome?
    @State private var selectedLocation: AppStorageLocation?
    @State private var columnVisibility = NavigationSplitViewVisibility.automatic
    @StateObject private var undoManager = UndoManager.shared
    @State private var undoSuccessCount = 0
    @ObservedObject private var siriService = SiriInventoryService.shared
    @ObservedObject private var shareAcceptance = ShareAcceptanceCoordinator.shared
    @State private var presentedSiriRequest: SiriNavigationRequest?
    @State private var presentedSiriRequestID: UUID?
    @State private var isSelectingItems = false
    @State private var showingBulkAdd = false
    @State private var unfinishedWalk: WalkRecording?
    @State private var walkRecovery: WalkRecoveryRequest?
    @State private var didCheckUnfinishedWalks = false

    @Environment(\.isSearching) private var isSearching
    @Environment(\.dismissSearch) private var dismissSearch
    @Environment(\.activePaywall) private var activePaywall
    @EnvironmentObject private var proAccessManager: ProAccessManager
    @EnvironmentObject private var appStore: AppStore
    @AppStorage("lastUsedHomeId") private var lastUsedHomeId: String?

    init(
        searchText: Binding<String>,
        showingAddItem: Binding<Bool>,
        canAddItem: Binding<Bool>,
        initialSelectedHomeID: UUID? = nil
    ) {
        _searchText = searchText
        _showingAddItem = showingAddItem
        _canAddItem = canAddItem
        self.initialSelectedHomeID = initialSelectedHomeID
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            HomeView(
                selectedHome: $selectedHome,
                selectedLocation: $selectedLocation,
                searchText: $searchText,
                showingAddItem: $showingAddItem,
                showingBulkAdd: $showingBulkAdd,
                isSelectingItems: $isSelectingItems
            )
            .searchable(text: $searchText, prompt: Text("Search Items"))
            .applyLiquidGlassSearchBehaviors()
            .scrollContentBackground(.hidden)
            .modifier(ApplyHomeDesign())
            .toolbar(.hidden, for: .navigationBar)
            .navigationBarBackButtonHidden(true)
            .modifier(ContentTopMarginZero())
            .toolbar {
                #if os(iOS)
                if #available(iOS 26.0, *), !isSelectingItems {
                    DefaultToolbarItem(kind: .search, placement: .bottomBar)
                    ToolbarItem(placement: .bottomBar) { Spacer(minLength: 12) }
                    ToolbarItem(placement: .bottomBar) { toolbarButton }
                }
                #endif
            }
        } detail: {
            if let selectedLocation {
                LocationDetailView(location: selectedLocation)
                    .environment(\.popToHomeList) { self.selectedLocation = nil }
            } else {
                ContentUnavailableView(
                    "Select a Location",
                    systemImage: "folder",
                    description: Text("Choose a storage location to view its items")
                )
            }
        }
        .toolbar { toolbarContent }
        .overlay(alignment: .topTrailing) {
            if undoManager.canUndo {
                HStack(spacing: 4) {
                    Button(action: performUndo) {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.uturn.backward")
                            Text(undoManager.undoDescription ?? "Undo")
                            if undoManager.timeRemaining > 0 {
                                Text("(\(undoManager.timeRemaining)s)")
                                    .font(.caption2)
                                    .opacity(0.8)
                            }
                        }
                        .font(.caption)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.orange.opacity(0.9))
                        .foregroundColor(.white)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .frame(minHeight: CubbyDesign.Layout.minimumTapTarget)
                    .contentShape(.rect)

                    Button(action: { undoManager.dismissUndo() }) {
                        Image(systemName: "xmark")
                            .font(.caption)
                            .frame(
                                width: CubbyDesign.Layout.compactIcon,
                                height: CubbyDesign.Layout.compactIcon
                            )
                            .background(Color.gray.opacity(0.6))
                            .foregroundColor(.white)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .frame(
                        minWidth: CubbyDesign.Layout.minimumTapTarget,
                        minHeight: CubbyDesign.Layout.minimumTapTarget
                    )
                    .contentShape(.rect)
                    .accessibilityLabel("Dismiss Undo")
                    .accessibilityHint("Hides the undo prompt.")
                }
                .transition(.scale.combined(with: .opacity))
                .padding(.top, 8)
            }
        }
        .sensoryFeedback(.success, trigger: undoSuccessCount)
        .cubbyAnimation(.emphasized, value: undoManager.canUndo)
        .cubbyAnimation(.standard, value: undoManager.timeRemaining)
        .onAppear {
            restoreSelectedHomeIfNeeded()
            presentPendingSiriNavigation()
            checkUnfinishedWalks()
        }
        .onChange(of: proAccessManager.entitlementState) { _, _ in
            checkUnfinishedWalks()
        }
        .alert(
            "Unfinished Walk-Around",
            isPresented: Binding(
                get: { unfinishedWalk != nil },
                set: { if !$0 { unfinishedWalk = nil } }
            ),
            presenting: unfinishedWalk
        ) { recording in
            Button(recording.candidates.isEmpty ? "Finish Sorting" : "Resume Review") {
                walkRecovery = WalkRecoveryRequest(
                    recordingID: recording.id,
                    action: recording.candidates.isEmpty || recording.lastError != nil ? .reprocess : .review
                )
            }
            Button("Re-process Recording") {
                walkRecovery = WalkRecoveryRequest(recordingID: recording.id, action: .reprocess)
            }
            Button("Delete Recording", role: .destructive) {
                WalkRecordingStore.shared.delete(id: recording.id)
            }
            Button("Later", role: .cancel) {}
        } message: { recording in
            Text("You have an unfinished walk-around (\(Self.duration(of: recording))). Nothing is added until you review it.")
        }
        .sheet(item: $walkRecovery) { request in
            BulkAddFlowView(initialText: nil, initialHomeID: selectedHome?.id, recovery: request)
        }
        .onChange(of: siriService.navigationRequest?.id) { _, _ in
            presentPendingSiriNavigation()
        }
        .onChange(of: showingAddItem) { _, isPresented in
            if !isPresented { presentPendingSiriNavigation() }
        }
        .onChange(of: showingBulkAdd) { _, isPresented in
            if !isPresented { presentPendingSiriNavigation() }
        }
        .onChange(of: siriService.hasPresentationBlockers) { _, isBlocked in
            if !isBlocked { presentPendingSiriNavigation() }
        }
        .onChange(of: proAccessManager.entitlementState) { _, state in
            if state == .pro {
                presentPendingSiriNavigation()
            } else {
                presentedSiriRequest = nil
            }
        }
        .sheet(item: $presentedSiriRequest, onDismiss: siriPresentationDidDismiss) { request in
            siriDestination(for: request)
                .id(request.id)
        }
        .onChange(of: appStore.homes) { _, newHomes in
            synchronizeSelectedHome(with: newHomes)
            if let joinedHomeID = shareAcceptance.homesDidChange(newHomes),
               let joinedHome = appStore.home(id: joinedHomeID) {
                selectedHome = joinedHome
            }
        }
        .overlay(alignment: .top) {
            if let joiningText = shareJoiningText {
                ShareJoiningBanner(text: joiningText)
                    .padding(.top, CubbyDesign.Spacing.small)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .cubbyAnimation(.standard, value: shareJoiningText)
        .alert(
            "Couldn't Join Shared Home",
            isPresented: Binding(
                get: { shareAcceptanceFailure != nil },
                set: { if !$0 { shareAcceptance.dismissFailure() } }
            )
        ) {
            Button("OK", role: .cancel) { shareAcceptance.dismissFailure() }
        } message: {
            Text(shareAcceptanceFailure ?? "")
        }
        .onChange(of: selectedHome) { _, newHome in
            if let newHome {
                lastUsedHomeId = newHome.id.uuidString
            }
            if selectedLocation?.homeID != newHome?.id {
                selectedLocation = nil
            }
            canAddItem = newHome != nil
        }
        .cubbyAnimation(.emphasized, value: selectedHome?.id)
        .siriInventoryAnnotationScope()
    }

    static func selectionAfterRemovingHome(
        _ removedHomeID: UUID,
        currentSelection: AppHome?,
        remainingHomes: [AppHome]
    ) -> AppHome? {
        guard currentSelection?.id == removedHomeID else {
            return currentSelection.flatMap { current in
                remainingHomes.first { $0.id == current.id }
            }
        }

        return remainingHomes.first
    }

    @ViewBuilder
    private func siriDestination(for request: SiriNavigationRequest) -> some View {
        switch request.destination {
        case .item(let itemID):
            NavigationStack {
                ItemDetailView(
                    itemId: itemID,
                    requiresSiriAccessValidation: true,
                    onSiriNavigationHandled: {
                        siriService.acknowledgeNavigation(id: request.id)
                    }
                )
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Close") { presentedSiriRequest = nil }
                    }
                }
            }
        case .search(let query):
            SiriSearchResultsView(initialQuery: query) {
                siriService.acknowledgeNavigation(id: request.id)
            }
        case .addItemsFromAudio(let url):
            BulkAddFlowView(
                initialText: nil,
                initialHomeID: selectedHome?.id,
                initialAudioURL: url,
                onAppearHandled: {
                    siriService.acknowledgeNavigation(id: request.id)
                }
            )
        case .addItems(let text):
            BulkAddFlowView(
                initialText: text,
                initialHomeID: selectedHome?.id,
                onAppearHandled: {
                    siriService.acknowledgeNavigation(id: request.id)
                }
            )
        }
    }

    private func presentPendingSiriNavigation() {
        guard proAccessManager.entitlementState == .pro,
              !showingAddItem,
              !showingBulkAdd,
              !siriService.hasPresentationBlockers,
              presentedSiriRequest == nil,
              let request = siriService.navigationRequest else { return }

        guard siriService.prepareQueuedNavigation(id: request.id) else { return }
        dismissSearch()
        // Keep an in-progress add or Siri detail/editor intact. A pending request is
        // retried when that presentation closes, then acknowledged by its destination.
        presentedSiriRequestID = request.id
        presentedSiriRequest = request
    }

    private func siriPresentationDidDismiss() {
        if let presentedSiriRequestID {
            // Dismissing a loading destination cancels that request. Do not reopen it.
            siriService.acknowledgeNavigation(id: presentedSiriRequestID)
        }
        presentedSiriRequestID = nil
        presentPendingSiriNavigation()
    }

    private var trimmedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearchEngaged: Bool {
        !trimmedSearchText.isEmpty || isSearching
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        #if os(iOS)
        if #unavailable(iOS 26.0) {
            ToolbarItem(placement: .bottomBar) { toolbarButton }
        }
        #else
        ToolbarItem(placement: .primaryAction) { toolbarButton }
        #endif
    }

    @ViewBuilder
    private var toolbarButton: some View {
        if isSearchEngaged {
            plainToolbarButton
        } else {
            // Tap adds one item; press and hold offers adding several from a list.
            Menu {
                Button("Add Item", systemImage: "plus", action: handleToolbarButtonTap)
                Button("Add from a List", systemImage: "list.bullet.rectangle", action: handleBulkAddTap)
            } label: {
                Image(systemName: toolbarIconName)
                    .font(.title3.weight(.semibold))
            } primaryAction: {
                handleToolbarButtonTap()
            }
            .labelStyle(.iconOnly)
            .controlSize(.large)
            .disabled(!canAddItem)
            .accessibilityLabel(toolbarAccessibilityLabel)
            .accessibilityHint(toolbarAccessibilityHint)
        }
    }

    private var plainToolbarButton: some View {
        Button(action: handleToolbarButtonTap) {
            Image(systemName: toolbarIconName)
                .font(.title3.weight(.semibold))
        }
        .labelStyle(.iconOnly)
        .controlSize(.large)
        .disabled(!isSearchEngaged && !canAddItem)
        .accessibilityLabel(toolbarAccessibilityLabel)
        .accessibilityHint(toolbarAccessibilityHint)
    }

    private var toolbarIconName: String {
        isSearchEngaged ? "xmark" : "plus"
    }

    private var toolbarAccessibilityLabel: String {
        isSearchEngaged ? "Cancel Search" : "Add Item"
    }

    private var toolbarAccessibilityHint: String {
        if isSearchEngaged {
            return "Clears the current search text"
        }
        return canAddItem
            ? "Opens the new item form. Press and hold to add several items from a list."
            : "Select a home to add items"
    }

    /// Once per launch, offer to finish the newest saved walk-around (for example after a crash).
    private func checkUnfinishedWalks() {
        guard !didCheckUnfinishedWalks, proAccessManager.entitlementState == .pro else { return }
        didCheckUnfinishedWalks = true
        #if DEBUG
        if WalkDebugOptions.autostart {
            showingBulkAdd = true
            return
        }
        if WalkDebugOptions.reprocessesLatest, let latest = WalkRecordingStore.shared.all().first {
            walkRecovery = WalkRecoveryRequest(recordingID: latest.id, action: .reprocess)
            return
        }
        #endif
        unfinishedWalk = WalkRecordingStore.shared.all().first
    }

    static func duration(of recording: WalkRecording) -> String {
        let seconds = Int(max(recording.elapsed, WalkRecordingStore.shared.audioDuration(for: recording.id)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func handleBulkAddTap() {
        guard canAddItem, let selectedHome else { return }
        let gate = appStore.canCreateItem(homeID: selectedHome.id, isPro: proAccessManager.isPro)
        guard gate.isAllowed else {
            activePaywall.wrappedValue = PaywallContext(reason: gate.reason == .overLimit ? .overLimit : .itemLimitReached)
            return
        }
        showingBulkAdd = true
    }

    private func handleToolbarButtonTap() {
        if isSearchEngaged {
            searchText = ""
            if #available(iOS 17.0, *) {
                dismissSearch()
            }
            return
        }

        guard canAddItem, let selectedHome else { return }
        let gate = appStore.canCreateItem(homeID: selectedHome.id, isPro: proAccessManager.isPro)
        guard gate.isAllowed else {
            if gate.reason == .overLimit {
                activePaywall.wrappedValue = PaywallContext(reason: .overLimit)
            } else {
                activePaywall.wrappedValue = PaywallContext(reason: .itemLimitReached)
            }
            return
        }
        showingAddItem = true
    }

    private func performUndo() {
        if undoManager.undo(using: appStore) {
            undoSuccessCount += 1
        }
    }

    private var shareJoiningText: String? {
        switch shareAcceptance.state {
        case .joining(let title), .waitingForImport(let title):
            if let title, title.isEmpty == false {
                return "Joining “\(title)”…"
            }
            return "Joining shared home…"
        case .idle, .failed:
            return nil
        }
    }

    private var shareAcceptanceFailure: String? {
        if case .failed(let message) = shareAcceptance.state {
            return message
        }
        return nil
    }

    private func restoreSelectedHomeIfNeeded() {
        guard selectedHome == nil else { return }

        if let initialSelectedHomeID,
           let initialHome = appStore.home(id: initialSelectedHomeID) {
            selectedHome = initialHome
        } else if let lastIdString = lastUsedHomeId,
           let lastId = UUID(uuidString: lastIdString),
           let restoredHome = appStore.home(id: lastId) {
            selectedHome = restoredHome
        } else {
            selectedHome = appStore.preferredHomeForLaunch(lastUsedHomeId: lastUsedHomeId)
        }
        canAddItem = selectedHome != nil
    }

    private func synchronizeSelectedHome(with homes: [AppHome]) {
        if let currentHome = selectedHome {
            if let refreshedSelection = homes.first(where: { $0.id == currentHome.id }) {
                selectedHome = refreshedSelection
            } else {
                selectedHome = Self.selectionAfterRemovingHome(
                    currentHome.id,
                    currentSelection: currentHome,
                    remainingHomes: homes
                )
            }
        } else if selectedHome == nil && !homes.isEmpty {
            selectedHome = appStore.preferredHomeForLaunch(lastUsedHomeId: lastUsedHomeId)
        }

        if let selectedLocation,
           appStore.location(id: selectedLocation.id) == nil {
            self.selectedLocation = nil
        }

        canAddItem = selectedHome != nil
    }
}

private extension View {
    @ViewBuilder
    func applyLiquidGlassSearchBehaviors() -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            self
                .searchToolbarBehavior(.minimize)
                .searchPresentationToolbarBehavior(.avoidHidingContent)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

private struct ContentTopMarginZero: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 17.0, *) {
            content
                .contentMargins(.top, 0, for: .scrollContent)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

private struct ApplyHomeDesign: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(CubbyDesign.Palette.homeCanvas)
    }
}

/// Shown at the top of the home screen while a share invitation is accepted
/// and the shared home downloads.
private struct ShareJoiningBanner: View {
    let text: String

    var body: some View {
        HStack(spacing: CubbyDesign.Spacing.small) {
            ProgressView()
                .controlSize(.small)
            Text(text)
                .font(CubbyDesign.Typography.bodySmallEmphasized)
                .lineLimit(2)
        }
        .padding(.horizontal, CubbyDesign.Spacing.standard)
        .padding(.vertical, CubbyDesign.Spacing.small)
        .background(.regularMaterial, in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }
}
