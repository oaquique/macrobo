import CryptoKit
import Foundation

public struct SourceState: Equatable, Sendable {
    let size: UInt64
    let seconds: Int
    let nanoseconds: Int

    init(_ info: stat) {
        size = UInt64(info.st_size)
        seconds = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
    }
}

/// Low-level file operations with support for resumable copies and attribute preservation
public struct FileOperations {
    private static let chunkSize: Int = 1024 * 1024  // 1MB chunks for streaming
    public static let partialSuffix = ".macrobo-partial"
    private static let nocacheThreshold: UInt64 = 10 * 1024 * 1024  // 10MB

    static func isFAT(_ type: String) -> Bool { type == "msdos" || type == "exfat" }
    /// What FAT and exFAT keep as written: 1980 (a day after `unfinishedDate`) to 2099
    private static let fatDates = 315_705_600...4_102_358_400

    /// A date the disk can't hold is stored, and compared, as the nearest one it can
    static func storable(_ date: Date, on type: String) -> Date {
        guard isFAT(type) else { return date }
        let seconds = date.timeIntervalSince1970
        let held = min(max(seconds, Double(fatDates.lowerBound)), Double(fatDates.upperBound))
        return held == seconds ? date : Date(timeIntervalSince1970: held)
    }

    /// Decomposed accents, as FileManager passes them; else the name's own or composed bytes (NFS, exFAT)
    static func withPath(_ path: String, _ body: (UnsafePointer<CChar>) -> Int32) -> Int32 {
        if path.utf8.allSatisfy({ $0 < 0x80 }) { return path.withCString(body) }  // no URL to build
        var result = URL(fileURLWithPath: path, isDirectory: false)
            .withUnsafeFileSystemRepresentation { $0.map(body) ?? -1 }
        guard result == -1, errno == ENOENT else { return result }
        result = path.withCString(body)
        guard result == -1, errno == ENOENT else { return result }
        return path.precomposedStringWithCanonicalMapping.withCString(body)
    }

    private static func posixError(_ code: Int32 = errno) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    static func info(_ path: String) -> stat? {
        var st = stat()
        return withPath(path) { lstat($0, &st) } == 0 ? st : nil
    }

    private static func openFile(_ path: String, _ flags: Int32, _ mode: mode_t = 0o600) -> Int32 {
        withPath(path) { open($0, flags | O_CLOEXEC, mode) }
    }

    /// Checks if two paths are on the same APFS volume. Runs once per copied file, so it uses
    /// statfs (one system call) rather than URL volume resource values, which query IOKit for
    /// the volume's format and encryption state and dominated the time to copy small files.
    /// The destination's folder may not exist yet: its nearest existing ancestor decides.
    public static func isSameAPFSVolume(source: String, destination: String) -> Bool {
        var src = statfs()
        guard withPath(source, { statfs($0, &src) }) == 0, fsTypeName(src) == "apfs" else { return false }

        var dir = (destination as NSString).deletingLastPathComponent
        var dst = statfs()
        while withPath(dir, { statfs($0, &dst) }) != 0 {
            guard errno == ENOENT, dir != "/", !dir.isEmpty else { return false }
            dir = (dir as NSString).deletingLastPathComponent
        }
        return fsTypeName(dst) == "apfs"
            && src.f_fsid.val.0 == dst.f_fsid.val.0
            && src.f_fsid.val.1 == dst.f_fsid.val.1
    }

    private static func fsTypeName(_ info: statfs) -> String {
        var copy = info
        return withUnsafeBytes(of: &copy.f_fstypename) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }

    /// A partial file untouched this long is left over from an interrupted copy; a copy in
    /// progress writes to its partial file all the time
    static let leftoverPartialAge: TimeInterval = 600

    /// The suffix can push a name past 255 bytes: those are cut and told apart by a hash
    static func partialPath(forDestination path: String) -> String {
        let name = (path as NSString).lastPathComponent
        // Decomposing at most triples the bytes: most names need no closer look
        guard name.utf8.count * 3 + partialSuffix.utf8.count > 255,
              (name + partialSuffix).decomposedStringWithCanonicalMapping.utf8.count > 255 else { return path + partialSuffix }
        let hash = SHA256.hash(data: Data(name.precomposedStringWithCanonicalMapping.utf8))
            .prefix(6).map { String(format: "%02x", $0) }.joined()
        var short = name
        let room = 255 - partialSuffix.utf8.count - hash.count - 1
        while short.decomposedStringWithCanonicalMapping.utf8.count > room { short.removeLast() }
        return (path as NSString).deletingLastPathComponent + "/" + short + "." + hash + partialSuffix
    }

    /// The leftover partial file next to a destination file, or nil if there is none. Called
    /// only for files found complete, so the partial is no longer needed.
    static func leftoverPartial(forDestination path: String) -> String? {
        let partial = partialPath(forDestination: path)
        guard let attrs = DestinationComparator.destinationAttributes(atPath: partial),
              Date().timeIntervalSince(attrs.modificationDate) > leftoverPartialAge else { return nil }
        return partial
    }

    /// Where to resume an interrupted copy, or nil to start over. Only a partial file shorter
    /// than the source and written after the source last changed is resumed: one started
    /// before the source was edited holds old bytes, and appending to it would mix two versions.
    static func resumableOffset(
        partialSize: UInt64?, partialModified: Date?, sourceSize: UInt64, sourceModified: Date?
    ) -> UInt64? {
        guard let partialSize, partialSize > 0, partialSize < sourceSize,
              let partialModified, let sourceModified, partialModified >= sourceModified else { return nil }
        return partialSize
    }

