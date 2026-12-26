import Foundation

/// A name or path as text on one line: a line break or a terminal code in it would forge lines of
/// output or act on the terminal
func shown(_ text: String) -> String {
    text.unicodeScalars.reduce(into: "") { out, scalar in
        if scalar == "\n" {
            out += "\\n"
        } else if scalar.properties.generalCategory == .control {
            out += String(format: "\\x%02x", scalar.value)
        } else {
            out.unicodeScalars.append(scalar)
        }
    }
}

/// Logger for file and console output
public actor Logger {
    private let logFile: URL?
    private let appendMode: Bool
    private let verbose: Bool
    private let quiet: Bool
    private var fileHandle: FileHandle?
    private var cachedTerminalWidth: Int = 0
    private var lastWidthCheck: Date = .distantPast

    private var terminalWidth: Int {
        let now = Date()
        if now.timeIntervalSince(lastWidthCheck) >= 1.0 {
            var ws = winsize()
            if ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0 {
                cachedTerminalWidth = Int(ws.ws_col)
            } else if cachedTerminalWidth == 0 {
                cachedTerminalWidth = 80
            }
            lastWidthCheck = now
        }
        return cachedTerminalWidth
    }

    private var totalFiles: Int = 0
    private var processedFiles: Int = 0
    private var suppressConsoleErrors: Bool = false
    private var bufferedErrors: [String] = []

    public init(logFile: URL? = nil, append: Bool = false, verbose: Bool = false, quiet: Bool = false) {
        self.logFile = logFile
        self.appendMode = append
        self.verbose = verbose && !quiet
        self.quiet = quiet
    }

    /// Sets the total file count for progress display
    func setTotalFiles(_ total: Int) {
        self.totalFiles = total
        self.processedFiles = 0
    }

    /// Opens the log file for writing
    func open() throws {
        guard let logFile = logFile else { return }

        // Only a macrobo log (or an empty file, or a device) may be overwritten
        var info = stat()
        if !appendMode, stat(logFile.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
           !logFile.path.hasPrefix("/dev/"), !Self.isLog(logFile) {
            throw MacroboError.refused("Can't use \(logFile.path) as the log: it isn't a macrobo log, "
                + "and it would be overwritten. Use --log-append or another name.")
        }

        // O_APPEND works on pipes and shared logs; O_NONBLOCK fails a pipe nothing reads
        let fd = Darwin.open(logFile.path, O_WRONLY | O_CREAT | O_NONBLOCK | (appendMode ? O_APPEND : O_TRUNC), 0o666)
        guard fd >= 0 else {
            throw MacroboError.refused("Can't use \(logFile.path) as the log: \(String(cString: strerror(errno)))")
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        fileHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)

        // Write header
        let header = """
            ----------------------------------------------------------------
            macrobo - Started at \(ISO8601DateFormatter().string(from: Date()))
            ----------------------------------------------------------------

            """
        writeToFile(header)
    }

    private static func isLog(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        let start = String(decoding: (try? handle.read(upToCount: 200)) ?? Data(), as: UTF8.self)
        return start.hasPrefix("----") && start.contains("\nmacrobo - Started at ")
    }

    /// Closes the log file
    func close() {
        if let handle = fileHandle {
            let footer = """

                ----------------------------------------------------------------
                macrobo - Finished at \(ISO8601DateFormatter().string(from: Date()))
                ----------------------------------------------------------------
                """
            writeToFile(footer)
            try? handle.close()
            fileHandle = nil
        }
    }

    /// Logs an info message
    func info(_ message: String) {
        let message = shown(message)
        if !quiet {
            print(message)
        }
        writeToFile(message)
    }

    /// Logs a verbose message (only if verbose mode is enabled)
    func debug(_ message: String) {
        let message = shown(message)
        if verbose {
            print("  \(message)")
        }
        writeToFile("  \(message)")
    }

    /// Logs an error message
    func error(_ message: String) {
        let errorMessage = "ERROR: \(shown(message))"
        if suppressConsoleErrors {
            bufferedErrors.append(errorMessage)
        } else {
            fputs("\(errorMessage)\n", stderr)
        }
        writeToFile(errorMessage)
    }

    /// Suppresses console error output (buffers them for later)
    func beginProgressDisplay() {
        suppressConsoleErrors = true
        bufferedErrors.removeAll()
    }

    /// Re-enables console error output and flushes buffered errors
    func endProgressDisplay() {
        suppressConsoleErrors = false
        for error in bufferedErrors {
            fputs("\(error)\n", stderr)
        }
        bufferedErrors.removeAll()
    }

    /// Logs a warning message
    func warning(_ message: String) {
        let warningMessage = "WARNING: \(shown(message))"
        if !quiet {
            print(warningMessage)
        }
        writeToFile(warningMessage)
    }

    /// Logs progress during a file copy (updates in place)
    func logFileProgress(fileName: String, currentBytes: UInt64, totalBytes: UInt64) {
        guard verbose && !quiet else { return }

        let percent = totalBytes > 0 ? Int(Double(currentBytes) / Double(totalBytes) * 100) : 0
        let currentStr = formatBytes(currentBytes)
        let totalStr = formatBytes(totalBytes)
        let displayName = formatTruncate(shown(fileName), maxWidth: 30)

        // Build mini progress bar (15 chars)
        let barWidth = 15
        let filled = Int(Double(barWidth) * Double(percent) / 100.0)
        let bar = String(repeating: "=", count: filled) + ">" + String(repeating: " ", count: max(0, barWidth - filled - 1))

        // Format: "  COPY: [======>        ] 45% filename (1.2/4.5 MB)"
        // Fixed-width elements first for alignment
        let line = String(format: "  COPY: [%@] %3d%% %@ (%@/%@)", bar, percent, displayName, currentStr, totalStr)

        // Overwrite current line
        print("\r" + line.padding(toLength: terminalWidth - 1, withPad: " ", startingAt: 0), terminator: "")
        fflush(stdout)
    }

    /// Clears the current progress line (call before printing final result)
    func clearProgressLine() {
        guard verbose && !quiet else { return }
        print("\r" + String(repeating: " ", count: terminalWidth - 1) + "\r", terminator: "")
        fflush(stdout)
    }

    /// Logs a file operation result
    func logOperation(_ result: FileOperationResult) {
        switch result {
        case .copied(let source, let dest, let bytes):
            processedFiles += 1
            clearProgressLine()
            let sizeStr = formatBytes(bytes)
            let fileName = shown(source.lastPathComponent)
            // Format: "  COPY: filename (size) [n/total]"
            let progress = totalFiles > 0 ? " [\(processedFiles)/\(totalFiles)]" : ""
            // The screen (--verbose) gets the short line; the log gets one full line per file
            if verbose {
                print("  COPY: \(formatTruncate(fileName, maxWidth: 35)) (\(sizeStr))\(progress)")
            }
            writeToFile("  COPY: \(fileName) -> \(shown(dest.path)) (\(sizeStr))\(progress)")
        case .skipped(let source, let reason, _):
            processedFiles += 1
            let progress = totalFiles > 0 ? " [\(processedFiles)/\(totalFiles)]" : ""
            let msg = "SKIP: \(formatTruncate(source.lastPathComponent, maxWidth: 35)) (\(reason))\(progress)"
            debug(msg)
        case .deleted(let path):
            debug("DELETE: \(path.path)")
        case .failed(let path, let error):
            processedFiles += 1
            clearProgressLine()
            self.error(CopyResult.failureText(path: path.path, error: error))
        case .directoryCreated(let path):
            // Short on the screen, the whole path in the log
            if verbose {
                print("  MKDIR: \(formatTruncate(shown(path.path), maxWidth: 50))")
            }
            writeToFile("  MKDIR: \(shown(path.path))")
        case .directoryDeleted(let path):
            debug("RMDIR: \(path.path)")
        }
    }

    /// Logs the final summary
    func logSummary(_ result: CopyResult) {
        let summary = result.summary
        if !quiet {
            print(summary)
        }
        writeToFile(summary)
    }

    /// Writes a line to the log file only (never to the terminal)
    func writeLogOnly(_ message: String) {
        writeToFile(shown(message))
    }

    private func writeToFile(_ message: String) {
        guard let handle = fileHandle,
              let data = "\(message)\n".data(using: .utf8) else { return }
        try? handle.write(contentsOf: data)
    }

}
