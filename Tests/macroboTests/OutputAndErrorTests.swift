import XCTest
@testable import MacroboLib

/// An unwritable destination, how failures are named, folder counts, the log, and line widths
final class OutputAndErrorTests: XCTestCase {
    var base: URL!
    var srcDir: URL!
    var dstDir: URL!
    let fm = FileManager.default

    override func setUp() {
        super.setUp()
        base = fm.temporaryDirectory.appendingPathComponent("macrobo-oe-\(UUID().uuidString)")
        srcDir = base.appendingPathComponent("src")
        dstDir = base.appendingPathComponent("dst")
        try! fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let paths = fm.enumerator(atPath: base.path) {
            for case let rel as String in paths {
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: base.appendingPathComponent(rel).path)
            }
        }
        try? fm.removeItem(at: base)
        super.tearDown()
    }

    private func write(_ name: String, in dir: URL, _ text: String = "data") {
        let file = dir.appendingPathComponent(name)
        try! fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data(text.utf8).write(to: file)
    }

    private func run(logFile: URL? = nil, _ configure: (inout CopyOptions) -> Void = { _ in }) async throws -> CopyResult {
        var options = CopyOptions(source: srcDir, destination: dstDir)
        configure(&options)
        let logger = Logger(logFile: logFile, quiet: true)
        return try await CopyEngine(options: options, logger: logger, progress: ProgressReporter(quiet: true)).run()
    }

    // MARK: - M1: a destination that can't be written to

    func testUnwritableDestinationStopsBeforeCopying() async throws {
        write("a.txt", in: srcDir)
        write("b/c.txt", in: srcDir)
        try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dstDir.path)
        do {
            _ = try await run { $0.mirror = true }
            XCTFail("expected the run to stop")
        } catch let error as MacroboError {
            XCTAssertEqual(error.localizedDescription, "Can't write to the destination \(dstDir.path): Permission denied")
        }
    }

    func testDryRunIntoUnwritableDestinationStillLists() async throws {
        write("a.txt", in: srcDir)
        try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dstDir.path)
        let result = try await run { $0.dryRun = true }
        XCTAssertEqual(result.wouldCopyFiles, 1)
    }

    func testLeftoverFolderUnderVolumesGetsTheHint() throws {
        // A stand-in for /Volumes: a plain folder in it is on the same device, like a mount
        // point left behind after its share was unmounted
        let volumes = base.appendingPathComponent("Volumes")
        try fm.createDirectory(at: volumes.appendingPathComponent("Share/sub"), withIntermediateDirectories: true)
        XCTAssertTrue(VolumeInfo.isUnderUnmountedVolumeFolder(volumes.path + "/Share", volumesRoot: volumes.path))
        XCTAssertTrue(VolumeInfo.isUnderUnmountedVolumeFolder(volumes.path + "/Share/sub/new", volumesRoot: volumes.path))
        XCTAssertFalse(VolumeInfo.isUnderUnmountedVolumeFolder(base.path + "/elsewhere", volumesRoot: volumes.path))
        XCTAssertFalse(VolumeInfo.isUnderUnmountedVolumeFolder(volumes.path + "/Missing", volumesRoot: volumes.path))

        let message = MacroboError.cannotWriteDestination(path: "/Volumes/Projects", reason: "Permission denied", unmountedVolume: true)
            .localizedDescription
        XCTAssertEqual(message, """
            Can't write to the destination /Volumes/Projects: Permission denied
            It's a folder on this Mac, not a mounted drive or share. Mount it and try again.
            """)
    }

    func testMountedVolumesGetNoHint() throws {
        // Every entry in the real /Volumes that is a mount point must not get the hint
        let entries = (try? fm.contentsOfDirectory(atPath: "/Volumes")) ?? []
        for name in entries {
            let path = "/Volumes/" + name
            guard VolumeInfo.networkFileSystemType(of: path) != nil || isMountPoint(path) else { continue }
            XCTAssertFalse(VolumeInfo.isUnderUnmountedVolumeFolder(path), path)
        }
    }

    private func isMountPoint(_ path: String) -> Bool {
        var a = stat(), b = stat()
        return stat(path, &a) == 0 && stat("/Volumes", &b) == 0 && a.st_dev != b.st_dev
    }

    // MARK: - M3: which side failed

    func testFailureAtTheDestinationNamesTheDestinationFile() async throws {
        write("locked/a.txt", in: srcDir)
        try fm.createDirectory(at: dstDir.appendingPathComponent("locked"), withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dstDir.appendingPathComponent("locked").path)
        let result = try await run { $0.retryCount = 0 }
        XCTAssertEqual(result.filesFailed, 1)
        let expected = "Can't copy to \(dstDir.path)/locked/a.txt: Permission denied"
        XCTAssertEqual(result.errors.first.map { CopyResult.failureText(path: $0.path, error: $0.error) }, expected)
        XCTAssertTrue(result.summary.contains("   " + expected), result.summary)
    }

    func testUnreadableSourceFileNamesTheSourceFile() async throws {
        write("secret.txt", in: srcDir)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: srcDir.appendingPathComponent("secret.txt").path)
        let result = try await run { $0.retryCount = 0 }
        XCTAssertEqual(result.filesFailed, 1)
        XCTAssertEqual(result.errors.first?.error.localizedDescription,
                       "Can't read \(String(cString: realpath(srcDir.path, nil)))/secret.txt: Permission denied")
    }

    func testOtherErrorsKeepTheirPathInFront() {
        let error = NSError(domain: "x", code: 1, userInfo: [NSLocalizedDescriptionKey: "Something broke"])
        XCTAssertEqual(CopyResult.failureText(path: "/a/b", error: error), "/a/b: Something broke")
    }

    // MARK: - S3: every created folder is counted

    func testParentFoldersAreCounted() async throws {
        write("objects/00/a", in: srcDir)
        write("objects/01/b", in: srcDir)
        let result = try await run()
        XCTAssertEqual(result.directoriesCreated, 4, "dst, objects, 00 and 01")
    }

    func testEmptyNestedFoldersAreCountedOnce() async throws {
        try fm.createDirectory(at: srcDir.appendingPathComponent("a/b/c"), withIntermediateDirectories: true)
        try fm.createDirectory(at: srcDir.appendingPathComponent("a/b/d"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
        let result = try await run()
        XCTAssertEqual(result.directoriesCreated, 4, "a, a/b, a/b/c and a/b/d")
    }

    func testMakeDirectoriesReportsEachFolderOnceAcrossThreads() throws {
        let target = base.appendingPathComponent("deep")
        let created = ResultSlots<[String]>(count: 32)
        parallelForEach(count: 32, workers: 16) { i in
            created[i] = (try? FileOperations.makeDirectories(target.path + "/x/y/z\(i % 4)")) ?? []
        }
        let all = created.all.compactMap { $0 }.flatMap { $0 }
        XCTAssertEqual(all.count, Set(all).count, "no folder reported twice")
        XCTAssertEqual(Set(all).count, 7, "deep, x, y and four z folders")
    }

    // MARK: - S2: one log line per copied file

    func testLogHasOneLinePerCopiedFile() async throws {
        write("a.txt", in: srcDir)
        write("b.txt", in: srcDir)
        let log = base.appendingPathComponent("run.log")
        _ = try await run(logFile: log)
        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").filter { $0.contains("COPY:") }
        XCTAssertEqual(lines.count, 2, lines.joined(separator: "\n"))
        for line in lines {
            XCTAssertTrue(line.contains(" -> \(dstDir.path)/"), String(line))
            XCTAssertTrue(line.hasSuffix("/2]"), String(line))
        }
    }

    // MARK: - JSON output, quiet, logged names

    /// What `body` writes to standard output, read through a pipe
    func stdoutOf(nonBlocking: Bool = false, _ body: () async throws -> Void) async rethrows -> String {
        var ends: [Int32] = [0, 0]
        pipe(&ends)
        fflush(stdout)
        let saved = dup(STDOUT_FILENO)
        dup2(ends[1], STDOUT_FILENO)
        close(ends[1])
        if nonBlocking { _ = fcntl(STDOUT_FILENO, F_SETFL, fcntl(STDOUT_FILENO, F_GETFL) | O_NONBLOCK) }
        let read = ResultSlots<Data>(count: 1)
        let done = DispatchSemaphore(value: 0)
        let input = ends[0]
        Thread.detachNewThread {
            var all = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            if nonBlocking { usleep(200_000) } // a slow reader: the pipe fills up first
            while true {
                let n = Darwin.read(input, &buffer, buffer.count)
                if n <= 0 { break }
                all.append(contentsOf: buffer[0..<n])
            }
            read[0] = all
            close(input)
            done.signal()
        }
        func restore() {
            fflush(stdout)
            dup2(saved, STDOUT_FILENO)
            close(saved)
            done.wait()
        }
        do { try await body() } catch { restore(); throw error }
        restore()
        return String(decoding: read[0] ?? Data(), as: UTF8.self)
    }

    private func jsonRun() async throws -> [[String: Any]] {
        var options = CopyOptions(source: srcDir, destination: dstDir)
        options.retryCount = 0
        let engine = CopyEngine(options: options, logger: Logger(quiet: true), progress: ProgressReporter(quiet: true, mode: .json))
        let text = try await stdoutOf { _ = try await engine.run() }
        return text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }

    func testSlowJSONReaderGetsEveryLine() async {
        let reporter = ProgressReporter(quiet: true, mode: .json)
        let name = String(repeating: "n", count: 200)
        let text = await stdoutOf(nonBlocking: true) {
            for i in 0..<2_000 { await reporter.wouldChange("copy", path: "\(name)\(i)") }
        }
        let lines = text.split(separator: "\n")
        XCTAssertEqual(lines.count, 2_000)
        XCTAssertTrue(lines.allSatisfy { $0.hasPrefix("{") && $0.hasSuffix("}") })
    }

    func testJSONReportsFailedFilesApart() async throws {
        write("good", in: srcDir)
        write("sub/bad", in: srcDir)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: srcDir.appendingPathComponent("sub/bad").path)
        let events = try await jsonRun()
        let failed = events.filter { $0["event"] as? String == "file_failed" }
        XCTAssertEqual(failed.map { $0["path"] as? String }, ["sub/bad"])
        XCTAssertTrue((failed.first?["error"] as? String)?.contains("Permission denied") == true)
        let summary = events.first { $0["event"] as? String == "summary" }
        XCTAssertEqual(summary?["completed_files"] as? Int, 1)
        XCTAssertEqual(summary?["failed"] as? Int, 1)
    }

    func testJSONSummaryIsSentOnceEvenWhenNothingIsCopied() async throws {
        write("a", in: srcDir)
        for run in 1...2 {
            let summaries = try await jsonRun().filter { $0["event"] as? String == "summary" }
            XCTAssertEqual(summaries.count, 1, "run \(run)")
        }
    }

    func testQuietWinsOverVerbose() async {
        let logger = Logger(verbose: true, quiet: true)
        let text = await stdoutOf {
            await logger.logOperation(.copied(source: srcDir, destination: dstDir, bytes: 1))
            await logger.logOperation(.directoryCreated(path: dstDir))
        }
        XCTAssertEqual(text, "")
    }

    func testLoggedNamesStayOnOneLine() async throws {
        write("evil\nERROR: fake\u{1B}[31m", in: srcDir)
        let log = base.appendingPathComponent("run.log")
        _ = try await run(logFile: log)
        let text = try String(contentsOf: log, encoding: .utf8)
        XCTAssertFalse(text.contains("\nERROR: fake"), text)
        XCTAssertFalse(text.contains("\u{1B}"), text)
        XCTAssertTrue(text.contains("evil\\nERROR: fake\\x1b[31m"), text)
    }

    func testUnreadableOddlyNamedFolderStaysOnOneLine() async throws {
        let odd = "x\nERROR: fake\u{1B}[31m"
        write("\(odd)/f", in: srcDir)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: srcDir.appendingPathComponent(odd).path)
        let log = base.appendingPathComponent("run.log")
        let engine = CopyEngine(options: CopyOptions(source: srcDir, destination: dstDir),
                                logger: Logger(logFile: log), progress: ProgressReporter(quiet: true))
        let screen = try await stdoutOf { _ = try await engine.run() }
        let logged = try String(contentsOf: log, encoding: .utf8)
        for text in [screen, logged] {
            XCTAssertTrue(text.contains("x\\nERROR: fake\\x1b[31m"), text)
            XCTAssertFalse(text.contains("\nERROR: fake"), text)
            XCTAssertFalse(text.contains("\u{1B}[31m"), text)
        }
    }

    func testDryRunLogHasOneLinePerName() async throws {
        write("two\nlines", in: srcDir)
        let log = base.appendingPathComponent("run.log")
        _ = try await run(logFile: log) { $0.dryRun = true }
        let text = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(text.contains("WOULD COPY: two\\nlines (4 B)"), text)
    }

    func testFoldersAreLoggedInFull() async throws {
        let long = String(repeating: "a-long-folder-name-", count: 4)
        try fm.createDirectory(at: srcDir.appendingPathComponent("\(long)/b/c"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: srcDir.appendingPathComponent("\(long)/b/d"), withIntermediateDirectories: true)
        let log = base.appendingPathComponent("run.log")
        _ = try await run(logFile: log)
        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        for folder in [long, "\(long)/b", "\(long)/b/c", "\(long)/b/d"] {
            XCTAssertTrue(lines.contains("  MKDIR: \(dstDir.path)/\(folder)"), folder + "\n" + lines.joined(separator: "\n"))
        }
    }

    // MARK: - M4: progress lines fit the terminal

    func testProgressLinesFitAndKeepTheTimeLeft() async {
        for (width, files, cells) in [(80, 7_892, 14), (80, 14_681, 12), (80, 5, 20), (120, 14_681, 20)] {
            let reporter = ProgressReporter()
            await reporter.useTerminalWidth(width)
            await reporter.simulate(totalFiles: files, completed: files / 2, bytes: 400_000_000)
            let total = await reporter.formatTotalLine(now: Date().addingTimeInterval(60))
            let active = await reporter.formatActiveLine(
                FileProgress(index: files / 2, fileName: String(repeating: "f", count: 38), totalBytes: 2_000,
                             copiedBytes: 1_000, startTime: Date().addingTimeInterval(-1)),
                now: Date())
            for line in [total, active] {
                XCTAssertEqual(line.count, width - 1, "\(width) columns, \(files) files: \(line)")
                XCTAssertNotNil(line.range(of: #"\d\dm\d\ds$"#, options: .regularExpression), line)
            }
            let bar = total.split(separator: "[").last!.split(separator: "]").first!
            XCTAssertEqual(bar.count, cells, "\(width) columns, \(files) files")
        }
    }
}

/// --bwlimit holds across many copy threads
final class RateLimiterTests: XCTestCase {
    func testManyThreadsStayWithinTheLimit() {
        // 2 MB/s with a 2 MB burst: 6 MB from 16 threads must take at least 2 seconds
        let limiter = RateLimiter(bytesPerSecond: 2_000_000)
        let start = Date()
        parallelForEach(count: 48, workers: 16) { _ in limiter.acquire(125_000) }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertGreaterThanOrEqual(elapsed, 1.9)
        XCTAssertLessThan(elapsed, 3.0)
    }

    func testUnlimitedNeverWaits() {
        let limiter = RateLimiter(bytesPerSecond: 0)
        let start = Date()
        for _ in 0..<1000 { limiter.acquire(10_000_000) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.1)
    }
}
