import CloudKit
import CoreData
import Foundation

enum AppRepositoryError: LocalizedError, Equatable {
    case homeNotFound
    case locationNotFound
    case itemNotFound
    case invalidLocationHome
    case duplicateLocationName
    case maximumNestingDepthReached
    case invalidMoveTarget
    case homeDeleteNotAllowed
    case invalidName
    case readOnlyHome

    var errorDescription: String? {
        switch self {
        case .homeNotFound:
            "The selected home could not be found."
        case .locationNotFound:
            "The selected location could not be found."
        case .itemNotFound:
            "The selected item could not be found."
        case .invalidLocationHome:
            "The selected location does not belong to this home."
        case .duplicateLocationName:
            "A location with this name already exists at this level."
        case .maximumNestingDepthReached:
            "Maximum nesting depth reached. Cannot create location here."
        case .invalidMoveTarget:
            "The item can’t be moved to that location."
        case .homeDeleteNotAllowed:
            "You can't delete a home shared with you. Leave the shared home instead."
        case .invalidName:
            "Enter a name."
        case .readOnlyHome:
            "You have view-only access to this home."
        }
    }
}

enum FirstRunInventoryCommitError: LocalizedError, Equatable {
    case invalidHomeName(String)
    case invalidItemTitle(String)
    case invalidLocationName(String)
    case simulatedFailure
    case simulatedSaveFailure
    case resultMappingFailed

    var errorDescription: String? {
        switch self {
        case .invalidHomeName(let message),
             .invalidItemTitle(let message),
             .invalidLocationName(let message):
            message
        case .simulatedFailure:
            "The first-run inventory save was intentionally interrupted."
        case .simulatedSaveFailure:
            "The first-run inventory save was intentionally failed."
        case .resultMappingFailed:
            "Cubby couldn’t finish creating your first inventory."
        }
    }
}

struct SiriSharedHomeAccess {
    let acceptanceStatus: CKShare.ParticipantAcceptanceStatus
    let permission: CKShare.ParticipantPermission

    var allowsRead: Bool {
        acceptanceStatus == .accepted && (permission == .readOnly || permission == .readWrite)
    }
}

@MainActor
final class CoreDataAppRepository: HomeRepository, LocationRepository, ItemRepository, FirstRunInventoryRepository, ShareRepository, FeatureGateDataSource {
    let persistenceController: PersistenceController
    private let shareService: (any HomeSharingServiceProtocol)?
    private let siriSharedHomeAccess: ((NSManagedObjectID) throws -> SiriSharedHomeAccess?)?

    init(
        persistenceController: PersistenceController,
        shareService: (any HomeSharingServiceProtocol)?,
        siriSharedHomeAccess: ((NSManagedObjectID) throws -> SiriSharedHomeAccess?)? = nil
    ) {
        self.persistenceController = persistenceController
        self.shareService = shareService
        self.siriSharedHomeAccess = siriSharedHomeAccess
    }

    var ckContainer: CKContainer {
        shareService?.cloudKitContainer
            ?? CKContainer(identifier: CloudKitSyncSettings.containerIdentifier)
    }

    func listHomes() throws -> [AppHome] {
        let homeObjects = Array(try fetchHomesByID().values)
        return makeHomes(homeObjects)
            .sorted { lhs, rhs in
                let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                if order == .orderedSame {
                    return lhs.id.uuidString < rhs.id.uuidString
                }
                return order == .orderedAscending
            }
    }

    func home(id: UUID) throws -> AppHome? {
        try fetchHomeObject(id: id).flatMap(makeHome)
    }

    func createHome(name: String) throws -> AppHome {
        guard let privateStore = persistenceController.privatePersistentStore() else {
            throw AppRepositoryError.homeNotFound
        }

        let context = viewContext
        let home = NSEntityDescription.insertNewObject(forEntityName: "CDHome", into: context)
        context.assign(home, to: privateStore)
        let homeID = UUID()
        let now = Date()
        home.setValue(homeID, forKey: "id")
        home.setValue(name, forKey: "name")
        home.setValue(now, forKey: "createdAt")
        home.setValue(now, forKey: "modifiedAt")

        let unsorted = NSEntityDescription.insertNewObject(forEntityName: "CDStorageLocation", into: context)
        context.assign(unsorted, to: privateStore)
        unsorted.setValue(UUID(), forKey: "id")
        unsorted.setValue("Unsorted", forKey: "name")
        unsorted.setValue(Int16(0), forKey: "depth")
        unsorted.setValue(now, forKey: "createdAt")
        unsorted.setValue(now, forKey: "modifiedAt")
        unsorted.setValue(home, forKey: "home")
        unsorted.setValue(nil, forKey: "parentLocation")

        try saveContext()
        guard let created = try self.home(id: homeID) else {
            throw AppRepositoryError.homeNotFound
        }
        return created
    }

    func createFirstRunInventory(
        _ draft: FirstRunInventoryDraft,
        testFailureAfterMutationCount: Int? = nil,
        testShouldFailSave: Bool = false
    ) throws -> FirstRunInventoryResult {
        let homeName = draft.homeName.trimmingCharacters(in: .whitespacesAndNewlines)
        let itemTitle = draft.itemTitle.trimmingCharacters(in: .whitespacesAndNewlines)

        if case .failure(let message) = ValidationHelpers.validateHomeName(homeName) {
            throw FirstRunInventoryCommitError.invalidHomeName(message)
        }
        if case .failure(let message) = ValidationHelpers.validateItemTitle(itemTitle) {
            throw FirstRunInventoryCommitError.invalidItemTitle(message)
        }

        let locationName: String?
        switch draft.locationChoice {
        case .unsorted:
            locationName = nil
        case .named(let rawName):
            let trimmedName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmedName.isEmpty == false else {
                throw FirstRunInventoryCommitError.invalidLocationName(
                    "Location name cannot be empty"
                )
            }
            guard trimmedName.count <= 100 else {
                throw FirstRunInventoryCommitError.invalidLocationName(
                    "Location name must be less than 100 characters"
                )
            }
            guard trimmedName.caseInsensitiveCompare("Unsorted") != .orderedSame else {
                throw FirstRunInventoryCommitError.invalidLocationName(
                    "Use the Unsorted option instead of creating another Unsorted location."
                )
            }
            locationName = trimmedName
        }

        guard let privateStore = persistenceController.privatePersistentStore() else {
            throw AppRepositoryError.homeNotFound
        }

        var mutationCount = 0

        func recordMutation() throws {
            mutationCount += 1
            if testFailureAfterMutationCount == mutationCount {
                throw FirstRunInventoryCommitError.simulatedFailure
            }
        }

        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = persistenceController.persistentContainer.persistentStoreCoordinator
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        context.undoManager = nil

        do {
            let now = Date()

            let homeID = UUID()
            let home = NSEntityDescription.insertNewObject(forEntityName: "CDHome", into: context)
            context.assign(home, to: privateStore)
            home.setValue(homeID, forKey: "id")
            home.setValue(homeName, forKey: "name")
            home.setValue(now, forKey: "createdAt")
            home.setValue(now, forKey: "modifiedAt")
            try recordMutation()

            let unsortedLocationID = UUID()
            let unsorted = NSEntityDescription.insertNewObject(
                forEntityName: "CDStorageLocation",
                into: context
            )
            context.assign(unsorted, to: privateStore)
            unsorted.setValue(unsortedLocationID, forKey: "id")
            unsorted.setValue("Unsorted", forKey: "name")
            unsorted.setValue(Int16(0), forKey: "depth")
            unsorted.setValue(now, forKey: "createdAt")
            unsorted.setValue(now, forKey: "modifiedAt")
            unsorted.setValue(home, forKey: "home")
            unsorted.setValue(nil, forKey: "parentLocation")
            try recordMutation()

            let selectedLocation: NSManagedObject
            let selectedLocationID: UUID
            if let locationName {
                selectedLocationID = UUID()
                let location = NSEntityDescription.insertNewObject(
                    forEntityName: "CDStorageLocation",
                    into: context
                )
                context.assign(location, to: privateStore)
                location.setValue(selectedLocationID, forKey: "id")
                location.setValue(locationName, forKey: "name")
                location.setValue(Int16(0), forKey: "depth")
                location.setValue(now, forKey: "createdAt")
                location.setValue(now, forKey: "modifiedAt")
                location.setValue(home, forKey: "home")
                location.setValue(nil, forKey: "parentLocation")
                selectedLocation = location
                try recordMutation()
            } else {
                selectedLocationID = unsortedLocationID
                selectedLocation = unsorted
            }

            let itemID = UUID()
            let isPendingAiEmoji = FoundationModelEmojiService.isSupported
            let item = NSEntityDescription.insertNewObject(
                forEntityName: "CDInventoryItem",
                into: context
            )
            context.assign(item, to: privateStore)
            item.setValue(itemID, forKey: "id")
            item.setValue(itemTitle, forKey: "title")
            item.setValue(nil, forKey: "itemDescription")
            item.setValue(nil, forKey: "photoFileName")
            item.setValue(EmojiPicker.emoji(for: itemID), forKey: "emoji")
            item.setValue(isPendingAiEmoji, forKey: "isPendingAiEmoji")
            item.setValue(now, forKey: "createdAt")
            item.setValue(now, forKey: "modifiedAt")
            item.setValue([], forKey: "tags")
            item.setValue(selectedLocation, forKey: "storageLocation")
            try recordMutation()

            let allLocations = locationName == nil ? [unsorted] : [unsorted, selectedLocation]
            let homesByID = [homeID: home]
            let locationsByID = uniqueObjectsByID(allLocations, entityName: "CDStorageLocation")
            guard let mappedLocation = makeLocation(
                selectedLocation,
                homesByID: homesByID,
                childIDsByParentID: makeChildIDsByParentID(Array(locationsByID.values))
            ), let mappedItem = makeItem(
                item,
                homesByID: homesByID,
                locationsByID: locationsByID
            ), let mappedHome = makeHome(home) else {
                throw FirstRunInventoryCommitError.resultMappingFailed
            }

            if testShouldFailSave {
                throw FirstRunInventoryCommitError.simulatedSaveFailure
            }
            try context.save()

            return FirstRunInventoryResult(
                home: mappedHome,
                defaultUnsortedLocationID: unsortedLocationID,
                selectedLocation: mappedLocation,
                item: mappedItem
            )
        } catch {
            if context.hasChanges {
                context.rollback()
            }
            throw error
        }
    }

