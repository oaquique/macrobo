import Foundation

/// Thread-safe set of named counters, written by worker threads and read by the progress ticker.
public final class LiveCounts: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int]

    public init(slots: Int) {
        values = Array(repeating: 0, count: slots)
    }

    public func add(_ slot: Int, _ amount: Int = 1) {
        lock.lock(); values[slot] += amount; lock.unlock()
    }

    public func get(_ slot: Int) -> Int {
        lock.lock(); defer { lock.unlock() }
        return values[slot]
    }

    public var all: [Int] {
        lock.lock(); defer { lock.unlock() }
        return values
    }
}

/// Runs `body` on a dedicated thread and resumes when it returns. Used for blocking file
/// system work (network round trips) that must not tie up Swift's cooperative thread pool.
func runOnThread<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        let thread = Thread { continuation.resume(returning: body()) }
        thread.start()
    }
}

/// Carries one file's progress from its copy thread to the display and log: at most 10 updates
/// a second (plus the last one), delivered in order.
final class ProgressRelay: @unchecked Sendable {
    private let progress: ProgressReporter
    private let logger: Logger
    private let key: String
    private let name: String
    private let lock = NSLock()
    private var lastSent = Date.distantPast
    /// Each update waits for the one before it, so they arrive in order
    private var tail: Task<Void, Never>?

    init(progress: ProgressReporter, logger: Logger, key: String, name: String) {
        self.progress = progress
        self.logger = logger
        self.key = key
        self.name = name
    }

    private func send(_ update: @escaping @Sendable () async -> Void) {
        lock.lock(); defer { lock.unlock() }
        let previous = tail
        tail = Task {
            await previous?.value
            await update()
        }
    }

    func bytes(_ current: UInt64, of total: UInt64) {
        let now = Date()
        lock.lock()
        let due = current >= total || now.timeIntervalSince(lastSent) >= 0.1
        if due { lastSent = now }
        lock.unlock()
        guard due else { return }
        let (progress, logger, key, name) = (self.progress, self.logger, self.key, self.name)
        send {
            await progress.bytesProgress(current: current, total: total, key: key)
            await logger.logFileProgress(fileName: name, currentBytes: current, totalBytes: total)
        }
    }

    func syncing() {
        let (progress, key) = (self.progress, self.key)
        send { await progress.fileSyncing(key: key) }
    }

    /// Waits until every update sent so far has been delivered
    func delivered() async {
        await lastUpdate()?.value
    }

    private func lastUpdate() -> Task<Void, Never>? {
        lock.withLock { tail }
    }
}

/// Runs `body(i)` for every i in 0..<count on `workers` threads and blocks until all are done.
/// Call it from `runOnThread`, never on the cooperative pool.
func parallelForEach(count: Int, workers: Int, _ body: @escaping @Sendable (Int) -> Void) {
    guard count > 0 else { return }
    let lock = NSLock()
    var next = 0
    let group = DispatchGroup()
    for _ in 0..<max(1, min(workers, count)) {
        group.enter()
        let thread = Thread {
            while true {
                lock.lock()
                let i = next
                next += 1
                lock.unlock()
                guard i < count else { break }
                body(i)
            }
            group.leave()
        }
        thread.start()
    }
    group.wait()
}

/// Fixed-size results written by worker threads at distinct indices
final class ResultSlots<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [T?]

    init(count: Int) { values = Array(repeating: nil, count: count) }

    subscript(i: Int) -> T? {
        get { lock.lock(); defer { lock.unlock() }; return values[i] }
        set { lock.lock(); values[i] = newValue; lock.unlock() }
    }

    var all: [T?] { lock.lock(); defer { lock.unlock() }; return values }
}

/// Walks a directory tree breadth-first on several threads. Each listed directory costs a
/// network round trip on NFS/SMB, so listing many directories at once hides that latency.
enum ParallelWalker {
    /// A directory waiting to be listed, with caller-defined context passed down the tree
    struct Directory<Context> {
        let url: URL
        /// Relative path from the walk root ("" for the root itself, else "/a/b")
        let relativePath: String
        let context: Context
        /// The directory itself, as it was when listed
        var info: stat? = nil
    }

    /// One entry of a listed directory, with its prefetched resource values
    struct Entry {
        let url: URL
        let name: String
        let relativePath: String
        let values: URLResourceValues?

        var isDirectory: Bool { values?.isDirectory == true }
        var isRegularFile: Bool { values?.isRegularFile == true }
    }

