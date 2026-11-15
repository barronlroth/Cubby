import CloudKit
import Foundation

@MainActor
protocol HomeRepository {
    func listHomes() throws -> [AppHome]
    func home(id: UUID) throws -> AppHome?
    func createHome(name: String) throws -> AppHome
    func renameHome(id: UUID, to name: String) throws -> AppHome
    @discardableResult
    func deleteHome(id: UUID) throws -> [String]
}

@MainActor
protocol LocationRepository {
    func listLocations() throws -> [AppStorageLocation]
    func location(id: UUID) throws -> AppStorageLocation?
    func createLocation(_ draft: AppLocationCreationDraft) throws -> AppStorageLocation
    func deleteLocation(id: UUID) throws
    func renameLocation(id: UUID, to name: String) throws -> AppStorageLocation
    /// Moves a location (and its whole subtree) under `parentID`; nil means the top level of its home.
    func moveLocation(id: UUID, toParent parentID: UUID?) throws -> AppStorageLocation
}

@MainActor
protocol ItemRepository {
    func listItems() throws -> [AppInventoryItem]
    func item(id: UUID) throws -> AppInventoryItem?
    func createItem(_ draft: AppItemDraft) throws -> AppInventoryItem
    func updateItem(id: UUID, draft: AppItemUpdateDraft) throws -> AppInventoryItem
    func moveItem(id: UUID, to locationID: UUID) throws -> AppInventoryItem
    /// Moves several items into one location with a single save.
    func moveItems(ids: [UUID], to locationID: UUID) throws -> [AppInventoryItem]
    func deleteItem(id: UUID) throws
    func restoreDeletedItem(_ snapshot: AppDeletedItemSnapshot) throws -> AppInventoryItem
}

@MainActor
protocol FirstRunInventoryRepository {
    func createFirstRunInventory(
        _ draft: FirstRunInventoryDraft,
        testFailureAfterMutationCount: Int?,
        testShouldFailSave: Bool
    ) throws -> FirstRunInventoryResult
}

@MainActor
protocol ShareRepository {
    var ckContainer: CKContainer { get }

    func shareLookup(for homeID: UUID) -> HomeShareLookup
    func prepareShare(for homeID: UUID) async throws -> CKShare
    func existingShare(for homeID: UUID) -> CKShare?
    func permission(for homeID: UUID) -> SharePermission
    func participants(for homeID: UUID) -> [CKShare.Participant]
    func isShared(homeID: UUID) -> Bool
    func leaveSharedHome(id: UUID) async throws
}

@MainActor
protocol FeatureGateDataSource {
    func ownerHomeCount() throws -> Int
    func ownerItemCount(for homeID: UUID) throws -> Int
}

extension FirstRunInventoryRepository {
    func createFirstRunInventory(
        _ draft: FirstRunInventoryDraft
    ) throws -> FirstRunInventoryResult {
        try createFirstRunInventory(
            draft,
            testFailureAfterMutationCount: nil,
            testShouldFailSave: false
        )
    }
}