    @discardableResult
    func deleteHome(id: UUID) throws -> [String] {
        guard let home = try fetchHomeObject(id: id) else {
            throw AppRepositoryError.homeNotFound
        }

        guard let appHome = makeHome(home), appHome.permission.role == .owner else {
            throw AppRepositoryError.homeDeleteNotAllowed
        }

        let items = try fetchItems(
            predicate: NSPredicate(format: "storageLocation.home.id == %@", id as CVarArg)
        )
        let photoFileNames = items.compactMap {
            $0.value(forKey: "photoFileName") as? String
        }

        for item in items {
            viewContext.delete(item)
        }
        viewContext.delete(home)
        try saveContext()

        return photoFileNames
    }

    func listLocations() throws -> [AppStorageLocation] {
        let homesByID = try fetchHomesByID()
        let locations = Array(try fetchLocationsByID().values)
        let childIDsByParentID = makeChildIDsByParentID(locations)
        return locations
            .compactMap { makeLocation($0, homesByID: homesByID, childIDsByParentID: childIDsByParentID) }
            .sorted { lhs, rhs in
                if lhs.homeName == rhs.homeName {
                    return lhs.fullPath.localizedCaseInsensitiveCompare(rhs.fullPath) == .orderedAscending
                }
                return lhs.homeName.localizedCaseInsensitiveCompare(rhs.homeName) == .orderedAscending
            }
    }

    func location(id: UUID) throws -> AppStorageLocation? {
        guard let location = try fetchLocationObject(id: id) else {
            return nil
        }
        let homesByID = try fetchHomesByID()
        let locations = Array(try fetchLocationsByID().values)
        return makeLocation(
            location,
            homesByID: homesByID,
            childIDsByParentID: makeChildIDsByParentID(locations)
        )
    }

    func createLocation(_ draft: AppLocationCreationDraft) throws -> AppStorageLocation {
        let trimmedName = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let home = try fetchHomeObject(id: draft.homeID) else {
            throw AppRepositoryError.homeNotFound
        }

        let parentLocation = try draft.parentLocationID.map(fetchRequiredLocationObject)
        if let parentLocation,
           parentLocation.uuidValue(forKey: "home.id") != draft.homeID {
            throw AppRepositoryError.invalidLocationHome
        }

        let parentDepth = parentLocation?.intValue(forKey: "depth") ?? -1
        if parentDepth >= StorageLocation.maxNestingDepth - 1 {
            throw AppRepositoryError.maximumNestingDepthReached
        }

        if try locationNameExists(trimmedName, homeID: draft.homeID, parentLocationID: draft.parentLocationID) {
            throw AppRepositoryError.duplicateLocationName
        }

        guard let store = persistentStoreForLocationGraph(
            home: home,
            parentLocation: parentLocation
        ) else {
            throw AppRepositoryError.locationNotFound
        }

        let now = Date()
        let location = NSEntityDescription.insertNewObject(forEntityName: "CDStorageLocation", into: viewContext)
        viewContext.assign(location, to: store)
        let locationID = UUID()
        location.setValue(locationID, forKey: "id")
        location.setValue(trimmedName, forKey: "name")
        location.setValue(Int16(parentDepth + 1), forKey: "depth")
        location.setValue(now, forKey: "createdAt")
        location.setValue(now, forKey: "modifiedAt")
        location.setValue(home, forKey: "home")
        location.setValue(parentLocation, forKey: "parentLocation")

        try saveContext()
        guard let created = try self.location(id: locationID) else {
            throw AppRepositoryError.locationNotFound
        }
        return created
    }

    func deleteLocation(id: UUID) throws {
        let childCount = try fetchCount(
            entityName: "CDStorageLocation",
            predicate: NSPredicate(format: "parentLocation.id == %@", id as CVarArg)
        )
        guard childCount == 0 else {
            throw StorageLocationDeletionError.hasChildren(childCount)
        }

        let itemCount = try fetchCount(
            entityName: "CDInventoryItem",
            predicate: NSPredicate(format: "storageLocation.id == %@", id as CVarArg)
        )
        guard itemCount == 0 else {
            throw StorageLocationDeletionError.hasItems(itemCount)
        }

        guard let location = try fetchLocationObject(id: id) else {
            throw StorageLocationDeletionError.locationNotFound
        }

        viewContext.delete(location)
        do {
            try saveContext()
        } catch {
            throw StorageLocationDeletionError.saveFailed
        }
    }

    func listItems() throws -> [AppInventoryItem] {
        let homesByID = try fetchHomesByID()
        let locationsByID = try fetchLocationsByID()
        let items = Array(uniqueObjectsByID(try fetchItems(), entityName: "CDInventoryItem").values)
        return items
            .compactMap { makeItem($0, homesByID: homesByID, locationsByID: locationsByID) }
            .sorted { lhs, rhs in
                lhs.modifiedAt > rhs.modifiedAt
            }
    }

