import Foundation

/// A model RollTag keeps as one named folder inside the models folder. Anything else in there is not RollTag's:
/// it is never moved, deleted or reported.
struct LocalModelSpec: Equatable, Sendable {
    var folderName: String
    /// Paths inside the folder that must all be there, and big enough, before the model counts as downloaded.
    var requiredFiles: [String]
    var minimumFileBytes: Int64 = 1_000_000
    /// Where the required files come from. Nil for a model that is no longer offered.
    var download: LocalModelDownload? = nil
    /// Files that come with the model but are not needed. They move and go away with it.
    var companionFiles: [String] = []

    /// Where unfinished downloads of this model's files are kept, to go on from.
    var partialFiles: [String] { download?.files.map(\.partialPath) ?? [] }
    var partialNames: Set<String> { Set(partialFiles.map { ($0 as NSString).lastPathComponent }) }

    /// Folders RollTag makes for this model, relative to its own folder ("") and outermost first.
    var ownedFolders: [String] {
        var folders = [""]
        for file in requiredFiles {
            let parents = file.split(separator: "/").dropLast()
            for depth in 0..<parents.count {
                let folder = parents.prefix(depth + 1).joined(separator: "/")
                if !folders.contains(folder) { folders.append(folder) }
            }
        }
        return folders
    }
}

/// One fixed revision of a model on Hugging Face, with the size and SHA-256 of every file that is fetched.
struct LocalModelDownload: Equatable, Sendable {
    struct File: Equatable, Sendable {
        var path: String
        var bytes: Int64
        var sha256: String
    }

    var repository: String
    var revision: String
    var files: [File]
    var host = URL(string: "https://huggingface.co")!

    var bytes: Int64 { files.reduce(0) { $0 + $1.bytes } }

    func url(for file: File) -> URL {
        host.appendingPathComponent("\(repository)/resolve/\(revision)/\(file.path)")
    }
}

extension LocalModelSpec {
    init(folderName: String, download: LocalModelDownload, companionFiles: [String] = []) {
        self.init(
            folderName: folderName, requiredFiles: download.files.map(\.path), download: download,
            companionFiles: companionFiles
        )
    }

    /// A pinned file has exactly its published size; anything else is not that file.
    func isComplete(_ path: String, bytes: Int64) -> Bool {
        if let file = download?.files.first(where: { $0.path == path }) { return bytes == file.bytes }
        return bytes > minimumFileBytes
    }
}

/// Tells an unplugged disk from an empty folder. Tests swap in a temporary directory for `/Volumes`.
struct LocalModelVolumes: Sendable {
    var volumesFolder: String
    var isMounted: @Sendable (String) -> Bool
    /// Whether two existing folders show the same files although their inodes differ, as when one network share is
    /// mounted twice.
    var isSameByProbe: @Sendable (String, String) throws -> Bool = { try LocalModelPath.isSameByProbe($0, $1) }

    static let live = LocalModelVolumes(volumesFolder: "/Volumes") { path in
        // A plain folder left behind at /Volumes/X (after a crash, say) is on the same device as /Volumes.
        var volume = stat()
        var parent = stat()
        guard lstat(path, &volume) == 0, (volume.st_mode & S_IFMT) == S_IFDIR,
              lstat((path as NSString).deletingLastPathComponent, &parent) == 0
        else { return false }
        return volume.st_dev != parent.st_dev
    }

    /// `/Volumes/X` for a resolved path on that disk, nil for the boot disk.
    func volumeRoot(of resolvedPath: String) -> String? {
        let root = LocalModelPath.resolved(volumesFolder).split(separator: "/").map(String.init)
        let parts = resolvedPath.split(separator: "/").map(String.init)
        guard parts.count > root.count,
              zip(root, parts).allSatisfy({ $0.caseInsensitiveCompare($1) == .orderedSame })
        else { return nil }
        return "/" + parts.prefix(root.count + 1).joined(separator: "/")
    }

    /// Name of the disk that has to be connected before `resolvedPath` can be used.
    func missingDisk(for resolvedPath: String) -> String? {
        guard let root = volumeRoot(of: resolvedPath), !isMounted(root) else { return nil }
        return (root as NSString).lastPathComponent
    }
}

