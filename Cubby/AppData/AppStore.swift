import CloudKit
import CoreData
import Foundation
import SwiftUI
import UIKit

@MainActor
final class AppStore: ObservableObject {
    @Published private(set) var homes: [AppHome] = []
    @Published private(set) var locations: [AppStorageLocation] = []
    @Published private(set) var items: [AppInventoryItem] = []
    @Published var recoveryMessage: String?
    @Published private(set) var inventoryRevision: UInt64 = 0

    let repository: CoreDataAppRepository

    private let notificationCenter: NotificationCenter
    private let legacyLeftHomes: LegacyLeftSharedHomes
    private var observers: [NSObjectProtocol] = []
    /// Homes older builds "left" by hiding them. They stay filtered until their
    /// zone is purged, then the old UserDefaults entry is dropped.
    private var pendingLegacyLeaveIDs = Set<UUID>()

    init(
        repository: CoreDataAppRepository,
        notificationCenter: NotificationCenter = .default,
        legacyLeftHomeDefaults: UserDefaults = .standard
    ) {
        self.repository = repository
        self.notificationCenter = notificationCenter
        self.legacyLeftHomes = LegacyLeftSharedHomes(userDefaults: legacyLeftHomeDefaults)
        self.pendingLegacyLeaveIDs = legacyLeftHomes.load()
        refresh()
        startObserving()
        completeLegacyLeavesIfNeeded()
    }

    deinit {
        observers.forEach(notificationCenter.removeObserver(_:))
    }

    func refresh() {
        defer { inventoryRevision &+= 1 }
        do {
            let allHomes = try repository.listHomes()
            let hidden = pendingLegacyLeaveIDs

            homes = allHomes
                .filter { !hidden.contains($0.id) }
            locations = try repository.listLocations()
                .filter { !hidden.contains($0.homeID) }
            items = try repository.listItems()
                .filter { item in
                    guard let homeID = item.homeID else { return true }
                    return !hidden.contains(homeID)
                }
        } catch {
            DebugLogger.error("AppStore refresh failed: \(error)")
        }
    }

    /// Siri uses a throwing read instead of the UI's last successful published snapshot.
    func siriInventoryRecords() throws -> [SiriInventoryRecord] {
        try repository.siriInventoryRecords(excludingHomeIDs: pendingLegacyLeaveIDs)
    }

    func home(id: UUID?) -> AppHome? {
        guard let id else { return nil }
        return homes.first { $0.id == id }
    }

    func preferredHomeForLaunch(lastUsedHomeId: String?) -> AppHome? {
        guard let preferredHomeID = HomeLaunchSelectionService.preferredHomeID(
            lastUsedHomeId: lastUsedHomeId,
            homes: homes,
            locations: locations,
            items: items
        ) else {
            return nil
        }

        return home(id: preferredHomeID)
    }

    func location(id: UUID?) -> AppStorageLocation? {
        guard let id else { return nil }
        return locations.first { $0.id == id }
    }

    func item(id: UUID) -> AppInventoryItem? {
        items.first { $0.id == id }
    }

    func rootLocations(in homeID: UUID?) -> [AppStorageLocation] {
        locations
            .filter { $0.homeID == homeID && $0.parentLocationID == nil }
            .sorted(by: locationSort)
    }

    func childLocations(of parentLocationID: UUID) -> [AppStorageLocation] {
        locations
            .filter { $0.parentLocationID == parentLocationID }
            .sorted(by: locationSort)
    }

    func items(in homeID: UUID?) -> [AppInventoryItem] {
        items
            .filter { $0.homeID == homeID }
            .sorted(by: itemSort)
    }

    func items(inLocation locationID: UUID?) -> [AppInventoryItem] {
        items
            .filter { $0.storageLocationID == locationID }
            .sorted(by: itemSort)
    }

    func searchItems(query: String, homeID: UUID?) -> [AppInventoryItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let searchableItems = homeID.map { items(in: $0) } ?? items.sorted(by: itemSort)

        guard trimmed.isEmpty == false else {
            return searchableItems
        }

        let terms = trimmed.split(separator: " ").map(String.init)
        return searchableItems
            .filter { item in
                terms.allSatisfy { term in
                    item.title.localizedCaseInsensitiveContains(term)
                        || (item.itemDescription?.localizedCaseInsensitiveContains(term) ?? false)
                        || item.tags.contains(where: { $0.localizedCaseInsensitiveContains(term) })
                }
            }
            .sorted { lhs, rhs in
                searchMatchCount(for: lhs, terms: terms) > searchMatchCount(for: rhs, terms: terms)
            }
    }

