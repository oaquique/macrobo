import Foundation

/// How a destination compares file names. Two source names that differ only in a way the
/// destination ignores can't both exist there: the second would land on the first.
public enum NameMatching: Sendable, Equatable {
    /// Every distinct name is a distinct file (case-sensitive, and no Unicode normalization)
    case exact
    /// Case-sensitive, but accented letters stored two ways (NFC/NFD) are one name (APFS, HFS+)
    case ignoresNormalization
    /// Capital letters don't matter, nor do ß and ss or NFC/NFD (APFS)
    case ignoresCase
    /// HFS+: ß and ss differ. Measured on real volumes; a pair wrongly joined is only reported, never lost
    case ignoresHFSCase
    /// The same, plus the characters Windows doesn't allow (exFAT, SMB shares)
    case ignoresSimpleCase
    /// As above, but only A to Z and the 30 letters À to Þ have capitals (FAT, measured)
    case ignoresWesternCase

    /// The name as the destination sees it: equal keys mean the same file there
    public func key(_ path: String) -> String {
        switch self {
        case .exact:
            return path
        case .ignoresNormalization:
            return path.precomposedStringWithCanonicalMapping
        case .ignoresCase:
            // Same result, far cheaper: this runs several times per file
            if path.utf8.allSatisfy({ $0 < 0x80 }) { return path.lowercased() }
            // Full case folding: "Die großen" and "Die Grossen" both become "die grossen"
            // Decomposed first: "İ" is one letter and its small form two, which must still match
            return Self.modernCyrillic(path.decomposedStringWithCanonicalMapping).folding(options: [.caseInsensitive], locale: nil)
        case .ignoresHFSCase, .ignoresSimpleCase:
            let swapped = self == .ignoresSimpleCase ? Self.windowsCharacters(path) : path
            // HFS+ ignores invisible characters and pairs Georgian capitals; exFAT ignores U+F02A
            let kept = String.UnicodeScalarView(swapped.unicodeScalars.compactMap { scalar in
                if self == .ignoresSimpleCase { return scalar.value == 0xF02A ? nil : scalar }
                switch scalar.value {
                case 0x200C...0x200F, 0x202A...0x202E, 0x206A...0x206F, 0xFEFF: return nil
                case 0x10A0...0x10C5: return Unicode.Scalar(scalar.value + 0x30)
                default: return scalar
                }
            })
            let name = Self.modernCyrillic(String(kept).decomposedStringWithCanonicalMapping)
            if name.utf8.allSatisfy({ $0 < 0x80 }) { return name.lowercased() }
            // One letter for one letter: a folding that makes two (ß to ss) doesn't apply
            var key = String.UnicodeScalarView()
            for scalar in name.unicodeScalars {
                let folded = String(scalar).folding(options: [.caseInsensitive], locale: nil).unicodeScalars
                let lower = scalar.properties.lowercaseMapping.unicodeScalars
                key.append(folded.count == 1 ? folded.first! : lower.count == 1 ? lower.first! : scalar)
            }
            return String(key)
        case .ignoresWesternCase:
            var key = String.UnicodeScalarView()
            for scalar in Self.windowsCharacters(path).precomposedStringWithCanonicalMapping.unicodeScalars {
                let hasCapital = (0x41...0x5A).contains(scalar.value) || (0xC0...0xDE).contains(scalar.value) && scalar.value != 0xD7
                key.append(hasCapital ? Unicode.Scalar(scalar.value + 0x20)! : scalar)
            }
            return String(key)
        }
    }

    /// macOS stores U+F001 to U+F029 for characters Windows formats and shares refuse (measured)
    private static func windowsCharacters(_ name: String) -> String {
        guard name.unicodeScalars.contains(where: { (0xF001...0xF029).contains($0.value) }) else { return name }
        let marks = Array("\"*:<>?\\| .".unicodeScalars)
        return String(String.UnicodeScalarView(name.unicodeScalars.map { scalar in
            switch scalar.value {
            case 0xF001...0xF01F: return Unicode.Scalar(scalar.value - 0xF000)!
            case 0xF020...0xF029: return marks[Int(scalar.value - 0xF020)]
            default: return scalar
            }
        }))
    }

    /// Nine historic Cyrillic letters are variants of common ones. APFS knows; Foundation's folding doesn't.
    private static func modernCyrillic(_ name: String) -> String {
        guard name.unicodeScalars.contains(where: { (0x1C80...0x1C88).contains($0.value) }) else { return name }
        return name.unicodeScalars.map {
            (0x1C80...0x1C88).contains($0.value) ? $0.properties.uppercaseMapping.lowercased() : String($0)
        }.joined()
    }

    /// Why two such names clash, for the summary
    var reason: String {
        switch self {
        case .ignoresCase, .ignoresHFSCase, .ignoresSimpleCase, .ignoresWesternCase: return "the destination ignores capital letters, so only one fits"
        case .exact, .ignoresNormalization: return "the destination treats these names as the same, so only one fits"
        }
    }

    /// A link is replaced by a folder, so what it points to doesn't count
    public static func of(_ path: String) -> NameMatching { NameRules.of(path).matching }

    var ignoresCapitals: Bool { self != .exact && self != .ignoresNormalization }
}

public struct NameRules: Sendable {
    public let matching: NameMatching
    /// It keeps the attributes of "x" in a file named "._x"
    public let attributeFiles: Bool
    var type = ""