enum LocalModelPath {
    /// Follows every symlink, including one whose target is gone (`~/rolltag/models` → an unplugged SSD).
    /// Parts that do not exist stay as written.
    static func resolved(_ path: String) -> String {
        var pending: [String] = path.split(separator: "/").reversed().map(String.init)
        var done: [String] = []
        var hops = 0
        while let part = pending.popLast() {
            if part == "." { continue }
            if part == ".." {
                _ = done.popLast()
                continue
            }
            let candidate = "/" + (done + [part]).joined(separator: "/")
            if hops < 40, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: candidate) {
                hops += 1
                if target.hasPrefix("/") { done = [] }
                pending.append(contentsOf: target.split(separator: "/").reversed().map(String.init))
                continue
            }
            done.append(part)
        }
        // Another spelling of /Volumes.
        if done.starts(with: ["System", "Volumes", "Data", "Volumes"]) { done.removeFirst(3) }
        return "/" + done.joined(separator: "/")
    }

    /// Whether two paths are the same real folder. Existing ones are compared by inode, others by resolved path.
    static func isSame(_ a: String, _ b: String) -> Bool {
        if let first = identity(a), let second = identity(b) { return first == second }
        return isInside(a, b) && isInside(b, a)
    }

    /// Whether `path` is `folder` or lies inside it. Neither has to exist.
    static func isInside(_ path: String, _ folder: String) -> Bool {
        let parts = comparable(path)
        let folderParts = comparable(folder)
        if parts.starts(with: folderParts) { return true }
        // The same folder can be spelled in ways symlinks do not explain (/System/Volumes/Data/Users/… is /Users/…),
        // so look for the closest existing part of `folder` among the folders above `path`.
        let anchor = nearestExisting(resolved(folder))
        guard let wanted = identity(anchor) else { return false }
        let below = folderParts.dropFirst(comparable(anchor).count)
        var current = nearestExisting(resolved(path))
        while true {
            if identity(current) == wanted, parts.dropFirst(comparable(current).count).starts(with: below) { return true }
            if current == "/" || current.isEmpty { return false }
            current = (current as NSString).deletingLastPathComponent
        }
    }

    private struct Identity: Equatable {
        var device: dev_t
        var inode: ino_t
    }

    private static func identity(_ path: String) -> Identity? {
        var info = stat()
        return stat(path, &info) == 0 ? Identity(device: info.st_dev, inode: info.st_ino) : nil
    }

    /// Puts an empty, uniquely named file into one folder and looks for it in the other, both ways round.
    /// Throws when `b` cannot be written to: then nothing is proven.
    static func isSameByProbe(_ a: String, _ b: String) throws -> Bool {
        func appears(from folder: String, in other: String) -> Bool? {
            let name = LocalAIStore.partialPrefix + UUID().uuidString
            let probe = (folder as NSString).appendingPathComponent(name)
            let descriptor = open(probe, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { return nil }
            close(descriptor)
            defer { unlink(probe) }
            var info = stat()
            return lstat((other as NSString).appendingPathComponent(name), &info) == 0
        }
        guard let found = appears(from: b, in: a) else { throw LocalModelsError.notWritable(b) }
        // A read-only `a` cannot be probed, but nothing can be removed from it either.
        return found || appears(from: a, in: b) == true
    }

    /// Case is ignored: most Mac disks do, and here a false match only makes RollTag more careful.
    static func comparable(_ path: String) -> [String] {
        resolved(path).split(separator: "/").map { $0.precomposedStringWithCanonicalMapping.lowercased() }
    }

    /// `path`, or the closest folder above it that exists.
    static func nearestExisting(_ path: String) -> String {
        var current = path
        while !FileManager.default.fileExists(atPath: current), current != "/", !current.isEmpty {
            current = (current as NSString).deletingLastPathComponent
        }
        return current
    }
}

/// Where the models folder is right now. URLs have symlinks resolved.
enum LocalModelsLocation: Equatable, Sendable {
    case ready(URL)
    /// The disk is there, the folder is not. It is made by the first download.
    case notCreated(URL)
    /// The folder is on a disk that is not connected. That says nothing about which models are downloaded.
    case diskMissing(disk: String, URL)

    var url: URL {
        switch self {
        case .ready(let url), .notCreated(let url), .diskMissing(_, let url): return url
        }
    }

    var missingDisk: String? {
        if case .diskMissing(let disk, _) = self { return disk }
        return nil
    }
}

/// What Settings and the tagging prompt show. A snapshot, refreshed when disks come and go.
struct LocalAIModelsStatus: Equatable, Sendable {
    var location: LocalModelsLocation
    /// Size of each downloaded model. Models that are not downloaded are absent.
    var installedBytes: [LocalAIScheme: Int64]
    /// What an unfinished download left, to go on from. Only models that are not downloaded are here.
    var unfinishedBytes: [LocalAIScheme: Int64] = [:]

