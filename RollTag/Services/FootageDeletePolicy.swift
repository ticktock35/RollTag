import Foundation

/// 媒體格裡「刪除」的規則：只刪 RollTag 資料庫裡「找不到」的紀錄，永遠不碰磁碟上的檔案。
/// 檔案還在的素材沒有刪除動作，混在選取裡也直接略過。
enum MissingDeletePolicy {
    /// 右鍵點的那支在選取裡，就看整個選取；不在選取裡，只看那一支。和「AI 打標選取」同一條規則。
    static func candidateIDs(clicked: UUID, selectedIDs: Set<UUID>) -> Set<UUID> {
        selectedIDs.contains(clicked) ? selectedIDs : [clicked]
    }

    /// 只留下狀態是「找不到」的。`status` 回傳 nil 表示這筆已經不在，也略過。
    static func missingIDs(in ids: Set<UUID>, status: (UUID) -> FootageStatus?) -> Set<UUID> {
        ids.filter { status($0) == .missing }
    }

    /// 右鍵選單實際要刪的紀錄。
    static func targetIDs(
        clicked: UUID,
        selectedIDs: Set<UUID>,
        status: (UUID) -> FootageStatus?
    ) -> Set<UUID> {
        missingIDs(in: candidateIDs(clicked: clicked, selectedIDs: selectedIDs), status: status)
    }

    /// 一筆直接刪；兩筆以上先問。
    static func needsConfirmation(count: Int) -> Bool {
        count > 1
    }

    /// 依倉庫有沒有接上分開：接上的才刪，沒接上的略過（紀錄寫在倉庫裡，碰不到）。
    static func split(_ ids: Set<UUID>, isOnline: (UUID) -> Bool) -> MissingDeleteSplit {
        var result = MissingDeleteSplit(deletable: [], offline: [])
        for id in ids {
            if isOnline(id) {
                result.deletable.insert(id)
            } else {
                result.offline.insert(id)
            }
        }
        return result
    }

    /// 刪完後焦點移到哪一支：依畫面順序，從原本焦點（或第一筆被刪的）往後找第一支還在、可選的；
    /// 後面沒有就往前找。`order` 要用刪之前的畫面順序。
    static func nextFocus(
        order: [UUID],
        removed: Set<UUID>,
        anchor: UUID?,
        eligible: (UUID) -> Bool = { _ in true }
    ) -> UUID? {
        let start = anchor.flatMap { order.firstIndex(of: $0) }
            ?? order.firstIndex(where: { removed.contains($0) })
        guard let start else { return nil }
        let usable = { (id: UUID) in !removed.contains(id) && eligible(id) }
        if let next = order[start...].first(where: usable) {
            return next
        }
        return order[..<start].last(where: usable)
    }
}

struct MissingDeleteSplit: Equatable {
    /// 倉庫接上的：可以刪。
    var deletable: Set<UUID>
    /// 倉庫沒接上的：這次略過。
    var offline: Set<UUID>
}
