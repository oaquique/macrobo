import XCTest
@testable import MacroboLib

final class CopyEngineTests: XCTestCase {
    var srcDir: URL!
    var dstDir: URL!

    override func setUp() {
        super.setUp()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("macrobo-integration-\(UUID().uuidString)")
        srcDir = base.appendingPathComponent("src")
        dstDir = base.appendingPathComponent("dst")
        try! FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: srcDir.deletingLastPathComponent())
        super.tearDown()
    }

    private func createFile(_ name: String, in dir: URL, content: String = "test content") {
        let file = dir.appendingPathComponent(name)
        let parent = file.deletingLastPathComponent()
        try! FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try! Data(content.utf8).write(to: file)
    }

    private func runCopy(options: CopyOptions) async throws -> CopyResult {
        let logger = Logger(quiet: true)
        let progress = ProgressReporter(quiet: true)
        let engine = CopyEngine(options: options, logger: logger, progress: progress)
        return try await engine.run()
    }

    func testBasicCopy() async throws {
        createFile("file1.txt", in: srcDir, content: "hello")
        createFile("subdir/file2.txt", in: srcDir, content: "world")
        let options = CopyOptions(source: srcDir, destination: dstDir)
        let result = try await runCopy(options: options)
        XCTAssertEqual(result.filesCopied, 2)
        XCTAssertEqual(result.filesFailed, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dstDir.appendingPathComponent("file1.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dstDir.appendingPathComponent("subdir/file2.txt").path))
    }

    func testReadOnlySourceFolderCopiesAgain() async throws {
        defer { for dir in [srcDir!, dstDir!] { Darwin.chmod(dir.path, 0o755) } }
        createFile("f", in: srcDir)
        Darwin.chmod(srcDir.path, 0o555)
        var options = CopyOptions(source: srcDir, destination: dstDir)
        _ = try await runCopy(options: options)
        Darwin.chmod(srcDir.path, 0o755)
        createFile("g", in: srcDir)
        Darwin.chmod(srcDir.path, 0o555)
        options.dryRun = true
        let dry = try await runCopy(options: options)
        XCTAssertEqual(dry.filesFailed, 0)
        options.dryRun = false
        let result = try await runCopy(options: options)
        XCTAssertEqual(result.filesFailed, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dstDir.appendingPathComponent("g").path))
        var there = stat()
        XCTAssertEqual(stat(dstDir.path, &there), 0)
        XCTAssertEqual(there.st_mode & 0o777, 0o555)
    }

    func testReadOnlyDestinationOfAWritableSourceIsStillRefused() async throws {
        createFile("f", in: srcDir)
        try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)
        Darwin.chmod(dstDir.path, 0o555)
        defer { Darwin.chmod(dstDir.path, 0o755) }
        do {
            _ = try await runCopy(options: CopyOptions(source: srcDir, destination: dstDir))
            XCTFail("not refused")
        } catch {
            XCTAssertTrue(error.localizedDescription.hasSuffix("/dst: Permission denied"), error.localizedDescription)
        }
    }

    func testNoPermissionsLeavesAReadOnlyDestinationAlone() async throws {
        createFile("f", in: srcDir)
        try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)
        for dir in [srcDir!, dstDir!] { Darwin.chmod(dir.path, 0o555) }
        defer { for dir in [srcDir!, dstDir!] { Darwin.chmod(dir.path, 0o755) } }
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.copyPermissions = false
        do {
            _ = try await runCopy(options: options)
            XCTFail("not refused")
        } catch {
            XCTAssertTrue(error.localizedDescription.hasSuffix("/dst: Permission denied"), error.localizedDescription)
        }
        var there = stat()
        XCTAssertEqual(stat(dstDir.path, &there), 0)
        XCTAssertEqual(there.st_mode & 0o777, 0o555)
    }

    /// The FAT test disk stands for a disk mounted inside the source
    func testADiskInsideTheSourceAnswersForItsOwnAttributeFiles() throws {
        guard let disks = ProcessInfo.processInfo.environment["MACROBO_DISKS"],
              FileManager.default.fileExists(atPath: disks + "/mnt_fat") else { throw XCTSkip("no test disk") }
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.moveFiles = true
        let engine = CopyEngine(options: options, logger: Logger(quiet: true), progress: ProgressReporter(quiet: true))
        XCTAssertFalse(engine.keepsAttributeFiles(srcDir.appendingPathComponent("f")))
        XCTAssertTrue(engine.keepsAttributeFiles(URL(fileURLWithPath: disks + "/mnt_fat/f")))
    }

    func testSkipsIdenticalFiles() async throws {
        createFile("same.txt", in: srcDir, content: "unchanged")
        let options = CopyOptions(source: srcDir, destination: dstDir)
        _ = try await runCopy(options: options)
        let result = try await runCopy(options: options)
        XCTAssertEqual(result.filesCopied, 0)
    }

    func testExcludeFiles() async throws {
        createFile("keep.txt", in: srcDir)
        createFile("skip.log", in: srcDir)
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.excludeFiles = ["*.log"]
        let result = try await runCopy(options: options)
        XCTAssertEqual(result.filesCopied, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dstDir.appendingPathComponent("keep.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dstDir.appendingPathComponent("skip.log").path))
    }

    func testIncludeFiles() async throws {
        createFile("wanted.swift", in: srcDir)
        createFile("unwanted.txt", in: srcDir)
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.includeFiles = ["*.swift"]
        let result = try await runCopy(options: options)
        XCTAssertEqual(result.filesCopied, 1)
    }

    func testExcludeDirectories() async throws {
        createFile("root.txt", in: srcDir)
        createFile("node_modules/dep.js", in: srcDir)
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.excludeDirectories = ["node_modules"]
        let result = try await runCopy(options: options)
        XCTAssertEqual(result.filesCopied, 1)
    }

    func testMirrorDeletesExtras() async throws {
        createFile("src_file.txt", in: srcDir)
        try! FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)
        createFile("extra.txt", in: dstDir, content: "should be deleted")
        createFile("src_file.txt", in: dstDir) // the half guard counts what was there before the copy
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.mirror = true
        let result = try await runCopy(options: options)
        XCTAssertTrue(result.filesDeleted > 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dstDir.appendingPathComponent("extra.txt").path))
    }

    func testDryRunCopiesNothing() async throws {
        createFile("file.txt", in: srcDir)
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.dryRun = true
        let result = try await runCopy(options: options)
        XCTAssertEqual(result.filesCopied, 0)
    }

    func testUnicodeFilenames() async throws {
        createFile("日本語ファイル.txt", in: srcDir, content: "unicode")
        createFile("émojis 🎉.txt", in: srcDir, content: "fun")
        let options = CopyOptions(source: srcDir, destination: dstDir)
        let result = try await runCopy(options: options)
        XCTAssertEqual(result.filesCopied, 2)
        XCTAssertEqual(result.filesFailed, 0)
    }

    func testEmptyFile() async throws {
        createFile("empty.txt", in: srcDir, content: "")
        let options = CopyOptions(source: srcDir, destination: dstDir)
        let result = try await runCopy(options: options)
        XCTAssertEqual(result.filesCopied, 1)
        let dstSize = FileOperations.fileSize(at: dstDir.appendingPathComponent("empty.txt"))
        XCTAssertEqual(dstSize, 0)
    }

    /// Regression: a large file (streaming-copy path) must keep the source mtime so
    /// the second run recognizes it as identical and skips it. On network volumes
    /// (SMB/NFS) with delayed write-back, failing to fsync the destination before
    /// stamping the mtime lets the server bump the mtime to commit-time, causing the
    /// file to be re-copied on every run. See streamingCopy() fsync-before-rename.
    func testLargeFilePreservesMtimeAndSkipsOnSecondRun() async throws {
        // > 2 * chunkSize (1MB) to force the streaming path rather than simpleFileCopy.
        let big = srcDir.appendingPathComponent("large.bin")
        try Data(repeating: 0x5A, count: 3 * 1024 * 1024).write(to: big)
        let pastDate = Date().addingTimeInterval(-3600)
        try FileManager.default.setAttributes([.modificationDate: pastDate], ofItemAtPath: big.path)

        let options = CopyOptions(source: srcDir, destination: dstDir)
        let first = try await runCopy(options: options)
        XCTAssertEqual(first.filesCopied, 1)

        // Destination mtime must match the source (streaming path stamped it).
        let dst = dstDir.appendingPathComponent("large.bin")
        let srcMtime = FileOperations.modificationDate(at: big)!
        let dstMtime = FileOperations.modificationDate(at: dst)!
        XCTAssertLessThan(abs(srcMtime.timeIntervalSince(dstMtime)), 1.0,
                          "large-file dest mtime drifted from source: \(srcMtime) vs \(dstMtime)")

        // Second run must skip it (this is the behavior that broke on SMB).
        let second = try await runCopy(options: options)
        XCTAssertEqual(second.filesCopied, 0, "identical large file was re-copied on the second run")
    }

    func testMinSizeFilter() async throws {
        createFile("small.txt", in: srcDir, content: "hi")
        createFile("big.txt", in: srcDir, content: String(repeating: "x", count: 1000))
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.minFileSize = 500
        let result = try await runCopy(options: options)
        XCTAssertEqual(result.filesCopied, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dstDir.appendingPathComponent("big.txt").path))
    }

    func testCopyFromSymlinkedParentPath() async throws {
        // /tmp is a symlink to /private/tmp on macOS, so using /tmp as parent
        // tests that resolving symlinks produces correct relative paths
        let tmpBase = URL(fileURLWithPath: "/tmp/macrobo-symlink-test-\(UUID().uuidString)")
        let tmpSrc = tmpBase.appendingPathComponent("src")
        let tmpDst = tmpBase.appendingPathComponent("dst")
        defer { try? FileManager.default.removeItem(at: tmpBase) }
        try FileManager.default.createDirectory(at: tmpSrc.appendingPathComponent("subdir"), withIntermediateDirectories: true)
        try Data("from symlink".utf8).write(to: tmpSrc.appendingPathComponent("subdir/nested.txt"))
        // Pass the /tmp path (unresolved symlink) as source
        let options = CopyOptions(source: tmpSrc, destination: tmpDst)
        let result = try await runCopy(options: options)
        XCTAssertEqual(result.filesCopied, 1)
        XCTAssertEqual(result.filesFailed, 0)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: tmpDst.appendingPathComponent("subdir/nested.txt").path
        ))
    }

    func testVerifyMode() async throws {
        createFile("verified.txt", in: srcDir, content: "verify me please")
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.verify = true
        let result = try await runCopy(options: options)
        XCTAssertEqual(result.filesCopied, 1)
        XCTAssertEqual(result.filesFailed, 0)
    }

    func testChecksumSkipsIdenticalContent() async throws {
        createFile("file.txt", in: srcDir, content: "same content")
        var options = CopyOptions(source: srcDir, destination: dstDir)
        _ = try await runCopy(options: options)
        let dstFile = dstDir.appendingPathComponent("file.txt")
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-100)],
            ofItemAtPath: dstFile.path
        )
        options.checksum = true
        let result = try await runCopy(options: options)
        XCTAssertEqual(result.filesCopied, 0)
    }

    // MARK: - Scan phase (parallel compare, purge lookup)

    // MARK: - Retry, move, verify

    private func write(_ name: String, in dir: URL, _ content: String, date: TimeInterval) throws {
        createFile(name, in: dir, content: content)
        try setMtime(Date(timeIntervalSince1970: date), name, in: dir)
    }

    private func read(_ name: String, in dir: URL) -> String? {
        try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
    }

    private func chmod(_ name: String, in dir: URL, _ mode: mode_t) {
        _ = Darwin.chmod(dir.appendingPathComponent(name).path, mode)
    }

    func testPermissionErrorIsNotRetried() async throws {
        createFile("locked", in: srcDir)
        chmod("locked", in: srcDir, 0)
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.retryCount = 3
        options.retryWaitSeconds = 2
        let start = Date()
        let result = try await runCopy(options: options)
        XCTAssertEqual(result.filesFailed, 1)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    func testMoveThatCantDeleteTheSourceSaysSo() async throws {
        createFile("a/f", in: srcDir)
        chmod("a", in: srcDir, 0o555)
        defer { chmod("a", in: srcDir, 0o755) }
        for verify in [false, true] {
            var options = CopyOptions(source: srcDir, destination: dstDir)
            options.moveFiles = true
            options.verify = verify
            options.includeSame = true
            options.retryCount = 0
            let result = try await runCopy(options: options)
            XCTAssertEqual(result.filesCopied, 0) // counted as failed, so not as copied too
            XCTAssertEqual(result.filesFailed, 1)
            let message = result.errors.first?.error.localizedDescription ?? ""
            XCTAssertTrue(message.hasPrefix("Copied, but can't delete the source "), message)
            XCTAssertTrue(message.hasSuffix("/src/a/f: Permission denied"), message)
        }
    }

    func testMoveOfIdenticalFileWithOtherDateComparesContents() async throws {
        let t: TimeInterval = 1_700_000_000
        try write("same", in: srcDir, "abc", date: t)
        try write("same", in: dstDir, "abc", date: t)
        try write("near", in: srcDir, "abc", date: t)
        try write("near", in: dstDir, "abc", date: t + 0.005)
        try write("differs", in: srcDir, "new", date: t)
        try write("differs", in: dstDir, "old", date: t + 0.005)
        try write("linked", in: srcDir, "abc", date: t)
        try FileManager.default.linkItem(
            at: srcDir.appendingPathComponent("linked"), to: dstDir.appendingPathComponent("linked"))
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.moveFiles = true
        let result = try await runCopy(options: options)
        XCTAssertEqual(result.filesFailed, 0)
        XCTAssertEqual(result.filesCopied, 1)
        XCTAssertEqual(read("differs", in: dstDir), "new")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: srcDir.path), ["linked"])
        XCTAssertEqual(read("linked", in: dstDir), "abc")
    }

    private func setTime(_ name: String, in dir: URL, _ seconds: Int, _ nanoseconds: Int) {
        let time = timespec(tv_sec: seconds, tv_nsec: nanoseconds)
        XCTAssertEqual(utimensat(AT_FDCWD, dir.appendingPathComponent(name).path, [time, time], 0), 0)
    }

    private func moveOptions(_ configure: (inout CopyOptions) -> Void = { _ in }) -> CopyOptions {
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.moveFiles = true
        options.retryCount = 0
        configure(&options)
        return options
    }

    private func jsonEvents(_ options: CopyOptions) async -> [[String: Any]] {
        let engine = CopyEngine(options: options, logger: Logger(quiet: true), progress: ProgressReporter(quiet: true, mode: .json))
        let text = await OutputAndErrorTests().stdoutOf { _ = try? await engine.run() }
        return text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }

    /// A date without a fraction on a disk that stores fractions is another date
    func testMoveDoesNotTakeAWholeSecondDateAsEqual() async throws {
        createFile("f", in: srcDir, content: "NEW")
        createFile("f", in: dstDir, content: "OLD")
        setTime("f", in: srcDir, 1_700_000_000, 700_000_000)
        setTime("f", in: dstDir, 1_700_000_000, 0)
        _ = try await runCopy(options: moveOptions())
        XCTAssertEqual(read("f", in: dstDir), "NEW")
        XCTAssertNil(read("f", in: srcDir))
    }

    func testMoveKeepsAnIdenticalSourceWhenTheCopyCantBeFlushed() async throws {
        for dir in [srcDir!, dstDir!] { try write("f", in: dir, "abc", date: 1_700_000_000) }
        chmod("f", in: dstDir, 0)
        defer { chmod("f", in: dstDir, 0o644) }
        let result = try await runCopy(options: moveOptions())
        XCTAssertEqual(result.filesFailed, 1)
        XCTAssertNotNil(read("f", in: srcDir))
    }

    func testMoveWithExcludeOlderKeepsADestinationNewerByAFraction() async throws {
        createFile("f", in: srcDir, content: "new")
        createFile("f", in: dstDir, content: "old")
        setTime("f", in: srcDir, 1_700_000_000, 100_000_000)
        setTime("f", in: dstDir, 1_700_000_000, 500_000_000)
        _ = try await runCopy(options: moveOptions { $0.excludeOlder = true })
        XCTAssertEqual(read("f", in: dstDir), "old")
        XCTAssertNotNil(read("f", in: srcDir))
    }

    func testMoveDryRunListsADifferingFileAndDeletesNothing() async throws {
        for dir in [srcDir!, dstDir!] { try write("same", in: dir, "abc", date: 1_700_000_000) }
        try write("differs", in: srcDir, "new", date: 1_700_000_000)
        try write("differs", in: dstDir, "old", date: 1_700_000_000.5)
        let result = try await runCopy(options: moveOptions { $0.dryRun = true })
        XCTAssertEqual(result.wouldCopyFiles, 1)
        XCTAssertEqual(result.unchangedFiles, 1)
        XCTAssertNotNil(read("same", in: srcDir))
        XCTAssertEqual(read("differs", in: dstDir), "old")
    }

    func testFailuresBeforeTheCopyStayInTheJSONSummaryAndAreNotSkipped() async throws {
        for dir in [srcDir!, dstDir!] { try write("a/f", in: dir, "abc", date: 1_700_000_000) }
        try write("new", in: srcDir, "x", date: 1_700_000_000)
        chmod("a", in: srcDir, 0o555)
        defer { chmod("a", in: srcDir, 0o755) }
        let events = await jsonEvents(moveOptions())
        XCTAssertEqual(events.last?["failed"] as? Int, 1)
        try write("new", in: srcDir, "x", date: 1_700_000_000)
        let result = try await runCopy(options: moveOptions())
        XCTAssertEqual(result.filesFailed, 1)
        XCTAssertEqual(result.filesSkipped, 1)  // "new" alone, identical by now and deleted
    }

    func testTheBarStillCountsAFileWhoseSourceStays() async {
        let reporter = ProgressReporter(quiet: true)
        await reporter.setTotals(files: 1, bytes: 10)
        await reporter.fileStarted(key: "f", displayName: "f", bytes: 10)
        await reporter.fileCompleted(key: "f", displayName: "f", bytes: 10)
        await reporter.fileFailed(path: "f", reason: "r", completed: true)
        let line = await reporter.formatTotalLine(now: Date())
        XCTAssertTrue(line.hasPrefix("[1/1]"), line)
    }

    /// Equal dates leave the checksum pass with nothing to do, so this step's line is the only one
    func testMoveWithChecksumShowsItsOwnReading() async throws {
        for dir in [srcDir!, dstDir!] { try write("f", in: dir, "abc", date: 1_700_000_000) }
        let log = srcDir.deletingLastPathComponent().appendingPathComponent("run.log")
        let engine = CopyEngine(
            options: moveOptions { $0.checksum = true },
            logger: Logger(logFile: log, quiet: true), progress: ProgressReporter(quiet: true))
        _ = try await engine.run()
        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").filter { $0.contains("Checksummed") }
        XCTAssertEqual(lines.count, 1)
    }

    func testMountOfALinkIsWhereTheLinkIs() throws {
        createFile("real/f", in: srcDir)
        let link = srcDir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: srcDir.appendingPathComponent("real"))
        XCTAssertEqual(VolumeInfo.mount(holding: link.path + "/f")?.isLocal, true)
        XCTAssertEqual(VolumeInfo.mount(holding: link.path)?.path.hasSuffix("/link"), true)
        XCTAssertNil(VolumeInfo.mount(holding: link.path + "/missing"))
    }

    func testAFailedSourceDeleteIsNotAlsoCompleted() async throws {
        createFile("a/f", in: srcDir)
        chmod("a", in: srcDir, 0o555)
        defer { chmod("a", in: srcDir, 0o755) }
        for verify in [false, true] {
            let events = await jsonEvents(moveOptions { $0.verify = verify; $0.includeSame = true })
            XCTAssertEqual(events.last?["completed_files"] as? Int, 0, "verify \(verify)")
            XCTAssertEqual(events.last?["failed"] as? Int, 1, "verify \(verify)")
        }
    }

    func testMoveAllOfIdenticalFilesRemovesEmptiedFolders() async throws {
        try write("a/f", in: srcDir, "abc", date: 1_700_000_000)
        try write("a/f", in: dstDir, "abc", date: 1_700_000_000)
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.moveAll = true
        _ = try await runCopy(options: options)
        XCTAssertFalse(FileManager.default.fileExists(atPath: srcDir.appendingPathComponent("a").path))
    }

    /// One failure for the file that went, the rest is copied, nothing is deleted
    func testVanishedSourceFileFailsAlone() async throws {
        createFile("a", in: srcDir)
        createFile("b", in: srcDir, content: "changed, longer")
        createFile("c", in: srcDir)
        createFile("b", in: dstDir, content: "older copy")
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.mirror = true
        options.retryCount = 0
        let engine = CopyEngine(options: options, logger: Logger(quiet: true), progress: ProgressReporter(quiet: true))
        let gone = srcDir.appendingPathComponent("b")
        await engine.setBeforeCopy { try? FileManager.default.removeItem(at: gone) }
        let result = try await engine.run()
        XCTAssertEqual(result.filesFailed, 1)
        XCTAssertEqual(result.filesCopied, 2)
        XCTAssertEqual(read("b", in: dstDir), "older copy")
        XCTAssertNotNil(read("c", in: dstDir))
    }

    func testCopiedFoldersAreLogged() async throws {
        createFile("p/q/f", in: srcDir)
        let log = srcDir.deletingLastPathComponent().appendingPathComponent("run.log")
        let engine = CopyEngine(
            options: CopyOptions(source: srcDir, destination: dstDir),
            logger: Logger(logFile: log, quiet: true), progress: ProgressReporter(quiet: true))
        _ = try await engine.run()
        let made = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").filter { $0.contains("MKDIR: ") }
        XCTAssertEqual(made.count, 3, made.joined(separator: "\n"))  // dst, dst/p, dst/p/q
    }

    func testSummaryEscapesNames() {
        var result = CopyResult()
        result.record(.failed(path: URL(fileURLWithPath: "/x"), error: MacroboError.cannotCopyTo(path: "/d/a\nb\u{1B}", reason: "r")))
        result.nameClashes = [NameClash(path: "/e\nf", sameAs: "/E\nf")]
        XCTAssertTrue(result.summary.contains("/d/a\\nb\\x1b: r"), result.summary)
        XCTAssertTrue(result.summary.contains("e\\nf"), result.summary)
    }

    /// A move that fails at the delete, and an extra that can't be deleted, both count in the JSON summary
    func testJSONSummaryComesLastAndCountsEveryFailure() async throws {
        createFile("a/f", in: srcDir)
        createFile("x/k", in: srcDir)
        createFile("x/extra", in: dstDir)
        createFile("x/k", in: dstDir)
        chmod("x", in: dstDir, 0o555)
        defer { chmod("x", in: dstDir, 0o755) }
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.mirror = true
        options.allowMassDelete = true
        options.retryCount = 0
        let engine = CopyEngine(options: options, logger: Logger(quiet: true), progress: ProgressReporter(quiet: true, mode: .json))
        let text = await OutputAndErrorTests().stdoutOf { _ = try? await engine.run() }
        let events = text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        XCTAssertEqual(events.last?["event"] as? String, "summary", text)
        XCTAssertEqual(events.last?["failed"] as? Int, 1, text)
        XCTAssertEqual(events.filter { $0["event"] as? String == "file_failed" }.map { $0["path"] as? String }, ["x/extra"])
    }

    func testRunAfterKillEndsIdentical() async throws {
        guard let disks = ProcessInfo.processInfo.environment["MACROBO_DISKS"],
              FileManager.default.fileExists(atPath: disks + "/mnt_vol") else { throw XCTSkip("no test disk") }
        let lock = open(disks + ".lock", O_RDWR | O_CREAT | O_EXLOCK, 0o600)
        defer { close(lock) }
        // Another volume than the source, so bytes are copied, not cloned
        let target = URL(fileURLWithPath: disks + "/mnt_vol/t5-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: target) }
        let data = Data((0..<20_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) })
        try data.write(to: srcDir.appendingPathComponent("big"))
        let macrobo = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("macrobo")
        let process = Process()
        process.executableURL = macrobo
        process.arguments = [srcDir.path, target.path, "--bwlimit", "4M", "-q"]
        try process.run()
        usleep(2_000_000)
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("big").path))
        let result = try await runCopy(options: CopyOptions(source: srcDir, destination: target))
        XCTAssertEqual(result.filesFailed, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), ["big"])
        XCTAssertTrue(try Data(contentsOf: target.appendingPathComponent("big")) == data)
    }

    private func setMtime(_ date: Date, _ relative: String, in dir: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: date],
                                              ofItemAtPath: dir.appendingPathComponent(relative).path)
    }

    func testEnumerationRelativePathsThroughSymlinkedParent() throws {
        // /tmp -> /private/tmp: relative paths must not depend on how the root is spelled
        let base = URL(fileURLWithPath: "/tmp/macrobo-enum-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        createFile("a.txt", in: base)
        createFile("sub/b.txt", in: base)
        createFile("sub/deep/c.txt", in: base)
        createFile("node_modules/x.js", in: base)
        let result = try FileEnumerator.enumerateSource(
            source: base, skipHidden: true, excludeDirs: ["node_modules"],
            excludeFiles: [], includeFiles: [], minSize: nil, maxSize: nil
        )
        XCTAssertEqual(Set(result.files.map(\.relativePath)), ["/a.txt", "/sub/b.txt", "/sub/deep/c.txt"])
        XCTAssertEqual(result.directoryRelativePaths, ["/sub", "/sub/deep"])
        XCTAssertTrue(result.files.allSatisfy { $0.modificationDate != nil })
    }

    func testIncrementalRunAcrossManyFiles() async throws {
        // Enough files to spread the compare across several workers and chunks
        for i in 0..<400 { createFile("dir\(i % 10)/file\(i).txt", in: srcDir, content: "content \(i)") }
        let options = CopyOptions(source: srcDir, destination: dstDir)
        let first = try await runCopy(options: options)
        XCTAssertEqual(first.filesCopied, 400)
        createFile("dir1/file11.txt", in: srcDir, content: "changed and longer")
        createFile("dir5/file105.txt", in: srcDir, content: "changed and longer")
        createFile("dir9/new.txt", in: srcDir, content: "new")
        let second = try await runCopy(options: options)
        XCTAssertEqual(second.filesCopied, 3)
        let third = try await runCopy(options: options)
        XCTAssertEqual(third.filesCopied, 0)
    }

    func testMirrorKeepsDestinationFilesThatExistInSourceButAreNotCopied() async throws {
        createFile("keep.txt", in: srcDir)
        createFile("sub/nested.txt", in: srcDir)
        createFile("skip.log", in: srcDir)          // excluded by pattern
        createFile(".hidden", in: srcDir)           // skipped by the scan
        createFile("cache/blob.bin", in: srcDir)    // excluded directory
        createFile("skip.log", in: dstDir)
        createFile(".hidden", in: dstDir)
        createFile("cache/blob.bin", in: dstDir)
        createFile("extra.txt", in: dstDir)
        createFile("gone/old.txt", in: dstDir)
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.mirror = true
        options.excludeFiles = ["*.log"]
        options.excludeDirectories = ["cache"]
        let result = try await runCopy(options: options)
        XCTAssertEqual(result.filesFailed, 0)
        let fm = FileManager.default
        for kept in ["keep.txt", "sub/nested.txt", "skip.log", ".hidden", "cache/blob.bin"] {
            XCTAssertTrue(fm.fileExists(atPath: dstDir.appendingPathComponent(kept).path), kept)
        }
        XCTAssertFalse(fm.fileExists(atPath: dstDir.appendingPathComponent("extra.txt").path))
        XCTAssertFalse(fm.fileExists(atPath: dstDir.appendingPathComponent("gone").path))
    }

    func testMirrorThroughSymlinkedParentKeepsNestedFiles() async throws {
        let base = URL(fileURLWithPath: "/tmp/macrobo-mirror-test-\(UUID().uuidString)")
        let src = base.appendingPathComponent("src")
        let dst = base.appendingPathComponent("dst")
        defer { try? FileManager.default.removeItem(at: base) }
        createFile("sub/keep.txt", in: src)
        createFile("sub/extra.txt", in: dst)
        var options = CopyOptions(source: src, destination: dst)
        options.mirror = true
        _ = try await runCopy(options: options)
        let second = try await runCopy(options: options)
        XCTAssertEqual(second.filesCopied, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst.appendingPathComponent("sub/keep.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst.appendingPathComponent("sub/extra.txt").path))
    }

    func testExcludeOlderSkipsWhenDestinationIsNewer() async throws {
        createFile("newer-dst.txt", in: srcDir, content: "source version")
        createFile("older-dst.txt", in: srcDir, content: "source version")
        createFile("newer-dst.txt", in: dstDir, content: "dest")
        createFile("older-dst.txt", in: dstDir, content: "dest")
        let now = Date()
        try setMtime(now.addingTimeInterval(-100), "newer-dst.txt", in: srcDir)
        try setMtime(now, "newer-dst.txt", in: dstDir)
        try setMtime(now, "older-dst.txt", in: srcDir)
        try setMtime(now.addingTimeInterval(-100), "older-dst.txt", in: dstDir)
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.excludeOlder = true
        let result = try await runCopy(options: options)
        XCTAssertEqual(result.filesCopied, 1)
        let kept = try String(contentsOf: dstDir.appendingPathComponent("newer-dst.txt"), encoding: .utf8)
        XCTAssertEqual(kept, "dest")
    }

    func testChecksumCopiesChangedContentOfSameSize() async throws {
        createFile("file.txt", in: srcDir, content: "AAAA")
        createFile("file.txt", in: dstDir, content: "BBBB")
        try setMtime(Date().addingTimeInterval(-100), "file.txt", in: dstDir)
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.checksum = true
        let result = try await runCopy(options: options)
        XCTAssertEqual(result.filesCopied, 1)
    }

    func testIncludeSameRecopiesIdenticalFiles() async throws {
        createFile("same.txt", in: srcDir)
        var options = CopyOptions(source: srcDir, destination: dstDir)
        _ = try await runCopy(options: options)
        options.includeSame = true
        let result = try await runCopy(options: options)
        XCTAssertEqual(result.filesCopied, 1)
    }

    func testDestinationAttributesTreatDanglingSymlinkAsMissing() throws {
        try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)
        let link = dstDir.appendingPathComponent("dangling")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/nonexistent-\(UUID().uuidString)")
        XCTAssertNil(DestinationComparator.destinationAttributes(atPath: link.path))
        XCTAssertNil(DestinationComparator.destinationAttributes(atPath: dstDir.appendingPathComponent("missing").path))
        createFile("real.txt", in: dstDir, content: "12345")
        XCTAssertEqual(DestinationComparator.destinationAttributes(atPath: dstDir.appendingPathComponent("real.txt").path)?.size, 5)
    }

    private func link(_ name: String, _ target: String, in dir: URL) throws {
        let path = dir.appendingPathComponent(name).path
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(atPath: path)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
    }

    private func target(_ name: String, in dir: URL) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: dir.appendingPathComponent(name).path)
    }

    private let linkTargets = ["file": "k", "folder": "dir", "broken": "nowhere", "up": "..", "dir/back": "../k"]

    private func createLinks() throws {
        createFile("k", in: srcDir)
        createFile("dir/f", in: srcDir)
        for (name, to) in linkTargets { try link(name, to, in: srcDir) }
    }

    func testLinksAreCopiedComparedMovedAndVerified() async throws {
        try createLinks()
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.verify = true
        var result = try await runCopy(options: options)
        XCTAssertEqual([result.filesCopied, result.filesFailed], [7, 0])
        for (name, to) in linkTargets { XCTAssertEqual(target(name, in: dstDir), to) }

        try link("file", "dir/f", in: srcDir)
        try link("dst-only", "k", in: dstDir)
        options.mirror = true
        result = try await runCopy(options: options)
        XCTAssertEqual([result.filesCopied, result.filesDeleted, result.filesFailed], [1, 1, 0])
        XCTAssertEqual(target("file", in: dstDir), "dir/f")

        // Already there (but one): every source link goes once the destination points the same way
        try link("broken", "elsewhere", in: srcDir)
        options.mirror = false
        options.moveFiles = true
        result = try await runCopy(options: options)
        XCTAssertEqual([result.filesCopied, result.filesFailed], [1, 0])
        XCTAssertEqual(target("broken", in: dstDir), "elsewhere")
        for name in linkTargets.keys { XCTAssertNil(target(name, in: srcDir), name) }
    }

    func testLinkReplacedByFileAndBack() async throws {
        let outside = srcDir.deletingLastPathComponent()
        createFile("victim", in: outside, content: "keep")
        createFile("x", in: srcDir, content: "file")
        try link("x", "../victim", in: dstDir)
        var options = CopyOptions(source: srcDir, destination: dstDir)
        var result = try await runCopy(options: options)
        XCTAssertEqual([result.filesCopied, result.filesFailed], [1, 0])
        XCTAssertNil(target("x", in: dstDir))
        XCTAssertEqual(try String(contentsOf: outside.appendingPathComponent("victim"), encoding: .utf8), "keep")

        try link("x", "../victim", in: srcDir)
        options.moveFiles = true
        result = try await runCopy(options: options)
        XCTAssertEqual([result.filesCopied, result.filesFailed], [1, 0])
        XCTAssertEqual(target("x", in: dstDir), "../victim")
        XCTAssertEqual(try String(contentsOf: outside.appendingPathComponent("victim"), encoding: .utf8), "keep")
    }

    func testSecondRunDoesNothing() async throws {
        try createLinks()
        try FileManager.default.createDirectory(at: srcDir.appendingPathComponent("empty"), withIntermediateDirectories: true)
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.mirror = true
        _ = try await runCopy(options: options)
        func dates() throws -> [String] {
            try FileManager.default.subpathsOfDirectory(atPath: dstDir.path).sorted().map {
                var st = stat()
                lstat(dstDir.path + "/" + $0, &st)
                return "\($0) \(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec) \(st.st_ino)"
            }
        }
        let before = try dates()
        let again = try await runCopy(options: options)
        XCTAssertEqual([again.filesCopied, again.filesDeleted, again.directoriesCreated, again.filesFailed], [0, 0, 0, 0])
        XCTAssertEqual(try dates(), before)
    }

    func testExcludedFolderPatternsApplyToLinks() async throws {
        createFile("k", in: srcDir)
        try link("node_modules", "k", in: srcDir)
        createFile("node_modules/dep.js", in: dstDir)
        try link("cache", "k", in: dstDir)
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.mirror = true
        options.allowMassDelete = true
        options.excludeDirectories = ["node_modules", "cache"]
        let result = try await runCopy(options: options)
        XCTAssertEqual([result.filesDeleted, result.filesFailed], [0, 0])
        XCTAssertTrue(FileManager.default.fileExists(atPath: dstDir.appendingPathComponent("node_modules/dep.js").path))
        XCTAssertEqual(target("cache", in: dstDir), "k")
        XCTAssertNil(target("node_modules", in: dstDir))
    }

    func testDryRunDoesNotCompareThroughALink() async throws {
        createFile("d/sub/f", in: srcDir)
        createFile("d/g", in: srcDir)
        try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: srcDir.appendingPathComponent("d"), to: srcDir.deletingLastPathComponent().appendingPathComponent("other"))
        try link("d", "../other", in: dstDir)
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.dryRun = true
        let result = try await runCopy(options: options)
        XCTAssertEqual([result.wouldCopyFiles, result.filesFailed], [2, 0])
    }

    func testFolderAtAFilesPathIsNotTakenForTheFile() throws {
        createFile("x/in", in: dstDir)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: dstDir.path + "/x")
        var folder = stat()
        XCTAssertEqual(lstat(dstDir.path + "/x", &folder), 0)
        let file = FileInfo(url: srcDir.appendingPathComponent("x"), size: UInt64(folder.st_size), relativePath: "/x", modificationDate: date)
        let settings = CompareSettings(includeSame: false, checksum: false, excludeOlder: false)
        XCTAssertEqual(DestinationComparator.verdict(for: file, destinationPath: dstDir.path + "/x", settings: settings), .copy)
    }

    func testExcludedNamesAreNeverTouchedAtTheDestination() async throws {
        let fm = FileManager.default, x = dstDir.appendingPathComponent("x")
        func seen() -> String {
            var st = stat()
            return lstat(x.path, &st) == 0 ? "\(st.st_mode & S_IFMT) \(st.st_ino) \(st.st_size) \(target("x", in: dstDir) ?? "")" : "gone"
        }
        for source in ["file", "folder", "link", "nothing"] {
            for there in ["file", "folder", "link"] {
                for dirs in [true, false] where dirs ? there != "file" : there != "folder" {
                    for (mirror, dry) in [(true, false), (true, true), (false, false), (false, true)] {
                        try? fm.removeItem(at: srcDir)
                        try? fm.removeItem(at: dstDir)
                        createFile("k", in: srcDir)
                        createFile("k", in: dstDir)
                        if source == "file" { createFile("x", in: srcDir) }
                        if source == "folder" { createFile("x/in", in: srcDir) }
                        if source == "link" { try link("x", "k", in: srcDir) }
                        if there == "file" { createFile("x", in: dstDir, content: "mine!") }
                        if there == "folder" { try fm.createDirectory(at: x, withIntermediateDirectories: true) }
                        if there == "link" { try link("x", "elsewhere", in: dstDir) }
                        var options = CopyOptions(source: srcDir, destination: dstDir)
                        options.mirror = mirror
                        options.purge = !mirror
                        options.dryRun = dry
                        options.allowMassDelete = true
                        if dirs { options.excludeDirectories = ["x"] } else { options.excludeFiles = ["x"] }
                        let before = seen()
                        _ = try await runCopy(options: options)
                        XCTAssertEqual(seen(), before, "\(source) over \(there), dirs \(dirs), mirror \(mirror), dry \(dry)")
                    }
                }
            }
        }
    }
}
