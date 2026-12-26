import Foundation

public struct ConfigFile {
    public let values: [String: String]
    private let lines: [String: Int]
    private let problem: String?

    public static func load(from path: String) throws -> ConfigFile {
        let expandedPath = (path as NSString).expandingTildeInPath
        let content = try String(contentsOfFile: expandedPath, encoding: .utf8)
        let config = parse(content)
        // A mistake is reported before anything else, a missing source included
        var unused = CopyOptions(source: URL(fileURLWithPath: "/"), destination: URL(fileURLWithPath: "/"))
        try config.apply(to: &unused)
        return config
    }

    public static func loadJob(named name: String) throws -> ConfigFile {
        let configDir = ("~/.config/macrobo" as NSString).expandingTildeInPath
        let path = (configDir as NSString).appendingPathComponent("\(name).conf")
        return try load(from: path)
    }

    public static func parse(_ content: String) -> ConfigFile {
        var values: [String: String] = [:]
        var lines: [String: Int] = [:]
        var problem: String?
        for (index, line) in content.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let number = index + 1
            guard let colonIndex = trimmed.firstIndex(of: ":") else {
                let what = trimmed.contains(" ") ? "unknown setting" : "invalid value \"\" for"
                let hint = switches[trimmed] != nil || trimmed == "include-empty" ? " (use true or false)" : ""
                problem = problem ?? "Config line \(number): \(what) \"\(trimmed)\"\(hint)"
                continue
            }
            let key = trimmed[..<colonIndex].trimmingCharacters(in: .whitespaces)
            let value = trimmed[trimmed.index(after: colonIndex)...].trimmingCharacters(in: .whitespaces)
            if values[key] != nil { problem = problem ?? "Config line \(number): repeated setting \"\(key)\"" }
            values[key] = value
            lines[key] = number
        }
        return ConfigFile(values: values, lines: lines, problem: problem)
    }

    /// Throws on anything it can't read; settings also on the command line are checked, not applied
    public func apply(to options: inout CopyOptions, setOnCommandLine: Set<String> = []) throws {
        if let problem { throw MacroboError.refused(problem) }
        for (key, value) in values.sorted(by: { lines[$0.key, default: 0] < lines[$1.key, default: 0] }) {
            var unused = options
            if setOnCommandLine.contains(key) { try set(key, value, in: &unused) } else { try set(key, value, in: &options) }
        }
    }
    /// Each switch and what "true" sets
    private static let switches: [String: (WritableKeyPath<CopyOptions, Bool>, Bool)] = [
        "mirror": (\.mirror, true), "purge": (\.purge, true), "allow-mass-delete": (\.allowMassDelete, true),
        "skip-hidden": (\.skipHidden, true), "exclude-older": (\.excludeOlder, true), "exclude-extra": (\.excludeExtra, true),
        "include-same": (\.includeSame, true), "checksum": (\.checksum, true), "checksum-full": (\.checksumFull, true),
        "verbose": (\.verbose, true), "quiet": (\.quiet, true), "move": (\.moveFiles, true), "move-all": (\.moveAll, true),
        "verify": (\.verify, true), "dry-run": (\.dryRun, true), "list": (\.dryRun, true),
        "no-empty": (\.includeEmptyDirectories, false), "no-resume": (\.resumePartial, false),
        "no-attributes": (\.copyAttributes, false), "no-timestamps": (\.copyTimestamps, false),
        "no-permissions": (\.copyPermissions, false), "no-xattr": (\.copyExtendedAttributes, false),
    ]

    private func set(_ key: String, _ value: String, in options: inout CopyOptions) throws {
        let invalid = "Config line \(lines[key, default: 0]): invalid value \"\(value)\" for \"\(key)\""
        func read<T>(_ parsed: T?) throws -> T {
            guard let parsed else { throw MacroboError.refused(invalid) }
            return parsed
        }
        var words: [String] { value.split(whereSeparator: \.isWhitespace).map(String.init) }
        if key == "include-empty" || Self.switches[key] != nil {
            guard let on = Bool(value.lowercased()) else { throw MacroboError.refused(invalid + " (use true or false)") }
            // include-empty is the default, so there is nothing to set
            if on, let (option, state) = Self.switches[key] { options[keyPath: option] = state }
            return
        }
        switch key {
        case "source", "destination": break
        case "threads": options.threadCount = try read(Int(value))
        case "retry": options.retryCount = try read(Int(value))
        case "wait": options.retryWaitSeconds = try read(Int(value))
        case "exclude-files": options.excludeFiles = words
        case "exclude-dirs": options.excludeDirectories = words
        case "include-files": options.includeFiles = words
        case "max-size": options.maxFileSize = try read(parseSize(value))
        case "min-size": options.minFileSize = try read(parseSize(value))
        case "bwlimit": options.bandwidthLimit = try read(parseSize(value))
        case "progress": options.progressMode = try read(CopyOptions.ProgressMode(rawValue: value))
        case "log", "log-append":
            if key == "log" && values["log-append"] != nil { return }
            let path = try read(value.isEmpty ? nil : value)
            options.logFile = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            options.appendLog = key == "log-append"
        default:
            throw MacroboError.refused("Config line \(lines[key, default: 0]): unknown setting \"\(key)\"")
        }
    }
}