    func allKnownTags() -> [String] {
        Array(Set(items.flatMap(\.tags))).sorted()
    }

    func canCreateHome(isPro: Bool) -> GateResult {
        FeatureGate.canCreateHome(dataSource: repository, isPro: isPro)
    }

    func canCreateItem(homeID: UUID?, isPro: Bool) -> GateResult {
        FeatureGate.canCreateItem(homeId: homeID, dataSource: repository, isPro: isPro)
    }

    func shareManagementAccess(
        for home: AppHome?,
        isPro: Bool,
        sharedHomesEnabled: Bool
    ) -> ShareManagementAccess {
        FeatureGate.shareManagementAccess(
            for: home,
            isPro: isPro,
            sharedHomesEnabled: sharedHomesEnabled
        )
    }

    func createHome(name: String) throws -> AppHome {
        let home = try repository.createHome(name: name)
        refresh()
        return home
    }

    func createFirstRunInventory(
        _ draft: FirstRunInventoryDraft
    ) throws -> FirstRunInventoryResult {
        let result = try repository.createFirstRunInventory(draft)
        refresh()
        LastUsedLocationService.remember(location: result.selectedLocation)

        if result.item.isPendingAiEmoji {
            EmojiAssignmentCoordinator.shared.postSaveEmojiEnhancement(
                for: result.item.id,
                title: result.item.title,
                repository: repository
            )
        }

        return result
    }

    func deleteHome(id: UUID) async throws {
        // A shared home is deleted by purging its share zone, which removes the
        // share for every collaborator. A failed lookup is read-only, so the
        // plain delete below rejects it.
        let photoFileNames: [String]
        if repository.shareLookup(for: id).share != nil {
            photoFileNames = try await repository.deleteSharedHome(id: id)
        } else {
            photoFileNames = try repository.deleteHome(id: id)
        }
        refresh()

        for photoFileName in photoFileNames {
            await PhotoService.shared.deletePhoto(fileName: photoFileName)
        }
    }

    func createLocation(name: String, homeID: UUID, parentLocationID: UUID?) throws -> AppStorageLocation {
        let location = try repository.createLocation(
            AppLocationCreationDraft(
                name: name,
                homeID: homeID,
                parentLocationID: parentLocationID
            )
        )
        refresh()
        return location
    }

    func deleteLocation(id: UUID) throws {
        try repository.deleteLocation(id: id)
        refresh()
    }

    func createItem(
        title: String,
        itemDescription: String?,
        storageLocationID: UUID,
        tags: Set<String>,
        selectedImage: UIImage?,
        emoji: String? = nil,
        itemID: UUID = UUID()
    ) async throws -> AppInventoryItem {
        var savedPhotoFileName: String?
        if let selectedImage {
            savedPhotoFileName = try await PhotoService.shared.savePhoto(selectedImage)
        }

        let selectedEmoji = EmojiPicker.firstEmoji(in: emoji)
        let shouldEnhanceEmoji = selectedEmoji == nil && FoundationModelEmojiService.isSupported
        let draft = AppItemDraft(
            id: itemID,
            title: title,
            itemDescription: itemDescription,
            storageLocationID: storageLocationID,
            tags: tags,
            emoji: selectedEmoji ?? EmojiPicker.emoji(for: itemID),
            isPendingAiEmoji: shouldEnhanceEmoji,
            photoFileName: savedPhotoFileName
        )

        do {
            let item = try repository.createItem(draft)
            refresh()
            LastUsedLocationService.remember(location: location(id: storageLocationID))
            if shouldEnhanceEmoji {
                EmojiAssignmentCoordinator.shared.postSaveEmojiEnhancement(
                    for: item.id,
                    title: item.title,
                    repository: repository
                )
            }
            return item
        } catch {
            if let savedPhotoFileName {
                await PhotoService.shared.deletePhoto(fileName: savedPhotoFileName)
            }
            throw error
        }
    }

