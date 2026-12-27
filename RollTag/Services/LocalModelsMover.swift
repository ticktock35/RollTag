import CryptoKit
import Foundation

extension LocalAIStore {
    /// The folder to save for what the user picked, symlinks resolved. A whole disk becomes its `RollTagModels`
    /// folder, which is not made yet. Throws the reason when the choice cannot be used.
    func checkedFolder(for chosen: URL, warehouses: [WarehousePreference]) throws -> String {
        var path = LocalModelPath.resolved(chosen.path)
        if let disk = volumes.missingDisk(for: path) { throw LocalModelsError.diskMissing(disk) }
        if path == "/" || path == volumes.volumeRoot(of: path) {
            path = LocalModelPath.resolved((path as NSString).appendingPathComponent(Self.volumeFolderName))
            if let disk = volumes.missingDisk(for: path) { throw LocalModelsError.diskMissing(disk) }
        }
        try checkUsable(path, warehouses: warehouses)
        return path
    }

    /// The default folder, checked like a chosen one. A symlink to a whole disk is used as it is.
    func checkedDefaultFolder(warehouses: [WarehousePreference]) throws -> String {
        let location = LocalAIStore(home: home, volumes: volumes).location()
        let path = location.url.path
        // Going back to the folder already in use changes no files, so there is nothing to refuse.
        if LocalModelPath.isSame(path, self.location().url.path) { return path }
        if let disk = location.missingDisk { throw LocalModelsError.diskMissing(disk) }
        try checkUsable(path, warehouses: warehouses)
        return path
    }

    private func checkUsable(_ path: String, warehouses: [WarehousePreference]) throws {
        if LocalModelPath.comparable(path).contains(MediaConstants.rolltagDirectory.lowercased()) {
            throw LocalModelsError.insideRollTagData
        }
        for warehouse in warehouses {
            if LocalModelPath.isInside(path, warehouse.path) { throw LocalModelsError.insideWarehouse(warehouse.name) }
            if LocalModelPath.isInside(warehouse.path, path) { throw LocalModelsError.containsWarehouse(warehouse.name) }
        }
        let current = location().url
        for model in Self.knownModels {
            // Neither inside a model's own folder, nor around a folder that would then be taken for one.
            if LocalModelPath.isInside(path, current.appendingPathComponent(model.folderName).path)
                || LocalModelPath.isInside(current.path, LocalModelContents.join(path, model.folderName)) {
                throw LocalModelsError.insideModel(model.folderName)
            }
        }
        try Self.checkWritable(path)
    }

    /// Really writes a file: permissions can look fine on disks macOS will not let an app write to.
    static func checkWritable(_ path: String) throws {
        let folder = LocalModelPath.nearestExisting(path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw LocalModelsError.notAFolder(folder)
        }
        let probe = (folder as NSString).appendingPathComponent(partialPrefix + UUID().uuidString)
        let descriptor = open(probe, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw LocalModelsError.notWritable(folder) }
        close(descriptor)
        unlink(probe)
    }

    /// Known models that have files here, with their total size. Empty when the disk is not connected.
    func movableModels() -> (models: [LocalModelSpec], bytes: Int64) {
        guard case .ready(let root) = location() else { return ([], 0) }
        var models: [LocalModelSpec] = []
        var bytes: Int64 = 0
        for model in Self.knownModels {
            let folder = root.appendingPathComponent(model.folderName).path
            guard let contents = try? LocalModelContents(of: model, in: folder) else {
                // Unreadable or made of links: still there, and the move says what is wrong with it.
                models.append(model)
                continue
            }
            guard !contents.files.isEmpty else { continue }
            models.append(model)
            bytes += contents.files.reduce(0) { $0 + $1.identity.size }
        }
        return (models, bytes)
    }
}

/// Enough of a file's `stat` to tell that it is still the same, unchanged file.
struct LocalModelFileIdentity: Equatable, Sendable {
    var device: dev_t
    var inode: ino_t
    var size: Int64
    var modified: Int
    var modifiedNanoseconds: Int

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modified = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
    }

    func isSameFile(as other: LocalModelFileIdentity) -> Bool {
        device == other.device && inode == other.inode
    }
}

/// What belongs to one model in its folder: its files that are there, whatever their size, unfinished downloads of
/// them, and the folders around them. Everything else in the folder is the user's. Paths are relative to the model folder.
struct LocalModelContents {
    struct File {
        var path: String
        var identity: LocalModelFileIdentity
    }

    var files: [File] = []
    /// Outermost first.
    var folders: [String] = []
    private var partialNames: Set<String> = []

