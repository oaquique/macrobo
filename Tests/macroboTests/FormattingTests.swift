import XCTest
@testable import MacroboLib

final class FormattingTests: XCTestCase {
    func testFormatBytesZero() {
        XCTAssertEqual(formatBytes(0), "0 B")
    }
    func testFormatBytesSmall() {
        XCTAssertEqual(formatBytes(500), "500 B")
        XCTAssertEqual(formatBytes(999), "999 B")
    }
    func testFormatBytesKilobytes() {
        XCTAssertEqual(formatBytes(1000), "1.00 KB")
        XCTAssertEqual(formatBytes(1500), "1.50 KB")
    }
    func testFormatBytesMegabytes() {
        XCTAssertEqual(formatBytes(1_000_000), "1.00 MB")
        XCTAssertEqual(formatBytes(2_500_000), "2.50 MB")
    }
    func testFormatBytesGigabytes() {
        XCTAssertEqual(formatBytes(1_000_000_000), "1.00 GB")
    }
    func testFormatBytesTerabytes() {
        XCTAssertEqual(formatBytes(1_000_000_000_000), "1.00 TB")
    }
    func testFormatBytesPrecision() {
        XCTAssertEqual(formatBytes(1_500_000, precision: 1), "1.5 MB")
        XCTAssertEqual(formatBytes(1_500_000, precision: 0), "2 MB")
    }

    // MARK: - formatDuration
    func testFormatDurationSeconds() {
        XCTAssertEqual(formatDuration(5.3), "5.3 seconds")
    }
    func testFormatDurationMinutes() {
        XCTAssertEqual(formatDuration(125), "2m 5s")
    }
    func testFormatDurationHours() {
        XCTAssertEqual(formatDuration(7260), "2h 1m")
    }
    func testFormatDurationCompact() {
        XCTAssertEqual(formatDuration(125, compact: true), "02m05s")
        XCTAssertEqual(formatDuration(7260, compact: true), "02h01m")
        XCTAssertEqual(formatDuration(90000, compact: true), "01d01h")
    }

    // MARK: - formatTruncate
    func testTruncateShortString() {
        XCTAssertEqual(formatTruncate("hello", maxWidth: 10), "hello")
    }
    func testTruncateLongString() {
        XCTAssertEqual(formatTruncate("very_long_filename.txt", maxWidth: 10), "...ame.txt")
    }
    func testTruncateWithPad() {
        XCTAssertEqual(formatTruncate("hi", maxWidth: 5, pad: true), "hi   ")
    }

    // MARK: - parseSize
    func testParseSizeBytes() { XCTAssertEqual(parseSize("1024"), 1024) }
    func testParseSizeKilobytes() { XCTAssertEqual(parseSize("100K"), 100_000) }
    func testParseSizeMegabytes() { XCTAssertEqual(parseSize("50M"), 50_000_000) }
    func testParseSizeGigabytes() { XCTAssertEqual(parseSize("2G"), 2_000_000_000) }
    func testParseSizeCaseInsensitive() { XCTAssertEqual(parseSize("100m"), 100_000_000) }
    func testUnitsWithFractionsAndB() {
        for (text, bytes) in [("1.5K", 1_500), ("1KB", 1_000), ("1 kb", 1_000), ("0.001M", 1_000),
                              ("1.5M", 1_500_000), ("10MB", 10_000_000), ("100B", 100), ("0", 0)] {
            XCTAssertEqual(parseSize(text), UInt64(bytes), text)
        }
        for bad in ["1.5", "99999999999999T", "0.0001K", "-1", "1X", "1e3K", "infK", "K", "B", "1..5K"] {
            XCTAssertNil(parseSize(bad), bad)
        }
    }
    func testParseSizeInvalid() { XCTAssertNil(parseSize("")); XCTAssertNil(parseSize("abc")) }
}

/// The live display's height, and what failed files do to the time left
final class ProgressDisplayTests: XCTestCase {
    func testDisplayFitsTheWindow() async {
        let reporter = ProgressReporter()
        for (height, finished, active, want) in [(12, 20, 8, (1, 8)), (30, 20, 8, (19, 8)), (50, 30, 8, (20, 8)),
                                                  (6, 20, 8, (0, 3)), (24, 3, 0, (3, 0))] {
            let shown = await reporter.linesShown(height: height, finished: finished, active: active)
            XCTAssertEqual(shown.finished, want.0, "height \(height)")
            XCTAssertEqual(shown.active, want.1, "height \(height)")
        }
        for (height, lines) in [(1, 0), (2, 1), (3, 2), (4, 3), (12, 11)] {
            let shown = await reporter.linesShown(height: height, finished: 20, active: 8)
            XCTAssertEqual(shown.finished + shown.active + shown.footer, lines, "height \(height)")
        }
    }

    func testTimeLeftAndCountLeaveOutFailedFiles() async {
        let reporter = ProgressReporter(quiet: true)
        await reporter.setTotals(files: 2, bytes: 2_000)
        await reporter.fileStarted(key: "/bad", displayName: "bad", bytes: 1_000)
        await reporter.fileFailed(path: "/bad", reason: "x")
        await reporter.fileStarted(key: "/good", displayName: "good", bytes: 1_000)
        await reporter.fileCompleted(key: "/good", displayName: "good", bytes: 1_000)
        let total = await reporter.formatTotalLine(now: Date().addingTimeInterval(10))
        XCTAssertTrue(total.hasPrefix("[1/2] Total"), total)
        XCTAssertTrue(total.hasSuffix("00m00s"), total)
    }
}