    func updateItem(
        id: UUID,
        title: String,
        itemDescription: String?,
        tags: Set<String>,
        selectedPhoto: UIImage?,
        removePhoto: Bool,
        emoji: String?,
        isPendingAiEmoji: Bool
    ) async throws -> AppInventoryItem {
        let existingItem = try repository.item(id: id)
        let oldPhotoFileName = existingItem?.photoFileName

        var replacementPhotoFileName = oldPhotoFileName
        if let selectedPhoto {
            replacementPhotoFileName = try await PhotoService.shared.savePhoto(selectedPhoto)
        }

        let draft = AppItemUpdateDraft(
            title: title,
            itemDescription: itemDescription,
            tags: tags,
            emoji: EmojiPicker.firstEmoji(in: emoji),
            isPendingAiEmoji: isPendingAiEmoji,
            photoFileName: replacementPhotoFileName,
            removePhoto: removePhoto
        )

        do {
            let item = try repository.updateItem(id: id, draft: draft)
            refresh()

            if selectedPhoto != nil,
               let oldPhotoFileName,
               oldPhotoFileName != replacementPhotoFileName {
                await PhotoService.shared.deletePhoto(fileName: oldPhotoFileName)
            }

            if removePhoto, let oldPhotoFileName {
                await PhotoService.shared.deletePhoto(fileName: oldPhotoFileName)
            }

            return item
        } catch {
            if selectedPhoto != nil,
               let replacementPhotoFileName,
               replacementPhotoFileName != oldPhotoFileName {
                await PhotoService.shared.deletePhoto(fileName: replacementPhotoFileName)
            }
            throw error
        }
    }

    func moveItem(id: UUID, to locationID: UUID) throws {
        _ = try repository.moveItem(id: id, to: locationID)
        refresh()
        LastUsedLocationService.remember(location: location(id: locationID))
    }

    @discardableResult
    func renameHome(id: UUID, to name: String) throws -> AppHome {
        let home = try repository.renameHome(id: id, to: name)
        refresh()
        let repository = repository
        Task { await repository.updateShareTitleIfNeeded(homeID: id) }
        return home
    }

    @discardableResult
    func renameLocation(id: UUID, to name: String) throws -> AppStorageLocation {
        let location = try repository.renameLocation(id: id, to: name)
        refresh()
        return location
    }

    @discardableResult
    func moveLocation(id: UUID, toParent parentID: UUID?) throws -> AppStorageLocation {
        let location = try repository.moveLocation(id: id, toParent: parentID)
        refresh()
        return location
    }

    func canMoveLocation(id: UUID, toParent parentID: UUID?) -> Bool {
        repository.canMoveLocation(id: id, toParent: parentID)
    }

    /// The location plus every nested location below it, from the published snapshot.
    func subtreeLocationIDs(of locationID: UUID) -> Set<UUID> {
        var result: Set<UUID> = []
        var queue = [locationID]
        while let next = queue.popLast() {
            guard result.insert(next).inserted else { continue }
            queue.append(contentsOf: location(id: next)?.childLocationIDs ?? [])
        }
        return result
    }

    /// Ancestors from the top level down to (but excluding) the location.
    func ancestorLocations(of locationID: UUID) -> [AppStorageLocation] {
        var result: [AppStorageLocation] = []
        var visited: Set<UUID> = [locationID]
        var current = location(id: locationID)?.parentLocationID
        while let id = current, visited.insert(id).inserted, let ancestor = location(id: id) {
            result.insert(ancestor, at: 0)
            current = ancestor.parentLocationID
        }
        return result
    }

    @discardableResult
    func moveItems(ids: [UUID], to locationID: UUID) throws -> [AppInventoryItem] {
        let moved = try repository.moveItems(ids: ids, to: locationID)
        refresh()
        LastUsedLocationService.remember(location: location(id: locationID))
        return moved
    }

    func deleteItem(id: UUID) throws {
        try repository.deleteItem(id: id)
        refresh()
    }

    func restoreDeletedItem(_ snapshot: AppDeletedItemSnapshot) throws {
        _ = try repository.restoreDeletedItem(snapshot)
        refresh()
    }

    func commitInventoryImportPlan(_ plan: InventoryImportPlan) throws -> InventoryImportCommitResult {
        let result = try repository.commitInventoryImportPlan(plan)
        refresh()

        for itemID in result.pendingEmojiItemIDs {
            guard let item = item(id: itemID) else { continue }
            EmojiAssignmentCoordinator.shared.postSaveEmojiEnhancement(
                for: item.id,
                title: item.title,
                repository: repository
            )
        }

        return result
    }