    /// A saved, consistent snapshot for Siri and system search, independent of UI caches.
    func siriInventoryRecords(excludingHomeIDs: Set<UUID>) throws -> [SiriInventoryRecord] {
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = persistenceController.persistentContainer.persistentStoreCoordinator
        context.undoManager = nil

        return try context.performAndWait {
            // Core Data executes this synchronous closure on its main queue.
            try MainActor.assumeIsolated {
                try context.setQueryGenerationFrom(.current)

                func fetch(_ entityName: String) throws -> [NSManagedObject] {
                    let request = NSFetchRequest<NSManagedObject>(entityName: entityName)
                    request.includesPendingChanges = false
                    request.returnsObjectsAsFaults = false
                    return try context.fetch(request)
                }

                let homes = try fetch("CDHome")
                let locations = try fetch("CDStorageLocation")
                let items = try fetch("CDInventoryItem")
                let locationsByObjectID = Dictionary(uniqueKeysWithValues: locations.map { ($0.objectID, $0) })
                let privateStore = persistenceController.privatePersistentStore()
                let sharedStore = persistenceController.sharedPersistentStore()

                let readableHomes = homes.filter { home in
                    guard let homeID = home.uuidValue(forKey: "id"),
                          !excludingHomeIDs.contains(homeID),
                          !home.stringValue(forKey: "name").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          let store = home.objectID.persistentStore else {
                        return false
                    }
                    if store == privateStore { return true }
                    guard store == sharedStore else { return false }

                    // A failed/missing share lookup must not be mistaken for ownership.
                    do {
                        let access: SiriSharedHomeAccess?
                        if let siriSharedHomeAccess {
                            access = try siriSharedHomeAccess(home.objectID)
                        } else {
                            let shares = try persistenceController.fetchShares(matching: [home.objectID])
                            access = shares[home.objectID]?.currentUserParticipant.map {
                                SiriSharedHomeAccess(acceptanceStatus: $0.acceptanceStatus, permission: $0.permission)
                            }
                        }
                        return access?.allowsRead == true
                    } catch {
                        return false
                    }
                }
                let homesByObjectID = Dictionary(uniqueKeysWithValues: readableHomes.map { ($0.objectID, $0) })

                return items.compactMap { item -> SiriInventoryRecord? in
                    guard let itemID = item.uuidValue(forKey: "id"),
                          !item.stringValue(forKey: "title").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          let locationReference = item.value(forKey: "storageLocation") as? NSManagedObject,
                          let location = locationsByObjectID[locationReference.objectID],
                          let homeReference = location.value(forKey: "home") as? NSManagedObject,
                          let home = homesByObjectID[homeReference.objectID],
                          let homeID = home.uuidValue(forKey: "id"),
                          item.objectID.persistentStore == home.objectID.persistentStore else {
                        return nil
                    }

                    var pathComponents: [String] = []
                    var visited = Set<NSManagedObjectID>()
                    var current: NSManagedObject? = location
                    while let component = current {
                        guard visited.insert(component.objectID).inserted,
                              locationsByObjectID[component.objectID] != nil,
                              component.uuidValue(forKey: "id") != nil,
                              component.objectID.persistentStore == home.objectID.persistentStore,
                              (component.value(forKey: "home") as? NSManagedObject)?.objectID == home.objectID else {
                            return nil
                        }
                        let name = component.stringValue(forKey: "name")
                        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                        pathComponents.insert(name, at: 0)
                        current = component.value(forKey: "parentLocation") as? NSManagedObject
                    }

                    return SiriInventoryRecord(
                        id: itemID,
                        title: item.stringValue(forKey: "title"),
                        homeID: homeID,
                        homeName: home.stringValue(forKey: "name"),
                        locationPath: pathComponents.joined(separator: " > "),
                        itemDescription: item.value(forKey: "itemDescription") as? String,
                        tags: item.value(forKey: "tags") as? [String] ?? [],
                        emoji: item.value(forKey: "emoji") as? String
                    )
                }
                .sorted { $0.id.uuidString < $1.id.uuidString }
            }
        }
    }

    func item(id: UUID) throws -> AppInventoryItem? {
        guard let item = try fetchItemObject(id: id) else {
            return nil
        }
        return makeItem(
            item,
            homesByID: try fetchHomesByID(),
            locationsByID: try fetchLocationsByID()
        )
    }

    func createItem(_ draft: AppItemDraft) throws -> AppInventoryItem {
        guard let location = try fetchLocationObject(id: draft.storageLocationID) else {
            throw AppRepositoryError.locationNotFound
        }
        guard let store = location.objectID.persistentStore else {
            throw AppRepositoryError.locationNotFound
        }

        let item = NSEntityDescription.insertNewObject(forEntityName: "CDInventoryItem", into: viewContext)
        viewContext.assign(item, to: store)
        let now = Date()
        item.setValue(draft.id, forKey: "id")
        item.setValue(draft.title, forKey: "title")
        item.setValue(draft.itemDescription, forKey: "itemDescription")
        item.setValue(draft.photoFileName, forKey: "photoFileName")
        item.setValue(draft.emoji, forKey: "emoji")
        item.setValue(draft.isPendingAiEmoji, forKey: "isPendingAiEmoji")
        item.setValue(now, forKey: "createdAt")
        item.setValue(now, forKey: "modifiedAt")
        item.setValue(Array(draft.tags).sorted(), forKey: "tags")
        item.setValue(location, forKey: "storageLocation")

        try saveContext()
        guard let created = try self.item(id: draft.id) else {
            throw AppRepositoryError.itemNotFound
        }
        return created
    }

    /// Apply only to the still-pending, unchanged item that requested the suggestion.
    /// A nil result clears loading while preserving the already assigned fallback.
    func completeEmojiSuggestion(id: UUID, expectedTitle: String, expectedEmoji: String?, emoji: String?) throws {
        guard let value = try item(id: id), value.isPendingAiEmoji,
              let homeID = value.homeID, permission(for: homeID).canMutate,
              let object = try fetchItemObject(id: id) else { return }
        if value.title == expectedTitle, value.emoji == expectedEmoji, let emoji {
            object.setValue(emoji, forKey: "emoji")
        }
        object.setValue(false, forKey: "isPendingAiEmoji")
        try saveContext()
    }

    func updateItem(id: UUID, draft: AppItemUpdateDraft) throws -> AppInventoryItem {
        guard let item = try fetchItemObject(id: id) else {
            throw AppRepositoryError.itemNotFound
        }
        item.setValue(draft.title, forKey: "title")
        item.setValue(draft.itemDescription, forKey: "itemDescription")
        item.setValue(Array(draft.tags).sorted(), forKey: "tags")
        item.setValue(draft.emoji, forKey: "emoji")
        item.setValue(draft.isPendingAiEmoji, forKey: "isPendingAiEmoji")
        if draft.removePhoto {
            item.setValue(nil, forKey: "photoFileName")
        } else {
            item.setValue(draft.photoFileName, forKey: "photoFileName")
        }
        item.setValue(Date(), forKey: "modifiedAt")

        try saveContext()
        guard let updated = try self.item(id: id) else {
            throw AppRepositoryError.itemNotFound
        }
        return updated
    }

    func moveItem(id: UUID, to locationID: UUID) throws -> AppInventoryItem {
        guard let item = try fetchItemObject(id: id) else {
            throw AppRepositoryError.itemNotFound
        }
        guard let location = try fetchLocationObject(id: locationID) else {
            throw AppRepositoryError.locationNotFound
        }
        guard canMoveItem(item, to: location) else {
            throw AppRepositoryError.invalidMoveTarget
        }

        item.setValue(location, forKey: "storageLocation")
        item.setValue(Date(), forKey: "modifiedAt")

        try saveContext()
        guard let moved = try self.item(id: id) else {
            throw AppRepositoryError.itemNotFound
        }
        return moved
    }

    func deleteItem(id: UUID) throws {
        guard let item = try fetchItemObject(id: id) else {
            throw AppRepositoryError.itemNotFound
        }
        viewContext.delete(item)
        try saveContext()
    }

    func restoreDeletedItem(_ snapshot: AppDeletedItemSnapshot) throws -> AppInventoryItem {
        guard let location = try fetchLocationObject(id: snapshot.storageLocationID) else {
            throw AppRepositoryError.locationNotFound
        }
        guard let store = location.objectID.persistentStore else {
            throw AppRepositoryError.locationNotFound
        }

        let item = NSEntityDescription.insertNewObject(forEntityName: "CDInventoryItem", into: viewContext)
        viewContext.assign(item, to: store)
        item.setValue(snapshot.itemID, forKey: "id")
        item.setValue(snapshot.title, forKey: "title")
        item.setValue(snapshot.itemDescription, forKey: "itemDescription")
        item.setValue(snapshot.photoFileName, forKey: "photoFileName")
        item.setValue(snapshot.emoji, forKey: "emoji")
        item.setValue(snapshot.isPendingAiEmoji, forKey: "isPendingAiEmoji")
        item.setValue(snapshot.createdAt, forKey: "createdAt")
        item.setValue(Date(), forKey: "modifiedAt")
        item.setValue(Array(snapshot.tags).sorted(), forKey: "tags")
        item.setValue(location, forKey: "storageLocation")

        try saveContext()
        guard let restored = try self.item(id: snapshot.itemID) else {
            throw AppRepositoryError.itemNotFound
        }
        return restored
    }

