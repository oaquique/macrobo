import XCTest
@testable import MacroboLib

final class FileOperationsTests: XCTestCase {
    var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macrobo-tests-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    // MARK: - DestinationComparator.verdict

    private func info(_ url: URL) -> FileInfo {
        let attrs = try! FileManager.default.attributesOfItem(atPath: url.path)
        return FileInfo(url: url, size: attrs[.size] as! UInt64, relativePath: "/" + url.lastPathComponent,
                        modificationDate: attrs[.modificationDate] as? Date)
    }

    private let defaults = CompareSettings(includeSame: false, checksum: false, excludeOlder: false)

    func testVerdictSkipsIdenticalFile() {
        let file = tempDir.appendingPathComponent("test.txt")
        try! Data("hello world".utf8).write(to: file)
        XCTAssertEqual(DestinationComparator.verdict(for: info(file), destinationPath: file.path, settings: defaults), .skip)
    }

    func testVerdictCopiesDifferentSize() {
        let src = tempDir.appendingPathComponent("src.txt")
        let dst = tempDir.appendingPathComponent("dst.txt")
        try! Data("short".utf8).write(to: src)
        try! Data("much longer content".utf8).write(to: dst)
        XCTAssertEqual(DestinationComparator.verdict(for: info(src), destinationPath: dst.path, settings: defaults), .copy)
    }

    func testVerdictCopiesMissingDestination() {
        let src = tempDir.appendingPathComponent("exists.txt")
        try! Data("data".utf8).write(to: src)
        let dst = tempDir.appendingPathComponent("missing.txt")
        XCTAssertEqual(DestinationComparator.verdict(for: info(src), destinationPath: dst.path, settings: defaults), .copy)
    }

    func testVerdictFallsBackToStatWhenDateWasNotPrefetched() {
        let file = tempDir.appendingPathComponent("nodate.txt")
        try! Data("x".utf8).write(to: file)
        let noDate = FileInfo(url: file, size: 1, relativePath: "/nodate.txt")
        XCTAssertEqual(DestinationComparator.verdict(for: noDate, destinationPath: file.path, settings: defaults), .skip)
    }

    // MARK: - fileSize

    func testFileSize() {
        let file = tempDir.appendingPathComponent("sized.txt")
        try! Data(repeating: 0x41, count: 1024).write(to: file)
        XCTAssertEqual(FileOperations.fileSize(at: file), 1024)
    }

    func testFileSizeEmpty() {
        let file = tempDir.appendingPathComponent("empty.txt")
        try! Data().write(to: file)
        XCTAssertEqual(FileOperations.fileSize(at: file), 0)
    }

    func testFileSizeMissing() {
        let file = tempDir.appendingPathComponent("nope.txt")
        XCTAssertNil(FileOperations.fileSize(at: file))
    }

    // MARK: - DestinationComparator.verdict with --exclude-older / --checksum

    func testVerdictExcludeOlder() {
        let older = tempDir.appendingPathComponent("older.txt")
        try! Data("old".utf8).write(to: older)
        try! FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: older.path)
        let newer = tempDir.appendingPathComponent("newer.txt")
        try! Data("newer".utf8).write(to: newer)

