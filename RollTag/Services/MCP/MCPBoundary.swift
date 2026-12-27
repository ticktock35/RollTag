import Foundation

/// Keeps an allowed warehouse from answering for folders that are not its to share. Warehouses can be nested on
/// disk (…/A allowed, …/A/Private not), and the outer warehouse's scan indexes the inner one's files.
///
/// A file of warehouse W is hidden when, after resolving symlinks,
/// - it is not inside W's root at all (a symlink leading out), or
/// - it is inside the root of a warehouse that is not visible, and that root is W's root or lies inside it
///   (an outer warehouse being off does not hide a nested one the user allowed), or
/// - a folder between W's root and the file has its own `.rolltag` and is not itself a visible warehouse:
///   a warehouse that was removed from RollTag, or one from another Mac. Removing it from the list must not share it.
/// Paths are compared component by component and case-insensitively, which can only hide more.
struct MCPBoundary {
    private let visibleRoots: Set<[String]>
    private let hiddenRoots: [[String]]

    init(visibleRootPaths: [String], hiddenRootPaths: [String]) {
        visibleRoots = Set(visibleRootPaths.map(Self.resolvedComponents))
        hiddenRoots = hiddenRootPaths.map(Self.resolvedComponents)
    }

    /// The warehouse with only the footage it may answer for, or nil when its root itself is off limits.
    func filtered(_ warehouse: WarehouseRuntime) -> WarehouseRuntime? {
        let rootPath = warehouse.preference.path
        let root = Self.resolvedComponents(rootPath)
        guard !hiddenRoots.contains(root) else { return nil }
        let inner = hiddenRoots.filter { Self.contains($0, root) }
        var directories: [String: (resolved: [String], allowed: Bool)] = [:]
        var markers: [String: Bool] = [:]

        func allowed(_ resolved: [String]) -> Bool {
            Self.contains(resolved, root) && !inner.contains { Self.contains(resolved, $0) }
        }
        func hasForeignMarker(_ relativeDirectory: String) -> Bool {
            var path = rootPath
            for component in relativeDirectory.split(separator: "/") {
                path += "/" + component
                let foreign: Bool
                if let known = markers[path] {
                    foreign = known
                } else {
                    var info = stat()
                    foreign = lstat(path + "/" + MediaConstants.rolltagDirectory, &info) == 0
                        && !visibleRoots.contains(Self.resolvedComponents(path))
                    markers[path] = foreign
                }
                if foreign { return true }
            }
            return false
        }

        let kept = warehouse.footage.filter { footage in
            if Task.isCancelled { return false }
            let relative = footage.relativePath
            let parts = relative.split(separator: "/")
            guard !relative.hasPrefix("/"), !parts.isEmpty, !parts.contains("..") else { return false }
            let directory = parts.dropLast().joined(separator: "/")
            let entry: (resolved: [String], allowed: Bool)
            if let known = directories[directory] {
                entry = known
            } else {
                let resolved = Self.resolvedComponents(directory.isEmpty ? rootPath : rootPath + "/" + directory)
                entry = (resolved, allowed(resolved) && !hasForeignMarker(directory))
                directories[directory] = entry
            }
            guard entry.allowed else { return false }
            let path = rootPath + "/" + relative
            var info = stat()
            guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK else { return true }
            // The file itself is a symlink: judge it by where it points.
            let target = Self.resolvedComponents(path)
            return allowed(target)
        }
        return kept.count == warehouse.footage.count ? warehouse : warehouse.updating(footage: kept)
    }

    /// `realpath` of the longest part of `path` that exists, plus the rest as written (missing files, unplugged disks).
    static func resolvedComponents(_ path: String) -> [String] {
        var existing = (path as NSString).standardizingPath
        var rest: [String] = []
        while true {
            if let resolved = realpath(existing, nil) {
                existing = String(cString: resolved)
                free(resolved)
                break
            }
            let parent = (existing as NSString).deletingLastPathComponent
            guard parent != existing, !parent.isEmpty else { break }
            rest.append((existing as NSString).lastPathComponent)
            existing = parent
        }
        let all = existing.split(separator: "/").map(String.init) + rest.reversed()
        return all.map { $0.precomposedStringWithCanonicalMapping.lowercased() }
    }

    /// Whether `path` is `root` or lies under it.
    static func contains(_ path: [String], _ root: [String]) -> Bool {
        path.count >= root.count && path.starts(with: root)
    }
}