    func commitInventoryImportPlan(
        _ plan: InventoryImportPlan,
        testFailureAfterMutationCount: Int? = nil
    ) throws -> InventoryImportCommitResult {
        guard let homeObject = try fetchHomeObject(id: plan.selectedHomeID) else {
            throw InventoryImportCommitError.selectedHomeNotFound
        }

        guard let selectedHome = makeHome(homeObject), selectedHome.permission.canMutate else {
            throw InventoryImportCommitError.selectedHomeReadOnly
        }
        guard plan.canCommit else {
            throw InventoryImportCommitError.planHasBlockingErrors(plan.blockingErrors)
        }

        var didMutate = false
        var mutationCount = 0

        func recordMutation() throws {
            mutationCount += 1
            if testFailureAfterMutationCount == mutationCount {
                throw InventoryImportCommitError.simulatedFailure
            }
        }

        do {
            var locationsByPathKey = try makeImportLocationObjectIndex(selectedHomeID: plan.selectedHomeID)
            var itemsByTargetKey = try makeImportItemObjectIndex(selectedHomeID: plan.selectedHomeID)
            var createdLocationIDs: [UUID] = []
            var createdItemIDs: [UUID] = []
            var updatedItemIDs: [UUID] = []
            var pendingEmojiItemIDs: [UUID] = []
            let now = Date()

            for plannedLocation in plan.newLocations {
                let pathKey = importLocationPathKey(plannedLocation.path)
                if locationsByPathKey[pathKey] != nil {
                    continue
                }

                let parentLocation: NSManagedObject?
                if let parentPath = plannedLocation.parentPath {
                    guard let resolvedParent = locationsByPathKey[importLocationPathKey(parentPath)] else {
                        throw InventoryImportCommitError.locationResolutionFailed(parentPath)
                    }
                    parentLocation = resolvedParent
                } else {
                    parentLocation = nil
                }

                let parentDepth = parentLocation?.intValue(forKey: "depth") ?? -1
                if parentDepth >= StorageLocation.maxNestingDepth - 1 {
                    throw AppRepositoryError.maximumNestingDepthReached
                }

                guard let store = persistentStoreForLocationGraph(
                    home: homeObject,
                    parentLocation: parentLocation
                ) else {
                    throw InventoryImportCommitError.locationResolutionFailed(plannedLocation.path)
                }

                let locationID = UUID()
                let location = NSEntityDescription.insertNewObject(
                    forEntityName: "CDStorageLocation",
                    into: viewContext
                )
                viewContext.assign(location, to: store)
                location.setValue(locationID, forKey: "id")
                location.setValue(plannedLocation.name, forKey: "name")
                location.setValue(Int16(parentDepth + 1), forKey: "depth")
                location.setValue(now, forKey: "createdAt")
                location.setValue(now, forKey: "modifiedAt")
                location.setValue(homeObject, forKey: "home")
                location.setValue(parentLocation, forKey: "parentLocation")

                didMutate = true
                createdLocationIDs.append(locationID)
                locationsByPathKey[pathKey] = location
                try recordMutation()
            }

            for plannedItem in plan.newItems {
                let targetKey = importItemTargetKey(
                    title: plannedItem.title,
                    locationPath: plannedItem.locationPath
                )
                if itemsByTargetKey[targetKey]?.isEmpty == false {
                    throw InventoryImportCommitError.planBecameStale
                }

                guard let location = try resolveImportLocation(
                    matchedLocationID: plannedItem.matchedLocationID,
                    locationPath: plannedItem.locationPath,
                    selectedHomeID: plan.selectedHomeID,
                    locationsByPathKey: locationsByPathKey
                ) else {
                    throw InventoryImportCommitError.locationResolutionFailed(plannedItem.locationPath)
                }
                guard let store = location.objectID.persistentStore else {
                    throw InventoryImportCommitError.locationResolutionFailed(plannedItem.locationPath)
                }

                let itemID = UUID()
                let selectedEmoji = EmojiPicker.firstEmoji(in: plannedItem.emoji)
                let isPendingAiEmoji = selectedEmoji == nil && FoundationModelEmojiService.isSupported
                let item = NSEntityDescription.insertNewObject(
                    forEntityName: "CDInventoryItem",
                    into: viewContext
                )
                viewContext.assign(item, to: store)
                item.setValue(itemID, forKey: "id")
                item.setValue(plannedItem.title, forKey: "title")
                item.setValue(plannedItem.itemDescription, forKey: "itemDescription")
                item.setValue(nil, forKey: "photoFileName")
                item.setValue(selectedEmoji ?? EmojiPicker.emoji(for: itemID), forKey: "emoji")
                item.setValue(isPendingAiEmoji, forKey: "isPendingAiEmoji")
                item.setValue(now, forKey: "createdAt")
                item.setValue(now, forKey: "modifiedAt")
                item.setValue(Array(Set(plannedItem.tags)).sorted(), forKey: "tags")
                item.setValue(location, forKey: "storageLocation")

                didMutate = true
                createdItemIDs.append(itemID)
                itemsByTargetKey[targetKey, default: []].append(item)
                if isPendingAiEmoji {
                    pendingEmojiItemIDs.append(itemID)
                }
                try recordMutation()
            }

            for plannedUpdate in plan.updatedItems {
                guard let item = try fetchItemObject(id: plannedUpdate.existingItemID),
                      item.uuidValue(forKey: "storageLocation.home.id") == plan.selectedHomeID else {
                    throw InventoryImportCommitError.itemNotFound(plannedUpdate.existingItemID)
                }
                guard let location = item.value(forKey: "storageLocation") as? NSManagedObject else {
                    throw InventoryImportCommitError.itemNotFound(plannedUpdate.existingItemID)
                }

                let targetKey = importItemTargetKey(
                    title: plannedUpdate.proposedTitle,
                    locationPath: plannedUpdate.locationPath
                )
                let currentTargetKey = importItemTargetKey(
                    title: item.stringValue(forKey: "title"),
                    locationPath: importPathComponents(for: location)
                )
                guard currentTargetKey == targetKey else {
                    throw InventoryImportCommitError.planBecameStale
                }
                let matchingItems = itemsByTargetKey[targetKey] ?? []
                guard matchingItems.count == 1,
                      matchingItems.first?.uuidValue(forKey: "id") == plannedUpdate.existingItemID else {
                    throw InventoryImportCommitError.planBecameStale
                }

                let currentDescription = item.value(forKey: "itemDescription") as? String
                let currentTags = (item.value(forKey: "tags") as? [String] ?? []).sorted()
                let currentEmoji = item.value(forKey: "emoji") as? String
                guard currentDescription == plannedUpdate.currentDescription,
                      currentTags == plannedUpdate.currentTags.sorted(),
                      currentEmoji == plannedUpdate.currentEmoji else {
                    throw InventoryImportCommitError.planBecameStale
                }

                item.setValue(plannedUpdate.proposedTitle, forKey: "title")
                item.setValue(plannedUpdate.proposedDescription, forKey: "itemDescription")
                item.setValue(Array(Set(plannedUpdate.proposedTags)).sorted(), forKey: "tags")
                item.setValue(plannedUpdate.proposedEmoji, forKey: "emoji")
                if plannedUpdate.proposedEmoji != currentEmoji {
                    item.setValue(false, forKey: "isPendingAiEmoji")
                }
                item.setValue(Date(), forKey: "modifiedAt")

                didMutate = true
                updatedItemIDs.append(plannedUpdate.existingItemID)
                try recordMutation()
            }

            try saveContext()

            return InventoryImportCommitResult(
                createdLocationIDs: createdLocationIDs,
                createdItemIDs: createdItemIDs,
                updatedItemIDs: updatedItemIDs,
                pendingEmojiItemIDs: pendingEmojiItemIDs
            )
        } catch {
            if didMutate {
                viewContext.rollback()
            }
            throw error
        }
    }

