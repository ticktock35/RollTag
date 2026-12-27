import CryptoKit
import Foundation

/// Downloads the files of a model one after the other. Each is written under a partial name next to its place, and
/// only gets its real name once its SHA-256 is right, so a model counts as downloaded when every file is verified.
/// A download that was cancelled or cut off goes on from there the next time.
actor LocalAIInstaller {
    /// Appends what `partial` (an existing file or none) still misses of a file, reporting its size as it grows.
    /// Tests replace it, so they need no network.
    typealias Fetch = @Sendable (
        _ url: URL, _ file: LocalModelDownload.File, _ partial: String, _ progress: @escaping @Sendable (Int64) -> Void
    ) async throws -> Void

    static let shared = LocalAIInstaller()

    private let fetch: Fetch
    private let spec: @Sendable (LocalAIScheme) -> LocalModelSpec?
    private var inFlight: [LocalAIScheme: Task<Void, Error>] = [:]

    init(
        fetch: @escaping Fetch = { try await FileDownload().get($0, file: $1, partial: $2, progress: $3) },
        spec: @escaping @Sendable (LocalAIScheme) -> LocalModelSpec? = { LocalAIStore.spec(for: $0) }
    ) {
        self.fetch = fetch
        self.spec = spec
    }

    func isDownloading(scheme: LocalAIScheme) -> Bool {
        inFlight[scheme] != nil
    }

    /// Downloads into the store's folder. Progress runs from 0 to 1 over all files together.
    func ensureInstalled(
        scheme: LocalAIScheme,
        store: LocalAIStore,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard let spec = spec(scheme) else {
            progress(1.0)
            return
        }
        if store.installedBytes(of: spec) != nil {
            progress(1.0)
            return
        }

        if let existing = inFlight[scheme] {
            try await existing.value
            return
        }

        guard let download = spec.download else { throw LocalModelsError.notDownloadable }
        if let file = download.files.first(where: { !$0.staysInFolder }) { throw LocalModelsError.unsafePath(file.path) }
        // Say so now, not after gigabytes, when the disk is not connected or cannot be written to.
        try LocalAIStore.checkWritable(store.prepareRoot().path)

        let fetch = fetch
        // Detached: hashing and writing must not hold up `cancel`.
        let task = Task.detached {
            do {
                try await Self.install(spec, download, in: store, fetch: fetch, progress: progress)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                // Pulling the cable shows up as some I/O error; say what really happened.
                if let disk = store.location().missingDisk { throw LocalModelsError.diskMissing(disk) }
                throw error
            }
        }

        inFlight[scheme] = task
        defer { inFlight[scheme] = nil }
        try await task.value
    }

    /// Returns once the download has really stopped and no longer touches the models folder.
    func cancel(scheme: LocalAIScheme) async {
        guard let task = inFlight[scheme] else { return }
        task.cancel()
        _ = await task.result
    }

    private static func install(
        _ spec: LocalModelSpec,
        _ download: LocalModelDownload,
        in store: LocalAIStore,
        fetch: Fetch,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let folder = try store.prepareRoot().appendingPathComponent(spec.folderName).path
        for owned in spec.ownedFolders {
            let path = LocalModelContents.join(folder, owned)
            try store.createFolders(path)
            // What other downloads left behind. Ours stay, to go on from.
            LocalModelFile.removePartials(in: path, except: spec.partialNames)
        }

        // Files that are already there count once they are the right ones.
        var missing: [LocalModelDownload.File] = []
        var done: Int64 = 0
        for file in download.files {
            let path = LocalModelContents.join(folder, file.path)
            if LocalModelFile.identity(of: path)?.size == file.bytes, try hash(path) == file.sha256 {
                done += file.bytes
            } else {
                missing.append(file)
            }
        }
        let total = Double(max(1, download.bytes))
        progress(Double(done) / total)

        var needed: Int64 = 0
        for file in missing {
            let partial = LocalModelContents.join(folder, file.partialPath)
            let size = LocalModelFile.identity(of: partial)?.size ?? 0
            if size > file.bytes { unlink(partial) }
            needed += size > file.bytes ? file.bytes : file.bytes - size
        }
        try LocalModelsMover.requireSpace(needed, at: folder, freeSpace: LocalModelsMover.freeSpace(at:))

        for file in missing {
            try Task.checkCancellation()
            let partial = LocalModelContents.join(folder, file.partialPath)
            if (LocalModelFile.identity(of: partial)?.size ?? 0) < file.bytes {
                let before = done
                try await fetch(download.url(for: file), file, partial) { size in
                    progress(min(1, Double(before + size) / total))
                }
            }
            try Task.checkCancellation()
            // Cut off: what arrived stays, for the next attempt.
            guard let size = LocalModelFile.identity(of: partial)?.size, size >= file.bytes else {
                throw URLError(.networkConnectionLost)
            }
            guard size == file.bytes, try hash(partial) == file.sha256 else {
                unlink(partial)
                throw LocalModelsError.downloadCorrupt(file.path)
            }
            let target = LocalModelContents.join(folder, file.path)
            guard rename(partial, target) == 0 else { throw LocalModelsError.system(path: target, code: errno) }
            done += file.bytes
            progress(Double(done) / total)
        }
        guard store.installedBytes(of: spec) != nil else { throw LocalModelsError.verifyFailed(folder) }
    }

    private static func hash(_ path: String) throws -> String {
        try LocalModelFile.hash(path).map { String(format: "%02x", $0) }.joined()
    }
}