    /// Lists `root` and every directory `visit` returns, using `workers` threads, and blocks
    /// until the whole tree is done. `visit` runs concurrently on worker threads: it must be
    /// thread-safe. Directories that can't be listed are passed to `unreadable`; the root
    /// failing to list throws.
    static func walk<Context>(
        root: URL,
        rootContext: Context,
        keys: [URLResourceKey],
        workers: Int = 16,
        unreadable: @escaping (Directory<Context>, Error) -> Void = { _, _ in },
        visit: @escaping (Directory<Context>, [Entry]) -> [Directory<Context>]
    ) throws {
        // The root is listed up front so that an unreadable root is an error, not a skip
        var rootDir = Directory(url: root, relativePath: "", context: rootContext)
        let rootEntries = try list(&rootDir, keys: keys)
        let queue = WorkQueue<Directory<Context>>()
        queue.push(visit(rootDir, rootEntries))

        let group = DispatchGroup()
        for _ in 0..<max(1, workers) {
            group.enter()
            let thread = Thread {
                while let dir = queue.pop() {
                    var dir = dir
                    do {
                        let entries = try list(&dir, keys: keys)
                        queue.push(visit(dir, entries))
                    } catch {
                        unreadable(dir, error)
                    }
                    queue.finishOne()
                }
                group.leave()
            }
            thread.start()
        }
        group.wait()
    }

    /// The entries of one directory
    static func list<Context>(_ dir: inout Directory<Context>, keys: [URLResourceKey]) throws -> [Entry] {
        let keySet = Set(keys)
        var urls = try FileManager.default.contentsOfDirectory(at: dir.url, includingPropertiesForKeys: keys)
        var info = stat()
        dir.info = dir.url.withUnsafeFileSystemRepresentation { stat($0!, &info) } == 0 ? info : nil
        if !(dir.info.map { isComplete(urls.count, of: $0, at: dir.url) } ?? false) {
            urls += try dotUnderscoreFiles(in: dir.url, beside: urls)
        }
        return urls.map { url in
            let name = url.lastPathComponent
            return Entry(
                url: url,
                name: name,
                relativePath: dir.relativePath + "/" + name,
                values: try? url.resourceValues(forKeys: keySet)
            )
        }
    }

    private static let countingDisks = NSCache<NSNumber, NSNumber>()

    /// APFS and HFS+ keep a folder's number of entries in its link count: a listing that has
    /// them all left no "._" file out, and the folder needn't be read a second time
    private static func isComplete(_ listed: Int, of folder: stat, at url: URL) -> Bool {
        guard Int(folder.st_nlink) == listed + 2 else { return false }
        let disk = NSNumber(value: folder.st_dev)
        if let known = countingDisks.object(forKey: disk) { return known.boolValue }
        let counts = ["apfs", "hfs"].contains(VolumeInfo.fileSystemType(of: url.path))
        countingDisks.setObject(NSNumber(value: counts), forKey: disk)
        return counts
    }

    /// The "._" entries of a folder, which Foundation's listing leaves out. On a disk that keeps
    /// the attributes of "x" in "._x", that disk's own file stays out: it goes wherever x goes.
    private static func dotUnderscoreFiles(in folder: URL, beside listed: [URL]) throws -> [URL] {
        guard let stream = folder.withUnsafeFileSystemRepresentation({ opendir($0!) }) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { closedir(stream) }
        var names: [String] = []
        errno = 0
        while let entry = readdir(stream) {
            // Bytes first: making a String of every name slows large folders
            guard entry.pointee.d_name.0 == 0x2E, entry.pointee.d_name.1 == 0x5F else { continue }
            var raw = entry.pointee.d_name
            names.append(withUnsafeBytes(of: &raw) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) })
        }
        guard errno == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard !names.isEmpty else { return [] }

        // Foundation hides only "._" files: it has already listed "._" folders, links and pipes
        let seen = Set(listed.map { Array($0.lastPathComponent.utf8) })
        // Such a disk takes "._Foo" for foo's attributes, as it takes the two names for one
        let matching = VolumeInfo.storesAttributes(folder.path) ? nil : NameMatching.of(folder.path)
        let beside = matching.map { matching in Set((listed.map(\.lastPathComponent) + names).map(matching.key)) } ?? []
        let prefix = folder.withUnsafeFileSystemRepresentation { String(cString: $0!) } + "/"
        return names.compactMap { name in
            guard !seen.contains(Array(name.utf8)) else { return nil }
            // From the bytes: appendingPathComponent decomposes accented names
            let bytes = Array((prefix + name).utf8)
            let url = CFURLCreateFromFileSystemRepresentation(nil, bytes, bytes.count, false)! as URL
            if let matching, beside.contains(matching.key(String(name.dropFirst(2)))), FileOperations.isAttributeFile(url.path) { return nil }
            return url
        }
    }
}

/// Work queue that knows when no more work can arrive: it is empty and nothing is in progress.
private final class WorkQueue<T>: @unchecked Sendable {
    private let condition = NSCondition()
    private var items: [T] = []
    /// Items queued or being processed
    private var outstanding = 0

    func push(_ newItems: [T]) {
        guard !newItems.isEmpty else { return }
        condition.lock()
        items.append(contentsOf: newItems)
        outstanding += newItems.count
        condition.broadcast()
        condition.unlock()
    }

    /// Next item, or nil once the walk is complete
    func pop() -> T? {
        condition.lock(); defer { condition.unlock() }
        while items.isEmpty && outstanding > 0 { condition.wait() }
        return items.isEmpty ? nil : items.removeLast()
    }

    func finishOne() {
        condition.lock()
        outstanding -= 1
        if outstanding == 0 { condition.broadcast() }
        condition.unlock()
    }
}