    static func of(_ path: String) -> NameRules {
        var dir = (path as NSString).standardizingPath
        var info = stat()
        while dir != "/", !dir.isEmpty, FileOperations.withPath(dir, { lstat($0, &info) }) != 0 || info.st_mode & S_IFMT != S_IFDIR {
            dir = (dir as NSString).deletingLastPathComponent
        }
        if dir.isEmpty { dir = "/" }
        let type = VolumeInfo.fileSystemType(of: dir) ?? ""
        let ignoring: [String: NameMatching] = ["apfs": .ignoresCase, "hfs": .ignoresHFSCase, "msdos": .ignoresWesternCase]
        // 0: case-insensitive; 1: case-sensitive; -1: unknown (treated as case-sensitive)
        let matching = pathconf(dir, _PC_CASE_SENSITIVE) == 0 ? ignoring[type] ?? .ignoresSimpleCase
            : type == "apfs" || type == "hfs" ? .ignoresNormalization : .exact
        return NameRules(matching: matching, attributeFiles: !VolumeInfo.storesAttributes(dir), type: type)
    }
}

/// Asked once per volume, found in the mount table; a missing folder has its parent's
struct DestinationRules: Sendable {
    let root: NameRules
    private var mounts: [(folder: String, rules: NameRules)] = []

    init(_ destination: String) {
        root = NameRules.of(destination)
        var table: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&table, MNT_NOWAIT)
        for i in 0..<max(0, Int(count)) {
            var entry = table![i]
            let point = withUnsafeBytes(of: &entry.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            if point.hasPrefix(destination + "/") {
                mounts.append((String(point.dropFirst(destination.count)), NameRules.of(point)))
            }
        }
        mounts.sort { $0.folder.count > $1.folder.count }
    }

    func of(_ folder: String) -> NameRules {
        mounts.first { (folder + "/").range(of: $0.folder + "/", options: [.anchored, .caseInsensitive]) != nil }?.rules ?? root
    }
}

/// A source file left out because another source file has the same name at the destination
public struct NameClash: Sendable, Equatable {
    /// Relative path of the file not copied ("/a/b.m4a")
    public let path: String
    /// Relative path of the file copied in its place
    public let sameAs: String
}

public enum NameClashes {
    /// Keeps the first of each group of names the destination takes for one; `stay` is what a move must not delete
    public static func resolve(
        _ files: [FileInfo], folders: Set<String> = [], unreadable: [String] = [], leftOut: [String] = [],
        rules: (String) -> NameRules
    ) -> (keep: [FileInfo], clashes: [NameClash], stay: Set<String>) {
        var cache: [String: NameRules] = [:]
        func rule(_ path: String) -> NameRules {
            // Not NSString: it shows with thousands of files
            let folder = String(path[..<(path.utf8.lastIndex(of: 0x2F) ?? path.startIndex)])
            if let known = cache[folder] { return known }
            let found = rules(folder)
            cache[folder] = found
            return found
        }
        func key(_ path: String) -> String { rule(path).matching.key(path) }
        func chain(_ path: String) -> [String] {
            var found: [String] = [], path = path
            while path.count > 1 { found.append(path); path = (path as NSString).deletingLastPathComponent }
            return found
        }
        let folderNames = Dictionary(folders.map { (key($0), $0) }) { min($0, $1) }
        let closed = Dictionary(unreadable.map { (key($0), $0) }) { min($0, $1) }
        lazy var fileNames = Set(files.map { key($0.relativePath) })
        var groups: [String: [Int]] = [:]
        var left = Set<Int>(), stay = Set<String>(), stayKeys = Set<String>()
        var clashes: [NameClash] = []
        func leave(_ i: Int, sameAs other: String) {
            left.insert(i)
            clashes.append(NameClash(path: files[i].relativePath, sameAs: other))
            stay.insert(files[i].relativePath)
            stayKeys.insert(key(other))
        }
        for (i, file) in files.enumerated() {
            let path = file.relativePath, its = rule(path), own = its.matching.key(path)
            if let folder = folderNames[own] {
                leave(i, sameAs: folder)
            } else if !closed.isEmpty, let other = chain(path).compactMap({ above in closed[key(above)].flatMap { $0 == above ? nil : $0 } }).first {
                leave(i, sameAs: other)
            } else if its.attributeFiles, case let name = file.url.lastPathComponent, name.hasPrefix("._"),
                      case let other = ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(String(name.dropFirst(2))), fileNames.contains(key(other)) {
                leave(i, sameAs: other)
            } else {
                groups[own, default: []].append(i)
            }
        }
        for indices in groups.values where indices.count > 1 {
            let sorted = indices.sorted { files[$0].relativePath < files[$1].relativePath }
            for i in sorted.dropFirst() { leave(i, sameAs: files[sorted[0]].relativePath) }
        }
        // What the options leave out may be copied by the next run, over the file a move took away
        if !leftOut.isEmpty {
            let names = Dictionary(leftOut.map { (key($0), $0) }) { min($0, $1) }
            var reported = Set<String>()
            for (i, file) in files.enumerated() where !left.contains(i) {
                for above in chain(file.relativePath) {
                    guard let other = names[key(above)], other != above else { continue }
                    stay.insert(file.relativePath)
                    if reported.insert(other).inserted { clashes.append(NameClash(path: other, sameAs: above)) }
                }
            }
        }
        for file in files where !stayKeys.isEmpty && chain(file.relativePath).contains(where: { stayKeys.contains(key($0)) }) {
            stay.insert(file.relativePath)
        }
        let keep = left.isEmpty ? files : files.indices.filter { !left.contains($0) }.map { files[$0] }
        return (keep, clashes.sorted { $0.path < $1.path }, stay)
    }
}
