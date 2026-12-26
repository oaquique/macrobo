import Foundation

/// File info with size and relative path captured during enumeration
public struct FileInfo: Sendable {
    public let url: URL
    public let size: UInt64
    public var relativePath: String  // Path relative to source root; its copy's, once respelled
    /// Part of a name clash: a move must not delete it
    var staysInSource = false
    /// Set for a symbolic link: where it points, as bytes
    var linkTarget: [CChar]? = nil
    /// Modification date captured during enumeration (nil if it could not be read)
    public let modificationDate: Date?

    public init(url: URL, size: UInt64, relativePath: String, modificationDate: Date? = nil) {
        self.url = url
        self.size = size
        self.relativePath = relativePath
        self.modificationDate = modificationDate
    }
}

/// Result of a source enumeration: the files that passed the filters, plus the
/// relative paths of every directory walked (used by mirror/purge to avoid a
/// per-entry existence check on the source).
public struct SourceEnumeration: Sendable {
    public let files: [FileInfo]
    public let directoryRelativePaths: Set<String>
    /// Directories that couldn't be listed, with the reason. Their contents are unknown,
    /// so a purge must not delete anything under them.
    public var unreadableDirectories: [(relativePath: String, reason: String)] = []
    /// Pipes, sockets and devices, by relative path: they are not copied
    public var specialFiles: [String] = []
    /// Source files named like macrobo's unfinished copies: they are not copied
    public var partialFiles: [String] = []
    /// Listed names in neither `files` nor `directoryRelativePaths`: filtered out, links,
    /// special and partial files
    public var leftOutNames: [String] = []
    /// Each listed folder as it was then ("" is the source)
    var folderInfo: [String: stat] = [:]
}

/// Enumerates source files with filtering support
public struct FileEnumerator {

    /// Compiles a glob pattern (*, ?) into a pre-compiled NSRegularExpression
    public static func compileGlobPattern(_ pattern: String) -> NSRegularExpression? {
        // Shell completion adds a "/" to folder names
        let glob = pattern.hasSuffix("/") ? String(pattern.dropLast()) : pattern
        let regexPattern = NSRegularExpression.escapedPattern(for: glob.precomposedStringWithCanonicalMapping)
            .replacingOccurrences(of: "\\*", with: ".*")
            .replacingOccurrences(of: "\\?", with: ".")
        return try? NSRegularExpression(pattern: "\\A\(regexPattern)\\z", options: [.caseInsensitive, .dotMatchesLineSeparators])
    }

    /// Checks if a name matches a pre-compiled regex, with fallback to case-insensitive string comparison
    public static func matches(_ name: String, regex: NSRegularExpression?, fallbackPattern: String) -> Bool {
        guard let regex = regex else {
            return name.lowercased() == fallbackPattern.lowercased()
        }
        // Disks store accented names in either Unicode form
        let name = name.precomposedStringWithCanonicalMapping
        let range = NSRange(name.startIndex..., in: name)
        return regex.firstMatch(in: name, range: range) != nil
    }

    /// Slots in the live counts passed to `enumerateSource`
    public static let filesSlot = 0
    public static let foldersSlot = 1

