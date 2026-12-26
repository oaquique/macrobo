import Foundation

/// Facts about where a path lives, read from the mount table so they work even when the
/// path itself can't be opened (a share that denies access is still listed as mounted).
enum VolumeInfo {
    /// File system types that are network shares
    private static let networkTypes: Set<String> = ["nfs", "smbfs", "afpfs", "webdav", "cifs"]

    /// The network file system type ("nfs", "smbfs", ...) of the mount holding `path`,
    /// or nil when it's a local disk or can't be determined
    static func networkFileSystemType(of path: String) -> String? {
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&mounts, MNT_NOWAIT)
        guard count > 0, let mounts else { return nil }

        let standardized = (path as NSString).standardizingPath
        var bestMatch: (length: Int, type: String)?
        for i in 0..<Int(count) {
            var entry = mounts[i]
            let mountPoint = withUnsafeBytes(of: &entry.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            let type = withUnsafeBytes(of: &entry.f_fstypename) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            let isUnder = mountPoint == "/" || standardized == mountPoint || standardized.hasPrefix(mountPoint + "/")
            if isUnder && mountPoint.count > (bestMatch?.length ?? -1) {
                bestMatch = (mountPoint.count, type)
            }
        }
        guard let bestMatch, networkTypes.contains(bestMatch.type) else { return nil }
        return bestMatch.type
    }

    struct Mount { let type, from, on, path: String; let isLocal: Bool }

