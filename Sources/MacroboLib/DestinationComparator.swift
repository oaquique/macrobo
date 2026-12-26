import Foundation

/// Outcome of comparing one source file with its destination counterpart
enum CompareVerdict: Sendable, Equatable {
    /// Destination is missing or differs: copy the file
    case copy
    /// Destination is identical (or excluded by --exclude-older): skip the file
    case skip
    /// Checksum mode, same size but different mtime: the contents must be compared.
    /// `skipIfDifferent` is true when --exclude-older would skip the file anyway.
    case checksum(skipIfDifferent: Bool)
}

typealias Attributes = (size: UInt64, modificationDate: Date)

/// Comparison settings taken from CopyOptions
struct CompareSettings: Sendable {
    var includeSame: Bool
    var checksum: Bool
    var excludeOlder: Bool
    /// --checksum-full: equal dates don't stand for equal contents
    var full = false
    /// How each destination folder's disk keeps dates
    var rules: DestinationRules? = nil
}

/// Thread-safe work counter shared by the compare workers and the progress poller
final class ScanCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var nextIndex = 0
    private var completedCount = 0
    private var copyCount = 0

    /// Claims the next chunk of indices, or nil when all work is handed out
    func claim(chunk: Int, limit: Int) -> Range<Int>? {
        lock.lock(); defer { lock.unlock() }
        guard nextIndex < limit else { return nil }
        let end = min(nextIndex + chunk, limit)
        defer { nextIndex = end }
        return nextIndex..<end
    }

    func finish(count: Int, toCopy: Int) {
        lock.lock(); defer { lock.unlock() }
        completedCount += count
        copyCount += toCopy
    }

    var snapshot: (completed: Int, toCopy: Int) {
        lock.lock(); defer { lock.unlock() }
        return (completedCount, copyCount)
    }
}

/// Paths gathered by worker threads
final class PathCollector<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []

    func add(_ path: T) {
        lock.lock(); defer { lock.unlock() }
        items.append(path)
    }

    var paths: [T] {
        lock.lock(); defer { lock.unlock() }
        return items
    }
}

/// Fixed-size result buffer written by the workers at distinct indices
private final class VerdictBuffer: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<CompareVerdict>
    let count: Int

    init(count: Int) {
        self.count = count
        pointer = UnsafeMutablePointer<CompareVerdict>.allocate(capacity: count)
        pointer.initialize(repeating: .copy, count: count)
    }

    deinit {
        pointer.deinitialize(count: count)
        pointer.deallocate()
    }

    func toArray() -> [CompareVerdict] {
        Array(UnsafeBufferPointer(start: pointer, count: count))
    }
}

/// Decides which source files need copying, using one metadata call per destination file
/// (two for a skipped file: the second looks for a leftover partial file)
/// and running the comparisons in parallel (each one is a network round trip on NFS/SMB).
enum DestinationComparator {
    /// Number of concurrent metadata lookups during the scan
    static let defaultWorkerCount = 16
    /// A destination folder with this many files to compare is listed once
    static let listedFolderSize = 16
    private static let chunkSize = 32

    /// Size and mtime of the destination, or nil if it doesn't exist.
    /// Matches the previous FileManager semantics: existence follows symlinks
    /// (fileExists), attributes describe the item itself (attributesOfItem).
    ///
    /// The path goes through `fileSystemRepresentation`, as FileManager does, so names are
    /// passed in decomposed (NFD) form. Byte-exact servers (NFS) store what macOS wrote,
    /// which is NFD: passing a composed (NFC) String straight to lstat misses those files.
    static func destinationAttributes(atPath path: String) -> Attributes? {
        URL(fileURLWithPath: path).withUnsafeFileSystemRepresentation { fsPath in
            guard let fsPath else { return nil }
            var st = stat()
            // A link or a folder there is never a copy of a file
            guard Darwin.lstat(fsPath, &st) == 0, ![S_IFLNK, S_IFDIR].contains(st.st_mode & S_IFMT) else { return nil }
            // As Foundation builds a listed date, so both compare paths see the same one
            let mtime = Date(timeIntervalSinceReferenceDate: TimeInterval(st.st_mtimespec.tv_sec - Int(kCFAbsoluteTimeIntervalSince1970))
                             + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000)
            return (UInt64(st.st_size), mtime)
        }
    }

    /// Size and date of the files of a destination folder, by name. Links, folders and names not
    /// here are looked up one by one: a listing is never taken to say that something is missing.
    private static func listing(_ folder: String) -> [[UInt8]: Attributes] {
        var dir = ParallelWalker.Directory(url: URL(fileURLWithPath: folder, isDirectory: true), relativePath: "", context: ())
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let entries = try? ParallelWalker.list(&dir, keys: keys) else { return [:] }
        return Dictionary(entries.compactMap { entry in
            guard entry.isRegularFile, let size = entry.values?.fileSize, let date = entry.values?.contentModificationDate else { return nil }
            return (Array(entry.name.utf8), (UInt64(size), date))
        }) { first, _ in first }
    }

    /// The name's bytes as `destinationAttributes` passes them to the system
    private static func nameBytes(_ name: String) -> [UInt8] {
        if name.utf8.allSatisfy({ $0 < 0x80 }) { return Array(name.utf8) }
        return URL(fileURLWithPath: "/" + name).withUnsafeFileSystemRepresentation { path in
            path.map { Array(UnsafeBufferPointer(start: UnsafeRawPointer($0 + 1).assumingMemoryBound(to: UInt8.self), count: strlen($0) - 1)) } ?? []
        }
    }