    func shareLookup(for homeID: UUID) -> HomeShareLookup {
        guard let shareService,
              let home = makeHomeReference(id: homeID) else {
            return .notShared
        }
        return shareService.shareLookup(for: home)
    }

    /// Returns the existing share or creates one after preflight validation.
    /// Only owned (private-store) homes can be shared.
    func prepareShare(for homeID: UUID) async throws -> CKShare {
        guard let shareService else {
            throw HomeSharingServiceError.shareCreationFailed
        }
        guard let home = makeHomeReference(id: homeID) else {
            throw AppRepositoryError.homeNotFound
        }
        return try await shareService.prepareShare(for: home)
    }

    func existingShare(for homeID: UUID) -> CKShare? {
        shareLookup(for: homeID).share
    }

    func permission(for homeID: UUID) -> SharePermission {
        guard let shareService,
              let home = makeHomeReference(id: homeID) else {
            return SharePermission(role: .owner)
        }
        return shareService.permission(for: home)
    }

    func participants(for homeID: UUID) -> [CKShare.Participant] {
        guard let shareService,
              let home = makeHomeReference(id: homeID) else {
            return []
        }
        return shareService.participants(for: home)
    }

    func isShared(homeID: UUID) -> Bool {
        guard let shareService,
              let home = makeHomeReference(id: homeID) else {
            return false
        }
        return shareService.isShared(home)
    }

    func leaveSharedHome(id: UUID) async throws {
        guard let shareService,
              let home = makeHomeReference(id: id) else {
            throw HomeSharingServiceError.shareNotFound
        }

        switch shareService.shareLookup(for: home) {
        case .notShared:
            throw HomeSharingServiceError.shareNotFound
        case .lookupFailed:
            throw HomeSharingServiceError.shareLookupFailed
        case .shared:
            break
        }

        guard shareService.permission(for: home).role != .owner else {
            throw HomeSharingServiceError.cannotLeaveOwnedShare
        }

        try await shareService.leaveSharedHome(home)
    }

    /// Deletes an owned shared home by purging its share zone (the share is
    /// removed for everyone), then removes anything the purge left locally.
    /// Returns the deleted items' photo file names.
    func deleteSharedHome(id: UUID) async throws -> [String] {
        guard let shareService,
              let homeObject = try fetchHomeObject(id: id),
              let appHome = makeHome(homeObject),
              appHome.permission.role == .owner else {
            throw AppRepositoryError.homeDeleteNotAllowed
        }

        let photoFileNames = try fetchItems(
            predicate: NSPredicate(format: "storageLocation.home.id == %@", id as CVarArg)
        ).compactMap { $0.value(forKey: "photoFileName") as? String }

        try await shareService.deleteSharedHome(appHome)

        viewContext.refreshAllObjects()
        if try fetchHomeObject(id: id) != nil {
            _ = try deleteHome(id: id)
        }
        return photoFileNames
    }

    /// Purges the zone of a home an older build "left" by hiding it.
    func purgeLegacyLeftSharedHome(id: UUID) async throws {
        guard let service = shareService as? HomeSharingService else { return }
        try await service.purgeSharedStoreZone(forHomeID: id)
    }

    func ownerHomeCount() throws -> Int {
        try fetchCount(
            entityName: "CDHome",
            predicate: nil,
            store: persistenceController.privatePersistentStore()
        )
    }

    func ownerItemCount(for homeID: UUID) throws -> Int {
        try fetchCount(
            entityName: "CDInventoryItem",
            predicate: NSPredicate(format: "storageLocation.home.id == %@", homeID as CVarArg),
            store: persistenceController.privatePersistentStore()
        )
    }
}

private extension CoreDataAppRepository {
    var viewContext: NSManagedObjectContext {
        persistenceController.persistentContainer.viewContext
    }

    func saveContext() throws {
        if viewContext.hasChanges {
            try viewContext.save()
        }
    }

    func fetchHomes() throws -> [NSManagedObject] {
        try fetchObjects(entityName: "CDHome", predicate: nil)
    }

    func fetchHomesByID() throws -> [UUID: NSManagedObject] {
        uniqueObjectsByID(try fetchHomes(), entityName: "CDHome")
    }

    func fetchLocations() throws -> [NSManagedObject] {
        try fetchObjects(entityName: "CDStorageLocation", predicate: nil)
    }

    func fetchLocationsByID() throws -> [UUID: NSManagedObject] {
        uniqueObjectsByID(try fetchLocations(), entityName: "CDStorageLocation")
    }

    /// Indexes objects by their `id`, tolerating the duplicate rows CloudKit can
    /// import (for example the same id in the private and shared stores).
    /// Rows without an id are skipped. Each duplicate is logged once per process.
    func uniqueObjectsByID(
        _ objects: [NSManagedObject],
        entityName: String
    ) -> [UUID: NSManagedObject] {
        var result: [UUID: NSManagedObject] = [:]
        result.reserveCapacity(objects.count)
        for object in objects {
            guard let id = object.uuidValue(forKey: "id") else {
                logMissingID(object, entityName: entityName)
                continue
            }
            guard let existing = result[id] else {
                result[id] = object
                continue
            }
            let survivor = preferredDuplicate(existing, object)
            let loser = survivor === existing ? object : existing
            result[id] = survivor
            logDuplicate(id: id, entityName: entityName, survivor: survivor, loser: loser)
        }
        return result
    }

    /// Prefers the private-store row, then the newest `modifiedAt`, then a
    /// stable object-ID ordering so the choice is deterministic.
    func preferredDuplicate(_ lhs: NSManagedObject, _ rhs: NSManagedObject) -> NSManagedObject {
        let privateStore = persistenceController.privatePersistentStore()
        let lhsIsPrivate = privateStore != nil && lhs.objectID.persistentStore == privateStore
        let rhsIsPrivate = privateStore != nil && rhs.objectID.persistentStore == privateStore
        if lhsIsPrivate != rhsIsPrivate {
            return lhsIsPrivate ? lhs : rhs
        }

        let lhsModified = lhs.dateValue(forKey: "modifiedAt")
        let rhsModified = rhs.dateValue(forKey: "modifiedAt")
        if lhsModified != rhsModified {
            return lhsModified > rhsModified ? lhs : rhs
        }

        return lhs.objectID.uriRepresentation().absoluteString
            <= rhs.objectID.uriRepresentation().absoluteString ? lhs : rhs
    }

    func storeLabel(for object: NSManagedObject) -> String {
        guard let store = object.objectID.persistentStore else { return "none" }
        if store == persistenceController.privatePersistentStore() { return "private" }
        if store == persistenceController.sharedPersistentStore() { return "shared" }
        return store.identifier ?? "unknown"
    }

    func logDuplicate(
        id: UUID,
        entityName: String,
        survivor: NSManagedObject,
        loser: NSManagedObject
    ) {
        let key = "\(entityName)|\(survivor.objectID.uriRepresentation())|\(loser.objectID.uriRepresentation())"
        guard RepositoryIntegrityLog.shouldLog(key) else { return }
        DebugLogger.warning(
            "Duplicate \(entityName) id \(id): keeping \(survivor.objectID.uriRepresentation()) "
                + "(\(storeLabel(for: survivor))), ignoring \(loser.objectID.uriRepresentation()) "
                + "(\(storeLabel(for: loser)))"
        )
    }

    func logMissingID(_ object: NSManagedObject, entityName: String) {
        let key = "nil-id|\(entityName)|\(object.objectID.uriRepresentation())"
        guard RepositoryIntegrityLog.shouldLog(key) else { return }
        DebugLogger.warning(
            "Skipping \(entityName) without an id: \(object.objectID.uriRepresentation()) "
                + "(\(storeLabel(for: object)))"
        )
    }

    func fetchItems() throws -> [NSManagedObject] {
        try fetchObjects(entityName: "CDInventoryItem", predicate: nil)
    }