    func isInstalled(_ scheme: LocalAIScheme) -> Bool {
        scheme == .appleVision || installedBytes[scheme] != nil
    }

    func sizeString(for scheme: LocalAIScheme) -> String {
        guard let bytes = installedBytes[scheme] else { return LocalAIStore.modelSizeString(for: scheme) }
        return LocalAIStore.formatted(bytes: bytes)
    }
}

/// The models folder: a root with one named folder per model. A value with no shared state, so whoever uses models
/// is handed the store of the current settings and tests point it at a temporary directory.
struct LocalAIStore: Sendable {
    static let volumeFolderName = "RollTagModels"
    /// Name prefix of files still being written. They never count as a model.
    static let partialPrefix = ".rolltag-partial-"

    /// `~/rolltag`
    let home: URL
    /// `ai.modelsFolder` in config.json. Nil means the default, `~/rolltag/models` (which may be a symlink).
    let customPath: String?
    let volumes: LocalModelVolumes

    init(home: URL, customPath: String? = nil, volumes: LocalModelVolumes = .live) {
        self.home = home
        let expanded = customPath.map { ($0 as NSString).expandingTildeInPath }
        self.customPath = expanded?.hasPrefix("/") == true ? expanded : nil
        self.volumes = volumes
    }

    var defaultRoot: URL { home.appendingPathComponent("models") }

    /// The configured folder, symlinks not resolved.
    var modelsRoot: URL { customPath.map { URL(fileURLWithPath: $0) } ?? defaultRoot }

    func location() -> LocalModelsLocation {
        let path = LocalModelPath.resolved(modelsRoot.path)
        let url = URL(fileURLWithPath: path)
        if let disk = volumes.missingDisk(for: path) { return .diskMissing(disk: disk, url) }
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
        return exists ? .ready(url) : .notCreated(url)
    }

    /// The folder to write into, made if needed. Throws when its disk is not connected.
    func prepareRoot() throws -> URL {
        let url = location().url
        try createFolders(url.path)
        return url
    }