    /// A folder that does not exist gives an empty result. A link where RollTag has a folder or file is refused:
    /// what is on the other end is not RollTag's.
    init(of model: LocalModelSpec, in folder: String) throws {
        for path in model.ownedFolders {
            // Below a missing folder there is nothing, and above every folder looked at here there is no link.
            if try Self.identity(of: Self.join(folder, path), type: S_IFDIR) != nil { folders.append(path) }
        }
        partialNames = model.partialNames
        for path in model.requiredFiles + model.companionFiles + model.partialFiles {
            if let identity = try Self.identity(of: Self.join(folder, path), type: S_IFREG) {
                files.append(File(path: path, identity: identity))
            }
        }
    }

    /// Clears Finder's own files and leftovers of no use out of the folders, then removes those that are empty.
    /// Returns whether the model folder is gone.
    @discardableResult
    func removeEmptyFolders(in folder: String) -> Bool {
        for path in folders.reversed() {
            let current = Self.join(folder, path)
            LocalModelFile.removePartials(in: current, except: partialNames)
            unlink(Self.join(current, ".DS_Store"))
            for name in LocalModelFile.names(in: current) where name.hasPrefix("._") {
                // `._X` holds the Finder tags and the like of X; it is only junk once X is gone.
                if LocalModelFile.identity(of: Self.join(current, String(name.dropFirst(2)))) == nil {
                    unlink(Self.join(current, name))
                }
            }
            // Refuses a folder that still has something in it.
            rmdir(current)
        }
        return LocalModelFile.identity(of: folder) == nil
    }

    static func join(_ root: String, _ relative: String) -> String {
        relative.isEmpty ? root : root + "/" + relative
    }

    private static func identity(of path: String, type: mode_t) throws -> LocalModelFileIdentity? {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw LocalModelsError.system(path: path, code: errno)
        }
        guard (info.st_mode & S_IFMT) == type else { throw LocalModelsError.unsupportedItem(path) }
        return LocalModelFileIdentity(info)
    }
}

/// Moves known models between two folders in steps, so that nothing is lost whatever happens in between:
/// `copy` (verified, source untouched) → the caller saves the setting → `removeSources`. `undo` instead of the
/// last two takes back what `copy` made. Blocking; run off the main thread.
struct LocalModelsMover: Sendable {
    /// Resolved folders.
    var from: String
    var to: String
    var models: [LocalModelSpec]
    var store: LocalAIStore
    var freeSpace: @Sendable (String) -> Int64? = { LocalModelsMover.freeSpace(at: $0) }

    struct Receipt: Sendable {
        /// An original, and the verified copy that lets it go.
        struct Source: Sendable {
            var path: String
            var identity: LocalModelFileIdentity
            var target: String
            var targetIdentity: LocalModelFileIdentity
        }

        fileprivate(set) var sources: [Source] = []
        /// Models that had something to move. Not those whose two folders turned out to be one.
        fileprivate(set) var models: [LocalModelSpec] = []
        /// Unfinished downloads that stay, because the new place has that file already.
        fileprivate(set) var partials: [String] = []
        fileprivate(set) var createdFiles: [(path: String, identity: LocalModelFileIdentity)] = []
        /// Outermost first.
        fileprivate(set) var createdFolders: [String] = []
    }

    struct Leftovers: Equatable, Sendable {
        /// Originals kept because they, or their copies, are no longer what was verified.
        var files: [String] = []
        /// Unfinished downloads kept because the new place already has the file, finished or not.
        var partials: [String] = []
        /// Model folders that stay because the user has files of their own in them.
        var folders: [String] = []
    }

    private struct Item {
        var source: String
        var target: String
        var identity: LocalModelFileIdentity
        /// Set when a file of the same size is there already.
        var existing: LocalModelFileIdentity?
    }

    /// Kept free beyond the models themselves.
    static let spaceMargin: Int64 = 50_000_000