    func fetchItems(predicate: NSPredicate) throws -> [NSManagedObject] {
        try fetchObjects(entityName: "CDInventoryItem", predicate: predicate)
    }

    func makeImportLocationObjectIndex(selectedHomeID: UUID) throws -> [String: NSManagedObject] {
        try fetchLocations().reduce(into: [:]) { result, location in
            guard location.uuidValue(forKey: "home.id") == selectedHomeID else { return }
            let key = importLocationPathKey(importPathComponents(for: location))
            result[key] = location
        }
    }

    func makeImportItemObjectIndex(selectedHomeID: UUID) throws -> [String: [NSManagedObject]] {
        try fetchItems().reduce(into: [:]) { result, item in
            guard let location = item.value(forKey: "storageLocation") as? NSManagedObject,
                  location.uuidValue(forKey: "home.id") == selectedHomeID else {
                return
            }

            let key = importItemTargetKey(
                title: item.stringValue(forKey: "title"),
                locationPath: importPathComponents(for: location)
            )
            result[key, default: []].append(item)
        }
    }

    func resolveImportLocation(
        matchedLocationID: UUID?,
        locationPath: [String],
        selectedHomeID: UUID,
        locationsByPathKey: [String: NSManagedObject]
    ) throws -> NSManagedObject? {
        if let location = locationsByPathKey[importLocationPathKey(locationPath)] {
            return location
        }

        guard let matchedLocationID else {
            return nil
        }
        guard let location = try fetchLocationObject(id: matchedLocationID),
              location.uuidValue(forKey: "home.id") == selectedHomeID else {
            return nil
        }
        return location
    }

    func fetchHomeObject(id: UUID) throws -> NSManagedObject? {
        try fetchPreferredObject(entityName: "CDHome", id: id)
    }

    func fetchLocationObject(id: UUID) throws -> NSManagedObject? {
        try fetchPreferredObject(entityName: "CDStorageLocation", id: id)
    }

    /// Fetches by id and resolves duplicates the same way the list indexes do.
    func fetchPreferredObject(entityName: String, id: UUID) throws -> NSManagedObject? {
        try fetchObjects(
            entityName: entityName,
            predicate: NSPredicate(format: "id == %@", id as CVarArg)
        ).reduce(nil) { current, object in
            current.map { preferredDuplicate($0, object) } ?? object
        }
    }

    func fetchRequiredLocationObject(id: UUID) throws -> NSManagedObject {
        guard let location = try fetchLocationObject(id: id) else {
            throw AppRepositoryError.locationNotFound
        }
        return location
    }

    func fetchItemObject(id: UUID) throws -> NSManagedObject? {
        try fetchObjects(
            entityName: "CDInventoryItem",
            predicate: NSPredicate(format: "id == %@", id as CVarArg),
            fetchLimit: 1
        ).first
    }

    func fetchObjects(
        entityName: String,
        predicate: NSPredicate?,
        fetchLimit: Int = 0
    ) throws -> [NSManagedObject] {
        let request = NSFetchRequest<NSManagedObject>(entityName: entityName)
        request.predicate = predicate
        request.fetchLimit = fetchLimit
        return try viewContext.fetch(request)
    }

    func fetchCount(
        entityName: String,
        predicate: NSPredicate?,
        store: NSPersistentStore? = nil
    ) throws -> Int {
        let request = NSFetchRequest<NSFetchRequestResult>(entityName: entityName)
        request.predicate = predicate
        request.resultType = .countResultType
        if let store {
            request.affectedStores = [store]
        }
        return try viewContext.count(for: request)
    }