    /// Creates a folder and any missing parents, one level at a time, and returns the folders
    /// this call created. Safe on several threads at once: mkdir succeeds for exactly one of
    /// them, so each new folder is reported once (a folder that appears meanwhile isn't counted).
    static func makeDirectories(_ path: String, mode: mode_t = 0o777) throws -> [String] {
        var missing: [String] = []
        var dir = (path as NSString).standardizingPath
        var isFolder: ObjCBool = false
        while !dir.isEmpty, dir != "/", !FileManager.default.fileExists(atPath: dir, isDirectory: &isFolder) {
            missing.append(dir)
            dir = (dir as NSString).deletingLastPathComponent
        }
        if !dir.isEmpty, dir != "/", !isFolder.boolValue {
            throw MacroboError.cannotCreateFolder(path: dir, reason: "a file with that name is there")
        }
        var created: [String] = []
        for folder in missing.reversed() {
            let result = URL(fileURLWithPath: folder).withUnsafeFileSystemRepresentation { fs -> Int32 in
                guard let fs else { return -1 }
                return mkdir(fs, folder == missing.first ? mode : 0o777)
            }
            if result == 0 {
                created.append(folder)
            } else if errno != EEXIST {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        return created
    }

    static func namesByKey(in folder: String, matching: NameMatching) -> [String: String]? {
        var stream: UnsafeMutablePointer<DIR>?
        _ = withPath(folder) { stream = opendir($0); return stream == nil ? -1 : 0 }
        guard let stream else { return nil }
        defer { closedir(stream) }
        var names: [String: String] = [:]
        while let entry = readdir(stream) {
            var raw = entry.pointee.d_name
            let name = withUnsafeBytes(of: &raw) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            if name != ".", name != ".." { names[matching.key(name)] = name }
        }
        return names
    }

    static func asideName(for path: String) -> String {
        (path as NSString).deletingLastPathComponent + "/.macrobo-aside-\(UUID().uuidString)" }

    /// Lists the folder once; goes through a temporary name where renaming straight does nothing
    static func setNames(_ names: [(old: String, new: String)], in folder: String) -> [String: Error] {
        var failed: [String: Error] = [:]
        for (old, new) in names where !renameItem(folder + "/" + old, folder + "/" + new) { failed[old] = posixError() }
        let stored = namesByKey(in: folder, matching: .exact) ?? [:]
        for (old, new) in names where failed[old] == nil && stored[new]?.utf8.elementsEqual(new.utf8) != true {
            let aside = asideName(for: folder + "/" + old)
            guard renameItem(folder + "/" + old, aside) else { failed[old] = posixError(); continue }
            if !renameItem(aside, folder + "/" + new) { failed[old] = posixError(); _ = renameItem(aside, folder + "/" + old) }
        }
        return failed
    }

    /// A rename that leaves an ordinary "._x" beside x where it is
    static func renameKeepingNeighbor(_ from: String, to: String) throws {
        let neighbor = ordinaryNeighbor(of: from) ?? ordinaryNeighbor(of: to)
        let held = asideName(for: from)
        if let neighbor, !renameItem(neighbor, held) { throw posixError() }
        defer { if let neighbor { _ = renameItem(held, neighbor) } }
        guard renameItem(from, to) else { throw posixError() }
    }

    /// Makes a folder writable when it is read-only because it was copied from a read-only source folder
    static func openFolder(_ path: String, like source: stat, at sourcePath: String) -> Bool {
        var opened = false
        if source.st_flags & lockFlags != 0, let now = info(path), now.st_flags & lockFlags != 0 {
            opened = withPath(path) { lchflags($0, now.st_flags & ~lockFlags) } == 0
        }
        if let list = hasAccessList(sourcePath) ? clearAccessList(path) : nil {
            acl_free(UnsafeMutableRawPointer(list))
            opened = true
        }
        if source.st_mode & 0o200 == 0, let now = info(path), now.st_mode & S_IFMT == S_IFDIR {
            opened = withPath(path) { chmod($0, now.st_mode & 0o7777 | 0o700) } == 0 || opened
        }
        return opened
    }

    static func hasAccessList(_ path: String) -> Bool {
        var list: acl_t?
        _ = withPath(path) { list = acl_get_link_np($0, ACL_TYPE_EXTENDED); return list == nil ? -1 : 0 }
        guard let list else { return false }
        acl_free(UnsafeMutableRawPointer(list))
        return true
    }

    static func folderDiffers(_ now: stat, from source: stat, on type: String, options: CopyOptions) -> Bool {
        if options.keepsPermissions, ["apfs", "hfs", "nfs"].contains(type), (now.st_mode ^ source.st_mode) & keptModes != 0 { return true }
        guard options.keepsTimestamps else { return false }
        let to = now.st_mtimespec, from = source.st_mtimespec
        if isFAT(type) { return abs(to.tv_sec - min(max(from.tv_sec, fatDates.lowerBound), fatDates.upperBound)) >= 2 }
        return to.tv_sec != from.tv_sec || to.tv_nsec != 0 && to.tv_nsec / 1000 != from.tv_nsec / 1000
    }

    /// Gives a folder its source folder's attributes. `original` is the source as it was before a move.
    static func copyFolderAttributes(from: String, to: String, options: CopyOptions, original: stat? = nil) throws {
        let input = openFile(from, O_RDONLY)
        guard input >= 0 else { throw posixError() }
        defer { close(input) }
        let output = openFile(to, O_RDONLY | O_NOFOLLOW)
        guard output >= 0 else { throw posixError() }
        defer { close(output) }
        var source = stat()
        if let original { source = original } else if fstat(input, &source) != 0 { throw posixError() }
        if source.st_flags & lockFlags != 0 { unprotect(to) } // set again below
        if options.copyExtendedAttributes { try copyExtendedAttributes(from: input, to: output) }
        if options.keepsPermissions { try check(fchmod(output, source.st_mode & keptModes)) }
        // Only a folder's owner can date it, and the top of a share often belongs to the server
        if options.keepsTimestamps { try check(setTimes(source, fd: output) ? 0 : -1, orAlso: EACCES) }
        try restoreProtection(source, input: input, at: to)
    }

    /// Blocks the calling thread (network file systems can stall for minutes): use a dedicated one
    public static func copyFile(
        from source: URL,
        to destination: URL,
        options: CopyOptions,
        rateLimiter: RateLimiter? = nil,
        progressHandler: ((UInt64, UInt64) -> Void)? = nil,
        syncHandler: (() -> Void)? = nil
    ) throws -> (bytes: UInt64, state: SourceState) {
        let target = destination.path
        guard let lock = try CopyLock.take(target) else { throw MacroboError.busy(target) }
        defer { _ = CopyLock.set(F_UNLCK, lock) }
        // A stat, not an open: a clone needs no open file, and opening costs more
        guard var before = info(source.path) else { throw posixError() }
        guard (before.st_mode & S_IFMT) == S_IFREG else { throw MacroboError.sourceChanged(target) }

        // A disk with whole-second dates can't show an edit made within the same second
        let age = Date().timeIntervalSince1970 - TimeInterval(before.st_mtimespec.tv_sec)
        if before.st_mtimespec.tv_nsec == 0, abs(age) < 2 {
            Thread.sleep(forTimeInterval: min(2, 2 - age))
            before = info(source.path) ?? before
        }
        let size = UInt64(before.st_size)

        // APFS clone fast path: instant copy-on-write for same-volume copies
        if isSameAPFSVolume(source: source.path, destination: target),
           try cloneCopy(source.path, before: before, to: target, options: options, syncHandler: syncHandler) {
            progressHandler?(size, size)
            return (size, SourceState(before))
        }

        // It was a file a moment ago. Now it may be a link, or a pipe that would never open.
        let input = openFile(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard input >= 0 else { throw posixError() }
        defer { close(input) }
        guard fstat(input, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG else { throw MacroboError.sourceChanged(target) }

        // Even creating x deletes an ordinary "._x" on a disk that keeps attributes there (never APFS)
        if ordinaryNeighbor(of: target) != nil {
            throw MacroboError.attributeFileInTheWay(target)
        }

        try streamingCopy(
            input: input, before: before, to: target, options: options,
            rateLimiter: rateLimiter, progressHandler: progressHandler, syncHandler: syncHandler
        )
        return (size, SourceState(before))
    }

    static func linkTarget(_ path: String) -> [CChar]? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = buffer.withUnsafeMutableBufferPointer { bytes in
            withPath(path) { Int32(readlink($0, bytes.baseAddress!, bytes.count - 1)) }
        }
        return length < 0 ? nil : Array(buffer[...Int(length)])
    }

    /// Copies a link as a link, its target unchanged, under a temporary name first
    static func copyLink(from source: String, to destination: String, options: CopyOptions) throws -> (bytes: UInt64, state: SourceState) {
        guard let lock = try CopyLock.take(destination) else { throw MacroboError.busy(destination) }
        defer { _ = CopyLock.set(F_UNLCK, lock) }
        // It was a link when listed: whatever else it has turned into isn't copied
        guard let before = info(source), let target = linkTarget(source) else { throw MacroboError.sourceChanged(destination) }
        try checkReplaceable(destination, source: before)
        let partial = partialPath(forDestination: destination)
        _ = withPath(partial) { unlink($0) }
        guard withPath(partial, { symlink(target, $0) }) == 0 else { throw posixError() }
        if options.keepsPermissions { try check(withPath(partial) { lchmod($0, before.st_mode & keptModes) }) }
        if options.keepsTimestamps {
            var times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), before.st_mtimespec]
            try check(withPath(partial) { utimensat(AT_FDCWD, $0, &times, AT_SYMLINK_NOFOLLOW) })
        }
        guard renameItem(partial, destination) else { throw posixError() }
        return (0, SourceState(before))
    }

    public static func sourceIsUnchanged(_ source: URL, since state: SourceState) -> Bool {
        info(source.path).map { SourceState($0) == state } ?? false
    }

    private static func cloneCopy(
        _ source: String, before: stat, to destination: String,
        options: CopyOptions, syncHandler: (() -> Void)?
    ) throws -> Bool {
        func clone(_ path: String, _ flags: Int32 = 0) -> Bool {
            withPath(source) { from in withPath(path) { clonefile(from, $0, UInt32(CLONE_NOFOLLOW | flags)) } } == 0
        }
        let partial = partialPath(forDestination: destination)
        var target = destination
        if !clone(target, CLONE_ACL) {
            guard errno == EEXIST else { return false }
            try checkReplaceable(destination, source: before)
            target = partial
            unprotect(partial)
            _ = withPath(partial) { unlink($0) }
            guard clone(partial) else { return false }
        }
        // A clone of a locked file is locked too: nothing could be changed or renamed
        let locked = before.st_flags & lockFlags != 0
        if locked { _ = withPath(target) { lchflags($0, before.st_flags & UInt32(UF_SETTABLE) & ~lockFlags) } }
        removeOmittedMetadata(at: URL(fileURLWithPath: target), options: options)
        if options.moveFiles || options.moveAll {
            syncHandler?()
            try flush(target)
        }
        if target == destination {
            _ = withPath(partial) { unlink($0) }
            if !locked { return true }
        }
        let input = openFile(source, O_RDONLY | O_NONBLOCK)
        guard input >= 0 else { throw posixError() }
        defer { close(input) }
        if target != destination { try replace(destination, with: target, source: before, input: input) }
        try restoreProtection(before, input: input, at: destination)
        return true
    }

    /// A small new file is created under its own name; anything else goes through a partial file
    private static func streamingCopy(
        input: Int32, before: stat, to destination: String, options: CopyOptions,
        rateLimiter: RateLimiter?, progressHandler: ((UInt64, UInt64) -> Void)?, syncHandler: (() -> Void)?
    ) throws {
        let size = UInt64(before.st_size)
        let moving = options.moveFiles || options.moveAll
        var target = destination
        var output: Int32 = -1
        var offset: off_t = 0
        // Not with --exclude-older: cut short, it would look newer and never be completed
        if size <= UInt64(chunkSize), !options.excludeOlder {
            output = openFile(destination, O_WRONLY | O_CREAT | O_EXCL)
            if output < 0, errno != EEXIST { throw posixError() }
        }
        if output < 0 {
            try checkReplaceable(destination, source: before)
            target = partialPath(forDestination: destination)
            (output, offset) = try openPartial(target, input: input, source: before,
                                               resume: options.resumePartial && size >= UInt64(chunkSize * 2))
        }

        var made = stat()
        defer { if output >= 0 { close(output) } }
        do {
            if size >= nocacheThreshold {
                for fd in [input, output] { _ = fcntl(fd, F_NOCACHE, 1) }
            }
            // A source that takes less room than its size has holes: blocks of zeros are skipped
            let sparse = UInt64(max(0, before.st_blocks)) * 512 < size
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: max(1, min(chunkSize, Int(size))), alignment: 16)
            defer { buffer.deallocate() }
            var done = UInt64(offset)
            while done < size {
                let count = readFully(input, buffer, min(chunkSize, Int(size - done)))
                guard count >= 0 else { throw posixError() }
                guard count > 0 else { throw MacroboError.sourceChanged(destination) }  // it got shorter
                var written = 0
                while written < count {
                    let piece = sparse ? min(64 * 1024, count - written) : count - written
                    let bytes = buffer + written
                    if sparse, bytes.load(as: UInt8.self) == 0, memcmp(bytes, bytes + 1, piece - 1) == 0 {
                        guard lseek(output, off_t(piece), SEEK_CUR) >= 0 else { throw posixError() }
                        written += piece
                        continue
                    }
                    let n = write(output, bytes, piece)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw posixError()
                    }
                    written += n
                }
                rateLimiter?.acquire(count)
                done += UInt64(count)
                progressHandler?(done, size)
            }
            if sparse, ftruncate(output, off_t(size)) != 0 { throw posixError() }  // zeros skipped at the end
            if size == 0 { progressHandler?(0, 0) }

            // Flush before the date is set (SMB/NFS would move it), and before a move deletes the source
            if size >= UInt64(chunkSize * 2) || moving {
                if moving { syncHandler?() }
                guard fsync(output) == 0 else { throw posixError() }
            }
            var after = stat()
            guard fstat(input, &after) == 0, SourceState(after) == SourceState(before) else {
                throw MacroboError.sourceChanged(destination)
            }

            // Permissions come after the extended attributes: a read-only file refuses those
            if options.copyExtendedAttributes { try copyExtendedAttributes(from: input, to: output) }
            try check(fchmod(output, options.keepsPermissions ? before.st_mode & keptModes : mode_t(defaultFileMode)))
            if options.keepsTimestamps { guard setTimes(before, fd: output) else { throw posixError() } }
            _ = fstat(output, &made)
            let closed = close(output)
            output = -1
            guard closed == 0 else { throw posixError() }
            if target != destination { try replace(destination, with: target, source: before, input: input) }
        } catch {
            // Cut short, it would pass for a finished copy; not removed if another Mac has since put its own there
            if output >= 0 { _ = fstat(output, &made) }
            if target == destination, let now = info(destination), now.st_dev == made.st_dev, now.st_ino == made.st_ino {
                _ = withPath(destination) { unlink($0) }
            }
            throw error
        }
        try restoreProtection(before, input: input, at: destination)
    }

    private static func checkReplaceable(_ destination: String, source: stat) throws {
        guard let existing = info(destination) else { return }
        if (existing.st_mode & S_IFMT) == S_IFDIR {
            guard withPath(destination, { rmdir($0) }) == 0 else { throw MacroboError.folderInTheWay(destination) }
        } else if existing.st_dev == source.st_dev, existing.st_ino == source.st_ino {
            throw posixError(EEXIST)
        }
    }

    private static func openPartial(_ path: String, input: Int32, source: stat, resume: Bool) throws -> (Int32, off_t) {
        var fd = openFile(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            // Read-only, or a link: replaced
            unprotect(path)
            _ = withPath(path) { unlink($0) }
            fd = openFile(path, O_RDWR | O_CREAT | O_EXCL)
        }
        guard fd >= 0 else { throw posixError() }
        var st = stat()
        var good: off_t = 0
        if resume, fstat(fd, &st) == 0, let length = resumableOffset(
            partialSize: UInt64(st.st_size), partialModified: date(st.st_mtimespec),
            sourceSize: UInt64(source.st_size), sourceModified: date(source.st_mtimespec)
        ) {
            // The date alone can't be trusted: every byte already there is compared
            good = matchingLength(input, fd, length: off_t(length))
        }
        guard ftruncate(fd, good) == 0, lseek(input, good, SEEK_SET) == good, lseek(fd, good, SEEK_SET) == good else {
            defer { close(fd) }
            throw posixError()
        }
        return (fd, good)
    }

    private static func date(_ time: timespec) -> Date {
        Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1e9)
    }

    private static func matchingLength(_ input: Int32, _ partial: Int32, length: off_t) -> off_t {
        // What the server or the disk holds, not this Mac's memory of it
        _ = fcntl(partial, F_NOCACHE, 1)
        let a = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 16)
        let b = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 16)
        defer { a.deallocate(); b.deallocate() }
        var done: off_t = 0
        while done < length {
            let count = min(chunkSize, Int(length - done))
            guard readFully(input, a, count) == count, readFully(partial, b, count) == count,
                  memcmp(a, b, count) == 0 else { break }
            done += off_t(count)
        }
        return done
    }

    private static func renameItem(_ from: String, _ to: String) -> Bool {
        withPath(from) { a in withPath(to) { rename(a, $0) } } == 0
    }

    /// A lock or access list there is lifted only if the source has one too, and put back if that doesn't help
    private static func replace(_ destination: String, with partial: String, source: stat, input: Int32) throws {
        if renameItem(partial, destination) { return }
        let code = errno
        guard code == EPERM || code == EACCES, let existing = info(destination) else { throw posixError(code) }
        var unlocked = false
        var lifted: acl_t?
        if existing.st_flags & lockFlags != 0, source.st_flags & lockFlags != 0 {
            unlocked = withPath(destination) { lchflags($0, existing.st_flags & ~lockFlags) } == 0
        }
        if let acl = acl_get_fd_np(input, ACL_TYPE_EXTENDED) {
            acl_free(UnsafeMutableRawPointer(acl))
            lifted = clearAccessList(destination)
        }
        defer { if let lifted { acl_free(UnsafeMutableRawPointer(lifted)) } }
        if unlocked || lifted != nil, renameItem(partial, destination) { return }
        if let lifted { _ = withPath(destination) { acl_set_link_np($0, ACL_TYPE_EXTENDED, lifted) } }
        if unlocked { _ = withPath(destination) { lchflags($0, existing.st_flags) } }
        throw posixError(code)
    }

    /// A volume or share that can't store it is let pass: anything else fails the copy, so a move keeps the source
    private static func check(_ result: Int32, orAlso allowed: Int32 = ENOTSUP) throws {
        if result != 0, ![ENOTSUP, EOPNOTSUPP, EPERM, allowed].contains(errno) { throw posixError() }
    }

    /// Access list, hidden and locked flags. Done last: they can forbid every other change.
    private static func restoreProtection(_ source: stat, input: Int32, at destination: String) throws {
        try markingUnfinished(destination) {
            if let acl = acl_get_fd_np(input, ACL_TYPE_EXTENDED) {
                defer { acl_free(UnsafeMutableRawPointer(acl)) }
                try check(withPath(destination) { acl_set_link_np($0, ACL_TYPE_EXTENDED, acl) })
            }
            let flags = source.st_flags & (UInt32(UF_HIDDEN | UF_NODUMP) | lockFlags)
            guard flags != 0 else { return }
            guard let now = info(destination) else { throw posixError() }
            // Added to the file's own (clearing "compressed" empties the file); FAT and exFAT refuse some with EINVAL
            try check(withPath(destination) { lchflags($0, now.st_flags & UInt32(UF_SETTABLE) | flags) }, orAlso: EINVAL)
        }
    }

    /// A date no source has: the next run copies the file again, so a move can't delete the source meanwhile
    static let unfinishedDate = Date(timeIntervalSince1970: 315_619_200)  // 1980-01-02 UTC

    static func flush(_ path: String) throws {
        let fd = openFile(path, O_RDONLY)
        defer { if fd >= 0 { close(fd) } }
        guard fd >= 0, fsync(fd) == 0 else { throw posixError() }
    }

    static func markUnfinished(_ destination: String) {
        unprotect(destination)
        try? FileManager.default.setAttributes([.modificationDate: unfinishedDate], ofItemAtPath: destination)
    }

    static func markingUnfinished(_ destination: String, _ step: () throws -> Void) throws {
        do { try step() } catch {
            markUnfinished(destination)
            throw error
        }
    }

    private static func clearAccessList(_ path: String) -> acl_t? {
        var old: acl_t?
        _ = withPath(path) { old = acl_get_link_np($0, ACL_TYPE_EXTENDED); return old == nil ? -1 : 0 }
        guard let old, let empty = acl_init(1) else { return nil }
        defer { acl_free(UnsafeMutableRawPointer(empty)) }
        if withPath(path, { acl_set_link_np($0, ACL_TYPE_EXTENDED, empty) }) == 0 { return old }
        acl_free(UnsafeMutableRawPointer(old))
        return nil
    }

    @discardableResult
    private static func unprotect(_ path: String) -> Bool {
        guard let st = info(path) else { return false }
        var changed = false
        if st.st_flags & lockFlags != 0 { changed = withPath(path) { lchflags($0, st.st_flags & ~lockFlags) } == 0 }
        guard let acl = clearAccessList(path) else { return changed }
        acl_free(UnsafeMutableRawPointer(acl))
        return true
    }

    private static func setTimes(_ source: stat, fd: Int32) -> Bool {
        var modified = source.st_mtimespec
        var disk = statfs()
        if !fatDates.contains(modified.tv_sec), fstatfs(fd, &disk) == 0, isFAT(fsTypeName(disk)) {
            modified = timespec(tv_sec: min(max(modified.tv_sec, fatDates.lowerBound), fatDates.upperBound), tv_nsec: 0)
        }
        var times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), modified]
        guard futimens(fd, &times) == 0 else { return false }
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
        var born = source.st_birthtimespec
        _ = fsetattrlist(fd, &request, &born, MemoryLayout<timespec>.size, 0)  // not every volume has one
        return true
    }

    static func isAttributeFile(_ path: String) -> Bool {
        // Never waits on a pipe; a file that can't be read is not taken for the disk's own, so it gets reported
        let fd = openFile(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var start: [UInt8] = [0, 0, 0, 0]
        return read(fd, &start, 4) == 4 && start == [0, 5, 0x16, 7]
    }

    private static let attributeFileFolders = NSCache<NSString, NSNumber>()

    /// An ordinary "._x" beside x, where macOS would overwrite or delete it along with x
    private static func ordinaryNeighbor(of path: String) -> String? {
        let folder = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        // Asked once per folder: on a share each question can be a round trip
        var fs = statfs()
        var shared = attributeFileFolders.object(forKey: folder as NSString)?.boolValue
        if shared == nil, withPath(folder, { statfs($0, &fs) }) == 0 {
            shared = ["msdos", "exfat", "nfs"].contains(fsTypeName(fs))
            attributeFileFolders.setObject(NSNumber(value: shared!), forKey: folder as NSString)
        }
        guard shared == true, !name.hasPrefix("._") else { return nil }
        let neighbor = folder + "/._" + name
        guard let st = info(neighbor), (st.st_mode & S_IFMT) == S_IFREG, !isAttributeFile(neighbor) else { return nil }
        return neighbor
    }

    /// Permissions a newly created file gets under this process's umask (0644 with the usual
    /// 022). Read once at startup: umask() can only be read by setting it, which isn't
    /// safe while other threads create files.
    public static let defaultFileMode: Int = {
        let mask = umask(0)
        umask(mask)
        return 0o666 & ~Int(mask)
    }()

    /// Not set-user-ID and set-group-ID: they would run the copy as whoever copied it
    private static let keptModes: mode_t = 0o1777
    static let lockFlags = UInt32(UF_IMMUTABLE | UF_APPEND)

    /// clonefile and FileManager.copyItem carry every piece of metadata over. Takes off what the
    /// options leave out (--no-timestamps, --no-permissions, --no-attributes, --no-xattr), so
    /// every copy path follows the same options. Best effort: the contents are already copied.
    static func removeOmittedMetadata(at destination: URL, options: CopyOptions) {
        if !options.copyExtendedAttributes, let names = try? listExtendedAttributes(at: destination) {
            for name in names {
                _ = removexattr(destination.path, name, XATTR_NOFOLLOW)
            }
        }
        var attributes: [FileAttributeKey: Any] = [:]
        if !options.keepsTimestamps {
            let now = Date()
            attributes[.modificationDate] = now
            attributes[.creationDate] = now
        }
        if !options.keepsPermissions {
            attributes[.posixPermissions] = defaultFileMode
        }
        if !attributes.isEmpty {
            try? FileManager.default.setAttributes(attributes, ofItemAtPath: destination.path)
        }
    }

    /// A volume or attribute that doesn't allow it is left out; any other failure is an error
    private static func copyExtendedAttributes(from input: Int32, to output: Int32) throws {
        let length = flistxattr(input, nil, 0, 0)
        // ENOATTR: on FAT, a "._" file beside this one that isn't a valid attribute file
        guard length >= 0 || errno == ENOATTR || errno == ENOTSUP || errno == EPERM else { throw posixError() }
        guard length > 0 else { return }
        var names = [CChar](repeating: 0, count: length)
        let count = flistxattr(input, &names, length, 0)
        guard count >= 0 || errno == ENOATTR else { throw posixError() }
        guard count > 0 else { return }
        for name in names[0..<count].split(separator: 0) {
            let name = Array(name) + [0]
            let size = fgetxattr(input, name, nil, 0, 0, 0)
            if size < 0 {
                // Removed meanwhile, or not ours to read
                if errno == ENOATTR || errno == ENOTSUP || errno == EPERM { continue }
                throw posixError()
            }
            var value = [UInt8](repeating: 0, count: max(1, size))
            let read = fgetxattr(input, name, &value, size, 0, 0)
            guard read >= 0 else { throw posixError() }
            if fsetxattr(output, name, value, read, 0, 0) != 0 {
                if errno != ENOTSUP, errno != EPERM { throw posixError() }
            } else if strcmp(name, XATTR_RESOURCEFORK_NAME) == 0, fgetxattr(output, name, nil, 0, 0, 0) != read {
                throw posixError(ENOSPC)  // a full disk can keep part of a resource fork and report success
            }
        }
    }

    /// Lists extended attribute names
    public static func listExtendedAttributes(at url: URL) throws -> [String] {
        let path = url.path
        let length = listxattr(path, nil, 0, 0)
        guard length >= 0 else {
            if errno == ENOTSUP || errno == EPERM {
                return []  // Extended attributes not supported
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard length > 0 else { return [] }

        var buffer = [CChar](repeating: 0, count: length)
        let result = listxattr(path, &buffer, length, 0)
        guard result >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        // Parse null-separated list
        var names: [String] = []
        var start = 0
        for i in 0..<result {
            if buffer[i] == 0 {
                let name = String(cString: Array(buffer[start..<i]) + [0])
                names.append(name)
                start = i + 1
            }
        }
        return names
    }

    /// Gets an extended attribute value
    public static func getExtendedAttribute(name: String, at url: URL) throws -> Data? {
        let path = url.path
        let length = getxattr(path, name, nil, 0, 0, 0)
        guard length >= 0 else {
            if errno == ENOATTR || errno == ENOTSUP {
                return nil
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard length > 0 else { return Data() }

        var buffer = [UInt8](repeating: 0, count: length)
        let result = getxattr(path, name, &buffer, length, 0, 0)
        guard result >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        return Data(buffer[0..<result])
    }

    /// Sets an extended attribute value
    public static func setExtendedAttribute(name: String, value: Data, at url: URL) throws {
        let path = url.path
        try value.withUnsafeBytes { buffer in
            let result = setxattr(path, name, buffer.baseAddress, value.count, 0, 0)
            guard result == 0 else {
                if errno != ENOTSUP && errno != EPERM {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                return
            }
        }
    }

    /// Gets file size
    public static func fileSize(at url: URL) -> UInt64? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attrs?[.size] as? UInt64
    }

    /// Gets modification date
    public static func modificationDate(at url: URL) -> Date? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attrs?[.modificationDate] as? Date
    }

    private static let sampleSize = 4096  // 4KB samples for lightweight checksum

    /// Computes a lightweight SHA256 checksum by reading small samples from the first, middle,
    /// and last 4KB of a file. Total I/O per file is ~12KB regardless of file size, making this
    /// safe for network volumes. For files smaller than 12KB, reads the entire file.
    public static func checksumFile(at url: URL, fileSize: UInt64? = nil) throws -> SHA256Digest {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let size = fileSize ?? (self.fileSize(at: url) ?? 0)
        let sample = UInt64(sampleSize)

        var hasher = SHA256()

        // For small files (< 3 samples), just read the whole thing
        if size <= sample * 3 {
            while let data = try handle.read(upToCount: sampleSize), !data.isEmpty {
                hasher.update(data: data)
            }
            return hasher.finalize()
        }

        // Read first 4KB
        if let data = try handle.read(upToCount: sampleSize), !data.isEmpty {
            hasher.update(data: data)
        }

        // Seek to middle and read 4KB
        let middleOffset = (size - sample) / 2
        try handle.seek(toOffset: middleOffset)
        if let data = try handle.read(upToCount: sampleSize), !data.isEmpty {
            hasher.update(data: data)
        }

        // Seek to end and read last 4KB
        let endOffset = size - sample
        try handle.seek(toOffset: endOffset)
        if let data = try handle.read(upToCount: sampleSize), !data.isEmpty {
            hasher.update(data: data)
        }

        return hasher.finalize()
    }

    /// SHA256 of the whole file. `fromDisk`: what was stored, not what this Mac holds in memory.
    public static func fullChecksumFile(at url: URL, fromDisk: Bool = false) throws -> SHA256Digest {
        // By now the file may have been replaced by a pipe, which would never open
        let fd = openFile(url.path, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw posixError() }
        guard (st.st_mode & S_IFMT) == S_IFREG else { throw posixError(EFTYPE) }
        if fromDisk { dropFromMemory(fd) }
        // One reused buffer: memory doesn't grow with the file
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 16)
        defer { buffer.deallocate() }
        var hasher = SHA256()
        while true {
            let count = readFully(fd, buffer, chunkSize)
            guard count >= 0 else { throw posixError() }
            if count == 0 { return hasher.finalize() }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: count))
        }
    }

    static func dropFromMemory(_ fd: Int32) {
        _ = fsync(fd)
        var st = stat()
        if fstat(fd, &st) == 0, st.st_size > 0,
           let map = mmap(nil, Int(st.st_size), PROT_READ, MAP_SHARED, fd, 0), map != MAP_FAILED {
            _ = msync(map, Int(st.st_size), MS_INVALIDATE)
            munmap(map, Int(st.st_size))
        }
        _ = fcntl(fd, F_NOCACHE, 1)
    }

    /// Checks whether two same-sized files have identical contents. Compares the first, middle
    /// and last 4KB of each (~24KB of reads, so a network volume costs round trips, not bandwidth).
    /// With `full`, files whose samples match are then compared byte for byte, stopping at the
    /// first difference. A file that can't be read counts as different (it gets copied).
    public static func areFileContentsIdentical(source: URL, destination: URL, sourceSize: UInt64? = nil, full: Bool = false) -> Bool {
        let size = sourceSize ?? fileSize(at: source)
        guard let srcHash = try? checksumFile(at: source, fileSize: size),
              let dstHash = try? checksumFile(at: destination, fileSize: size) else {
            return false
        }
        guard srcHash == dstHash else { return false }
        // Small files were read whole by the sample pass
        guard full, let size, size > UInt64(sampleSize * 3) else { return true }
        return (try? fullContentsEqual(source, destination)) ?? false
    }

    /// Streams both files side by side and compares every byte, stopping at the first difference.
    /// Large files bypass the page cache so a big pass doesn't evict everything else.
    static func fullContentsEqual(_ a: URL, _ b: URL) throws -> Bool {
        let fdA = open(a.path, O_RDONLY)
        guard fdA >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fdA) }
        let fdB = open(b.path, O_RDONLY)
        guard fdB >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fdB) }
        if (fileSize(at: a) ?? 0) >= nocacheThreshold {
            _ = fcntl(fdA, F_NOCACHE, 1)
            _ = fcntl(fdB, F_NOCACHE, 1)
        }

        let bufferSize = chunkSize * 4
        let bufA = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 16)
        let bufB = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 16)
        defer { bufA.deallocate(); bufB.deallocate() }

        while true {
            let readA = readFully(fdA, bufA, bufferSize)
            let readB = readFully(fdB, bufB, bufferSize)
            guard readA >= 0, readB >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if readA != readB { return false }
            if readA == 0 { return true }
            if memcmp(bufA, bufB, readA) != 0 { return false }
        }
    }

    /// Reads up to `count` bytes, retrying short reads (common on network volumes). -1 on error.
    private static func readFully(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int {
        var total = 0
        while total < count {
            let n = read(fd, buffer + total, count - total)
            if n < 0 {
                if errno == EINTR { continue }
                return -1
            }
            if n == 0 { break }
            total += n
        }
        return total
    }

    /// Deletes a file with retry. Blocks the calling thread.
    public static func deleteFile(at url: URL, retryCount: Int = 3, retryWait: Int = 1) throws {
        var lastError: Error?
        let totalAttempts = 1 + retryCount  // 1 initial + N retries

        for attempt in 0..<max(1, totalAttempts) {
            do {
                try removeItem(atPath: url.path, restoringNeighbor: true, unlocking: false)  // a source
                return
            } catch let error as MacroboError {
                throw error  // not worth another try, which could succeed and hide where a "._" file was left
            } catch {
                lastError = error
                if attempt < totalAttempts - 1 {
                    Thread.sleep(forTimeInterval: TimeInterval(retryWait))
                }
            }
        }

        throw MacroboError.deleteFailed(url.path, lastError ?? NSError(domain: "macrobo", code: 5))
    }

    /// `restoringNeighbor` (a mirror) keeps an ordinary "._x" that would go with x; else it's an error
    static func removeItem(atPath path: String, restoringNeighbor: Bool, unlocking: Bool = true) throws {
        guard let st = info(path) else {
            if errno == ENOENT { return }
            throw posixError()
        }
        if (st.st_mode & S_IFMT) == S_IFDIR {
            guard withPath(path, { rmdir($0) }) == 0 else { throw MacroboError.folderInTheWay(path) }
            return
        }
        let neighbor = ordinaryNeighbor(of: path)
        let aside = (path as NSString).deletingLastPathComponent + "/.macrobo-aside-\(UUID().uuidString)"
        if let neighbor {
            guard restoringNeighbor else { throw MacroboError.attributeFileInTheWay(path) }
            guard renameItem(neighbor, aside) else { throw posixError() }
        }
        var failed: Error?
        if withPath(path, { unlink($0) }) != 0 {
            let code = errno
            if !(unlocking && (code == EPERM || code == EACCES) && unprotect(path) && withPath(path, { unlink($0) }) == 0) {
                failed = posixError(code)
            }
        }
        if let neighbor, !renameItem(aside, neighbor) {
            let left = "\(neighbor) was left at \(aside)"
            throw MacroboError.deleteFailed(path, NSError(domain: "macrobo", code: 11, userInfo: [NSLocalizedDescriptionKey: left]))
        }
        if let failed { throw failed }
    }

    /// Removes the partial file of a copy that failed for good, unless another run is copying it
    static func removePartial(forDestination destination: String) {
        let partial = partialPath(forDestination: destination)
        guard info(partial) != nil, let lock = try? CopyLock.take(destination) else { return }
        defer { _ = CopyLock.set(F_UNLCK, lock) }
        _ = withPath(partial) { unlink($0) }
    }
}