    static func freeSpace(at path: String) -> Int64? {
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: path)
        let plain = (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
        let important = (try? URL(fileURLWithPath: path)
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        return [plain, important].compactMap { $0 }.max()
    }

    static func requireSpace(_ bytes: Int64, at path: String, freeSpace: (String) -> Int64?) throws {
        guard bytes > 0, let free = freeSpace(LocalModelPath.nearestExisting(path)) else { return }
        let needed = bytes + spaceMargin
        if free < needed { throw LocalModelsError.notEnoughSpace(needed: needed, free: free) }
    }

    func copy(progress: @escaping @Sendable (Double) -> Void) throws -> Receipt {
        var receipt = Receipt()
        do {
            try copy(into: &receipt, progress: progress)
            try Task.checkCancellation()
            return receipt
        } catch {
            undo(receipt)
            if error is CancellationError { throw error }
            // Pulling the cable shows up as some I/O error; say what really happened.
            for path in [from, to] {
                if let disk = store.volumes.missingDisk(for: path) { throw LocalModelsError.diskMissing(disk) }
            }
            throw error
        }
    }

    private func copy(into receipt: inout Receipt, progress: @escaping @Sendable (Double) -> Void) throws {
        try Task.checkCancellation()
        var items: [Item] = []
        var folders: [(path: String, partials: Set<String>)] = []
        for model in models {
            let source = LocalModelContents.join(from, model.folderName)
            let target = LocalModelContents.join(to, model.folderName)
            // The same real folder seen twice: there is nothing to move, and removing the source would lose it.
            if LocalModelPath.isSame(source, target) { continue }
            if LocalModelPath.isInside(target, source) || LocalModelPath.isInside(source, target) {
                throw LocalModelsError.insideModel(model.folderName)
            }
            let contents = try LocalModelContents(of: model, in: source)
            var found: [Item] = []
            for file in contents.files {
                if let of = model.download?.files.first(where: { $0.partialPath == file.path }),
                   [of.path, of.partialPath].contains(where: {
                       LocalModelFile.identity(of: LocalModelContents.join(target, $0)) != nil
                   }) {
                    receipt.partials.append(LocalModelContents.join(source, file.path))
                    continue
                }
                let item = Item(
                    source: LocalModelContents.join(source, file.path),
                    target: LocalModelContents.join(target, file.path),
                    identity: file.identity
                )
                var info = stat()
                guard lstat(item.target, &info) == 0 else {
                    found.append(item)
                    continue
                }
                let identity = LocalModelFileIdentity(info)
                if identity.isSameFile(as: file.identity) { continue }
                guard (info.st_mode & S_IFMT) == S_IFREG, identity.size == file.identity.size else {
                    throw LocalModelsError.conflict(item.target)
                }
                // One share mounted twice gives one file two identities. Only a file in a folder proven to be
                // another one is a copy.
                let isSame = try store.volumes.isSameByProbe(
                    (item.source as NSString).deletingLastPathComponent,
                    (item.target as NSString).deletingLastPathComponent
                )
                if isSame { continue }
                var copy = item
                copy.existing = identity
                found.append(copy)
            }
            guard !found.isEmpty else { continue }
            items += found
            folders += contents.folders.map { (LocalModelContents.join(target, $0), model.partialNames) }
            receipt.models.append(model)
        }
        try Self.requireSpace(
            items.filter { $0.existing == nil }.reduce(0) { $0 + $1.identity.size },
            at: to,
            freeSpace: freeSpace
        )

        // Every file is read twice: once to copy (or compare), once to check what is on the destination disk.
        let total = max(1, items.reduce(0) { $0 + $1.identity.size } * 2)
        var done: Int64 = 0
        let advance: (Int64) -> Void = { bytes in
            done += bytes
            progress(min(1, Double(done) / Double(total)))
        }

        // Files already there are compared first, so a conflict is found before anything is written.
        for item in items {
            guard let existing = item.existing else { continue }
            let original = try LocalModelFile.hash(item.source, expecting: item.identity, advance: advance)
            guard try LocalModelFile.hash(item.target, expecting: existing, advance: advance) == original else {
                throw LocalModelsError.conflict(item.target)
            }
            receipt.sources.append(Receipt.Source(
                path: item.source, identity: item.identity, target: item.target, targetIdentity: existing
            ))
        }
        for folder in folders {
            receipt.createdFolders += try store.createFolders(folder.path)
            LocalModelFile.removePartials(in: folder.path, except: folder.partials)
        }
        for item in items where item.existing == nil {
            let created = try LocalModelFile.install(
                item.source, expecting: item.identity, at: item.target, replacing: false, advance: advance
            )
            receipt.createdFiles.append((item.target, created))
            receipt.sources.append(Receipt.Source(
                path: item.source, identity: item.identity, target: item.target, targetIdentity: created
            ))
        }
    }

    /// Takes back what `copy` made. Anything that was at the destination before, or changed since, stays.
    func undo(_ receipt: Receipt) {
        for file in receipt.createdFiles where LocalModelFile.identity(of: file.path) == file.identity {
            unlink(file.path)
        }
        receipt.createdFolders.reversed().forEach { rmdir($0) }
    }

    /// Removes the originals `copy` verified, as long as original and copy are both still what was verified.
    /// The user's own files are not touched.
    func removeSources(_ receipt: Receipt) -> Leftovers {
        var left = Leftovers(partials: receipt.partials)
        for file in receipt.sources {
            guard LocalModelFile.identity(of: file.target) == file.targetIdentity,
                  LocalModelFile.identity(of: file.path) == file.identity,
                  unlink(file.path) == 0
            else {
                left.files.append(file.path)
                continue
            }
        }
        for model in receipt.models {
            let folder = LocalModelContents.join(from, model.folderName)
            guard let contents = try? LocalModelContents(of: model, in: folder) else { continue }
            if !contents.removeEmptyFolders(in: folder), contents.files.isEmpty { left.folders.append(folder) }
        }
        return left
    }
}

/// Copies one file under a temporary name, checks it by reading it back, then gives it its real name in one step.
enum LocalModelFile {
    private static let chunk = 4 << 20