    func locationNameExists(_ name: String, homeID: UUID, parentLocationID: UUID?) throws -> Bool {
        let predicate: NSPredicate
        if let parentLocationID {
            predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                NSPredicate(format: "home.id == %@", homeID as CVarArg),
                NSPredicate(format: "parentLocation.id == %@", parentLocationID as CVarArg),
                NSPredicate(format: "name =[c] %@", name)
            ])
        } else {
            predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                NSPredicate(format: "home.id == %@", homeID as CVarArg),
                NSPredicate(format: "parentLocation == nil"),
                NSPredicate(format: "name =[c] %@", name)
            ])
        }

        return try fetchCount(entityName: "CDStorageLocation", predicate: predicate) > 0
    }

    func persistentStoreForLocationGraph(
        home: NSManagedObject,
        parentLocation: NSManagedObject?
    ) -> NSPersistentStore? {
        if let parentStore = parentLocation?.objectID.persistentStore {
            return parentStore
        }
        if let homeStore = home.objectID.persistentStore {
            return homeStore
        }
        return persistenceController.privatePersistentStore()
    }

    func canMoveItem(_ item: NSManagedObject, to location: NSManagedObject) -> Bool {
        guard let currentLocation = item.value(forKey: "storageLocation") as? NSManagedObject,
              let currentStore = currentLocation.objectID.persistentStore,
              let targetStore = location.objectID.persistentStore,
              currentStore == targetStore else {
            return false
        }

        let currentHomeID = currentLocation.uuidValue(forKey: "home.id")
        let targetHomeID = location.uuidValue(forKey: "home.id")
        return currentHomeID == targetHomeID
    }

    func makeHome(_ homeObject: NSManagedObject) -> AppHome? {
        makeHomes([homeObject]).first
    }

    /// Maps homes with one batched share lookup instead of several per home.
    func makeHomes(_ homeObjects: [NSManagedObject]) -> [AppHome] {
        let requests = homeObjects.compactMap { object -> HomeShareLookupRequest? in
            guard let home = makeHomeReference(object) else {
                logMissingID(object, entityName: "CDHome")
                return nil
            }
            return HomeShareLookupRequest(home: home, objectID: object.objectID)
        }
        let snapshots = shareService?.sharingSnapshots(for: requests) ?? [:]

        return requests.map { request in
            let baseHome = request.home
            let snapshot = snapshots[baseHome.id] ?? .unshared
            return AppHome(
                id: baseHome.id,
                name: baseHome.name,
                createdAt: baseHome.createdAt,
                modifiedAt: baseHome.modifiedAt,
                isShared: snapshot.isShared,
                isOwnedByCurrentUser: snapshot.permission.role == .owner,
                permission: snapshot.permission,
                participantSummary: participantSummary(for: snapshot.participants)
            )
        }
    }

    /// Parent location id to child ids, sorted by child name, built in one pass.
    func makeChildIDsByParentID(_ locations: [NSManagedObject]) -> [UUID: [UUID]] {
        var children: [UUID: [(id: UUID, name: String)]] = [:]
        for location in locations {
            guard let id = location.uuidValue(forKey: "id"),
                  let parent = location.value(forKey: "parentLocation") as? NSManagedObject,
                  let parentID = parent.uuidValue(forKey: "id") else {
                continue
            }
            children[parentID, default: []].append((id, location.stringValue(forKey: "name")))
        }
        return children.mapValues { entries in
            entries
                .sorted { lhs, rhs in
                    let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                    if order == .orderedSame {
                        return lhs.id.uuidString < rhs.id.uuidString
                    }
                    return order == .orderedAscending
                }
                .map(\.id)
        }
    }

    func makeLocation(
        _ locationObject: NSManagedObject,
        homesByID: [UUID: NSManagedObject],
        childIDsByParentID: [UUID: [UUID]]
    ) -> AppStorageLocation? {
        guard let id = locationObject.value(forKey: "id") as? UUID,
              let homeObject = locationObject.value(forKey: "home") as? NSManagedObject,
              let homeID = homeObject.value(forKey: "id") as? UUID,
              let persistedHome = homesByID[homeID] else {
            return nil
        }

        let itemCount = (locationObject.value(forKey: "items") as? Set<NSManagedObject>)?.count ?? 0
        let parentLocationID = (locationObject.value(forKey: "parentLocation") as? NSManagedObject)?
            .value(forKey: "id") as? UUID

        return AppStorageLocation(
            id: id,
            name: locationObject.stringValue(forKey: "name"),
            createdAt: locationObject.dateValue(forKey: "createdAt"),
            modifiedAt: locationObject.dateValue(forKey: "modifiedAt"),
            depth: locationObject.intValue(forKey: "depth"),
            homeID: homeID,
            homeName: persistedHome.stringValue(forKey: "name"),
            parentLocationID: parentLocationID,
            fullPath: fullPath(for: locationObject),
            childLocationIDs: childIDsByParentID[id] ?? [],
            itemCount: itemCount
        )
    }

    func makeItem(
        _ itemObject: NSManagedObject,
        homesByID: [UUID: NSManagedObject],
        locationsByID: [UUID: NSManagedObject]
    ) -> AppInventoryItem? {
        guard let id = itemObject.value(forKey: "id") as? UUID else {
            return nil
        }

        let locationObject = itemObject.value(forKey: "storageLocation") as? NSManagedObject
        let locationID = locationObject?.value(forKey: "id") as? UUID
        let homeObject = locationObject?.value(forKey: "home") as? NSManagedObject
        let homeID = homeObject?.value(forKey: "id") as? UUID

        let resolvedLocation = locationID.flatMap { locationsByID[$0] }
        let resolvedHome = homeID.flatMap { homesByID[$0] }

        let tags = (itemObject.value(forKey: "tags") as? [String] ?? []).sorted()
        return AppInventoryItem(
            id: id,
            title: itemObject.stringValue(forKey: "title"),
            itemDescription: itemObject.value(forKey: "itemDescription") as? String,
            photoFileName: itemObject.value(forKey: "photoFileName") as? String,
            emoji: itemObject.value(forKey: "emoji") as? String,
            isPendingAiEmoji: itemObject.boolValue(forKey: "isPendingAiEmoji"),
            createdAt: itemObject.dateValue(forKey: "createdAt"),
            modifiedAt: itemObject.dateValue(forKey: "modifiedAt"),
            tags: tags,
            homeID: homeID,
            homeName: resolvedHome?.stringValue(forKey: "name"),
            storageLocationID: locationID,
            storageLocationName: resolvedLocation?.stringValue(forKey: "name"),
            storageLocationPath: resolvedLocation.map(fullPath(for:))
        )
    }

    func fullPath(for locationObject: NSManagedObject) -> String {
        var names: [String] = []
        var visitedObjectIDs = Set<NSManagedObjectID>()
        var current: NSManagedObject? = locationObject
        while let currentObject = current {
            guard visitedObjectIDs.insert(currentObject.objectID).inserted else {
                let key = "cycle|\(locationObject.objectID.uriRepresentation())"
                if RepositoryIntegrityLog.shouldLog(key) {
                    DebugLogger.warning(
                        "Location parent cycle detected at \(currentObject.objectID.uriRepresentation())"
                    )
                }
                break
            }
            names.insert(currentObject.stringValue(forKey: "name"), at: 0)
            current = currentObject.value(forKey: "parentLocation") as? NSManagedObject
        }
        return names.joined(separator: " > ")
    }

    func importPathComponents(for locationObject: NSManagedObject) -> [String] {
        var components: [String] = []
        var currentLocation: NSManagedObject? = locationObject
        var visitedObjectIDs = Set<NSManagedObjectID>()

        while let location = currentLocation,
              !visitedObjectIDs.contains(location.objectID) {
            visitedObjectIDs.insert(location.objectID)
            let name = importCleanDisplayString(location.stringValue(forKey: "name"))
            if !name.isEmpty {
                components.insert(name, at: 0)
            }
            currentLocation = location.value(forKey: "parentLocation") as? NSManagedObject
        }

        return components
    }

    func importLocationPathKey(_ path: [String]) -> String {
        path
            .map(importNormalizedKeyComponent)
            .map { "\($0.count):\($0)" }
            .joined(separator: "|")
    }

    func importItemTargetKey(title: String, locationPath: [String]) -> String {
        let normalizedTitle = importNormalizedKeyComponent(title)
        return "\(normalizedTitle.count):\(normalizedTitle)|\(importLocationPathKey(locationPath))"
    }

    func importNormalizedKeyComponent(_ value: String) -> String {
        importCleanDisplayString(value).lowercased()
    }

    func importCleanDisplayString(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    func participantSummary(for participants: [CKShare.Participant]) -> String? {
        guard participants.isEmpty == false else { return nil }

        let formatter = PersonNameComponentsFormatter()
        formatter.style = .default
        let names = participants
            .compactMap { $0.userIdentity.nameComponents }
            .map(formatter.string(from:))
            .filter { $0.isEmpty == false }

        if names.isEmpty {
            return "Shared with \(participants.count) people"
        }

        if names.count <= 2 {
            return "Shared with " + names.joined(separator: ", ")
        }

        return "Shared with \(names.prefix(2).joined(separator: ", ")) +\(names.count - 2)"
    }

    func makeHomeReference(id: UUID) -> AppHome? {
        guard let homeObject = try? fetchHomeObject(id: id) else {
            return nil
        }
        return makeHomeReference(homeObject)
    }

    /// Returns nil for rows without an id rather than inventing one, which
    /// would give the home a different identity on every refresh.
    func makeHomeReference(_ homeObject: NSManagedObject) -> AppHome? {
        guard let id = homeObject.uuidValue(forKey: "id") else { return nil }
        return AppHome(
            id: id,
            name: homeObject.stringValue(forKey: "name"),
            createdAt: homeObject.dateValue(forKey: "createdAt"),
            modifiedAt: homeObject.dateValue(forKey: "modifiedAt"),
            isShared: false,
            isOwnedByCurrentUser: true,
            permission: SharePermission(role: .owner),
            participantSummary: nil
        )
    }
}

/// Remembers which data-integrity warnings were already logged so a refresh
/// loop does not repeat them.
@MainActor
enum RepositoryIntegrityLog {
    private static var loggedKeys = Set<String>()

    static func shouldLog(_ key: String) -> Bool {
        loggedKeys.insert(key).inserted
    }
}

private extension NSManagedObject {
    func stringValue(forKey key: String) -> String {
        value(forKey: key) as? String ?? ""
    }

    func dateValue(forKey key: String) -> Date {
        value(forKey: key) as? Date ?? .distantPast
    }

    func intValue(forKey key: String) -> Int {
        if let number = value(forKey: key) as? NSNumber {
            return number.intValue
        }
        return 0
    }

    func boolValue(forKey key: String) -> Bool {
        if let value = value(forKey: key) as? Bool {
            return value
        }
        if let number = value(forKey: key) as? NSNumber {
            return number.boolValue
        }
        return false
    }

    func uuidValue(forKey key: String) -> UUID? {
        value(forKeyPath: key) as? UUID
    }
}

// MARK: - Rename and reorganize

extension CoreDataAppRepository {
    static let maximumLocationNameLength = 100
    static let maximumHomeNameLength = 50