    func deleteSnapshot(for itemID: UUID) -> AppDeletedItemSnapshot? {
        guard let item = item(id: itemID),
              let storageLocationID = item.storageLocationID else {
            return nil
        }

        return AppDeletedItemSnapshot(
            itemID: item.id,
            storageLocationID: storageLocationID,
            title: item.title,
            itemDescription: item.itemDescription,
            photoFileName: item.photoFileName,
            emoji: item.emoji,
            tags: item.tagsSet,
            isPendingAiEmoji: item.isPendingAiEmoji,
            createdAt: item.createdAt,
            modifiedAt: item.modifiedAt
        )
    }

    func preferredLocation(for homeID: UUID?) -> AppStorageLocation? {
        LastUsedLocationService.preferredLocation(for: homeID, availableLocations: locations)
    }

    /// Used by ShareLink's CKShareTransferRepresentation: returns the existing
    /// share or creates one. Lookup failures and invalid home graphs throw
    /// without creating a share.
    func prepareShareForTransfer(homeID: UUID) async throws -> CKShare {
        let share = try await repository.prepareShare(for: homeID)
        refresh()
        return share
    }

    func leaveSharedHome(id: UUID) async throws {
        try await repository.leaveSharedHome(id: id)
        refresh()
    }

    func existingShare(homeID: UUID) -> CKShare? {
        repository.existingShare(for: homeID)
    }

    func shareLookup(homeID: UUID) -> HomeShareLookup {
        repository.shareLookup(for: homeID)
    }

    var shareContainer: CKContainer {
        repository.ckContainer
    }

    private func completeLegacyLeavesIfNeeded() {
        guard pendingLegacyLeaveIDs.isEmpty == false else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            for id in self.pendingLegacyLeaveIDs {
                do {
                    try await self.repository.purgeLegacyLeftSharedHome(id: id)
                    self.pendingLegacyLeaveIDs.remove(id)
                } catch {
                    DebugLogger.warning("Could not finish earlier leave of \(id); will retry: \(error)")
                }
            }
            self.legacyLeftHomes.save(self.pendingLegacyLeaveIDs)
            self.refresh()
        }
    }

    private func startObserving() {
        observers.append(
            notificationCenter.addObserver(
                forName: .NSManagedObjectContextDidSave,
                object: repository.persistenceController.persistentContainer.viewContext,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.refresh()
                }
            }
        )

        observers.append(
            notificationCenter.addObserver(
                forName: RemoteChangeHandler.didMergeRemoteChangesNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.refresh()
                }
            }
        )

        observers.append(
            notificationCenter.addObserver(
                forName: DataMigrationService.didRequestRecoveryNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                Task { @MainActor in
                    self?.recoveryMessage = notification.userInfo?[DataMigrationService.recoveryMessageUserInfoKey] as? String
                    self?.refresh()
                }
            }
        )
    }

    private func itemSort(lhs: AppInventoryItem, rhs: AppInventoryItem) -> Bool {
        lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
    }

    private func locationSort(lhs: AppStorageLocation, rhs: AppStorageLocation) -> Bool {
        lhs.fullPath.localizedCaseInsensitiveCompare(rhs.fullPath) == .orderedAscending
    }

    private func searchMatchCount(for item: AppInventoryItem, terms: [String]) -> Int {
        terms.reduce(0) { count, term in
            var matches = 0
            if item.title.localizedCaseInsensitiveContains(term) { matches += 1 }
            if item.itemDescription?.localizedCaseInsensitiveContains(term) ?? false { matches += 1 }
            if item.tags.contains(where: { $0.localizedCaseInsensitiveContains(term) }) { matches += 1 }
            return count + matches
        }
    }
}

/// Reads the `hiddenSharedHomeIDs` list older builds wrote when a collaborator
/// "left" a home without purging it. Only read and trimmed now; never added to.
struct LegacyLeftSharedHomes {
    static let key = "hiddenSharedHomeIDs"

    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults) {
        self.userDefaults = userDefaults
    }

    func load() -> Set<UUID> {
        let rawValues = userDefaults.stringArray(forKey: Self.key) ?? []
        return Set(rawValues.compactMap(UUID.init(uuidString:)))
    }

    func save(_ ids: Set<UUID>) {
        if ids.isEmpty {
            userDefaults.removeObject(forKey: Self.key)
        } else {
            userDefaults.set(ids.map(\.uuidString).sorted(), forKey: Self.key)
        }
    }
}
