import AppKit
import Foundation

enum ShortcutKeyWindow: Equatable, Sendable {
    case library
    case playerStage
    case settings
    case trim
    case sheet
    case other
}

enum ItineraryPlayerPlacement {
    /// 單螢幕時行程佔掉播放區，所以卸掉播放。雙螢幕時另一台仍有播放區，媒體要留著。
    static func playerShowsMap(isItinerary: Bool, isDualScreen: Bool) -> Bool {
        isItinerary && !isDualScreen
    }

    /// 雙螢幕看行程才對調。預設地圖在清單那一台，⌘T 後改到主要顯示器。
    /// 全螢幕時不對調，不然播放換到另一個視窗，全螢幕會被拆在兩邊。
    static func canSwapPanes(isItinerary: Bool, isDualScreen: Bool, isFullscreen: Bool) -> Bool {
        isItinerary && isDualScreen && !isFullscreen
    }

    static func libraryShowsMap(isItinerary: Bool, isDualScreen: Bool, mapOnPrimary: Bool) -> Bool {
        isItinerary && isDualScreen && !mapOnPrimary
    }

    static func primaryShowsMap(isItinerary: Bool, isDualScreen: Bool, mapOnPrimary: Bool) -> Bool {
        guard isItinerary else { return false }
        if !isDualScreen { return true }
        return mapOnPrimary
    }

    /// 全螢幕要先把放播放的那個視窗叫到前面。雙螢幕看行程按過 ⌘T，播放在媒體庫那一台。
    /// 單螢幕不用換視窗，回 nil。
    static func fullscreenWindow(isItinerary: Bool, isDualScreen: Bool, mapOnPrimary: Bool) -> ShortcutKeyWindow? {
        guard isDualScreen else { return nil }
        if isItinerary && mapOnPrimary { return .library }
        return .playerStage
    }
}

enum ShortcutKeyPolicy {
    /// 媒體清單快捷鍵：單螢幕在媒體庫視窗；雙螢幕時播放視窗在最前也算。
    static func allowsLibraryCommands(window: ShortcutKeyWindow, isDualScreen: Bool) -> Bool {
        switch window {
        case .library:
            return true
        case .playerStage:
            return isDualScreen
        case .settings, .trim, .sheet, .other:
            return false
        }
    }

    static func allowsSelectAll(window: ShortcutKeyWindow, isDualScreen: Bool) -> Bool {
        allowsLibraryCommands(window: window, isDualScreen: isDualScreen)
    }

    static func allowsGridMove(
        window: ShortcutKeyWindow,
        isDualScreen: Bool,
        sidebarFocused: Bool,
        libraryGridFocused: Bool,
        isFullscreen: Bool,
        duplicatesActive: Bool,
        isDuplicatesCollection: Bool
    ) -> Bool {
        guard !duplicatesActive, !isFullscreen, !isDuplicatesCollection else { return false }
        guard allowsLibraryCommands(window: window, isDualScreen: isDualScreen) else { return false }
        if window == .library, sidebarFocused, !libraryGridFocused {
            return false
        }
        return true
    }

    static func allowsStepMedia(window: ShortcutKeyWindow, isFullscreen: Bool) -> Bool {
        guard !isFullscreen else { return false }
        switch window {
        case .library, .playerStage:
            return true
        default:
            return false
        }
    }

    /// 側欄選著行程時，⌫ 或 ⌘⌫ 刪除（會先問）。焦點在文字欄位時交給文字欄位，其他修飾鍵不算。
    static func allowsSidebarItineraryDelete(
        window: ShortcutKeyWindow,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        sidebarFocused: Bool,
        isEditingText: Bool,
        itinerarySelected: Bool
    ) -> Bool {
        guard keyCode == ShortcutKeys.delete, window == .library, sidebarFocused, !isEditingText, itinerarySelected else {
            return false
        }
        let significant = modifiers.intersection([.command, .shift, .option, .control])
        return significant.isEmpty || significant == .command
    }

    static func allowsPlayback(window: ShortcutKeyWindow) -> Bool {
        switch window {
        case .library, .playerStage:
            return true
        default:
            return false
        }
    }
}