    /// Makes `path` and missing parents, never a missing `/Volumes/X` itself. Returns what it made, outermost first.
    @discardableResult
    func createFolders(_ path: String) throws -> [String] {
        var missing: [String] = []
        var current = LocalModelPath.resolved(path)
        if let disk = volumes.missingDisk(for: current) { throw LocalModelsError.diskMissing(disk) }
        let volumeRoot = volumes.volumeRoot(of: current)
        while true {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: current, isDirectory: &isDirectory) {
                guard isDirectory.boolValue else { throw LocalModelsError.notAFolder(current) }
                break
            }
            if current == volumeRoot { throw LocalModelsError.diskMissing((current as NSString).lastPathComponent) }
            missing.append(current)
            current = (current as NSString).deletingLastPathComponent
        }
        var made: [String] = []
        for folder in missing.reversed() {
            guard mkdir(folder, 0o755) == 0 else {
                let code = errno
                made.reversed().forEach { rmdir($0) }
                throw LocalModelsError.system(path: folder, code: code)
            }
            made.append(folder)
        }
        return made
    }

    // MARK: - Any model

    func folder(for model: LocalModelSpec) -> URL {
        location().url.appendingPathComponent(model.folderName, isDirectory: true)
    }

    /// Total size of the required files, or nil unless every one of them is there.
    func installedBytes(of model: LocalModelSpec) -> Int64? {
        guard case .ready(let root) = location() else { return nil }
        let folder = root.appendingPathComponent(model.folderName)
        var total: Int64 = 0
        for name in model.requiredFiles {
            var info = stat()
            guard stat(folder.appendingPathComponent(name).path, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG, model.isComplete(name, bytes: info.st_size)
            else { return nil }
            total += info.st_size
        }
        return total
    }

    /// How much of an unfinished download is here, 0 when none was started.
    func unfinishedBytes(of model: LocalModelSpec) -> Int64 {
        guard let download = model.download, case .ready(let root) = location() else { return 0 }
        let folder = root.appendingPathComponent(model.folderName).path
        return download.files.reduce(0) { total, file in
            let sizes = [file.path, file.partialPath].compactMap {
                LocalModelFile.identity(of: LocalModelContents.join(folder, $0))?.size
            }
            return total + min(file.bytes, sizes.max() ?? 0)
        }
    }

    /// Removes the files RollTag downloaded for this model, complete or not, and the folders that leaves empty.
    /// Returns the model's folder when files of the user's keep it there.
    @discardableResult
    func delete(_ model: LocalModelSpec) throws -> String? {
        let location = location()
        if let disk = location.missingDisk { throw LocalModelsError.diskMissing(disk) }
        let folder = location.url.appendingPathComponent(model.folderName).path
        let contents = try LocalModelContents(of: model, in: folder)
        for file in contents.files {
            let path = LocalModelContents.join(folder, file.path)
            if unlink(path) != 0, errno != ENOENT { throw LocalModelsError.system(path: path, code: errno) }
        }
        return contents.removeEmptyFolders(in: folder) ? nil : folder
    }

    /// Same real folder, also when it is reached through two mounts. Writes a probe file when both exist.
    func isSamePlace(_ a: String, _ b: String) throws -> Bool {
        if LocalModelPath.isSame(a, b) { return true }
        let fm = FileManager.default
        guard fm.fileExists(atPath: a), fm.fileExists(atPath: b) else { return false }
        return try volumes.isSameByProbe(a, b)
    }

    // MARK: - Schemes

    /// Models that can have files here, the retired ones included.
    static let knownSchemes: [LocalAIScheme] = LocalAIScheme.retired + LocalAIScheme.allCases
    static let knownModels: [LocalModelSpec] = knownSchemes.compactMap(spec)

    static func spec(for scheme: LocalAIScheme) -> LocalModelSpec? {
        switch scheme {
        case .appleVision: return nil
        case .qwen4B: return qwen4B
        case .qwen2B: return qwen2B
        case .florence2Base: return LocalModelSpec(folderName: "florence2", requiredFiles: ["model.onnx"])
        case .ramPlus: return LocalModelSpec(folderName: "ram_plus", requiredFiles: ["model.onnx"])
        }
    }

    private static let qwen4B = LocalModelSpec(
        folderName: "qwen3-vl-4b-4bit",
        download: LocalModelDownload(
            repository: "mlx-community/Qwen3-VL-4B-Instruct-4bit",
            revision: "2fd8dacbdb8f1e54b8c005f081ec5bf79c56376b",
            files: qwenSharedFiles + [
                .init(path: "config.json", bytes: 7137,
                      sha256: "07406d087dfb8a8849427a4da81bc9edd1dd942e518493629b5a983169b47820"),
                .init(path: "generation_config.json", bytes: 269,
                      sha256: "8469742d1fce0de951c8909b26a2c0c0d8490837ce476efb114da9e0cefc4d44"),
                .init(path: "model.safetensors", bytes: 3_093_767_283,
                      sha256: "90eeb02604181dbcccd0a30a1f550a4a8928ca7dcbee4aee1449239306cfdfca"),
            ]
        ),
        companionFiles: qwenCompanionFiles
    )

    private static let qwen2B = LocalModelSpec(
        folderName: "qwen3-vl-2b-4bit",
        download: LocalModelDownload(
            repository: "mlx-community/Qwen3-VL-2B-Instruct-4bit",
            revision: "9c4f5209e57b31f4b9dfba735de3fb983739c9cc",
            files: qwenSharedFiles + [
                .init(path: "config.json", bytes: 7137,
                      sha256: "6e992843f82cbaf02e8eae2f1c803f8a56f70951fa8a1f30fc1bf8d9ec2d7ec3"),
                .init(path: "generation_config.json", bytes: 269,
                      sha256: "1e241830b48b397cb0900101421df5450baddc7adf01e5fc86b5615865f3bae4"),
                .init(path: "model.safetensors", bytes: 1_782_040_921,
                      sha256: "4750d95a2162829e127a94e83ac350d498d02070aab216c4687da48804a06ffb"),
            ]
        ),
        companionFiles: qwenCompanionFiles
    )

    private static let qwenSharedFiles: [LocalModelDownload.File] = [
        .init(path: "preprocessor_config.json", bytes: 782,
              sha256: "93585062a80db5e8ca038efc7726a3e6411d9db948472d81d63c6303993be8c5"),
        .init(path: "tokenizer.json", bytes: 11_422_654,
              sha256: "aeb13307a71acd8fe81861d94ad54ab689df773318809eed3cbe794b4492dae4"),
    ]

    /// The rest of the repository, there when the whole of it was downloaded by hand.
    private static let qwenCompanionFiles = [
        "README.md", "SOURCE.json", "added_tokens.json", "chat_template.jinja", "chat_template.json", "merges.txt",
        "model.safetensors.index.json", "special_tokens_map.json", "tokenizer_config.json",
        "video_preprocessor_config.json", "vocab.json",
    ]

    func status() -> LocalAIModelsStatus {
        var installed: [LocalAIScheme: Int64] = [:]
        var unfinished: [LocalAIScheme: Int64] = [:]
        for scheme in Self.knownSchemes {
            guard let spec = Self.spec(for: scheme) else { continue }
            installed[scheme] = installedBytes(of: spec)
            if installed[scheme] == nil {
                let bytes = unfinishedBytes(of: spec)
                if bytes > 0 { unfinished[scheme] = bytes }
            }
        }
        return LocalAIModelsStatus(location: location(), installedBytes: installed, unfinishedBytes: unfinished)
    }

    func isInstalled(scheme: LocalAIScheme) -> Bool {
        guard let spec = Self.spec(for: scheme) else { return true }
        return installedBytes(of: spec) != nil
    }

    /// For the engines: throws the reason a model cannot run, keeping an unplugged disk apart from a missing download.
    func requireInstalled(_ scheme: LocalAIScheme, notReady reason: String) throws {
        if isInstalled(scheme: scheme) { return }
        if let disk = location().missingDisk { throw LocalModelsError.diskMissing(disk) }
        throw AITagError.requestFailed(reason)
    }

    static func modelSizeString(for scheme: LocalAIScheme) -> String {
        guard scheme != .appleVision else { return "0 GB" }
        return spec(for: scheme)?.download.map { "~" + formatted(bytes: $0.bytes) } ?? ""
    }

    static func formatted(bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useMB, .useGB]
        return formatter.string(fromByteCount: bytes)
    }

    // MARK: - Legacy

    /// JoyTag was RollTag's own model until 1.0. Only looked for in the default place, and not through a symlink:
    /// what is on the other end is the user's folder.
    func cleanupLegacyJoyTag() {
        let fm = FileManager.default
        var folders = [home.appendingPathComponent("joytag")]
        if (try? fm.destinationOfSymbolicLink(atPath: defaultRoot.path)) == nil {
            folders.append(defaultRoot.appendingPathComponent("joytag"))
        }
        for folder in folders where fm.fileExists(atPath: folder.path) {
            try? fm.removeItem(at: folder)
        }
    }
}

