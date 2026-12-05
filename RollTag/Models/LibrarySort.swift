import Foundation

enum LibrarySort: String, CaseIterable, Identifiable, Sendable {
    case relevance
    case filename
    case capturedAt
    case modified
    case duration
    case size
    case kind

    var id: String { rawValue }

    var localizationKey: String { "sort.\(rawValue)" }

    var defaultAscending: Bool {
        switch self {
        case .filename, .kind, .capturedAt:
            return true
        case .relevance, .modified, .duration, .size:
            return false
        }
    }
}