    func renameHome(id: UUID, to name: String) throws -> AppHome {
        guard let home = try fetchHomeObject(id: id) else {
            throw AppRepositoryError.homeNotFound
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedName.isEmpty == false,
              trimmedName.count <= Self.maximumHomeNameLength else {
            throw AppRepositoryError.invalidName
        }

        guard let appHome = makeHome(home) else {
            throw AppRepositoryError.homeNotFound
        }
        // Only owners rename homes; the name is shared with every participant.
        guard appHome.permission.role == .owner else {
            throw AppRepositoryError.readOnlyHome
        }
        guard home.stringValue(forKey: "name") != trimmedName else {
            return appHome
        }

        home.setValue(trimmedName, forKey: "name")
        home.setValue(Date(), forKey: "modifiedAt")
        try saveOrRollback()

        guard let renamed = try self.home(id: id) else {
            throw AppRepositoryError.homeNotFound
        }
        return renamed
    }

    /// Best-effort: keeps the CKShare title (shown in invitations) in step with an owned home's name.
    func updateShareTitleIfNeeded(homeID: UUID) async {
        guard let homeObject = try? fetchHomeObject(id: homeID),
              let home = makeHome(homeObject) else { return }
        guard home.isShared,
              home.permission.role == .owner,
              home.name.isEmpty == false,
              let share = existingShare(for: homeID),
              (share[CKShare.SystemFieldKey.title] as? String) != home.name,
              let privateStore = persistenceController.privatePersistentStore() else {
            return
        }

        share[CKShare.SystemFieldKey.title] = home.name as CKRecordValue
        do {
            _ = try await persistenceController.persistentContainer.persistUpdatedShare(share, in: privateStore)
        } catch {
            DebugLogger.error("Updating share title failed for home \(homeID): \(error)")
        }
    }

    func renameLocation(id: UUID, to name: String) throws -> AppStorageLocation {
        guard let location = try fetchLocationObject(id: id) else {
            throw AppRepositoryError.locationNotFound
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedName.isEmpty == false,
              trimmedName.count <= Self.maximumLocationNameLength else {
            throw AppRepositoryError.invalidName
        }
        try requireMutableHome(for: location)

        if location.stringValue(forKey: "name") != trimmedName {
            guard let homeID = location.uuidValue(forKey: "home.id") else {
                throw AppRepositoryError.homeNotFound
            }
            let parentID = location.uuidValue(forKey: "parentLocation.id")
            if try locationNameExists(
                trimmedName,
                homeID: homeID,
                parentLocationID: parentID,
                excludingLocationID: id
            ) {
                throw AppRepositoryError.duplicateLocationName
            }

            location.setValue(trimmedName, forKey: "name")
            location.setValue(Date(), forKey: "modifiedAt")
            try saveOrRollback()
        }

        guard let renamed = try self.location(id: id) else {
            throw AppRepositoryError.locationNotFound
        }
        return renamed
    }

    func moveLocation(id: UUID, toParent parentID: UUID?) throws -> AppStorageLocation {
        guard let location = try fetchLocationObject(id: id) else {
            throw AppRepositoryError.locationNotFound
        }
        try requireMutableHome(for: location)

        let target = try parentID.map(fetchRequiredLocationObject)
        try validateLocationMove(location, to: target)

        let currentParentID = location.uuidValue(forKey: "parentLocation.id")
        if currentParentID != parentID {
            guard let homeID = location.uuidValue(forKey: "home.id") else {
                throw AppRepositoryError.homeNotFound
            }
            if try locationNameExists(
                location.stringValue(forKey: "name"),
                homeID: homeID,
                parentLocationID: parentID,
                excludingLocationID: id
            ) {
                throw AppRepositoryError.duplicateLocationName
            }

            let newDepth = (target?.intValue(forKey: "depth") ?? -1) + 1
            location.setValue(target, forKey: "parentLocation")
            location.setValue(Date(), forKey: "modifiedAt")
            for (descendant, relativeLevel) in subtreeWithRelativeLevels(of: location) {
                descendant.setValue(Int16(newDepth + relativeLevel), forKey: "depth")
            }
            try saveOrRollback()
        }

        guard let moved = try self.location(id: id) else {
            throw AppRepositoryError.locationNotFound
        }
        return moved
    }

    /// Non-throwing pre-check for drag-and-drop highlighting and pickers. Mirrors `moveLocation`'s rules.
    func canMoveLocation(id: UUID, toParent parentID: UUID?) -> Bool {
        guard let location = try? fetchLocationObject(id: id) else { return false }
        guard (try? requireMutableHome(for: location)) != nil else { return false }
        let target: NSManagedObject?
        if let parentID {
            guard let resolved = try? fetchLocationObject(id: parentID) else { return false }
            target = resolved
        } else {
            target = nil
        }
        guard (try? validateLocationMove(location, to: target)) != nil else { return false }
        guard location.uuidValue(forKey: "parentLocation.id") != parentID else { return true }
        guard let homeID = location.uuidValue(forKey: "home.id") else { return false }
        let duplicate = (try? locationNameExists(
            location.stringValue(forKey: "name"),
            homeID: homeID,
            parentLocationID: parentID,
            excludingLocationID: id
        )) ?? true
        return duplicate == false
    }

    func moveItems(ids: [UUID], to locationID: UUID) throws -> [AppInventoryItem] {
        guard let location = try fetchLocationObject(id: locationID) else {
            throw AppRepositoryError.locationNotFound
        }
        try requireMutableHome(for: location)

        var itemObjects: [NSManagedObject] = []
        for id in ids {
            guard let item = try fetchItemObject(id: id) else {
                throw AppRepositoryError.itemNotFound
            }
            guard canMoveItem(item, to: location) else {
                throw AppRepositoryError.invalidMoveTarget
            }
            itemObjects.append(item)
        }

        let now = Date()
        for item in itemObjects where (item.value(forKey: "storageLocation") as? NSManagedObject) != location {
            item.setValue(location, forKey: "storageLocation")
            item.setValue(now, forKey: "modifiedAt")
        }
        try saveOrRollback()

        let homesByID = try fetchHomesByID()
        let locationsByID = try fetchLocationsByID()
        return itemObjects.compactMap { makeItem($0, homesByID: homesByID, locationsByID: locationsByID) }
    }
}

private extension CoreDataAppRepository {
    func saveOrRollback() throws {
        do {
            try saveContext()
        } catch {
            viewContext.rollback()
            throw error
        }
    }

    func requireMutableHome(for location: NSManagedObject) throws {
        guard let home = location.value(forKey: "home") as? NSManagedObject else {
            throw AppRepositoryError.homeNotFound
        }
        guard makeHome(home)?.permission.canMutate == true else {
            throw AppRepositoryError.readOnlyHome
        }
    }

    /// Same home, same store, no cycles, and the moved subtree must fit under the nesting limit.
    func validateLocationMove(_ location: NSManagedObject, to target: NSManagedObject?) throws {
        if let target {
            guard let locationStore = location.objectID.persistentStore,
                  let targetStore = target.objectID.persistentStore,
                  locationStore == targetStore,
                  let homeID = location.uuidValue(forKey: "home.id"),
                  homeID == target.uuidValue(forKey: "home.id") else {
                throw AppRepositoryError.invalidMoveTarget
            }

            var visited = Set<NSManagedObjectID>()
            var current: NSManagedObject? = target
            while let ancestor = current, visited.insert(ancestor.objectID).inserted {
                if ancestor.objectID == location.objectID {
                    throw AppRepositoryError.invalidMoveTarget
                }
                current = ancestor.value(forKey: "parentLocation") as? NSManagedObject
            }
        }

        let newDepth = (target?.intValue(forKey: "depth") ?? -1) + 1
        let subtreeHeight = subtreeWithRelativeLevels(of: location).map(\.1).max() ?? 0
        if newDepth + subtreeHeight > StorageLocation.maxNestingDepth - 1 {
            throw AppRepositoryError.maximumNestingDepthReached
        }
    }

    /// The location and every descendant, paired with its level below the location (the location is 0).
    func subtreeWithRelativeLevels(of location: NSManagedObject) -> [(NSManagedObject, Int)] {
        var result: [(NSManagedObject, Int)] = []
        var visited = Set<NSManagedObjectID>()
        var queue: [(NSManagedObject, Int)] = [(location, 0)]
        while queue.isEmpty == false {
            let (node, level) = queue.removeFirst()
            guard visited.insert(node.objectID).inserted else { continue }
            result.append((node, level))
            let children = node.value(forKey: "childLocations") as? Set<NSManagedObject> ?? []
            queue.append(contentsOf: children.map { ($0, level + 1) })
        }
        return result
    }

    func locationNameExists(
        _ name: String,
        homeID: UUID,
        parentLocationID: UUID?,
        excludingLocationID: UUID
    ) throws -> Bool {
        var subpredicates = [
            NSPredicate(format: "home.id == %@", homeID as CVarArg),
            NSPredicate(format: "name =[c] %@", name),
            NSPredicate(format: "id != %@", excludingLocationID as CVarArg)
        ]
        if let parentLocationID {
            subpredicates.append(NSPredicate(format: "parentLocation.id == %@", parentLocationID as CVarArg))
        } else {
            subpredicates.append(NSPredicate(format: "parentLocation == nil"))
        }
        return try fetchCount(
            entityName: "CDStorageLocation",
            predicate: NSCompoundPredicate(andPredicateWithSubpredicates: subpredicates)
        ) > 0
    }
}