enum LocalModelsError: LocalizedError, Equatable {
    case diskMissing(String)
    case notWritable(String)
    case notAFolder(String)
    case insideWarehouse(String)
    case containsWarehouse(String)
    case insideRollTagData
    case insideModel(String)
    case notEnoughSpace(needed: Int64, free: Int64)
    case conflict(String)
    case unsupportedItem(String)
    case sourceChanged(String)
    case verifyFailed(String)
    case downloadCorrupt(String)
    case downloadHTTP(Int)
    case notDownloadable
    case unsafePath(String)
    case system(path: String, code: Int32)

    var errorDescription: String? {
        func text(_ key: String.LocalizationValue, _ arguments: CVarArg...) -> String {
            String(format: String(localized: key), locale: .current, arguments: arguments)
        }
        switch self {
        case .diskMissing(let disk): return text("models.error.diskMissing", disk)
        case .notWritable(let path): return text("models.error.notWritable", path)
        case .notAFolder(let path): return text("models.error.notAFolder", path)
        case .insideWarehouse(let name): return text("models.error.insideWarehouse", name)
        case .containsWarehouse(let name): return text("models.error.containsWarehouse", name)
        case .insideRollTagData: return text("models.error.insideRollTagData")
        case .insideModel(let name): return text("models.error.insideModel", name)
        case .notEnoughSpace(let needed, let free):
            return text(
                "models.error.notEnoughSpace",
                LocalAIStore.formatted(bytes: needed),
                LocalAIStore.formatted(bytes: free)
            )
        case .conflict(let path): return text("models.error.conflict", path)
        case .unsupportedItem(let path): return text("models.error.unsupportedItem", path)
        case .sourceChanged(let path): return text("models.error.sourceChanged", path)
        case .verifyFailed(let path): return text("models.error.verifyFailed", path)
        case .downloadCorrupt(let file): return text("models.error.downloadCorrupt", file)
        case .downloadHTTP(let status): return text("models.error.downloadHTTP", status)
        case .notDownloadable: return text("models.error.notDownloadable")
        case .unsafePath(let path): return text("models.error.unsafePath", path)
        case .system(let path, let code): return text("models.error.system", path, String(cString: strerror(code)))
        }
    }
}