    /// Lists the source on several threads with filtering, also returning walked directories.
    /// Blocks until done; `counts` (slots `filesSlot`, `foldersSlot`) updates as it goes.
    public static func enumerateSource(
        source: URL,
        skipHidden: Bool,
        excludeDirs: [String],
        excludeFiles: [String],
        includeFiles: [String],
        minSize: UInt64?,
        maxSize: UInt64?,
        counts: LiveCounts = LiveCounts(slots: 2),
        workers: Int = 16
    ) throws -> SourceEnumeration {
        // Pre-compile all glob patterns once (instead of per-file)
        let excludeDirRegexes = excludeDirs.map { (pattern: $0, regex: compileGlobPattern($0)) }
        let excludeFileRegexes = excludeFiles.map { (pattern: $0, regex: compileGlobPattern($0)) }
        let includeFileRegexes = includeFiles.map { (pattern: $0, regex: compileGlobPattern($0)) }

        let lock = NSLock()
        var files: [FileInfo] = []
        var directoryRelativePaths: Set<String> = []
        var unreadable: [(relativePath: String, reason: String)] = []
        var specialFiles: [String] = []
        var partialFiles: [String] = []
        var leftOutNames: [String] = []
        var folderInfo: [String: stat] = [:]

        // Symlinked directories are never followed (they list as symlinks, not directories),
        // so the walk can't loop.
        try ParallelWalker.walk(
            root: source,
            rootContext: (),
            keys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey],
            workers: workers,
            unreadable: { dir, error in
                lock.lock()
                unreadable.append((dir.relativePath, CopyEngine.reason(for: error)))
                lock.unlock()
            },
            visit: { dir, entries in
                var subdirs: [ParallelWalker.Directory<Void>] = []
                var batch: [FileInfo] = []
                var special: [String] = []
                var partial: [String] = []
                var leftOut: [String] = []
                for entry in entries {
                    // Taken back below if the entry is kept
                    leftOut.append(entry.relativePath)
                    // By name only: a file hidden in Finder is not a hidden file here
                    if skipHidden && entry.name.hasPrefix(".") { continue }
                    if entry.values?.isDirectory == nil {
                        // Its type can't be read. Unless it's gone, say so rather than drop it
                        var st = stat()
                        let code = lstat(entry.url.path, &st) == 0 ? EIO : errno
                        if code != ENOENT {
                            lock.lock()
                            unreadable.append((entry.relativePath, String(cString: strerror(code))))
                            lock.unlock()
                        }
                        continue
                    }
                    let isLink = entry.values?.isSymbolicLink == true
                    // Folder patterns cover links too: a link may stand for a folder
                    if (entry.isDirectory || isLink) && excludeDirRegexes.contains(where: { matches(entry.name, regex: $0.regex, fallbackPattern: $0.pattern) }) { continue }
                    if entry.isDirectory {
                        subdirs.append(.init(url: entry.url, relativePath: entry.relativePath, context: ()))
                        leftOut.removeLast()
                        continue
                    }

                    if excludeFileRegexes.contains(where: { matches(entry.name, regex: $0.regex, fallbackPattern: $0.pattern) }) { continue }
                    if !includeFileRegexes.isEmpty
                        && !includeFileRegexes.contains(where: { matches(entry.name, regex: $0.regex, fallbackPattern: $0.pattern) }) { continue }

                    guard isLink || entry.isRegularFile else { special.append(entry.relativePath); continue }
                    if !isLink, entry.name.hasSuffix(FileOperations.partialSuffix) { partial.append(entry.relativePath); continue }

                    // Size from the prefetched values (fall back to a stat only if missing)
                    let size: UInt64
                    if isLink {
                        size = 0
                    } else if let prefetched = entry.values?.fileSize {
                        size = UInt64(prefetched)
                    } else {
                        size = FileOperations.fileSize(at: entry.url) ?? 0
                    }
                    // Size limits are about files, as in rsync
                    if !isLink, let min = minSize, size < min { continue }
                    if !isLink, let max = maxSize, size > max { continue }

                    leftOut.removeLast()
                    var file = FileInfo(
                        url: entry.url,
                        size: size,
                        relativePath: entry.relativePath,
                        modificationDate: entry.values?.contentModificationDate
                    )
                    if isLink { file.linkTarget = FileOperations.linkTarget(entry.url.path) ?? [] }
                    batch.append(file)
                }
                lock.lock()
                files.append(contentsOf: batch)
                folderInfo[dir.relativePath] = dir.info
                for dir in subdirs { directoryRelativePaths.insert(dir.relativePath) }
                specialFiles += special
                partialFiles += partial
                leftOutNames += leftOut
                lock.unlock()
                counts.add(filesSlot, batch.count)
                counts.add(foldersSlot, subdirs.count)
                return subdirs
            }
        )

        // Directories finish in any order; a stable order keeps runs and logs predictable
        files.sort { $0.relativePath < $1.relativePath }
        return SourceEnumeration(
            files: files,
            directoryRelativePaths: directoryRelativePaths,
            unreadableDirectories: unreadable.sorted { $0.relativePath < $1.relativePath },
            specialFiles: specialFiles.sorted(),
            partialFiles: partialFiles.sorted(),
            leftOutNames: leftOutNames.sorted(),
            folderInfo: folderInfo
        )
    }
}
