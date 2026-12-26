import Foundation

/// One file or folder at the destination that isn't in the source, with everything under it
struct ExtraItem: Sendable {
    var url: URL
    /// Relative path from the destination root ("/a/b")
    var relativePath: String
    let isDirectory: Bool
    /// Files inside (folders only), relative paths, for counting and logging
    var innerFiles: [String] = []
    /// Folders inside (folders only), relative paths, deepest first
    var innerFolders: [String] = []
    var aside = false
    var isInTheWay = false
    var isOtherName = false

    var fileCount: Int { isDirectory ? innerFiles.count : 1 }
    var folderCount: Int { isDirectory ? innerFolders.count + 1 : 0 }
}

/// Collects extras found by the destination walk's worker threads
private final class ExtraCollector: @unchecked Sendable {
    private let lock = NSLock()
    /// Extra items whose parent is kept, by relative path
    private(set) var tops: [String: ExtraItem] = [:]
    /// Everything inside an extra folder, with the extra folder it belongs to
    private(set) var inner: [(top: String, path: String, isDir: Bool)] = []

    func add(tops newTops: [ExtraItem], inner newInner: [(top: String, path: String, isDir: Bool)]) {
        lock.lock(); defer { lock.unlock() }
        for item in newTops { tops[item.relativePath] = item }
        inner.append(contentsOf: newInner)
    }
}

private struct DestinationGone: Error {}
private struct FolderFailure: Error { let error: Error }