    /// Safe on worker threads, unlike the mount table. A link is placed where it is, not where it points; nil when it can't be asked
    static func mount(holding path: String) -> Mount? {
        var st = stat(), fs = statfs()
        let isLink = FileOperations.withPath(path, { lstat($0, &st) }) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
        let base = isLink ? (path as NSString).deletingLastPathComponent : path
        guard FileOperations.withPath(base, { statfs($0, &fs) }) == 0 else { return nil }
        func text<T>(_ field: inout T) -> String { withUnsafeBytes(of: &field) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) } }
        return Mount(type: text(&fs.f_fstypename), from: text(&fs.f_mntfromname), on: text(&fs.f_mntonname),
                     path: CopyOptions.resolved(base) + (isLink ? "/" + (path as NSString).lastPathComponent : ""),
                     isLocal: fs.f_flags & UInt32(MNT_LOCAL) != 0)
    }

    /// Whether two network paths are one file by server, share and path; nil when unsure: false only
    /// for two SMB mounts, or two NFS mounts, or one of each that name the share, whose paths differ
    static func isSameAddress(_ a: Mount, _ b: Mount, lookup: (String) -> Set<Data> = addresses) -> Bool? {
        guard [a.type, b.type].allSatisfy({ $0 == "smbfs" || $0 == "nfs" }) else {
            return a.from == b.from && a.path.dropFirst(a.on.count) == b.path.dropFirst(b.on.count) ? true : nil
        }
        guard var x = address(a), var y = address(b) else { return nil }
        if x.isNFS != y.isNFS {
            if x.isNFS { swap(&x, &y) }  // x: SMB, y: NFS
            // The export may go on below the share's folder, in hidden folders (".../Share/.data")
            guard let share = y.root.lastIndex(of: x.root[0]) else { return nil }
            y.root = [x.root[0]] + y.root[(share + 1)...].filter { !$0.hasPrefix(".") }
        }
        guard x.root + x.below == y.root + y.below else { return false }
        // Looked up only now, so ordinary runs do no lookups
        if x.server == y.server { return true }
        // One server can have addresses that share nothing (two network cards, a VPN)
        return lookup(x.server).isDisjoint(with: lookup(y.server)) ? nil : true
    }

    /// `from` may hold a password: never print or log it
    private static func address(_ mount: Mount) -> (isNFS: Bool, server: String, root: [String], below: [String])? {
        func folded(_ text: String) -> String { text.precomposedStringWithCanonicalMapping.lowercased() }
        func parts(_ path: some StringProtocol) -> [String] { path.split(separator: "/").map { folded(String($0)) } }
        let top = parts(mount.on), full = parts(mount.path)
        guard full.starts(with: top) else { return nil }
        var server: String, root: [String]
        if mount.type == "smbfs", mount.from.hasPrefix("//") {
            var names = mount.from.dropFirst(2).split(separator: "/").map(String.init)
            guard names.count > 1 else { return nil }
            server = String(names.removeFirst().split(separator: "@").last ?? "")
            if !server.hasPrefix("["), server.filter({ $0 == ":" }).count == 1 { server = String(server.prefix { $0 != ":" }) }
            server = server.removingPercentEncoding ?? server
            root = names.map { folded($0.removingPercentEncoding ?? $0) }
        } else if mount.type == "nfs", let colon = mount.from.range(of: ":/") {
            server = String(mount.from[..<colon.lowerBound])
            root = parts(mount.from[colon.upperBound...])
        } else {
            return nil
        }
        // Finder's Bonjour name for a server isn't a host name; "<name>.local" is
        server = folded(server).replacingOccurrences(of: "._smb._tcp", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return (mount.type == "nfs", server, root, Array(full.dropFirst(top.count)))
    }

    private static func addresses(of server: String) -> Set<Data> {
        var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
        hints.ai_socktype = SOCK_STREAM
        guard getaddrinfo(server, nil, &hints, &list) == 0, let list else { return [] }
        defer { freeaddrinfo(list) }
        return Set(sequence(first: list) { $0.pointee.ai_next }.map { Data(bytes: $0.pointee.ai_addr, count: Int($0.pointee.ai_addrlen)) })
    }

    /// The file system type ("apfs", "hfs", "smbfs", ...) of the volume holding `path`
    static func fileSystemType(of path: String) -> String? {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return nil }
        return withUnsafeBytes(of: &fs.f_fstypename) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }

    /// True when the volume stores extended attributes itself. Elsewhere (FAT, exFAT, NFS) macOS
    /// keeps those of "x" in a file named "._x".
    static func storesAttributes(_ path: String) -> Bool {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return false }
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
        struct Reply { var length: UInt32 = 0; var capabilities = vol_capabilities_attr_t() }
        var reply = Reply()
        // It only answers for the top of the volume
        guard withUnsafeBytes(of: &fs.f_mntonname, { getattrlist($0.baseAddress!.assumingMemoryBound(to: CChar.self), &request, &reply, MemoryLayout<Reply>.size, 0) }) == 0
        else { return false }
        let interfaces = Int(VOL_CAPABILITIES_INTERFACES)
        let flag = UInt32(VOL_CAP_INT_EXTENDED_ATTR)
        return withUnsafeBytes(of: reply.capabilities) { bytes in
            let words = bytes.bindMemory(to: UInt32.self)  // capabilities[4], then valid[4]
            return words[interfaces] & words[4 + interfaces] & flag != 0
        }
    }

    enum DirectoryProblem: Equatable {
        case missing
        case notDirectory
        /// Exists but can't be opened; the reason is the system's ("Permission denied")
        case unreadable(String)
    }

    /// Checks that `path` can be opened as a directory. Returns nil when it can.
    static func directoryProblem(at path: String) -> DirectoryProblem? {
        var st = stat()
        let found = URL(fileURLWithPath: path).withUnsafeFileSystemRepresentation { fsPath -> Int32 in
            guard let fsPath else { return -1 }
            return fstatat(AT_FDCWD, fsPath, &st, 0)
        }
        if found != 0 {
            let code = errno
            return code == ENOENT ? .missing : .unreadable(String(cString: strerror(code)))
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { return .notDirectory }
        // Listing needs read and search permission
        if access(path, R_OK | X_OK) != 0 {
            return .unreadable(String(cString: strerror(errno)))
        }
        return nil
    }

    /// Why files can't be created in the folder at `path` ("Permission denied"), or nil if they can
    static func writeProblem(at path: String) -> String? {
        access(path, W_OK | X_OK) == 0 ? nil : String(cString: strerror(errno))
    }

    /// True when `path` sits in a plain folder under /Volumes rather than on a mounted drive or
    /// share: a mount point left behind after its share was unmounted (or never mounted)
    static func isUnderUnmountedVolumeFolder(_ path: String, volumesRoot: String = "/Volumes") -> Bool {
        // standardizingPath drops "/private" only from paths that exist, so a match as given comes first
        let standardized = path.hasPrefix(volumesRoot + "/") ? path : (path as NSString).standardizingPath
        guard standardized.hasPrefix(volumesRoot + "/") else { return false }
        // The deepest folder that exists: a share may be mounted further down
        var deepest = standardized
        var volumes = stat(), folder = stat()
        while deepest != volumesRoot, stat(deepest, &folder) != 0 { deepest = (deepest as NSString).deletingLastPathComponent }
        guard deepest != volumesRoot, stat(volumesRoot, &volumes) == 0,
              (folder.st_mode & S_IFMT) == S_IFDIR else { return false }
        // A mounted volume has its own device; a leftover folder shares /Volumes' device
        return folder.st_dev == volumes.st_dev
    }
}