    /// How far apart two dates of the same file can be on a disk of this type
    static func timeTolerance(on type: String, destination: Date) -> TimeInterval {
        if FileOperations.isFAT(type) { return 2 }
        // Whole seconds: the disk or the server keeps no fraction
        return destination.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1) == 0 ? 1 : 0.011
    }

    /// Compares one source file with its destination
    static func verdict(
        for file: FileInfo, destinationPath: String, settings: CompareSettings, listed: Attributes? = nil
    ) -> CompareVerdict {
        if let target = file.linkTarget {
            // A link is up to date when it points to the same place
            guard let there = FileOperations.info(destinationPath) else { return .copy }
            if !settings.includeSame, FileOperations.linkTarget(destinationPath) == target { return .skip }
            let thereDate = Date(timeIntervalSince1970: TimeInterval(there.st_mtimespec.tv_sec))
            return settings.excludeOlder && file.modificationDate.map { $0 <= thereDate } == true ? .skip : .copy
        }
        guard let dest = listed ?? destinationAttributes(atPath: destinationPath) else { return .copy }

        // Its attributes couldn't be set, so the copy isn't complete
        if dest.modificationDate == FileOperations.unfinishedDate { return .copy }

        let type = settings.rules?.of((file.relativePath as NSString).deletingLastPathComponent).type ?? ""
        let sourceDate = (file.modificationDate ?? FileOperations.modificationDate(at: file.url))
            .map { FileOperations.storable($0, on: type) }

        // Identical: same size, and dates as close as the destination's disk keeps them
        if !settings.includeSame, !settings.full, let sourceDate,
           file.size == dest.size,
           abs(sourceDate.timeIntervalSince(dest.modificationDate)) < timeTolerance(on: type, destination: dest.modificationDate) {
            return .skip
        }

        // --exclude-older: skip unless the source is strictly newer (unknown date counts as newer)
        let excludedAsOlder = settings.excludeOlder && !(sourceDate.map { $0 > dest.modificationDate } ?? true)

        if !settings.includeSame && settings.checksum && file.size == dest.size {
            return .checksum(skipIfDifferent: excludedAsOlder)
        }
        return excludedAsOlder ? .skip : .copy
    }

    /// Compares every candidate on `workerCount` threads. Results keep the candidates' order.
    static func compareAll(
        _ candidates: [FileInfo],
        destinationBase: String,
        settings: CompareSettings,
        workerCount: Int = defaultWorkerCount,
        listedFolderSize: Int = listedFolderSize,
        counter: ScanCounter,
        leftovers: PathCollector<String>? = nil,
        absent: Set<String> = []
    ) async -> [CompareVerdict] {
        let total = candidates.count
        guard total > 0 else { return [] }

        let buffer = VerdictBuffer(count: total)
        // True when the file is to be copied
        let compare: @Sendable (Int, Attributes?) -> Bool = { index, listed in
            let file = candidates[index]
            let destinationPath = destinationBase + file.relativePath
            // In a folder that isn't there (a dry run leaves a link in its place) nothing is looked up
            let folder = file.relativePath[..<(file.relativePath.utf8.lastIndex(of: 0x2F) ?? file.relativePath.startIndex)]
            let result = !absent.isEmpty && absent.contains(String(folder)) ? .copy
                : verdict(for: file, destinationPath: destinationPath, settings: settings, listed: listed)
            buffer.pointer[index] = result
            // A skipped file is complete at the destination, so a partial file
            // beside it is left over from an interrupted copy
            if result == .skip, let leftovers,
               let partial = FileOperations.leftoverPartial(forDestination: destinationPath) {
                leftovers.add(partial)
            }
            return result == .copy
        }

        // Dedicated threads: these calls block on network I/O, which must not tie up Swift's
        // cooperative thread pool.
        return await runOnThread {
            var folders: [String: [Int]] = [:]
            // Too few files in all means no folder is large enough
            if total >= listedFolderSize {
                for (index, file) in candidates.enumerated() {
                    folders[String(file.relativePath[..<(file.relativePath.utf8.lastIndex(of: 0x2F) ?? file.relativePath.startIndex)]), default: []].append(index)
                }
            }
            let large = folders.filter { $0.value.count >= listedFolderSize }.map { $0 }
            let found = ResultSlots<[Int]>(count: large.count)
            parallelForEach(count: large.count, workers: workerCount) { i in
                let listed = listing(destinationBase + large[i].key)
                var settled: [Int] = []
                var toCopy = 0
                for index in large[i].value {
                    guard let attributes = listed[nameBytes((candidates[index].relativePath as NSString).lastPathComponent)] else { continue }
                    if compare(index, attributes) { toCopy += 1 }
                    settled.append(index)
                }
                found[i] = settled
                counter.finish(count: settled.count, toCopy: toCopy)
            }
            let settled = Set(found.all.flatMap { $0 ?? [] })
            let rest = settled.isEmpty ? Array(0..<total) : (0..<total).filter { !settled.contains($0) }
            parallelForEach(count: (rest.count + chunkSize - 1) / chunkSize, workers: workerCount) { _ in
                guard let range = counter.claim(chunk: chunkSize, limit: rest.count) else { return }
                var toCopy = 0
                for index in rest[range] where compare(index, nil) { toCopy += 1 }
                counter.finish(count: range.count, toCopy: toCopy)
            }
            return buffer.toArray()
        }
    }
}
