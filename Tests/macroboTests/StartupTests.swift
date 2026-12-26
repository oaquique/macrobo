import XCTest
@testable import MacroboLib

final class StartupTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("macrobo-startup-\(UUID().uuidString)")
        try make("s")
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: dir) }

    private func make(_ path: String) throws {
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(path), withIntermediateDirectories: true)
    }

    private func options(_ source: String, _ destination: String, _ change: (inout CopyOptions) -> Void = { _ in }) -> CopyOptions {
        var o = CopyOptions(source: dir.appendingPathComponent(source), destination: dir.appendingPathComponent(destination))
        change(&o)
        return o
    }

    private func refusal(_ o: CopyOptions) -> String? {
        do { try o.validate(); return nil } catch { return error.localizedDescription }
    }

    func testSameFolderByAnyPathIsRefused() throws {
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("l"), withDestinationURL: dir.appendingPathComponent("s"))
        for destination in ["s", "l", "s/../s"] {
            XCTAssertEqual(refusal(options("s", destination)), "The source and the destination are the same folder.", destination)
        }
    }

    func testNestedDestination() throws {
        let plain = options("s", "s/new/bak")
        XCTAssertNil(refusal(plain))
        XCTAssertEqual(plain.nestedDestination, "/new/bak")
        XCTAssertNil(options("s", "d").nestedDestination)
        try make("s/Bak") // the folder's own capitals, so it can be matched in the listing
        XCTAssertEqual(options("s", "s/bak").nestedDestination, "/Bak")
        let changes: [(inout CopyOptions) -> Void] = [{ $0.mirror = true }, { $0.purge = true }, { $0.moveFiles = true }, { $0.moveAll = true }]
        for change in changes {
            XCTAssertEqual(refusal(options("s", "s/bak", change)), "The destination is inside the source, so this run could delete it.")
        }
    }

    func testSourceInsideDestination() throws {
        try make("d/s")
        XCTAssertNil(refusal(options("d/s", "d")))
        XCTAssertEqual(refusal(options("d/s", "d") { $0.mirror = true }), "The source is inside the destination, so this run could delete it.")
        try make("d/s/s") // copying it would land on the source
        XCTAssertEqual(refusal(options("d/s", "d")), "The source is inside the destination, so this run could delete it.")
    }

    func testNestedDestinationIsLookedUpOnce() throws {
        try make("s/bak")
        let o = options("s", "s/bak")
        XCTAssertEqual(o.nestedDestination, "/bak")
        try FileManager.default.removeItem(at: dir.appendingPathComponent("s/bak"))
        try make("s/bak2")
        XCTAssertEqual(o.nestedDestination, "/bak")
    }

    private func smb(_ from: String, _ below: String = "", on: String = "/Volumes/S-1") -> VolumeInfo.Mount {
        VolumeInfo.Mount(type: "smbfs", from: from, on: on, path: on + below, isLocal: false)
    }
    private func nfs(_ from: String, _ below: String = "", on: String = "/Volumes/S") -> VolumeInfo.Mount {
        VolumeInfo.Mount(type: "nfs", from: from, on: on, path: on + below, isLocal: false)
    }

    private func dav(_ from: String, _ below: String = "", on: String = "/V") -> VolumeInfo.Mount {
        VolumeInfo.Mount(type: "webdav", from: from, on: on, path: on + below, isLocal: false)
    }

    /// No test disk is a network mount, so the two delete decisions are asked directly
    func testWhenAMoveKeepsItsSource() {
        for (same, afterCopy, includeSame, keeps): (Bool?, Bool, Bool, Bool) in [
            (true, false, false, true), (true, true, false, true), (false, false, false, false), (false, true, true, false),
            (nil, false, false, true), (nil, false, true, true), (nil, true, false, false), (nil, true, true, true),
        ] {
            XCTAssertEqual(CopyEngine.keepsSource(oneFile: same, afterCopy: afterCopy, includeSame: includeSame), keeps,
                           "\(String(describing: same)) \(afterCopy) \(includeSame)")
        }
    }

    func testSameAddressThroughTwoMounts() {
        let export = "10.0.0.5:/volume/x/.srv/.unifi-drive/Projects/.data"
        let share = "//me@10.0.0.5/Projects"
        let table: [(String, VolumeInfo.Mount, VolumeInfo.Mount, Bool?)] = [
            ("NFS and SMB, root", nfs(export), smb(share), true),
            ("NFS and SMB, subfolder", nfs(export, "/a/b"), smb(share, "/a/b"), true),
            ("SMB and NFS", smb(share, "/a"), nfs(export, "/a"), true),
            ("NFS and SMB, other path", nfs(export, "/a"), smb(share, "/b"), false),
            ("a hidden folder below the mount counts", nfs(export, "/.a"), smb(share), false),
            ("one share twice over SMB", smb(share, "/a"), smb("//other:pw@10.0.0.5:445/Projects", "/a", on: "/Volumes/T"), true),
            ("NFS twice", nfs(export, "/a"), nfs(export, "/a", on: "/Volumes/T"), true),
            ("NFS, a subfolder of the export", nfs(export, "/a/b"), nfs(export + "/a", "/b"), true),
            ("different shares, same path", smb(share, "/a"), smb("//me@10.0.0.5/Other", "/a"), false),
            ("export without the share", nfs("10.0.0.5:/volume/y", "/a"), smb(share, "/a"), nil),
            ("two NFS exports", nfs(export, "/a"), nfs("10.0.0.5:/volume/y", "/a"), false),
            ("same share name on two servers", smb(share), smb("//me@10.0.0.6/Projects"), nil),
            ("NFS and SMB, two addresses", nfs(export), smb("//me@10.0.0.6/Projects"), nil),
            ("one server by two names", smb(share), smb("//me@nas/Projects"), true),
            ("Bonjour name", smb(share), smb("//me@nas._smb._tcp.local/Projects"), true),
            ("a server that can't be looked up", smb(share), smb("//me@gone/Projects"), nil),
            ("a mount of a subfolder of a share", smb(share + "/a", "/b"), smb(share, "/a/b"), true),
            ("capitals, accents, %20", smb("//me@10.0.0.5/My%20Caf%C3%A9", "/A"), smb("//me@10.0.0.5/my%20cafe%CC%81", "/a"), true),
            ("password with %40", smb("//me:a%40b@10.0.0.5/Projects"), smb(share), true),
            ("WebDAV and SMB", dav("http://x"), smb(share), nil),
            ("WebDAV twice, one address", dav("http://x", "/a"), dav("http://x", "/a", on: "/W"), true),
            ("WebDAV twice, other folder", dav("http://x", "/a"), dav("http://x", "/b"), nil),
            ("AFP, two addresses", dav("afp://a/S"), dav("afp://b/S"), nil),
        ]
        let names = ["10.0.0.5": "10.0.0.5", "10.0.0.6": "10.0.0.6", "nas": "10.0.0.5", "nas.local": "10.0.0.5"]
        for (name, a, b, same) in table {
            XCTAssertEqual(VolumeInfo.isSameAddress(a, b) { names[$0].map { [Data($0.utf8)] } ?? [] }, same, name)
        }
        // A destination inside the source through the other mount: a folder above it is the source
        let source = smb(share, "/a")
        XCTAssertEqual(VolumeInfo.isSameAddress(nfs(export, "/a/b"), source), false)
        XCTAssertEqual(VolumeInfo.isSameAddress(nfs(export, "/a"), source), true)
    }

    func testOneDiskGoesByNumbers() {
        var one = stat(), other = stat()
        (one.st_dev, one.st_ino, other.st_dev, other.st_ino) = (1, 10, 1, 11)
        XCTAssertEqual(CopyOptions.isSameFolder(one, one, "/", "/"), true)
        XCTAssertEqual(CopyOptions.isSameFolder(one, other, "/", "/"), false)
        other.st_dev = 2
        XCTAssertEqual(CopyOptions.isSameFolder(one, other, "/", "/"), false, "local disks")
        XCTAssertNil(CopyOptions.isSameFolder(one, other, "/", "/missing"))
    }

    func testMountDeeperInALeftoverFolderIsAllowed() {
        // /System/Volumes is a plain folder; VM below it is another disk, mounted there
        XCTAssertTrue(VolumeInfo.isUnderUnmountedVolumeFolder("/System/Volumes/x", volumesRoot: "/System"))
        XCTAssertFalse(VolumeInfo.isUnderUnmountedVolumeFolder("/System/Volumes/VM/x", volumesRoot: "/System"))
    }

    func testLeftoverMountMessage() throws {
        try make("Volumes/share")
        let o = options("s", "Volumes/share")
        XCTAssertThrowsError(try o.validate(volumesRoot: dir.appendingPathComponent("Volumes").path)) {
            XCTAssertEqual($0.localizedDescription, "Can't write to the destination \(o.destination.path).\nIt's a folder on this Mac, not a mounted drive or share. Mount it and try again.")
        }
    }

    func testMoveWithMirrorOrPurgeIsRefused() {
        let o = options("s", "d") { $0.purge = true; $0.moveAll = true }
        XCTAssertEqual(refusal(o), "--move can't be combined with --mirror or --purge")
    }

    func testOutOfRangeNumbersAreRefused() {
        XCTAssertEqual(refusal(options("s", "d") { $0.retryWaitSeconds = -1 }), "Invalid value for --wait: \"-1\"")
        XCTAssertNotNil(refusal(options("s", "d") { $0.retryWaitSeconds = 99_999_999_999 }))
        XCTAssertNotNil(refusal(options("s", "d") { $0.retryCount = Int.max }))
    }

    func testPurgeNeedsAnExistingDestination() {
        let message = refusal(options("s", "no") { $0.purge = true })
        XCTAssertEqual(message, "Destination not found: \(dir.appendingPathComponent("no").path)")
    }

    func testLeftoverMountFolderIsRefused() throws {
        try make("Volumes/share")
        let o = options("s", "Volumes/share/backup")
        XCTAssertThrowsError(try o.validate(volumesRoot: dir.appendingPathComponent("Volumes").path)) {
            XCTAssertEqual($0.localizedDescription, "Can't write to the destination \(o.destination.path): No such file or directory\nIt's a folder on this Mac, not a mounted drive or share. Mount it and try again.")
        }
    }

    func testManyThreadsRaiseTheOpenFileLimit() throws {
        var limit = rlimit()
        getrlimit(RLIMIT_NOFILE, &limit)
        limit.rlim_cur = 256
        setrlimit(RLIMIT_NOFILE, &limit)
        try options("s", "d") { $0.threadCount = 300 }.validate()
        getrlimit(RLIMIT_NOFILE, &limit)
        XCTAssertGreaterThan(limit.rlim_cur, 900)
    }

    func testLogNeverOverwritesAnotherFile() async throws {
        let file = dir.appendingPathComponent("mine.txt")
        try Data("MINE".utf8).write(to: file)
        do {
            try await Logger(logFile: file).open()
            XCTFail("opened over another file")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Can't use \(file.path) as the log: it isn't a macrobo log, and it would be overwritten. Use --log-append or another name.")
        }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "MINE")
        // Its own log, an empty file and a device are fine
        let log = dir.appendingPathComponent("run.log")
        try Data().write(to: log)
        for url in [log, log, URL(fileURLWithPath: "/dev/null")] {
            let logger = Logger(logFile: url)
            try await logger.open()
            await logger.close()
        }
    }
}
