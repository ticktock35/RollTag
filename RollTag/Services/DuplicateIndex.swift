import Foundation

struct ResolvedDuplicateGroup: Identifiable, Hashable {
    var warehouseID: UUID
    var group: DuplicateGroup
    var members: [Footage]

    var id: UUID { group.id }
}

enum DuplicateIndex {
    /// Groups already stored from `content_hash`. Folder scope only keeps groups that touch those paths.
    /// Only warehouses that are connected count (`isOnline`: folder there, not ejected or being ejected in
    /// RollTag), the same notion the sidebar uses to dim a warehouse. Offline groups cannot show thumbnails or be
    /// resolved, so they are left out, not resolved; they come back when the warehouse reconnects.
    static func resolve(warehouses: [WarehouseRuntime], scopes: Set<FolderRef>) -> [ResolvedDuplicateGroup] {
        warehouses.filter(\.isOnline).flatMap { warehouse in
            warehouse.groups.compactMap { group -> ResolvedDuplicateGroup? in
                guard group.resolution == .unresolved, group.memberIDs.count > 1 else { return nil }
                let members = group.memberIDs.compactMap { warehouse.footageByID[$0] }
                    .filter { $0.status == .available }
                    .sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
                guard members.count > 1 else { return nil }
                if !scopes.isEmpty {
                    let hits = members.contains { FootageFilter.matchesScopes(footage: $0, scopes: scopes) }
                    guard hits else { return nil }
                }
                return ResolvedDuplicateGroup(warehouseID: warehouse.id, group: group, members: members)
            }
        }
    }

    /// The group id still listed, or nil once it left the list (warehouse went offline, resolved, out of scope,
    /// or regrouped by a rescan). Selection, the keeper and the pending delete must not point at a vanished group.
    static func listed(_ groupID: UUID?, in groups: [ResolvedDuplicateGroup]) -> UUID? {
        guard let groupID, groups.contains(where: { $0.id == groupID }) else { return nil }
        return groupID
    }

    /// A pending trash confirmation brought up to date with the list: same group with its current members, or nil
    /// when the group or the keeper is gone.
    static func refreshed(_ pending: DuplicateKeepRequest, in groups: [ResolvedDuplicateGroup]) -> DuplicateKeepRequest? {
        guard let item = groups.first(where: { $0.id == pending.group.id }),
              item.warehouseID == pending.warehouseID,
              item.members.contains(where: { $0.id == pending.keeperID })
        else { return nil }
        var next = pending
        next.group = item.group
        next.otherCount = item.members.count - 1
        return next
    }
}
