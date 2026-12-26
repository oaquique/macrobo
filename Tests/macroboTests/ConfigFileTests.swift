import XCTest
@testable import MacroboLib

final class ConfigFileTests: XCTestCase {
    func testParseBasicConfig() {
        let content = "source: ~/Photos\ndestination: /Volumes/NAS\nmirror: true\nthreads: 4"
        let config = ConfigFile.parse(content)
        XCTAssertEqual(config.values["source"], "~/Photos")
        XCTAssertEqual(config.values["mirror"], "true")
        XCTAssertEqual(config.values["threads"], "4")
    }

    func testSkipsCommentsAndEmptyLines() {
        let content = "# comment\nsource: /src\n\ndestination: /dst"
        let config = ConfigFile.parse(content)
        XCTAssertEqual(config.values.count, 2)
    }

    private func blank() -> CopyOptions {
        CopyOptions(source: URL(fileURLWithPath: "/src"), destination: URL(fileURLWithPath: "/dst"))
    }

    private func options(_ content: String, commandLine: Set<String> = []) throws -> CopyOptions {
        var options = blank()
        try ConfigFile.parse(content).apply(to: &options, setOnCommandLine: commandLine)
        return options
    }

    private func refusal(_ content: String) -> String? {
        do { _ = try options(content); return nil } catch { return error.localizedDescription }
    }

    /// Every key v2.0.57 accepts, with valid values, gives the same options
    func testExistingConfigStillWorks() throws {
        let o = try options("""
            # backup
            source: /a
            destination: /b
            mirror: true
            purge: True
            allow-mass-delete: true
            skip-hidden: true
            threads: 16
            retry: 1
            wait: 2
            exclude-files: *.tmp  *.log
            exclude-dirs: .git node_modules
            include-files: *.jpg
            exclude-older: true
            exclude-extra: true
            include-same: true
            checksum: true
            checksum-full: false
            max-size: 2G
            min-size: 1K
            bwlimit: 50M
            verbose: false
            quiet: true
            """)
        XCTAssertTrue(o.mirror && o.purge && o.allowMassDelete && o.skipHidden)
        XCTAssertTrue(o.excludeOlder && o.excludeExtra && o.includeSame && o.checksum && o.quiet)
        XCTAssertFalse(o.checksumFull || o.verbose)
        XCTAssertEqual([o.threadCount, o.retryCount, o.retryWaitSeconds], [16, 1, 2])
        XCTAssertEqual(o.excludeFiles, ["*.tmp", "*.log"])
        XCTAssertEqual(o.excludeDirectories, [".git", "node_modules"])
        XCTAssertEqual(o.includeFiles, ["*.jpg"])
        XCTAssertEqual(o.maxFileSize, 2_000_000_000)
        XCTAssertEqual(o.minFileSize, 1_000)
        XCTAssertEqual(o.bandwidthLimit, 50_000_000)
    }

    func testEveryOptionWorksInConfig() throws {
        let o = try options("""
            no-empty: true
            no-resume: true
            log-append: ~/run.log
            progress: json
            no-attributes: true
            no-timestamps: true
            no-permissions: true
            no-xattr: true
            move: true
            move-all: true
            verify: true
            dry-run: true
            """)
        XCTAssertFalse(o.includeEmptyDirectories || o.resumePartial || o.copyAttributes)
        XCTAssertFalse(o.copyTimestamps || o.copyPermissions || o.copyExtendedAttributes)
        XCTAssertEqual(o.logFile?.path, ("~/run.log" as NSString).expandingTildeInPath)
        XCTAssertTrue(o.appendLog && o.moveFiles && o.moveAll && o.verify && o.dryRun)
        XCTAssertEqual(o.progressMode, .json)
        XCTAssertFalse(try options("log: /x.log").appendLog)
        XCTAssertTrue(try options("list: true").dryRun)
        XCTAssertTrue(try options("include-empty: true").includeEmptyDirectories)
    }

    func testCommandLineWinsOverConfig() throws {
        let o = try options("no-empty: true\nlog-append: /c.log", commandLine: ["no-empty", "log-append"])
        XCTAssertTrue(o.includeEmptyDirectories)
        XCTAssertNil(o.logFile)
    }

    func testRepeatedSettingStops() {
        XCTAssertEqual(refusal("exclude-dirs: a\n\nexclude-dirs: b"), "Config line 3: repeated setting \"exclude-dirs\"")
    }

    func testBadSettingsStop() {
        XCTAssertEqual(refusal("mirorr: true"), "Config line 1: unknown setting \"mirorr\"")
        XCTAssertEqual(refusal("# c\nmirror: yes"), "Config line 2: invalid value \"yes\" for \"mirror\" (use true or false)")
        XCTAssertEqual(refusal("threads: many"), "Config line 1: invalid value \"many\" for \"threads\"")
        XCTAssertEqual(refusal("max-size: big"), "Config line 1: invalid value \"big\" for \"max-size\"")
        XCTAssertEqual(refusal("progress: bogus"), "Config line 1: invalid value \"bogus\" for \"progress\"")
        XCTAssertEqual(refusal("exclude-dirs .git"), "Config line 1: unknown setting \"exclude-dirs .git\"")
        XCTAssertEqual(refusal("mirror"), "Config line 1: invalid value \"\" for \"mirror\" (use true or false)")
        XCTAssertEqual(refusal("threads"), "Config line 1: invalid value \"\" for \"threads\"")
    }
}