/// One lock file, one byte per destination; macOS drops the locks however macrobo ends
/// shortcut: misses another Mac, another user (sudo), and two names of one run differing only in capitals; needs a lock at the destination
enum CopyLock {
    static let path = NSTemporaryDirectory() + "macrobo.locks"  // TMPDIR doesn't move it
    // Never closed: closing any descriptor of it drops every lock of the process
    private static let file = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)

    /// The folder is named by its device and inode, so every path that leads to it locks the same byte
    static func take(_ destination: String) throws -> off_t? {
        let parent = (destination as NSString).deletingLastPathComponent
        var folder = stat()
        if FileOperations.withPath(parent, { stat($0, &folder) }) != 0 {
            try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
            _ = FileOperations.withPath(parent) { stat($0, &folder) }
        }
        let name = (destination as NSString).lastPathComponent.precomposedStringWithCanonicalMapping
            .folding(options: .caseInsensitive, locale: nil)
        let key = "\(folder.st_dev) \(folder.st_ino) \(name)"
        let position = SHA256.hash(data: Data(key.utf8)).prefix(7).reduce(off_t(0)) { $0 << 8 | off_t($1) }
        guard file >= 0, !set(F_WRLCK, position) else { return position }
        // Locks that don't work at all must not stop the copy
        return errno == EAGAIN || errno == EACCES ? nil : position
    }

    static func set(_ type: Int32, _ position: off_t) -> Bool {
        var range = flock()
        range.l_type = Int16(type)
        range.l_whence = Int16(SEEK_SET)
        range.l_start = position
        range.l_len = 1
        return fcntl(file, F_SETLK, &range) == 0
    }
}