    static func identity(of path: String) -> LocalModelFileIdentity? {
        var info = stat()
        return lstat(path, &info) == 0 ? LocalModelFileIdentity(info) : nil
    }

    /// Everything in a folder. `FileManager` leaves out some `._` files, which then keep the folder from going away.
    static func names(in folder: String) -> [String] {
        guard let directory = opendir(folder) else { return [] }
        defer { closedir(directory) }
        var names: [String] = []
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != ".", name != ".." { names.append(name) }
        }
        return names
    }

    static func removePartials(in folder: String, except kept: Set<String> = []) {
        for name in names(in: folder) where name.hasPrefix(LocalAIStore.partialPrefix) && !kept.contains(name) {
            unlink(LocalModelContents.join(folder, name))
        }
    }

    /// The folder of `target` has to exist. Stops when the surrounding task is cancelled.
    @discardableResult
    static func install(
        _ source: String,
        expecting expected: LocalModelFileIdentity? = nil,
        at target: String,
        replacing: Bool,
        advance: (Int64) -> Void = { _ in }
    ) throws -> LocalModelFileIdentity {
        let folder = (target as NSString).deletingLastPathComponent
        let partial = LocalModelContents.join(folder, LocalAIStore.partialPrefix + UUID().uuidString)
        let output = open(partial, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard output >= 0 else { throw LocalModelsError.system(path: folder, code: errno) }
        var isOpen = true
        var installed = false
        defer {
            if isOpen { close(output) }
            if !installed { unlink(partial) }
        }
        _ = fcntl(output, F_NOCACHE, 1)

        let written = try read(source, expecting: expected, advance: advance) { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = write(output, buffer.baseAddress! + offset, buffer.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw LocalModelsError.system(path: target, code: errno)
                }
                offset += count
            }
        }
        if fcntl(output, F_FULLFSYNC) != 0, fsync(output) != 0 {
            throw LocalModelsError.system(path: target, code: errno)
        }
        isOpen = false
        guard close(output) == 0 else { throw LocalModelsError.system(path: target, code: errno) }
        guard try hash(partial, advance: advance) == written else { throw LocalModelsError.verifyFailed(target) }
        try Task.checkCancellation()
        try rename(partial, to: target, replacing: replacing)
        installed = true
        guard let identity = identity(of: target) else { throw LocalModelsError.verifyFailed(target) }
        return identity
    }

    static func hash(
        _ path: String, expecting expected: LocalModelFileIdentity? = nil, advance: (Int64) -> Void = { _ in }
    ) throws -> SHA256.Digest {
        try read(path, expecting: expected, advance: advance) { _ in }
    }

    private static func rename(_ partial: String, to target: String, replacing: Bool) throws {
        if replacing {
            guard Darwin.rename(partial, target) == 0 else { throw LocalModelsError.system(path: target, code: errno) }
            return
        }
        if renamex_np(partial, target, UInt32(RENAME_EXCL)) == 0 { return }
        switch errno {
        case EEXIST:
            throw LocalModelsError.conflict(target)
        case ENOTSUP, EINVAL:
            // exFAT and some network disks have no exclusive rename.
            guard identity(of: target) == nil else { throw LocalModelsError.conflict(target) }
            guard Darwin.rename(partial, target) == 0 else { throw LocalModelsError.system(path: target, code: errno) }
        default:
            throw LocalModelsError.system(path: target, code: errno)
        }
    }

    private static func read(
        _ path: String,
        expecting expected: LocalModelFileIdentity?,
        advance: (Int64) -> Void,
        body: (UnsafeRawBufferPointer) throws -> Void
    ) throws -> SHA256.Digest {
        let input = open(path, O_RDONLY | O_NOFOLLOW)
        guard input >= 0 else { throw LocalModelsError.system(path: path, code: errno) }
        defer { close(input) }
        _ = fcntl(input, F_NOCACHE, 1)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk, alignment: Int(getpagesize()))
        defer { buffer.deallocate() }
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            let count = Darwin.read(input, buffer.baseAddress, chunk)
            if count < 0 {
                if errno == EINTR { continue }
                throw LocalModelsError.system(path: path, code: errno)
            }
            if count == 0 { break }
            let bytes = UnsafeRawBufferPointer(rebasing: buffer[0..<count])
            hasher.update(bufferPointer: bytes)
            try body(bytes)
            advance(Int64(count))
        }
        if let expected {
            var info = stat()
            guard fstat(input, &info) == 0, LocalModelFileIdentity(info) == expected else {
                throw LocalModelsError.sourceChanged(path)
            }
        }
        return hasher.finalize()
    }
}