        var settings = defaults
        settings.excludeOlder = true
        XCTAssertEqual(DestinationComparator.verdict(for: info(newer), destinationPath: older.path, settings: settings), .copy)
        XCTAssertEqual(DestinationComparator.verdict(for: info(older), destinationPath: newer.path, settings: settings), .skip)
    }

    func testVerdictChecksumWhenSameSizeDifferentDate() {
        let src = tempDir.appendingPathComponent("a.txt")
        let dst = tempDir.appendingPathComponent("b.txt")
        try! Data("same".utf8).write(to: src)
        try! Data("diff".utf8).write(to: dst)
        try! FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: dst.path)
        var settings = defaults
        settings.checksum = true
        XCTAssertEqual(DestinationComparator.verdict(for: info(src), destinationPath: dst.path, settings: settings),
                       .checksum(skipIfDifferent: false))
        settings.excludeOlder = true
        XCTAssertEqual(DestinationComparator.verdict(for: info(src), destinationPath: dst.path, settings: settings),
                       .checksum(skipIfDifferent: false))
        XCTAssertEqual(DestinationComparator.verdict(for: info(dst), destinationPath: src.path, settings: settings),
                       .checksum(skipIfDifferent: true))
    }

    // MARK: - checksumFile

    func testChecksumIdenticalContent() throws {
        let file1 = tempDir.appendingPathComponent("a.bin")
        let file2 = tempDir.appendingPathComponent("b.bin")
        let data = Data(repeating: 0xAB, count: 100)
        try data.write(to: file1)
        try data.write(to: file2)
        let hash1 = try FileOperations.checksumFile(at: file1)
        let hash2 = try FileOperations.checksumFile(at: file2)
        XCTAssertEqual(hash1, hash2)
    }

    func testChecksumDifferentContent() throws {
        let file1 = tempDir.appendingPathComponent("a.bin")
        let file2 = tempDir.appendingPathComponent("b.bin")
        try Data(repeating: 0xAA, count: 100).write(to: file1)
        try Data(repeating: 0xBB, count: 100).write(to: file2)
        let hash1 = try FileOperations.checksumFile(at: file1)
        let hash2 = try FileOperations.checksumFile(at: file2)
        XCTAssertNotEqual(hash1, hash2)
    }

    func testChecksumLargeFile() throws {
        let file = tempDir.appendingPathComponent("large.bin")
        var data = Data(count: 50_000)
        for i in 0..<data.count { data[i] = UInt8(i % 256) }
        try data.write(to: file)
        let hash = try FileOperations.checksumFile(at: file)
        XCTAssertNotNil(hash)
    }

    // MARK: - areFileContentsIdentical

    func testContentsIdentical() {
        let src = tempDir.appendingPathComponent("src.bin")
        let dst = tempDir.appendingPathComponent("dst.bin")
        let data = Data(repeating: 0xCC, count: 200)
        try! data.write(to: src)
        try! data.write(to: dst)
        XCTAssertTrue(FileOperations.areFileContentsIdentical(source: src, destination: dst))
    }

    func testContentsDifferent() {
        let src = tempDir.appendingPathComponent("src.bin")
        let dst = tempDir.appendingPathComponent("dst.bin")
        try! Data(repeating: 0xAA, count: 200).write(to: src)
        try! Data(repeating: 0xBB, count: 200).write(to: dst)
        XCTAssertFalse(FileOperations.areFileContentsIdentical(source: src, destination: dst))
    }

    // MARK: - Extended Attributes

    func testExtendedAttributes() throws {
        let file = tempDir.appendingPathComponent("xattr.txt")
        try Data("content".utf8).write(to: file)
        let testValue = Data("test-value".utf8)
        try FileOperations.setExtendedAttribute(name: "com.macrobo.test", value: testValue, at: file)
        let names = try FileOperations.listExtendedAttributes(at: file)
        XCTAssertTrue(names.contains("com.macrobo.test"))
        let retrieved = try FileOperations.getExtendedAttribute(name: "com.macrobo.test", at: file)
        XCTAssertEqual(retrieved, testValue)
    }

    // MARK: - APFS Clone Detection

    func testSameVolumeDetection() {
        // Use tempDir itself (which exists) as source
        let src = tempDir.path
        let dst = tempDir.appendingPathComponent("dst_file.txt").path
        XCTAssertTrue(FileOperations.isSameAPFSVolume(source: src, destination: dst))
    }

    func testSameVolumeDetectionWhenDestinationFolderDoesNotExistYet() {
        let dst = tempDir.appendingPathComponent("not/created/yet/file.txt").path
        XCTAssertTrue(FileOperations.isSameAPFSVolume(source: tempDir.path, destination: dst))
    }

    func testDifferentVolumesAreNotSame() {
        // /dev is devfs, never the same APFS volume as the temp folder
        XCTAssertFalse(FileOperations.isSameAPFSVolume(source: tempDir.path, destination: "/dev/null"))
        XCTAssertFalse(FileOperations.isSameAPFSVolume(source: "/dev", destination: tempDir.appendingPathComponent("x").path))
    }

    // MARK: - Copy path

    private var disksLock: Int32 = -1

    /// A new folder on one of the shared test disks, held for this test alone
    private func disk(_ name: String) throws -> URL {
        guard let disks = ProcessInfo.processInfo.environment["MACROBO_DISKS"] else { throw XCTSkip("MACROBO_DISKS isn't set") }
        let mount = disks + "/mnt_" + name
        var fs = statfs(), parent = statfs()
        guard statfs(mount, &fs) == 0, statfs(disks, &parent) == 0, fs.f_fsid.val.0 != parent.f_fsid.val.0 else {
            throw XCTSkip("\(mount) isn't mounted")
        }
        if disksLock < 0 {
            disksLock = open(disks + ".lock", O_RDWR | O_CREAT | O_EXLOCK, 0o600)
            addTeardownBlock { [self] in close(disksLock); disksLock = -1 }
        }
        // Emptied as the acceptance cases do it, which leave the disks full
        for item in try FileManager.default.contentsOfDirectory(atPath: mount) where !item.hasPrefix(".") && !item.hasPrefix("rev") {
            try? FileManager.default.removeItem(atPath: mount + "/" + item)
        }
        let folder = URL(fileURLWithPath: mount).appendingPathComponent("t1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: folder)
        }
        return folder
    }

    private func options(_ configure: (inout CopyOptions) -> Void = { _ in }) -> CopyOptions {
        var options = CopyOptions(source: tempDir, destination: tempDir)
        configure(&options)
        return options
    }

    func testEditDuringCopyOnWholeSecondDiskIsCaught() throws {
        let folder = try disk("hfs")
        let source = folder.appendingPathComponent("f")
        try Data(repeating: 1, count: 300_000).write(to: source)
        var edited = false
        XCTAssertThrowsError(try FileOperations.copyFile(
            from: source, to: tempDir.appendingPathComponent("f"), options: options(),
            progressHandler: { _, _ in
                guard !edited else { return }
                edited = true
                let handle = try! FileHandle(forWritingTo: source)
                try! handle.write(contentsOf: Data([2]))
                try! handle.close()
            }))
        XCTAssertTrue(edited)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("f").path))
    }

    func testLostResourceForkFails() throws {
        let folder = try disk("tiny")
        let source = tempDir.appendingPathComponent("f")
        try Data("data".utf8).write(to: source)
        let fork = [UInt8](repeating: 7, count: 600_000)
        XCTAssertEqual(setxattr(source.path, "com.apple.ResourceFork", fork, fork.count, 0, 0), 0)
        // Leave about 48 KB: room for the data, not for the resource fork
        var fs = statfs()
        XCTAssertEqual(statfs(folder.path, &fs), 0)
        let free = Int(fs.f_bavail) * Int(fs.f_bsize)
        try Data(count: max(0, free - 49_152)).write(to: folder.appendingPathComponent("fill"))
        let destination = folder.appendingPathComponent("f")
        XCTAssertThrowsError(try FileOperations.copyFile(from: source, to: destination, options: options()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testMoveFlushesSmallAndClonedFiles() throws {
        let source = tempDir.appendingPathComponent("f")
        try Data("data".utf8).write(to: source)
        var flushes = 0
        // Cloned (same APFS volume)
        _ = try FileOperations.copyFile(from: source, to: tempDir.appendingPathComponent("clone"),
                                        options: options { $0.moveFiles = true }, syncHandler: { flushes += 1 })
        XCTAssertEqual(flushes, 1, "cloned")
        // Small, written byte by byte to another volume
        let folder = try disk("hfs")
        _ = try FileOperations.copyFile(from: source, to: folder.appendingPathComponent("f"),
                                        options: options { $0.moveFiles = true }, syncHandler: { flushes += 1 })
        XCTAssertEqual(flushes, 2, "small")
    }

    func testComposedNameOnExFATIsReplacedAndDeleted() throws {
        let folder = try disk("exf")
        let path = folder.path + "/\u{e9}.txt"
        func make() {
            let fd = path.withCString { open($0, O_CREAT | O_WRONLY, 0o644) }  // composed, as stored by others
            XCTAssertEqual(write(fd, "old", 3), 3)
            close(fd)
        }
        let source = tempDir.appendingPathComponent("\u{e9}.txt")
        try Data("newer".utf8).write(to: source)
        make()
        _ = try FileOperations.copyFile(from: source, to: URL(fileURLWithPath: path), options: options())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 1)
        XCTAssertEqual(FileManager.default.contents(atPath: path), Data("newer".utf8))
        try FileManager.default.removeItem(atPath: folder.path + "/" + FileManager.default.contentsOfDirectory(atPath: folder.path)[0])
        make()
        try FileOperations.deleteFile(at: URL(fileURLWithPath: path), retryCount: 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testChecksumFromDiskReadsAgain() throws {
        let file = tempDir.appendingPathComponent("f")
        try Data(repeating: 9, count: 1 << 20).write(to: file)
        let fd = open(file.path, O_RDONLY)
        defer { close(fd) }
        let map = mmap(nil, 1 << 20, PROT_READ, MAP_SHARED, fd, 0)!
        defer { munmap(map, 1 << 20) }
        func inMemory() -> Int {
            var pages = [CChar](repeating: 0, count: (1 << 20) / Int(getpagesize()))
            XCTAssertEqual(mincore(map, 1 << 20, &pages), 0)
            return pages.filter { $0 & 1 != 0 }.count
        }
        XCTAssertGreaterThan(inMemory(), 0)
        let cached = try FileOperations.fullChecksumFile(at: file)
        XCTAssertGreaterThan(inMemory(), 0)
        XCTAssertEqual(try FileOperations.fullChecksumFile(at: file, fromDisk: true), cached)
        XCTAssertEqual(inMemory(), 0)
    }

    func testRemovingKeepsAnOrdinaryDotUnderscoreFile() throws {
        let folder = try disk("fat")
        let x = folder.appendingPathComponent("x"), own = folder.appendingPathComponent("._x")
        try Data("x".utf8).write(to: x)
        try Data("mine".utf8).write(to: own)
        XCTAssertThrowsError(try FileOperations.removeItem(atPath: x.path, restoringNeighbor: false))
        XCTAssertTrue(FileManager.default.fileExists(atPath: x.path))
        try FileOperations.removeItem(atPath: x.path, restoringNeighbor: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: x.path))
        XCTAssertEqual(FileManager.default.contents(atPath: own.path), Data("mine".utf8))
    }

    func testSourceIsUnchangedSeesAnEdit() throws {
        let source = tempDir.appendingPathComponent("f")
        try Data("one".utf8).write(to: source)
        let copied = try FileOperations.copyFile(from: source, to: tempDir.appendingPathComponent("g"), options: options())
        XCTAssertTrue(FileOperations.sourceIsUnchanged(source, since: copied.state))
        try Data("three".utf8).write(to: source)
        XCTAssertFalse(FileOperations.sourceIsUnchanged(source, since: copied.state))
    }

    /// Unreadable counts as a file of its own, so removing x doesn't take it along
    func testUnreadableDotUnderscoreIsNotTakenForAttributes() throws {
        let file = tempDir.appendingPathComponent("._x")
        try Data([0, 5, 0x16, 7]).write(to: file)
        XCTAssertTrue(FileOperations.isAttributeFile(file.path))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        XCTAssertFalse(FileOperations.isAttributeFile(file.path))
    }

    /// Holds the locks of these destinations from another process, as a second run would
    private func holdingLocks(_ destinations: [URL], _ body: () throws -> Void) throws {
        let positions = try destinations.map {
            let position = try XCTUnwrap(try CopyLock.take($0.path))
            _ = CopyLock.set(F_UNLCK, position)
            return String(position)
        }
        let other = Process(), input = Pipe(), output = Pipe()
        other.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        other.arguments = ["python3", "-I", "-c", """
            import fcntl,os,sys
            fd=os.open(sys.argv[1],os.O_RDWR|os.O_CREAT,0o600)
            for p in sys.argv[2:]: fcntl.lockf(fd,fcntl.LOCK_EX|fcntl.LOCK_NB,1,int(p))
            print('held',flush=True); sys.stdin.read()
            """, CopyLock.path] + positions
        other.standardInput = input
        other.standardOutput = output
        try other.run()
        defer { try? input.fileHandleForWriting.close(); other.waitUntilExit() }
        XCTAssertEqual(String(data: output.fileHandleForReading.availableData, encoding: .utf8), "held\n")
        try body()
    }

    func testAnotherRunsCopyIsLeftAlone() throws {
        let folder = try disk("hfs")
        let source = tempDir.appendingPathComponent("s")
        try Data("new".utf8).write(to: source)
        let small = folder.appendingPathComponent("small")  // written directly
        let clone = tempDir.appendingPathComponent("clone")
        let partial = folder.appendingPathComponent("partial")
        for file in [clone, partial] {
            try Data("old".utf8).write(to: file)
            try Data("theirs".utf8).write(to: URL(fileURLWithPath: file.path + FileOperations.partialSuffix))
        }
        try holdingLocks([small, clone, partial]) {
            for file in [small, clone, partial] {
                XCTAssertThrowsError(try FileOperations.copyFile(from: source, to: file, options: options())) {
                    XCTAssertTrue("\($0.localizedDescription)".contains("another macrobo run"), "\($0)")
                }
                FileOperations.removePartial(forDestination: file.path)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: small.path))
        for file in [clone, partial] {
            XCTAssertEqual(FileManager.default.contents(atPath: file.path), Data("old".utf8))
            XCTAssertEqual(FileManager.default.contents(atPath: file.path + FileOperations.partialSuffix), Data("theirs".utf8))
        }
    }

    func testFailedDirectCopyLeavesAnothersFile() throws {
        let folder = try disk("hfs")
        let source = tempDir.appendingPathComponent("s")
        try Data("mine".utf8).write(to: source)
        let destination = folder.appendingPathComponent("f")
        XCTAssertThrowsError(try FileOperations.copyFile(from: source, to: destination, options: options(), progressHandler: { _, _ in
            try! FileManager.default.removeItem(at: destination)
            try! Data("theirs".utf8).write(to: destination)
            try! Data("changed".utf8).write(to: source)
        }))
        XCTAssertEqual(FileManager.default.contents(atPath: destination.path), Data("theirs".utf8))
    }

    func testFailedDirectCopyRemovesItsOwnFile() throws {
        for name in ["hfs", "fat", "exf"] {
            let folder = try disk(name)
            let source = tempDir.appendingPathComponent(name)
            try Data("mine".utf8).write(to: source)
            let destination = folder.appendingPathComponent("f")
            XCTAssertThrowsError(try FileOperations.copyFile(from: source, to: destination, options: options(),
                                                             progressHandler: { _, _ in try! Data("changed".utf8).write(to: source) }))
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path), name)
        }
    }

    func testClonedNewFileKeepsItsAccessList() throws {
        let source = tempDir.appendingPathComponent("s")
        try Data("x".utf8).write(to: source)
        XCTAssertEqual(shell("/bin/chmod", "+a", "everyone deny writeextattr", source.path), "")
        _ = try FileOperations.copyFile(from: source, to: tempDir.appendingPathComponent("d"), options: options())
        XCTAssertTrue(shell("/bin/ls", "-le", tempDir.appendingPathComponent("d").path).contains("deny writeextattr"))
    }

    func testLockStaysWhenTheReplacementFails() throws {
        let source = tempDir.appendingPathComponent("s")
        try Data("new".utf8).write(to: source)
        let folder = tempDir.appendingPathComponent("closed")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("f")
        try Data("old".utf8).write(to: file)
        try Data().write(to: URL(fileURLWithPath: file.path + FileOperations.partialSuffix))
        XCTAssertEqual(chflags(source.path, UInt32(UF_IMMUTABLE)), 0)
        XCTAssertEqual(chflags(file.path, UInt32(UF_IMMUTABLE)), 0)
        XCTAssertEqual(chmod(folder.path, 0o500), 0)  // no rename in here
        defer { _ = chmod(folder.path, 0o700); _ = chflags(file.path, 0); _ = chflags(source.path, 0) }
        XCTAssertThrowsError(try FileOperations.copyFile(from: source, to: file, options: options()))
        var st = stat()
        XCTAssertEqual(lstat(file.path, &st), 0)
        XCTAssertNotEqual(st.st_flags & UInt32(UF_IMMUTABLE), 0)
    }

    func testNewFileDoesNotDestroyADotUnderscoreFile() throws {
        let folder = try disk("fat")
        let own = folder.appendingPathComponent("._x")
        try Data("mine".utf8).write(to: own)
        let source = tempDir.appendingPathComponent("x")
        try Data("x".utf8).write(to: source)
        XCTAssertThrowsError(try FileOperations.copyFile(from: source, to: folder.appendingPathComponent("x"), options: options()))
        XCTAssertEqual(FileManager.default.contents(atPath: own.path), Data("mine".utf8))
    }

    private func shell(_ tool: String, _ arguments: String...) -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        try! process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    func testFailedFinishingStepMarksTheFileForAnotherCopy() throws {
        let file = tempDir.appendingPathComponent("f")
        try Data("x".utf8).write(to: file)
        XCTAssertEqual(chflags(file.path, UInt32(UF_IMMUTABLE)), 0)
        XCTAssertThrowsError(try FileOperations.markingUnfinished(file.path) { throw POSIXError(.EIO) })
        XCTAssertEqual(FileOperations.modificationDate(at: file), FileOperations.unfinishedDate)
    }

    /// The top folder of an NFS share can belong to another account: it can be written into, but not dated
    func testFolderOwnedBySomeoneElseKeepsItsDate() throws {
        let shared = "/private/tmp"  // root's, open to everyone
        guard geteuid() != 0, FileOperations.info(shared)?.st_uid == 0 else { throw XCTSkip("needs a folder owned by someone else") }
        var options = CopyOptions(source: tempDir, destination: URL(fileURLWithPath: shared))
        options.copyExtendedAttributes = false
        XCTAssertNoThrow(try FileOperations.copyFolderAttributes(from: tempDir.path, to: shared, options: options))
    }
}