extension LocalModelDownload.File {
    /// Neither absolute nor going up: every part is the plain name of a folder or file.
    var staysInFolder: Bool {
        path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !["", ".", ".."].contains($0) }
    }

    /// Named after the contents, so a partial file never continues as another file or another revision.
    var partialPath: String {
        let folder = (path as NSString).deletingLastPathComponent
        return LocalModelContents.join(folder, LocalAIStore.partialPrefix + sha256.prefix(16))
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}

/// One request that writes into the partial file as data arrives, starting where the file ends.
private final class FileDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var session: URLSession?
    private var cancelled = false
    // Only used on the session's serial delegate queue once the request has started.
    private var output: FileHandle?
    private var size: Int64 = 0
    private var limit: Int64 = 0
    private var fileName = ""
    private var progress: (@Sendable (Int64) -> Void)?

    func get(
        _ url: URL, file: LocalModelDownload.File, partial: String, progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        let descriptor = open(partial, O_WRONLY | O_CREAT | O_NOFOLLOW, 0o644)
        guard descriptor >= 0 else { throw LocalModelsError.system(path: partial, code: errno) }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        self.output = output
        size = Int64(try output.seekToEnd())
        limit = file.bytes
        fileName = file.path
        self.progress = progress

        var request = URLRequest(url: url)
        request.setValue("RollTag/1.0", forHTTPHeaderField: "User-Agent")
        // Compressed on the way, a range would count compressed bytes.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if size > 0 { request.setValue("bytes=\(size)-", forHTTPHeaderField: "Range") }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiting: CheckedContinuation<Void, Error>) in
                let configuration = URLSessionConfiguration.ephemeral
                configuration.timeoutIntervalForRequest = 120
                configuration.timeoutIntervalForResource = 24 * 60 * 60
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                lock.lock()
                let alreadyCancelled = cancelled
                if !alreadyCancelled {
                    continuation = waiting
                    self.session = session
                }
                lock.unlock()
                if alreadyCancelled {
                    session.invalidateAndCancel()
                    waiting.resume(throwing: CancellationError())
                } else {
                    session.dataTask(with: request).resume()
                }
            }
        } onCancel: {
            lock.lock()
            cancelled = true
            lock.unlock()
            finish(.failure(CancellationError()))
        }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let http = response as? HTTPURLResponse
        do {
            switch http?.statusCode {
            case 206 where http?.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes \(size)-") == true:
                break
            case 200:
                // The server sends the whole file, asked for a part of it or not.
                try output?.truncate(atOffset: 0)
                size = 0
            default:
                throw LocalModelsError.downloadHTTP(http?.statusCode ?? 0)
            }
            completionHandler(.allow)
        } catch {
            completionHandler(.cancel)
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard isWaiting else { return }
        do {
            guard size + Int64(data.count) <= limit else { throw LocalModelsError.downloadCorrupt(fileName) }
            try output?.write(contentsOf: data)
            size += Int64(data.count)
            progress?(size)
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(error.map { .failure($0) } ?? .success(()))
    }

    private var isWaiting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return continuation != nil
    }

    /// The first result counts; later ones are ignored.
    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        let waiting = continuation
        continuation = nil
        let session = session
        self.session = nil
        lock.unlock()
        guard let waiting else { return }
        session?.invalidateAndCancel()
        waiting.resume(with: result)
    }
}