/// Core copy engine with multi-threaded file operations
public actor CopyEngine {
    private let options: CopyOptions
    private let logger: Logger
    private let progress: ProgressReporter
    private let rateLimiter: RateLimiter?
    private var result = CopyResult()
    private let resolvedSourcePath: String
    private let resolvedDestPath: String
    /// The destination folder as it was when the run started: a disk can disconnect meanwhile
    private var root: stat?
    private var names = DestinationRules("/")
    private var leftoverFolders: Set<String> = []
    private nonisolated let neighbors = NSRecursiveLock()
    private nonisolated let attributeDisks = NSCache<NSNumber, NSNumber>()
    private var printedChecksumLine = false

    /// For tests: runs between the compare and the copy
    private var beforeCopy: (@Sendable () -> Void)?
    func setBeforeCopy(_ hook: @escaping @Sendable () -> Void) { beforeCopy = hook }

    /// Concurrent directory listings and metadata lookups (network round trips)
    private static let walkWorkers = 16
    /// Concurrent checksums. Sampled checks are bound by network round trips: measured on an
    /// SMB share, 16 at a time ran 2.4x faster than 4, and 32 barely faster than 16.
    private static let checksumWorkers = 16

    public init(options: CopyOptions, logger: Logger, progress: ProgressReporter) {
        self.options = options
        self.logger = logger
        self.progress = progress
        self.rateLimiter = options.bandwidthLimit > 0 ? RateLimiter(bytesPerSecond: options.bandwidthLimit) : nil
        // Read the umask now, before any copy threads start
        _ = FileOperations.defaultFileMode
        // Resolve symlinks using realpath for consistent path handling
        self.resolvedSourcePath = Self.realPath(options.source.path) ?? options.source.path
        // For destination, resolve the parent directory (which should exist) and append the name
        let destParent = options.destination.deletingLastPathComponent().path
        let resolvedParent = Self.realPath(destParent) ?? destParent
        self.resolvedDestPath = (resolvedParent as NSString).appendingPathComponent(options.destination.lastPathComponent)
    }

    /// Resolves a path to its real path, following all symlinks
    private static func realPath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// --purge on its own deletes extras without copying; --mirror copies and deletes
    private var copies: Bool { options.mirror || !options.purge }
    private var deletes: Bool { (options.mirror || options.purge) && !options.excludeExtra }
    private var deleteVerb: String { options.mirror ? "mirroring" : "purging" }

    /// Runs the copy operation
    public func run() async throws -> CopyResult {
        try options.validate()

        // Open logger - ensure it's always closed, even on error
        try await logger.open()

        do {
            await logger.info("Source: \(options.source.path)")
            await logger.info("Destination: \(options.destination.path)")
            if options.mirror {
                await logger.info("Mode: Mirror (copy + purge)")
            } else if options.purge {
                await logger.info("Mode: Delete extras only (nothing is copied)")
            }
            if options.dryRun {
                await logger.info("Dry run: nothing will be changed.")
            }
            await logger.info("")

            result.isDryRun = options.dryRun
            result.showsCopies = copies
            result.showsDeletes = deletes

            try ensureDestinationExists()
            if result.directoriesCreated > 0 {
                await logger.logOperation(.directoryCreated(path: options.destination))
            }
            var info = stat()
            if stat(options.destination.path, &info) == 0 { root = info }
            names = DestinationRules(Self.realPath(options.destination.path) ?? resolvedDestPath)

            if options.dryRun, root != nil, let reason = destinationProblem() {
                let error = MacroboError.cannotWriteDestination(path: options.destination.path, reason: reason, unmountedVolume: false)
                await recordFailure(options.destination, error, relativePath: options.destination.path)
            }
            let source = try await listSource()
            let real = Self.realPath(options.destination.path) ?? resolvedDestPath
            if let log = options.logFile.flatMap({ Self.realPath($0.path) }), log.hasPrefix(real + "/") {
                let key = { (path: String) in self.names.root.matching.key(path) }
                let inside = key(String(log.dropFirst(real.count)))
                if copies, source.files.contains(where: { key($0.relativePath) == inside }) {
                    throw MacroboError.refused("Can't use \(log) as the log: it isn't a macrobo log, and it would be overwritten. Use --log-append or another name.")
                }
            }
            if deletes {
                try guardEmptySource(source)
            }
            var extras = DestinationCheck(items: [], totalItems: 0)
            var opened = Folders()
            if deletes && result.stopReason == nil {
                extras = await checkDestination(source)
                try guardMassDelete(extras)
                if options.mirror && !options.dryRun {
                    let paths = extras.renames.map(\.0) + extras.items.filter(\.isInTheWay).map(\.relativePath)
                    await openForWriting(Set(paths.map(Self.parent)), &opened)
                    await makeWay(&extras)
                }
                for (path, isFolder) in extras.blocked {
                    let there = options.destination.path + path
                    await recordFailure(URL(fileURLWithPath: there), isFolder ? MacroboError.cannotCreateFolder(path: there, reason: "a file with that name is there") : .folderInTheWay(there), relativePath: path)
                }
            }

            if copies {
                var folders = await prepareFolders(source, blocked: Set(extras.blocked.map(\.0)))
                folders.changed.formUnion(opened.changed)
                let (candidates, clashes, stay) = NameClashes.resolve(
                    source.files, folders: source.directoryRelativePaths,
                    unreadable: source.unreadableDirectories.map(\.relativePath), leftOut: source.leftOutNames,
                    rules: names.of
                )
                var respelled = candidates.filter { folders.blocked.isEmpty || !folders.blocked.contains(Self.parent($0.relativePath)) && !folders.blocked.contains($0.relativePath) }.map { file -> FileInfo in
                    var file = file
                    file.staysInSource = stay.contains(file.relativePath)
                    if !folders.spelled.isEmpty, let spelled = folders.spelled[Self.parent(file.relativePath)] { file.relativePath = spelled + "/" + file.url.lastPathComponent }
                    return file
                }
                var toCopy = await compare(&respelled, clashes: clashes.count, missing: folders.missing)
                let moves = options.moveFiles || options.moveAll
                let failedBefore = result.filesFailed
                if moves {
                    let different = await deleteIdenticalSources(respelled, copying: toCopy)
                    if !different.isEmpty {
                        toCopy = (toCopy + different).sorted { $0.relativePath < $1.relativePath }
                    }
                }
                await reportNameClashes(clashes)
                let paths = toCopy.map(\.relativePath) + folders.missing + extras.items.map(\.relativePath)
                var written = Set(paths.map(Self.parent))
                written.formUnion(leftoverFolders)
                await openForWriting(written.subtracting(folders.missing), &folders)
                await createMissingFolders(folders, copying: toCopy)
                let unchanged = respelled.count - toCopy.count - (result.filesFailed - failedBefore)
                if options.dryRun {
                    await listWouldCopy(toCopy, unchanged: unchanged, behindLinks: folders.linked)
                } else if !toCopy.isEmpty {
                    // Nothing to copy needs no copy block: "Compared ... 0 to copy" already says so
                    result.filesSkipped += unchanged
                    beforeCopy?()
                    let copied = await copyPhase(toCopy)
                    if options.verify && !copied.isEmpty {
                        await verifyFiles(copied)
                    }
                } else {
                    result.filesSkipped += unchanged
                }
                await deleteOrKeep(extras, source: source)
                await applyFolderAttributes(folders, written: written)
                if moves && options.moveAll && !options.dryRun && result.stopReason == nil {
                    await removeEmptySourceFolders(source, spelled: folders.spelled, blocked: folders.blocked)
                }
            } else {
                await deleteOrKeep(extras, source: source)
            }

            await progress.summarize()
            result.finish()
            await logger.logSummary(result)
            await logger.close()
            return result
        } catch {
            if case MacroboError.massDeleteBlocked = error { await logger.writeLogOnly("ERROR: \(error.localizedDescription)") }
            // A run stopped after copying (a guard) still reports what it did
            if result.filesCopied + result.filesFailed > 0 { await progress.summarize() }
            await logger.close()
            throw error
        }
    }

    // MARK: - Destination

    /// A disconnected disk can leave its mount folder behind: files would land on this Mac
    private func destinationIsGone() -> Bool {
        guard Self.isGone(options.destination.path, since: root) else { return false }
        result.stopReason = "The destination disappeared during the run. The rest wasn't copied or deleted."
        return true
    }

    private static func isGone(_ path: String, since before: stat?) -> Bool {
        guard let before else { return false }
        var now = stat()
        guard stat(path, &now) == 0 else { return errno == ENOENT }
        return now.st_dev != before.st_dev || now.st_ino != before.st_ino
    }

    /// Ensures the destination directory exists and can be opened
    private func ensureDestinationExists() throws {
        let path = options.destination.path
        switch VolumeInfo.directoryProblem(at: path) {
        case nil:
            // Stop now rather than fail on every file (an unmounted share's leftover folder)
            if !options.dryRun, let reason = destinationProblem() {
                throw MacroboError.cannotWriteDestination(
                    path: path, reason: reason, unmountedVolume: VolumeInfo.isUnderUnmountedVolumeFolder(path)
                )
            }
            return
        case .notDirectory:
            throw MacroboError.cannotOpen(role: "destination", path: path, reason: "Not a directory", networkType: nil)
        case .unreadable(let reason):
            throw MacroboError.cannotOpen(
                role: "destination", path: path, reason: reason,
                networkType: VolumeInfo.networkFileSystemType(of: path)
            )
        case .missing:
            if options.dryRun { return }
            do {
                try FileManager.default.createDirectory(at: options.destination, withIntermediateDirectories: true)
                result.record(.directoryCreated(path: options.destination))
            } catch {
                throw MacroboError.cannotCreateDestination(
                    path: path, reason: Self.reason(for: error),
                    unmountedVolume: VolumeInfo.isUnderUnmountedVolumeFolder(path)
                )
            }
        }
    }

    /// Why the destination can't be written. A read-only or locked folder of this user's, made so
    /// by a source folder like it, doesn't count: it is opened for the run, as subfolders are
    private func destinationProblem() -> String? {
        let path = options.destination.path
        guard let reason = VolumeInfo.writeProblem(at: path) else { return nil }
        guard copies, access(path, W_OK) != 0, errno != EROFS,
              let there = FileOperations.info(path), there.st_uid == geteuid(),
              let source = FileOperations.info(resolvedSourcePath) else { return reason }
        let opens = options.keepsPermissions && (source.st_mode | there.st_mode) & 0o200 == 0
            || source.st_flags & FileOperations.lockFlags != 0 && there.st_flags & FileOperations.lockFlags != 0
            || FileOperations.hasAccessList(resolvedSourcePath) && FileOperations.hasAccessList(path)
        return opens ? nil : reason
    }

    /// The system's short reason for a file error ("Permission denied"), not Foundation's sentence
    static func reason(for error: Error) -> String {
        // macrobo's own wrapper: the system's reason is inside
        if case MacroboError.copyFailed(_, let inner) = error { return reason(for: inner) }
        if case MacroboError.deleteFailed(_, let inner) = error { return reason(for: inner) }
        let ns = error as NSError
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
            return String(cString: strerror(Int32(underlying.code)))
        }
        if ns.domain == NSPOSIXErrorDomain {
            return String(cString: strerror(Int32(ns.code)))
        }
        return ns.localizedDescription
    }

    // MARK: - Steps

    /// Starts the live line of a step; `detail` is read 10 times a second from worker counters
    private func startStep(
        id: String, name: String,
        _ detail: @escaping @Sendable () -> (String, [String: Int])?  // nil: nothing to show yet
    ) -> Task<Void, Never> {
        let progress = self.progress
        return Task.detached {
            while !Task.isCancelled {
                if let (text, counts) = detail() {
                    await progress.stepRunning(id: id, name: name, detail: text, counts: counts)
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    /// Stops the live line and prints the finished step on screen and in the log
    private func finishStep(
        _ ticker: Task<Void, Never>, id: String, name: String, detail: String,
        counts: [String: Int], since start: Date, printed: Bool = true
    ) async {
        ticker.cancel()
        await ticker.value
        let seconds = Date().timeIntervalSince(start)
        await progress.stepDone(id: id, name: name, detail: detail, seconds: seconds, counts: counts, printed: printed)
        guard printed else { return }
        await logger.writeLogOnly(formatStepLine(mark: "", name: name, detail: detail, seconds: seconds))
    }

    // MARK: - Listing the source

    private func listSource() async throws -> SourceEnumeration {
        let counts = LiveCounts(slots: 2)
        let start = Date()
        let ticker = startStep(id: "list_source", name: "Listing source") {
            let c = counts.all
            return ("\(formatCount(c[0], "file")), \(formatCount(c[1], "folder"))", ["files": c[0], "folders": c[1]])
        }

        let sourceURL = FileOperations.info(options.source.path).map { $0.st_mode & S_IFMT } == S_IFLNK ? URL(fileURLWithPath: resolvedSourcePath) : options.source
        let skipHidden = options.skipHidden
        let excludeDirs = options.excludeDirectories
        let excludeFiles = options.excludeFiles
        let includeFiles = options.includeFiles
        let minSize = options.minFileSize
        let maxSize = options.maxFileSize
        let workers = Self.walkWorkers
        let listing: Result<SourceEnumeration, Error> = await runOnThread {
            Result {
                try FileEnumerator.enumerateSource(
                    source: sourceURL, skipHidden: skipHidden, excludeDirs: excludeDirs,
                    excludeFiles: excludeFiles, includeFiles: includeFiles,
                    minSize: minSize, maxSize: maxSize, counts: counts, workers: workers
                )
            }
        }

        var enumeration: SourceEnumeration
        switch listing {
        case .success(let value):
            enumeration = value
        case .failure(let error):
            ticker.cancel()
            await ticker.value
            throw MacroboError.cannotOpen(
                role: "source", path: options.source.path, reason: Self.reason(for: error),
                networkType: VolumeInfo.networkFileSystemType(of: options.source.path)
            )
        }

        leaveOut(&enumeration)
        let files = enumeration.files.count
        let folders = enumeration.directoryRelativePaths.count
        await finishStep(
            ticker, id: "list_source", name: "Listed source",
            detail: "\(formatCount(files, "file")), \(formatCount(folders, "folder"))",
            counts: ["files": files, "folders": folders], since: start
        )
        for dir in enumeration.unreadableDirectories {
            let path = options.source.path + dir.relativePath
            await recordFailure(URL(fileURLWithPath: path), Self.unreadable(path, dir.reason), relativePath: dir.relativePath)
        }
        for path in enumeration.specialFiles {
            await logger.warning("Skipped \(options.source.path + path): it's not a file, folder or link")
            result.filesSkipped += 1
        }
        for path in enumeration.partialFiles {
            await logger.warning("Skipped \(options.source.path + path): it's a partial file from an interrupted copy")
        }
        return enumeration
    }

    private func leaveOut(_ source: inout SourceEnumeration) {
        let inside = options.nestedDestination
        let log = options.logFile.flatMap { Self.realPath($0.path) }
            .flatMap { $0.hasPrefix(resolvedSourcePath + "/") ? String($0.dropFirst(resolvedSourcePath.count)) : nil }
        guard inside != nil || log != nil else { return }
        func isOut(_ path: String) -> Bool {
            path == log || inside.map { path == $0 || path.utf8.starts(with: ($0 + "/").utf8) } == true
        }
        source = SourceEnumeration(
            files: source.files.filter { !isOut($0.relativePath) }, directoryRelativePaths: source.directoryRelativePaths.filter { !isOut($0) },
            unreadableDirectories: source.unreadableDirectories.filter { !isOut($0.relativePath) },
            specialFiles: source.specialFiles.filter { !isOut($0) }, partialFiles: source.partialFiles.filter { !isOut($0) },
            leftOutNames: source.leftOutNames + (log.map { [$0] } ?? []), folderInfo: source.folderInfo
        )
    }

    private static func unreadable(_ path: String, _ reason: String) -> MacroboError {
        .refused("Can't read \(path): \(reason). Nothing will be deleted in this run.")
    }

    /// The folder of "/a/b" ("" for the root), without NSString: it shows with thousands of files
    private static func parent(_ path: String) -> String {
        String(path[..<(path.utf8.lastIndex(of: 0x2F) ?? path.startIndex)])
    }

    // MARK: - Comparing

    static func storedName(_ name: String, among names: [String], matching: NameMatching) -> String? {
        let same = names.filter { matching.key($0) == matching.key(name) }
        return same.contains { $0.precomposedStringWithCanonicalMapping == name.precomposedStringWithCanonicalMapping } ? nil : same.first
    }

    /// Decides which source files need copying: a parallel metadata compare, then content
    /// checksums for same-size files when --checksum is on.
    private func compare(_ candidates: inout [FileInfo], clashes: Int = 0, missing absent: Set<String>) async -> [FileInfo] {
        let settings = CompareSettings(
            includeSame: options.includeSame,
            checksum: options.checksum || options.checksumFull,
            excludeOlder: options.excludeOlder,
            full: options.checksumFull,
            rules: names
        )
        let total = candidates.count
        let counter = ScanCounter()
        let start = Date()
        let ticker = startStep(id: "compare", name: "Comparing") {
            let s = counter.snapshot
            var text = "\(formatCount(s.completed)) of \(formatCount(total, "file")), \(formatCount(s.toCopy)) to copy"
            if let left = formatTimeLeft(elapsed: Date().timeIntervalSince(start), done: Double(s.completed), total: Double(total)) {
                text += ", \(left)"
            }
            return (text, ["checked": s.completed, "total": total, "to_copy": s.toCopy])
        }
        let leftovers = PathCollector<String>()
        var verdicts = await DestinationComparator.compareAll(
            candidates,
            destinationBase: options.destination.path,
            settings: settings,
            counter: counter,
            leftovers: leftovers,
            // A real run looks every file up: a folder's lookup can fail for a moment
            absent: options.dryRun ? absent : []
        )

        // A share can say a name stored in other capitals is missing: the folder's listing knows
        let missing = verdicts.indices.filter { if case .copy = verdicts[$0] { return true }; return false }
        let renamed = await respell(&candidates, at: missing, absent: absent)
        if !renamed.isEmpty {
            let again = await DestinationComparator.compareAll(
                renamed.map { candidates[$0] }, destinationBase: options.destination.path,
                settings: settings, counter: ScanCounter(), leftovers: leftovers
            )
            for (i, verdict) in zip(renamed, again) { verdicts[i] = verdict }
        }
        var toCopy: [FileInfo] = []
        var toChecksum: [(file: FileInfo, skipIfDifferent: Bool)] = []
        for (file, verdict) in zip(candidates, verdicts) {
            switch verdict {
            case .skip: continue
            case .copy: toCopy.append(file)
            case .checksum(let skipIfDifferent): toChecksum.append((file, skipIfDifferent))
            }
        }
        // Files left out for name clashes were still compared by name: count them in the total
        var detail = "\(formatCount(total + clashes, "file")), \(formatCount(toCopy.count)) to copy"
        if !toChecksum.isEmpty {
            detail += ", \(formatCount(toChecksum.count)) to checksum"
        }
        if clashes > 0 {
            detail += ", \(formatCount(clashes, "name clash", "name clashes"))"
        }
        await finishStep(
            ticker, id: "compare", name: "Compared", detail: detail,
            counts: ["checked": total + clashes, "to_copy": toCopy.count, "to_checksum": toChecksum.count, "name_clashes": clashes],
            since: start
        )

        if !toChecksum.isEmpty {
            toCopy += await checksumPass(toChecksum, leftovers: leftovers)
            printedChecksumLine = true
            // Keep the copy order stable (source order)
            toCopy.sort { $0.relativePath < $1.relativePath }
        }
        await removeLeftoverPartials(leftovers.paths.sorted())
        return toCopy
    }

    private func respell(_ files: inout [FileInfo], at indices: [Int], absent: Set<String>) async -> [Int] {
        var byFolder: [String: [Int]] = [:]
        for i in indices { byFolder[Self.parent(files[i].relativePath), default: []].append(i) }
        let listed = await listings(byFolder.keys.filter { !absent.contains($0) && names.of($0).matching.ignoresCapitals }, exact: true)
        var changed: [Int] = []
        for (folder, stored) in listed {
            let matching = names.of(folder).matching
            let byKey = Dictionary(grouping: stored.values, by: matching.key)
            for i in byFolder[folder]! {
                let name = (files[i].relativePath as NSString).lastPathComponent
                guard let found = Self.storedName(name, among: byKey[matching.key(name)] ?? [], matching: matching) else { continue }
                files[i].relativePath = (folder == "/" ? "" : folder) + "/" + found
                changed.append(i)
            }
        }
        return changed
    }

    private func listings(_ folders: [String], exact: Bool = false) async -> [String: [String: String]] {
        let destBase = options.destination.path, names = self.names
        let slots = ResultSlots<[String: String]>(count: folders.count)
        await runOnThread {
            parallelForEach(count: folders.count, workers: Self.walkWorkers) { i in
                slots[i] = FileOperations.namesByKey(in: destBase + folders[i], matching: exact ? .exact : names.of(folders[i]).matching)
            }
        }
        return Dictionary(zip(folders, slots.all.map { $0 ?? [:] })) { first, _ in first }
    }

    /// Removes partial files left by interrupted copies of files now complete at the
    /// destination. A file that is copied again replaces its own partial file instead.
    private func removeLeftoverPartials(_ paths: [String]) async {
        guard !paths.isEmpty else { return }
        let root = options.destination.path
        if options.dryRun {
            for path in paths {
                let relative = String(path.dropFirst(root.count + 1))
                await progress.wouldChange("delete", path: relative)
                await logger.writeLogOnly("  WOULD DELETE: \(relative) (leftover partial file)")
            }
            result.wouldRemoveLeftovers = paths.count
            return
        }

        let counts = LiveCounts(slots: 1)
        let start = Date()
        let ticker = startStep(id: "remove_leftovers", name: "Removing leftovers") {
            let done = counts.get(0)
            return ("\(formatCount(done)) of \(formatCount(paths.count, "partial file"))", ["removed": done, "total": paths.count])
        }
        let failures = ResultSlots<String>(count: paths.count)
        await runOnThread {
            parallelForEach(count: paths.count, workers: Self.walkWorkers) { i in
                do {
                    try FileManager.default.removeItem(atPath: paths[i])
                    counts.add(0)
                } catch {
                    if (error as NSError).code == NSFileNoSuchFileError { counts.add(0); return }
                    failures[i] = Self.reason(for: error)
                }
            }
        }
        leftoverFolders = Set(paths.map { String(($0 as NSString).deletingLastPathComponent.dropFirst(root.count)) })
        var removed = 0
        for (i, reason) in failures.all.enumerated() {
            if let reason {
                await logger.warning("Couldn't remove the leftover partial file \(paths[i]): \(reason)")
            } else {
                removed += 1
                await logger.writeLogOnly("  DELETE: \(paths[i]) (leftover partial file)")
            }
        }
        var detail = "\(formatCount(removed, "partial file")) from interrupted copies"
        if removed < paths.count { detail += ", \(formatCount(paths.count - removed)) failed" }
        await finishStep(
            ticker, id: "remove_leftovers", name: "Removed leftovers", detail: detail,
            counts: ["removed": removed, "failed": paths.count - removed], since: start
        )
    }

    /// Compares contents of same-size files on several threads (samples, or every byte with
    /// --checksum-full). Returns the files whose contents changed.
    private func checksumPass(_ items: [(file: FileInfo, skipIfDifferent: Bool)], leftovers: PathCollector<String>) async -> [FileInfo] {
        let total = items.count
        let totalBytes = items.reduce(0) { $0 + Int($1.file.size) }
        let counts = LiveCounts(slots: 3) // checked, changed, bytes checked
        let start = Date()
        let ticker = startStep(id: "checksum", name: "Checksumming") {
            let c = counts.all
            var text = "\(formatCount(c[0])) of \(formatCount(total, "file")), \(formatCount(c[1])) changed"
            // Estimated from bytes, since file sizes vary widely
            if let left = formatTimeLeft(elapsed: Date().timeIntervalSince(start), done: Double(c[2]), total: Double(totalBytes)) {
                text += ", \(left)"
            }
            return (text, ["checked": c[0], "total": total, "changed": c[1]])
        }

        // Once contents are proven identical, give the destination the source's modification
        // time, so later runs match on size and time and don't checksum the file again
        let stampTimes = options.keepsTimestamps && !options.dryRun
        let destBase = options.destination.path
        let changed = ResultSlots<Bool>(count: total)
        let full = options.checksumFull, names = self.names
        await runOnThread {
            parallelForEach(count: total, workers: Self.checksumWorkers) { i in
                let item = items[i]
                let destURL = URL(fileURLWithPath: destBase + item.file.relativePath)
                let identical = FileOperations.areFileContentsIdentical(
                    source: item.file.url, destination: destURL, sourceSize: item.file.size, full: full
                )
                if identical, stampTimes, let sourceDate = item.file.modificationDate {
                    let date = FileOperations.storable(sourceDate, on: names.of((item.file.relativePath as NSString).deletingLastPathComponent).type)
                    if DestinationComparator.destinationAttributes(atPath: destURL.path)?.modificationDate != date {
                        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: destURL.path)
                    }
                }
                if identical, let partial = FileOperations.leftoverPartial(forDestination: destURL.path) {
                    leftovers.add(partial)
                }
                let copy = !identical && !item.skipIfDifferent
                changed[i] = copy
                counts.add(0)
                counts.add(2, Int(item.file.size))
                if copy { counts.add(1) }
            }
        }

        let flags = changed.all
        let result = items.indices.filter { flags[$0] == true }.map { items[$0].file }
        await finishStep(
            ticker, id: "checksum", name: "Checksummed",
            detail: "\(formatCount(total, "file")), \(formatCount(result.count)) changed",
            counts: ["checked": total, "changed": result.count], since: start
        )
        return result
    }

    // MARK: - Copying

    private func reportNameClashes(_ clashes: [NameClash]) async {
        guard !clashes.isEmpty else { return }
        result.nameClashes = clashes
        result.nameClashReason = names.root.matching.reason
        for clash in clashes {
            let path = String(clash.path.dropFirst())
            let sameAs = String(clash.sameAs.dropFirst())
            await progress.nameClash(path: path, sameAs: sameAs, dryRun: options.dryRun)
            await logger.writeLogOnly("  NAME CLASH, not copied: \(path) (same name at the destination as \(sameAs))")
        }
    }

    private struct Folders {
        var spelled: [String: String] = [:]
        var source: [String: stat] = [:]
        var destination: [String: stat] = [:]
        var missing: Set<String> = []
        var changed: Set<String> = []
        var blocked: Set<String> = []
        var linked: Set<String> = []
    }

    /// Folders the destination takes for one share a spelling; a link there is replaced, never written through
    private func prepareFolders(_ source: SourceEnumeration, blocked: Set<String>) async -> Folders {
        var folders = Folders(blocked: blocked)
        let destBase = options.destination.path, sourceBase = options.source.path
        let byDepth = Dictionary(grouping: source.directoryRelativePaths) { $0.utf8.filter { $0 == 0x2F }.count }
        var firsts: [String: String] = [:]
        let top = source.folderInfo[""] ?? FileOperations.info(resolvedSourcePath)
        if let top { folders.source[""] = top }
        folders.destination[""] = root
        let unreadable = Set(source.unreadableDirectories.map(\.relativePath))
        for depth in byDepth.keys.sorted() {
            if !folders.blocked.isEmpty { folders.blocked.formUnion(byDepth[depth]!.filter { folders.blocked.contains(Self.parent($0)) }) }
            let level = byDepth[depth]!.filter { !folders.blocked.contains($0) }.sorted()
            var targets: [String] = []
            for folder in level {
                let slash = folder.utf8.lastIndex(of: 0x2F) ?? folder.startIndex
                let parent = String(folder[..<slash])
                var target = (folders.spelled[parent] ?? parent) + folder[slash...]
                let matching = names.of(parent).matching
                if matching != .exact {
                    if let first = firsts[matching.key(target)] { target = first } else { firsts[matching.key(target)] = target }
                }
                targets.append(target)
            }
            let found = ResultSlots<stat>(count: level.count), originals = ResultSlots<stat>(count: level.count)
            let paths = targets, listedAs = level.map { source.folderInfo[$0] }
            await runOnThread {
                parallelForEach(count: level.count, workers: Self.walkWorkers) { i in
                    originals[i] = listedAs[i] ?? FileOperations.info(sourceBase + level[i])
                    found[i] = FileOperations.info(destBase + paths[i])
                }
            }
            // A missing folder may be there in other capitals: its parent's listing knows
            let parents = level.indices.compactMap { i -> String? in
                let parent = (targets[i] as NSString).deletingLastPathComponent
                return found[i] == nil && !folders.missing.contains(parent) && names.of(parent).matching.ignoresCapitals ? parent : nil
            }
            let listed = await listings(Array(Set(parents)))
            let places = level.indices.map { i -> String in
                guard found[i] == nil else { return targets[i] }
                let parent = (targets[i] as NSString).deletingLastPathComponent
                let stored = listed[parent]?[names.of(parent).matching.key((targets[i] as NSString).lastPathComponent)]
                return stored.map { (parent == "/" ? "" : parent) + "/" + $0 } ?? targets[i]
            }
            let links = level.indices.filter { found[$0].map { $0.st_mode & S_IFMT == S_IFLNK } == true }
            await openForWriting(Set(links.map { Self.parent(level[$0]) }), &folders)
            let replaced = ResultSlots<Int32>(count: level.count)
            let dryRun = options.dryRun
            // Only a link to replace, or a folder found under other capitals, needs another call
            if !links.isEmpty || places != paths { await runOnThread {
                parallelForEach(count: level.count, workers: Self.walkWorkers) { i in
                    let path = destBase + places[i]
                    if places[i] != paths[i] { found[i] = FileOperations.info(path) }
                    guard !dryRun, let link = found[i], link.st_mode & S_IFMT == S_IFLNK else { return }
                    let done = FileOperations.withPath(path, { unlink($0) }) == 0 && FileOperations.withPath(path, { mkdir($0, 0o777) }) == 0
                    replaced[i] = done ? 0 : errno
                    found[i] = done ? FileOperations.info(path) : link
                }
            } }
            for (i, folder) in level.enumerated() {
                let target = places[i]
                var there = found[i]
                // Made only where needed: a file URL asks the disk about its path, once per folder
                if let code = replaced[i], code != 0 {
                    folders.blocked.insert(folder)
                    let url = URL(fileURLWithPath: destBase + target)
                    await recordFailure(url, MacroboError.cannotCreateFolder(path: url.path, reason: String(cString: strerror(code))), relativePath: folder)
                    continue
                } else if replaced[i] != nil {
                    folders.changed.insert(folder)
                    let url = URL(fileURLWithPath: destBase + target)
                    result.record(.directoryCreated(path: url))
                    await logger.logOperation(.directoryCreated(path: url))
                } else if dryRun, folders.linked.contains(Self.parent(target)) || there.map({ $0.st_mode & S_IFMT == S_IFLNK }) == true {
                    folders.linked.insert(target) // what is seen here and below is behind a link
                    there = nil
                }
                if target != folder { folders.spelled[folder] = target }
                if !unreadable.contains(folder) { folders.source[folder] = originals[i] }
                folders.destination[folder] = there
                if there == nil { folders.missing.insert(target) }
            }
        }
        return folders
    }

    /// All missing folders, or with --no-empty only those a file goes into
    private func createMissingFolders(_ folders: Folders, copying toCopy: [FileInfo]) async {
        // Every folder some copied file sits in, at any depth
        var holding = Set<String>()
        for file in toCopy {
            var path = Self.parent(file.relativePath)
            while path.count > 1, holding.insert(path).inserted {
                path = Self.parent(path)
            }
        }
        if options.dryRun {
            guard options.includeEmptyDirectories else { return }
            for folder in folders.missing.subtracting(holding).sorted() {
                let path = String(folder.dropFirst())
                await progress.wouldChange("copy", path: path, folder: true)
                await logger.writeLogOnly("  WOULD COPY: \(path)/ (folder)")
                result.wouldCopyFolders += 1
            }
            return
        }
        let wanted = options.includeEmptyDirectories ? folders.missing : folders.missing.intersection(holding)
        guard !wanted.isEmpty else { return }
        let byDepth = Dictionary(grouping: wanted) { $0.utf8.filter { $0 == 0x2F }.count }
        let destBase = options.destination.path, before = root, keeps = options.keepsPermissions
        let standard = (destBase as NSString).standardizingPath
        let modes = Dictionary(folders.source.map { (folders.spelled[$0.key] ?? $0.key, $0.value.st_mode & 0o777 | 0o700) }) { first, _ in first }
        for depth in byDepth.keys.sorted() where result.stopReason == nil {
            let level = byDepth[depth]!.sorted()
            let outcomes = ResultSlots<Result<[String], Error>>(count: level.count)
            await runOnThread {
                parallelForEach(count: level.count, workers: Self.walkWorkers) { i in
                    guard !Self.isGone(destBase, since: before) else { return }
                    let mode = keeps ? modes[level[i]] ?? 0o777 : 0o777
                    // Parents came a level earlier: one mkdir does it, or the long way says why not
                    let folder = standard + level[i]
                    outcomes[i] = URL(fileURLWithPath: folder, isDirectory: true).withUnsafeFileSystemRepresentation { mkdir($0!, mode) } == 0
                        ? .success([folder]) : Result { try FileOperations.makeDirectories(destBase + level[i], mode: mode) }
                }
            }
            if destinationIsGone() { return }
            for (i, outcome) in outcomes.all.enumerated() {
                let path = destBase + level[i]
                switch outcome {
                case .success(let made)?:
                    for made in made {
                        let url = URL(fileURLWithPath: made)
                        result.record(.directoryCreated(path: url))
                        await logger.logOperation(.directoryCreated(path: url))
                    }
                case .failure(let error)?:
                    if let why = Self.stopReason(for: error) { result.stopReason = why }
                    await recordFailure(URL(fileURLWithPath: path), Self.folderFailure(path, error), relativePath: level[i])
                case nil: break
                }
            }
        }
    }

    private static func folderFailure(_ path: String, _ error: Error) -> MacroboError {
        error as? MacroboError ?? .cannotCreateFolder(path: path, reason: reason(for: error))
    }

    private func openForWriting(_ paths: Set<String>, _ folders: inout Folders) async {
        guard !options.dryRun, !paths.isEmpty else { return }
        let destBase = options.destination.path, sourceBase = options.source.path
        let work = paths.compactMap { path in (folders.source[path] ?? FileOperations.info(sourceBase + path)).map { (path: path, source: $0) } }
        let opened = ResultSlots<Bool>(count: work.count)
        await runOnThread {
            parallelForEach(count: work.count, workers: Self.walkWorkers) { i in
                let path = destBase + work[i].path
                guard access(path, W_OK) != 0 else { return }
                opened[i] = FileOperations.openFolder(path, like: work[i].source, at: sourceBase + work[i].path)
            }
        }
        for (item, done) in zip(work, opened.all) where done == true { folders.changed.insert(item.path) }
    }

    private func applyFolderAttributes(_ folders: Folders, written: Set<String>) async {
        guard !options.dryRun, !destinationIsGone() else { return }
        let options = self.options, stopped = result.stopReason != nil
        // An existing folder nothing was written into is settled here, without a call
        let work = folders.source.compactMap { folder, was -> (to: String, from: String, was: stat, force: Bool, found: stat?, type: String)? in
            let target = folders.spelled[folder] ?? folder
            let force = folders.changed.contains(folder) || folders.missing.contains(target)
            let found = force || written.contains(target) ? nil : folders.destination[folder]
            let type = names.of(target).type
            if let found, !FileOperations.folderDiffers(found, from: was, on: type, options: options) { return nil }
            return (options.destination.path + target, options.source.path + folder, was, force, found, type)
        }
        .filter { !stopped || $0.force }
        let byDepth = Dictionary(grouping: work) { $0.to.utf8.filter { $0 == 0x2F }.count }
        let failures = ResultSlots<(String, Error)>(count: work.count)
        var offset = 0
        for depth in byDepth.keys.sorted(by: >) {
            let level = byDepth[depth]!, base = offset
            offset += level.count
            await runOnThread {
                parallelForEach(count: level.count, workers: Self.walkWorkers) { i in
                    let item = level[i]
                    guard let now = item.found ?? FileOperations.info(item.to), now.st_mode & S_IFMT == S_IFDIR,
                          item.force || FileOperations.folderDiffers(now, from: item.was, on: item.type, options: options) else { return }
                    do { try FileOperations.copyFolderAttributes(from: item.from, to: item.to, options: options, original: item.was) }
                    catch { failures[base + i] = (item.to, error) }
                }
            }
        }
        for case let (path, error)? in failures.all {
            let url = URL(fileURLWithPath: path)
            await recordFailure(url, MacroboError.cannotCopyTo(path: path, reason: Self.reason(for: error)), relativePath: url.lastPathComponent)
        }
    }

    /// --move-all: after moving the files, removes source folders left empty, deepest first.
    private func removeEmptySourceFolders(_ source: SourceEnumeration, spelled: [String: String], blocked: Set<String>) async {
        let root = options.source.path, destBase = options.destination.path
        let needsCopy = options.includeEmptyDirectories
        let byDepth = Dictionary(grouping: source.directoryRelativePaths.subtracting(blocked)) { $0.filter { $0 == "/" }.count }
        let removed = ResultSlots<Bool>(count: source.directoryRelativePaths.count)
        var order: [String] = []
        for depth in byDepth.keys.sorted(by: >) {
            let level = byDepth[depth]!.sorted()
            let offset = order.count
            order += level
            await runOnThread {
                parallelForEach(count: level.count, workers: Self.walkWorkers) { i in
                    guard !needsCopy || FileOperations.info(destBase + (spelled[level[i]] ?? level[i])).map({ $0.st_mode & S_IFMT == S_IFDIR }) == true,
                          FileOperations.namesByKey(in: root + level[i], matching: .exact)?.isEmpty == true else { return }
                    removed[offset + i] = rmdir(root + level[i]) == 0
                }
            }
        }
        let flags = removed.all
        for (i, folder) in order.enumerated() where flags[i] == true {
            await logger.writeLogOnly("  RMDIR: \(root + folder)")
        }
    }

    private func listWouldCopy(_ files: [FileInfo], unchanged: Int, behindLinks: Set<String>) async {
        var possible: [FileInfo] = []
        let obstacles = ResultSlots<MacroboError>(count: files.count)
        await runOnThread { parallelForEach(count: files.count, workers: Self.walkWorkers) { i in obstacles[i] = self.obstacle(to: files[i], behindLinks: behindLinks) } }
        for (file, obstacle) in zip(files, obstacles.all) {
            if let error = obstacle {
                await recordFailure(file.url, error, relativePath: file.relativePath)
            } else {
                possible.append(file)
            }
        }
        for file in possible {
            let path = String(file.relativePath.dropFirst())
            await progress.wouldChange("copy", path: path, bytes: file.size)
            await logger.writeLogOnly("  WOULD COPY: \(path) (\(formatBytes(file.size)))")
        }
        result.wouldCopyFiles = possible.count
        result.wouldCopyBytes = possible.reduce(UInt64(0)) { $0 + $1.size }
        result.unchangedFiles = unchanged
    }

    private nonisolated func obstacle(to file: FileInfo, behindLinks: Set<String>) -> MacroboError? {
        if file.linkTarget == nil, access(file.url.path, R_OK) != 0 { return .cannotRead(path: file.url.path, reason: String(cString: strerror(errno))) }
        guard !options.mirror, !behindLinks.contains(Self.parent(file.relativePath)) else { return nil }
        let path = options.destination.path + file.relativePath
        if let there = FileOperations.info(path) {
            let isFull = there.st_mode & S_IFMT == S_IFDIR && FileOperations.namesByKey(in: path, matching: .exact)?.isEmpty == false
            return isFull ? .folderInTheWay(path) : nil
        }
        guard errno == ENOTDIR else { return nil }
        var parent = (path as NSString).deletingLastPathComponent
        while FileOperations.info(parent) == nil, parent != "/" { parent = (parent as NSString).deletingLastPathComponent }
        return .cannotCreateFolder(path: parent, reason: "a file with that name is there")
    }

    private func copyPhase(_ filesToCopy: [FileInfo]) async -> [(file: FileInfo, state: SourceState)] {
        let totalBytes = filesToCopy.reduce(UInt64(0)) { $0 + $1.size }
        await progress.line("")
        await progress.line("Copying \(formatCount(filesToCopy.count, "file")) (\(formatBytes(totalBytes, precision: 1)))...")

        await progress.setTotals(files: filesToCopy.count, bytes: totalBytes)
        await logger.setTotalFiles(filesToCopy.count)

        // Begin progress display phase - suppress inline errors
        await logger.beginProgressDisplay()
        let copied = await copyFiles(filesToCopy)
        // The summary's speed uses the copy line's own time, so the two always agree
        result.copyDuration = await progress.finish()
        // Flush any buffered errors
        await logger.endProgressDisplay()
        return copied
    }

    /// Copies files using a thread pool, returns those copied with the source as it was copied
    private func copyFiles(_ files: [FileInfo]) async -> [(file: FileInfo, state: SourceState)] {
        var copied: [(file: FileInfo, state: SourceState)] = []
        await withTaskGroup(of: (FileOperationResult, FileInfo, SourceState?, Error?).self) { group in
            var pendingFiles = files[...]
            var activeTasks = 0

            // Start initial batch
            while activeTasks < options.threadCount && !pendingFiles.isEmpty {
                let fileInfo = pendingFiles.removeFirst()
                activeTasks += 1
                group.addTask { await self.copyFile(fileInfo) }
            }

            // Process results and add more tasks
            for await (opResult, file, state, keptSource) in group {
                result.record(opResult)
                await logger.logOperation(opResult)

                // Update progress for both successful and failed files
                switch opResult {
                case .copied(let source, _, let bytes):
                    if let state { copied.append((file, state)) }
                    await progress.fileCompleted(key: file.relativePath, displayName: source.lastPathComponent, bytes: bytes)
                case .failed(_, let error):
                    await progress.fileFailed(path: file.relativePath, reason: error.localizedDescription)
                default:
                    break
                }
                if let keptSource {
                    await recordFailure(file.url, keptSource, relativePath: file.relativePath, completed: true)
                }

                // Add next file if available; none after a full or read-only disk
                if result.stopReason == nil && !pendingFiles.isEmpty {
                    let fileInfo = pendingFiles.removeFirst()
                    group.addTask { await self.copyFile(fileInfo) }
                }
            }
            result.notTried = pendingFiles.count
        }
        return copied
    }

    /// Every failure outside the copy itself: counted, logged and sent as "file_failed"
    private func recordFailure(_ path: URL, _ error: Error, relativePath: String, completed: Bool = false) async {
        let failure = FileOperationResult.failed(path: path, error: error)
        result.record(failure)
        if completed { result.filesCopied -= 1 } // counted as failed, so not as copied too
        await logger.logOperation(failure)
        await progress.fileFailed(path: relativePath, reason: error.localizedDescription, completed: completed)
    }

    /// Copies a single file with retry support. Also returns the source as copied, and why it
    /// couldn't be deleted after a move
    private func copyFile(_ fileInfo: FileInfo) async -> (FileOperationResult, FileInfo, SourceState?, Error?) {
        let source = fileInfo.url
        let fileSize = fileInfo.size
        // Use the pre-computed relative path for destination
        let destPath = options.destination.path + fileInfo.relativePath
        let destURL = URL(fileURLWithPath: destPath)

        // Dry run
        if options.dryRun {
            return (.skipped(source: source, reason: .dryRun, bytes: fileSize), fileInfo, nil, nil)
        }

        // Notify progress that we're starting this file (use captured size)
        // Use relativePath as unique key to avoid collisions between same-named files in different directories
        let progressKey = fileInfo.relativePath
        await progress.fileStarted(key: progressKey, displayName: source.lastPathComponent, bytes: fileSize)

        let parentDir = destURL.deletingLastPathComponent()
        let destBase = options.destination.path, before = root

        // Copy with retry. The copy itself runs on a dedicated thread: its file calls block
        // (an NFS server can stall for minutes), and on the cooperative pool they would hold up
        // every other task, the live display included, and cap --threads at the core count.
        var lastError: Error?
        let totalAttempts = 1 + options.retryCount  // 1 initial + N retries
        let options = self.options
        let limiter = rateLimiter
        let updates = ProgressRelay(progress: progress, logger: logger, key: progressKey, name: source.lastPathComponent)
        for attempt in 0..<max(1, totalAttempts) {
            let (made, outcome): ([String], Result<(bytes: UInt64, state: SourceState), Error>) = await runOnThread {
                var made: [String] = []
                return self.holdingNeighbors(of: fileInfo) { (made, Result {
                    if Self.isGone(destBase, since: before) { throw DestinationGone() }
                    do { made = try FileOperations.makeDirectories(parentDir.path) } catch { throw FolderFailure(error: error) }
                    if fileInfo.linkTarget != nil { return try FileOperations.copyLink(from: source.path, to: destPath, options: options) }
                    return try FileOperations.copyFile(
                        from: source,
                        to: destURL,
                        options: options,
                        rateLimiter: limiter,
                        progressHandler: { current, total in updates.bytes(current, of: total) },
                        syncHandler: { if fileSize >= 2 << 20 { updates.syncing() } }
                    )
                }) }
            }
            for folder in made {
                let created = FileOperationResult.directoryCreated(path: URL(fileURLWithPath: folder))
                result.record(created)
                await logger.logOperation(created)
            }
            // Every progress update reaches the display before the file is reported done
            await updates.delivered()
            switch outcome {
            case .success(let done):
                // With --verify the source goes only after the check
                var keptSource: Error?
                if (options.moveFiles || options.moveAll) && !options.verify {
                    keptSource = await runOnThread {
                        do { try self.deleteMovedSource(fileInfo, state: done.state, afterCopy: true); return nil } catch { return error }
                    }
                }
                return (.copied(source: source, destination: destURL, bytes: done.bytes), fileInfo, done.state, keptSource)
            case .failure(let failure as FolderFailure):
                if let why = Self.stopReason(for: failure.error) { result.stopReason = why }
                return (.failed(path: parentDir, error: Self.folderFailure(parentDir.path, failure.error)), fileInfo, nil, nil)
            case .failure(is DestinationGone):
                _ = destinationIsGone()
                return (.failed(path: destURL, error: MacroboError.cannotCopyTo(path: destPath, reason: String(cString: strerror(ENOENT)))), fileInfo, nil, nil)
            case .failure(let error):
                lastError = error
                if let why = Self.stopReason(for: error) { result.stopReason = why }
            }
            let code = lastError.flatMap(Self.errnoCode)
            if code == EACCES || code == EPERM || result.stopReason != nil || attempt >= totalAttempts - 1 { break }
            try? await Task.sleep(nanoseconds: UInt64(options.retryWaitSeconds) * 1_000_000_000)
            // Another file may have filled the disk meanwhile
            if result.stopReason != nil { break }
        }

        _ = destinationIsGone()
        // Clean up orphaned partial file after all retries exhausted
        FileOperations.removePartial(forDestination: destURL.path)

        let failure = Self.copyFailure(source: source, destination: destURL, error: lastError)
        return (.failed(path: destURL, error: failure), fileInfo, nil, nil)
    }

    private static func errnoCode(_ error: Error) -> Int32? {
        if case MacroboError.copyFailed(_, let inner) = error { return errnoCode(inner) }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain { return Int32(ns.code) }
        return (ns.userInfo[NSUnderlyingErrorKey] as? Error).flatMap(errnoCode)
    }

    /// The summary's sentence when an error means no other file can be written either
    private static func stopReason(for error: Error) -> String? {
        switch errnoCode(error) {
        case ENOSPC, EDQUOT: return "The copy stopped because the destination is full."
        case EROFS: return "The copy stopped because the destination is read-only."
        default: return nil
        }
    }

    /// Names the side that failed: the source if it can't be read, otherwise the destination
    private static func copyFailure(source: URL, destination: URL, error: Error?) -> MacroboError {
        // These already name the destination and the reason
        switch error as? MacroboError {
        case .folderInTheWay?, .sourceChanged?, .busy?, .attributeFileInTheWay?: return error as! MacroboError
        default: break
        }
        let reason = error.map { Self.reason(for: $0) } ?? "Unknown error"
        // access() would follow a link
        if FileOperations.linkTarget(source.path) == nil, access(source.path, R_OK) != 0 {
            return .cannotRead(path: source.path, reason: String(cString: strerror(errno)))
        }
        return .cannotCopyTo(path: destination.path, reason: reason)
    }

    // MARK: - Moving

    private static func sameTarget(_ source: String, _ destination: String) -> Bool {
        FileOperations.linkTarget(source).map { $0 == FileOperations.linkTarget(destination) } ?? false
    }

    /// Whether a move keeps a source that may be its own destination (nil: unsure). An identical file
    /// never loses it then; after a real copy only --include-same does, as that may have copied it onto itself
    static func keepsSource(oneFile: Bool?, afterCopy: Bool, includeSame: Bool) -> Bool {
        oneFile ?? (!afterCopy || includeSame)
    }

    /// Whether a move must keep "._x" and x together. Asked once per disk, as one mounted
    /// inside the source answers for itself
    nonisolated func keepsAttributeFiles(_ file: URL) -> Bool {
        guard options.moveFiles || options.moveAll else { return false }
        let path = file.deletingLastPathComponent().path
        var folder = stat()
        guard stat(path, &folder) == 0 else { return false }
        let disk = NSNumber(value: folder.st_dev)
        if let known = attributeDisks.object(forKey: disk) { return known.boolValue }
        let keeps = !VolumeInfo.storesAttributes(path)
        attributeDisks.setObject(NSNumber(value: keeps), forKey: disk)
        return keeps
    }

    private nonisolated func holdingNeighbors<T>(of file: FileInfo, _ body: () -> T) -> T {
        guard file.url.lastPathComponent.hasPrefix("._"), keepsAttributeFiles(file.url) else { return body() }
        neighbors.lock(); defer { neighbors.unlock() }
        return body()
    }

    /// The only place that deletes a source file. False: source and destination are one file, so it stays
    @discardableResult
    private nonisolated func deleteMovedSource(_ file: FileInfo, state: SourceState, afterCopy: Bool) throws -> Bool {
        let destination = options.destination.path + file.relativePath
        guard let copy = FileOperations.info(destination), let original = FileOperations.info(file.url.path) else {
            throw MacroboError.cannotDeleteSource(path: file.url.path, reason: String(cString: strerror(errno)))
        }
        let oneFile = CopyOptions.isSameFolder(original, copy, file.url.path, destination)
        if file.staysInSource || Self.keepsSource(oneFile: oneFile, afterCopy: afterCopy, includeSame: options.includeSame) { return false }
        let arrived = file.linkTarget == nil
            ? (copy.st_mode & S_IFMT) == S_IFREG && UInt64(copy.st_size) == state.size
            : Self.sameTarget(file.url.path, destination)
        guard arrived,
              FileOperations.sourceIsUnchanged(file.url, since: state) else {
            throw MacroboError.sourceChanged(destination)
        }
        let name = file.url.lastPathComponent
        let parted = keepsAttributeFiles(file.url) && (name.hasPrefix("._") || FileOperations.info(file.url.deletingLastPathComponent().path + "/._" + name) != nil)
        if parted { neighbors.lock() }
        defer { if parted { neighbors.unlock() } }
        do {
            // One try: a later one would need the source checked again
            try FileOperations.deleteFile(at: file.url, retryCount: 0)
        } catch {
            throw MacroboError.cannotDeleteSource(path: file.url.path, reason: Self.reason(for: error))
        }
        return true
    }

    /// For a move, the files the compare left out: deletes each source that is identical at the
    /// destination and returns those that differ. Size and date, or else every byte, decide a
    /// deletion: never the compare's date tolerance or checksum samples
    private func deleteIdenticalSources(_ candidates: [FileInfo], copying toCopy: [FileInfo]) async -> [FileInfo] {
        let copying = Set(toCopy.map(\.relativePath))
        let files = candidates.filter { !copying.contains($0.relativePath) }
        let total = files.count
        let counts = LiveCounts(slots: 3) // checked, changed, contents read
        let start = Date()
        let ticker = startStep(id: "checksum", name: "Checksumming") {
            let c = counts.all
            if c[2] == 0 { return nil }
            return ("\(formatCount(c[0])) of \(formatCount(total, "file")), \(formatCount(c[1])) changed",
                    ["checked": c[0], "total": total, "changed": c[1]])
        }

        let options = self.options
        let outcomes = ResultSlots<Result<Bool?, Error>>(count: total) // true: deleted, false: copy, nil: kept
        await runOnThread {
            parallelForEach(count: total, workers: options.threadCount) { i in
                let file = files[i]
                let destination = options.destination.path + file.relativePath
                outcomes[i] = self.holdingNeighbors(of: file) { Result { () throws -> Bool? in
                    guard let original = FileOperations.info(file.url.path), let copy = FileOperations.info(destination) else { return nil }
                    if file.linkTarget != nil {
                        guard !options.dryRun, Self.sameTarget(file.url.path, destination) else { return nil }
                        return try self.deleteMovedSource(file, state: SourceState(original), afterCopy: false) ? true : nil
                    }
                    guard (original.st_mode & S_IFMT) == S_IFREG, (copy.st_mode & S_IFMT) == S_IFREG else { return nil }
                    var identical = false
                    if original.st_size == copy.st_size {
                        let from = original.st_mtimespec, to = copy.st_mtimespec
                        // SMB stores tenths of a microsecond
                        identical = from.tv_sec == to.tv_sec
                            && (from.tv_nsec == to.tv_nsec || from.tv_nsec / 100 == to.tv_nsec / 100
                                && VolumeInfo.fileSystemType(of: destination) == "smbfs")
                            && !(options.verify || options.checksum || options.checksumFull)
                        if !identical {
                            counts.add(2)
                            let url = URL(fileURLWithPath: destination)
                            identical = options.verify
                                ? try FileOperations.fullChecksumFile(at: file.url)
                                    == FileOperations.fullChecksumFile(at: url, fromDisk: true)
                                : try FileOperations.fullContentsEqual(file.url, url)
                        }
                    }
                    if identical {
                        if options.dryRun { return nil }
                        // The copy may be from a run that didn't flush it
                        do { try FileOperations.flush(destination) } catch {
                            throw MacroboError.cannotDeleteSource(path: file.url.path, reason: Self.reason(for: error))
                        }
                        return try self.deleteMovedSource(file, state: SourceState(original), afterCopy: false) ? true : nil
                    }
                    // --exclude-older never overwrites a newer destination
                    let from = original.st_mtimespec, to = copy.st_mtimespec
                    if options.excludeOlder && (to.tv_sec, to.tv_nsec) > (from.tv_sec, from.tv_nsec) { return nil }
                    counts.add(1)
                    return false
                } }
                counts.add(0)
            }
        }

        if counts.get(2) > 0 {
            await finishStep(
                ticker, id: "checksum", name: "Checksummed",
                detail: "\(formatCount(total, "file")), \(formatCount(counts.get(1))) changed",
                counts: ["checked": total, "changed": counts.get(1)], since: start,
                printed: !printedChecksumLine
            )
        } else {
            ticker.cancel()
            await ticker.value
        }
        var different: [FileInfo] = []
        for (file, outcome) in zip(files, outcomes.all) {
            switch outcome {
            case .success(true)?: await logger.logOperation(.deleted(path: file.url))
            case .success(false)?: different.append(file)
            case .failure(let error)?:
                let destination = URL(fileURLWithPath: options.destination.path + file.relativePath)
                let failure = error as? MacroboError
                    ?? Self.copyFailure(source: file.url, destination: destination, error: error)
                await recordFailure(file.url, failure, relativePath: file.relativePath)
            default: break
            }
        }
        return different
    }

    // MARK: - Verifying

    /// Verifies copied files by comparing full SHA256 checksums, on --threads threads.
    /// A move deletes each source here, once its own copy has passed
    private func verifyFiles(_ copied: [(file: FileInfo, state: SourceState)]) async {
        let total = copied.count
        let counts = LiveCounts(slots: 2) // checked, failed
        let start = Date()
        let ticker = startStep(id: "verify", name: "Verifying") {
            let c = counts.all
            var text = "\(formatCount(c[0])) of \(formatCount(total, "file"))"
            if let left = formatTimeLeft(elapsed: Date().timeIntervalSince(start), done: Double(c[0]), total: Double(total)) {
                text += ", \(left)"
            }
            return (text, ["checked": c[0], "total": total, "failed": c[1]])
        }

        let destBase = options.destination.path
        let moves = (options.moveFiles || options.moveAll) && result.stopReason == nil
        let outcomes = ResultSlots<String>(count: total) // nil = OK, else the failure message
        let kept = ResultSlots<Error>(count: total)
        let threads = options.threadCount
        await runOnThread {
            parallelForEach(count: total, workers: threads) { i in
                let item = copied[i]
                let destination = URL(fileURLWithPath: destBase + item.file.relativePath)
                let isLink = item.file.linkTarget != nil
                self.holdingNeighbors(of: item.file) { do {
                    let same = isLink ? Self.sameTarget(item.file.url.path, destination.path)
                        : try FileOperations.fullChecksumFile(at: item.file.url)
                            == FileOperations.fullChecksumFile(at: destination, fromDisk: true)
                    if !same {
                        outcomes[i] = "Verification failed: checksum mismatch"
                    }
                } catch {
                    outcomes[i] = "Verification error: \(error.localizedDescription)"
                }
                if outcomes[i] != nil {
                    counts.add(1)
                    // A link's date would be set on the file it points to
                    if !isLink { FileOperations.markUnfinished(destination.path) }
                } else if moves {
                    do { try self.deleteMovedSource(item.file, state: item.state, afterCopy: true) } catch { kept[i] = error }
                } }
                counts.add(0)
            }
        }

        let failed = counts.get(1)
        let detail = failed == 0
            ? "\(formatCount(total, "file")) OK"
            : "\(formatCount(total - failed, "file")) OK, \(formatCount(failed)) failed"
        await finishStep(
            ticker, id: "verify", name: "Verified", detail: detail,
            counts: ["checked": total, "failed": failed], since: start
        )
        for (i, item) in copied.enumerated() {
            if let message = outcomes[i] {
                let destination = URL(fileURLWithPath: destBase + item.file.relativePath)
                await recordFailure(destination, MacroboError.copyFailed(
                    destination.path,
                    NSError(domain: "macrobo", code: 10, userInfo: [NSLocalizedDescriptionKey: message])
                ), relativePath: item.file.relativePath, completed: true)
            }
            if let error = kept[i] {
                await recordFailure(item.file.url, error, relativePath: item.file.relativePath, completed: true)
            }
        }
    }

    // MARK: - Checking the destination for extras

    /// What the destination walk found
    struct DestinationCheck: Sendable {
        var items: [ExtraItem]
        /// Every file and folder seen at the destination
        var totalItems: Int
        var renames: [(String, String)] = []
        /// Source items that what the options leave out stands in the way of (true: a folder)
        var blocked: [(String, Bool)] = []
        var extraFiles: Int { items.reduce(0) { $0 + $1.fileCount } }
        var extraFolders: Int { items.reduce(0) { $0 + $1.folderCount } }
        var extraItems: Int { extraFiles + extraFolders }
    }

    /// Walks the destination on several threads and collects what isn't in the source.
    /// Everything under an extra folder is counted, so deletion totals are complete.
    private func checkDestination(_ source: SourceEnumeration) async -> DestinationCheck {
        let destBase = options.destination.path
        let destination = URL(fileURLWithPath: Self.realPath(destBase) ?? destBase)
        // Names are compared as their folder's disk does, or a copy under another spelling looks extra
        let names = self.names
        func key(_ path: String) -> String { names.of((path as NSString).deletingLastPathComponent).matching.key(path) }
        let folders = Dictionary(source.directoryRelativePaths.map { (key($0), $0) }) { min($0, $1) }
        let files = Dictionary(source.files.map { (key($0.relativePath), $0.relativePath) }) { min($0, $1) }
        var kept = Set(source.leftOutNames.map(key))
        var above = Set<String>()
        for file in source.files where file.relativePath.utf8.count > 80 {
            kept.insert(key(String(FileOperations.partialPath(forDestination: destBase + file.relativePath).dropFirst(destBase.count))))
        }
        if let log = options.logFile.flatMap({ Self.realPath($0.path) }), log.hasPrefix(destination.path + "/") {
            var path = String(log.dropFirst(destination.path.count))
            kept.insert(key(path))
            while case let parent = (path as NSString).deletingLastPathComponent, parent != "/" {
                above.insert(key(parent))
                path = parent
            }
        }
        let unreadable = Set(source.unreadableDirectories.map { key($0.relativePath) })
        let logFolders = above, fileNames = files, leftOut = kept
        let sourceRoot = resolvedSourcePath
        let listed = source.files.map(\.relativePath) + source.directoryRelativePaths + source.leftOutNames
        let sourceMatching = NameMatching.of(sourceRoot)
        let asSource = sourceMatching == names.root.matching ? [] : Set(listed.map { sourceMatching.key($0) })
        let skipHidden = options.skipHidden, mirrors = options.mirror
        let compile = { (patterns: [String]) in patterns.map { (pattern: $0, regex: FileEnumerator.compileGlobPattern($0)) } }
        let excludedFolders = compile(options.excludeDirectories), excludedFiles = compile(options.excludeFiles)

        let counts = LiveCounts(slots: 2) // items seen, extra items
        let start = Date()
        let ticker = startStep(id: "check_destination", name: "Checking destination") {
            let c = counts.all
            return ("\(formatCount(c[0], "item")), \(formatCount(c[1])) extra", ["items": c[0], "extra": c[1]])
        }

        // A folder's context: the extra folder it sits in, if any
        typealias Context = String?
        let found = ExtraCollector()
        let closed = PathCollector<(String, String)>()
        let renames = PathCollector<(String, String)>()
        let blocked = PathCollector<(String, Bool)>()

        let walked: Bool = await runOnThread {
            do {
                try ParallelWalker.walk(
                    root: destination,
                    rootContext: nil as Context,
                    keys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey],
                    workers: Self.walkWorkers,
                    unreadable: { dir, error in
                        if dir.context == nil { closed.add((dir.relativePath, Self.reason(for: error))) }
                    },
                    visit: { dir, entries in
                        var subdirs: [ParallelWalker.Directory<Context>] = []
                        var newTops: [ExtraItem] = []
                        var newInner: [(top: String, path: String, isDir: Bool)] = []
                        var extra = 0
                        let matching = names.of(dir.relativePath).matching
                        for entry in entries {
                            let isDir = entry.isDirectory
                            func descend(_ top: Context) {
                                if isDir { subdirs.append(.init(url: entry.url, relativePath: entry.relativePath, context: top)) }
                            }
                            if let top = dir.context {
                                // Inside an extra folder: all of it goes
                                newInner.append((top, entry.relativePath, isDir))
                                extra += 1
                                descend(top)
                                continue
                            }
                            let key = matching.key(entry.relativePath)
                            var inTheWay = false
                            // What the options leave out stays as it is, whatever the source has there
                            let patterns = isDir ? excludedFolders : entry.values?.isSymbolicLink == true ? excludedFolders + excludedFiles : excludedFiles
                            // A left-out "Big" doesn't stand in the way of a wanted file "big"
                            if leftOut.contains(key) && !(entry.isRegularFile && fileNames[key] != nil) || skipHidden && entry.name.hasPrefix(".")
                                || patterns.contains(where: { FileEnumerator.matches(entry.name, regex: $0.regex, fallbackPattern: $0.pattern) }) {
                                if mirrors, let path = isDir ? fileNames[key] : folders[key] ?? fileNames[key] { blocked.add((path, folders[key] != nil)) }
                                continue
                            }
                            func matchCapitals(_ path: String) {
                                let wanted = (path as NSString).lastPathComponent.precomposedStringWithCanonicalMapping
                                let name = entry.name.precomposedStringWithCanonicalMapping
                                if mirrors, matching.ignoresCapitals, !wanted.utf8.elementsEqual(name.utf8), wanted.lowercased() == name.lowercased() {
                                    renames.add((entry.relativePath, (path as NSString).lastPathComponent))
                                }
                            }
                            if let path = folders[key] {
                                if isDir {
                                    matchCapitals(path)
                                    if !unreadable.contains(key) { descend(nil) }
                                    continue
                                }
                                guard mirrors, entry.isRegularFile else { continue }
                                inTheWay = true
                            } else if let path = fileNames[key] {
                                guard mirrors, isDir else { matchCapitals(path); continue }
                                inTheWay = true
                            } else if logFolders.contains(key) {
                                descend(nil)
                                continue
                            }
                            // Pipes and other special files at the top of an extra were never
                            // copied by macrobo, so they are left alone
                            guard isDir || entry.isRegularFile || entry.values?.isSymbolicLink == true else { continue }
                            var otherName = false
                            if !inTheWay {
                                if !isDir, entry.name.hasSuffix(FileOperations.partialSuffix) {
                                    // The copy resumes or replaces it, or another run may be writing it
                                    if fileNames[String(key.dropLast(FileOperations.partialSuffix.count))] != nil { continue }
                                    if let date = entry.values?.contentModificationDate, -date.timeIntervalSinceNow < FileOperations.leftoverPartialAge { continue }
                                }
                                if !Self.isAbsent(sourceRoot + entry.relativePath) {
                                    guard !asSource.isEmpty, asSource.contains(sourceMatching.key(entry.relativePath)) else { continue }
                                    otherName = true
                                }
                            }
                            newTops.append(ExtraItem(
                                url: entry.url, relativePath: entry.relativePath, isDirectory: isDir,
                                isInTheWay: inTheWay, isOtherName: otherName
                            ))
                            extra += 1
                            descend(entry.relativePath)
                        }
                        found.add(tops: newTops, inner: newInner)
                        counts.add(0, entries.count)
                        counts.add(1, extra)
                        return subdirs
                    }
                )
                return true
            } catch {
                if FileOperations.info(destination.path) != nil { closed.add(("", Self.reason(for: error))) }
                return false
            }
        }

        var tops = found.tops
        for entry in found.inner {
            if entry.isDir {
                tops[entry.top]?.innerFolders.append(entry.path)
            } else {
                tops[entry.top]?.innerFiles.append(entry.path)
            }
        }
        var items = tops.values.sorted { $0.relativePath < $1.relativePath }
        for i in items.indices {
            items[i].innerFiles.sort()
            // Deepest first, so a folder is logged after everything in it
            items[i].innerFolders.sort { a, b in
                let depthA = a.filter { $0 == "/" }.count
                let depthB = b.filter { $0 == "/" }.count
                return depthA != depthB ? depthA > depthB : a < b
            }
        }
        let check = DestinationCheck(
            items: walked ? items : [], totalItems: walked ? counts.get(0) : 0,
            renames: renames.paths.sorted { $0.0.utf8.count > $1.0.utf8.count }, blocked: blocked.paths.sorted { $0.0 < $1.0 }
        )

        await finishStep(
            ticker, id: "check_destination", name: "Checked destination",
            detail: "\(formatCount(check.totalItems, "item")), \(formatCount(check.extraItems)) extra",
            counts: ["items": check.totalItems, "extra": check.extraItems], since: start
        )
        for (relative, why) in closed.paths.sorted(by: { $0.0 < $1.0 }) {
            let path = destBase + relative
            await recordFailure(URL(fileURLWithPath: path), Self.unreadable(path, why), relativePath: relative)
        }
        return check
    }

    /// True only when the system says there is nothing at `path`: any other error leaves it unknown
    private static func isAbsent(_ path: String) -> Bool {
        FileOperations.info(path) == nil && (errno == ENOENT || errno == ENOTDIR)
    }

    private func makeWay(_ check: inout DestinationCheck) async {
        let byFolder = Dictionary(grouping: check.renames) { ($0.0 as NSString).deletingLastPathComponent }
        for folder in byFolder.keys.sorted(by: { $0.utf8.count > $1.utf8.count }) where !destinationIsGone() {
            let parent = folder == "/" ? "" : folder, base = options.destination.path
            let wanted = byFolder[folder]!.map { (($0.0 as NSString).lastPathComponent, $0.1) }
            let failed = FileOperations.setNames(wanted, in: base + parent)
            for (old, name) in wanted {
                let relative = parent + "/" + old
                if let error = failed[old] { await recordFailure(URL(fileURLWithPath: base + relative), MacroboError.cannotCopyTo(path: base + relative, reason: Self.reason(for: error)), relativePath: name); continue }
                for i in check.items.indices where check.items[i].relativePath.hasPrefix(relative + "/") {
                    check.items[i].relativePath = parent + "/" + name + check.items[i].relativePath.dropFirst(relative.count)
                    check.items[i].url = URL(fileURLWithPath: base + check.items[i].relativePath)
                }
            }
        }
        guard result.filesFailed == 0, !destinationIsGone() else { return }
        for i in check.items.indices where check.items[i].isInTheWay {
            let path = check.items[i].url.path, aside = FileOperations.asideName(for: path)
            do {
                try FileOperations.renameKeepingNeighbor(path, to: aside)
                check.items[i].url = URL(fileURLWithPath: aside)
                check.items[i].aside = true
            } catch {
                await recordFailure(URL(fileURLWithPath: path), MacroboError.cannotCopyTo(path: path, reason: Self.reason(for: error)), relativePath: check.items[i].relativePath)
            }
        }
    }

    private func putBack(_ items: [ExtraItem]) async {
        for item in items where item.aside {
            let path = options.destination.path + item.relativePath
            if Self.isAbsent(path), (try? FileOperations.renameKeepingNeighbor(item.url.path, to: path)) != nil { continue }
            await recordFailure(item.url, MacroboError.refused("Kept what \(path) replaced at \(item.url.path)"), relativePath: item.relativePath)
        }
    }

    /// A failure keeps the extras: the backup could end up with neither the old file nor the new
    private func deleteOrKeep(_ check: DestinationCheck, source: SourceEnumeration) async {
        guard !check.items.isEmpty, !destinationIsGone() else { return }
        if result.stopReason != nil || result.filesFailed > 0 {
            if result.stopReason == nil { result.failuresKeepingExtras = result.filesFailed }
            await putBack(check.items) // nothing renamed aside is lost
        } else if options.dryRun {
            await listWouldDelete(check.items)
        } else if Self.isAbsent(resolvedSourcePath) {
            let path = options.source.path
            await recordFailure(options.source, Self.unreadable(path, String(cString: strerror(ENOENT))), relativePath: path)
            result.failuresKeepingExtras = result.filesFailed
            await putBack(check.items)
        } else {
            await deleteExtras(check.items)
        }
    }

    // MARK: - Guards against wiping the destination

    /// An empty source would make a mirror or purge delete everything at the destination
    private func guardEmptySource(_ source: SourceEnumeration) throws {
        guard !options.allowMassDelete, source.files.isEmpty, source.directoryRelativePaths.isEmpty else { return }
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: options.destination.path)) ?? []
        guard !entries.isEmpty else { return }
        let what = source.leftOutNames.isEmpty
            ? "The source has no files, so \(deleteVerb) would delete everything at the destination. "
            : "The options leave out every file in the source. "
        throw MacroboError.massDeleteBlocked(
            what
            + "Nothing was changed. Check that the source is the right folder and is mounted, "
            + "or add --allow-mass-delete to go ahead."
        )
    }

    /// Stops before deleting more than half of the destination
    private func guardMassDelete(_ check: DestinationCheck) throws {
        guard !options.allowMassDelete, check.totalItems > 0, check.extraItems * 2 > check.totalItems else { return }
        let percent = Int((Double(check.extraItems) / Double(check.totalItems) * 100).rounded())
        let verb = deleteVerb.prefix(1).uppercased() + deleteVerb.dropFirst()
        throw MacroboError.massDeleteBlocked(
            "\(verb) would delete \(formatCount(check.extraItems)) of \(formatCount(check.totalItems, "item")) "
            + "(\(percent)%) at the destination. Nothing was deleted. Check that the source is the right folder, "
            + "or add --allow-mass-delete to go ahead."
        )
    }

    // MARK: - Deleting extras

    private func listWouldDelete(_ items: [ExtraItem]) async {
        for item in items {
            for file in item.innerFiles + (item.isDirectory ? [] : [item.relativePath]) {
                let path = String(file.dropFirst())
                await progress.wouldChange("delete", path: path)
                await logger.writeLogOnly("  WOULD DELETE: \(path)")
            }
            if item.isDirectory {
                for folder in item.innerFolders + [item.relativePath] {
                    let path = String(folder.dropFirst())
                    await progress.wouldChange("delete", path: path, folder: true)
                    await logger.writeLogOnly("  WOULD DELETE: \(path)/ (folder)")
                }
            }
            result.wouldDeleteFiles += item.fileCount
            result.wouldDeleteFolders += item.folderCount
        }
    }

    /// Deletes extras on --threads threads. A folder goes in one call with everything in it.
    private func deleteExtras(_ items: [ExtraItem]) async {
        let totalItems = items.reduce(0) { $0 + $1.fileCount + $1.folderCount }
        let counts = LiveCounts(slots: 1) // items deleted
        let start = Date()
        let ticker = startStep(id: "delete", name: "Deleting") {
            let done = counts.get(0)
            var text = "\(formatCount(done)) of \(formatCount(totalItems, "item"))"
            if let left = formatTimeLeft(elapsed: Date().timeIntervalSince(start), done: Double(done), total: Double(totalItems)) {
                text += ", \(left)"
            }
            return (text, ["deleted": done, "total": totalItems])
        }

        let work = items
        let retries = options.retryCount
        let failures = ResultSlots<String>(count: items.count)
        let threads = options.threadCount
        let kept = ResultSlots<Bool>(count: items.count)
        let sourceRoot = resolvedSourcePath, destBase = options.destination.path, before = root
        let stillExtra: @Sendable (ExtraItem) -> Bool = { $0.isInTheWay || $0.isOtherName || Self.isAbsent(sourceRoot + $0.relativePath) }
        await runOnThread {
            parallelForEach(count: work.count, workers: threads) { i in
                let item = work[i]
                if !stillExtra(item) {
                    kept[i] = true
                    return
                }
                var lastError: Error?
                for attempt in 0...max(0, retries) {
                    do {
                        if item.isDirectory {
                            try FileManager.default.removeItem(at: item.url)
                        } else {
                            try FileOperations.removeItem(atPath: item.url.path, restoringNeighbor: true, unlocking: false)
                        }
                        lastError = nil
                        break
                    } catch {
                        // Already gone (removed by someone else) counts as deleted
                        if (error as NSError).code == NSFileNoSuchFileError { lastError = nil; break }
                        lastError = error
                        if attempt < retries { Thread.sleep(forTimeInterval: 1) }
                    }
                }
                // On a disk that is gone, "no such file" means nothing was deleted
                if Self.isGone(destBase, since: before) {
                    kept[i] = true
                } else if let lastError {
                    failures[i] = Self.reason(for: lastError)
                } else {
                    counts.add(0, item.fileCount + item.folderCount)
                }
            }
        }

        let failed = failures.all
        var deletedFiles = 0
        var deletedFolders = 0
        var failedCount = 0
        let root = options.destination.path
        let skipped = kept.all
        for (i, item) in items.enumerated() {
            if skipped[i] == true { continue }
            if let reason = failed[i] {
                failedCount += 1
                let failure = FileOperationResult.failed(path: item.url, error: MacroboError.deleteFailed(
                    item.url.path, NSError(domain: "macrobo", code: 5, userInfo: [NSLocalizedDescriptionKey: reason])
                ))
                result.record(failure)
                await logger.logOperation(failure)
                await progress.fileFailed(path: item.relativePath, reason: reason)
                // What went before the folder's removal failed is gone all the same
                for file in item.innerFiles where Self.isAbsent(item.url.path + file.dropFirst(item.relativePath.count)) {
                    deletedFiles += 1
                    await logger.logOperation(.deleted(path: URL(fileURLWithPath: root + file)))
                }
                continue
            }
            for file in item.innerFiles + (item.isDirectory ? [] : [item.relativePath]) {
                await logger.logOperation(.deleted(path: URL(fileURLWithPath: root + file)))
            }
            if item.isDirectory {
                for folder in item.innerFolders + [item.relativePath] {
                    await logger.logOperation(.directoryDeleted(path: URL(fileURLWithPath: root + folder)))
                }
            }
            deletedFiles += item.fileCount
            deletedFolders += item.folderCount
        }
        result.filesDeleted += deletedFiles
        result.directoriesDeleted += deletedFolders
        _ = destinationIsGone()

        var detail = "\(formatCount(deletedFiles, "file")), \(formatCount(deletedFolders, "folder"))"
        if failedCount > 0 { detail += ", \(formatCount(failedCount)) failed" }
        await finishStep(
            ticker, id: "delete", name: "Deleted", detail: detail,
            counts: ["files": deletedFiles, "folders": deletedFolders, "failed": failedCount], since: start
        )
    }
}
