import CryptoKit
import Darwin
import Foundation

extension SHA256.Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

/// A list of SHA-256 checksums in the standard format that `shasum -a 256 -c`
/// also reads: the checksum, two spaces, then the file's path relative to the
/// folder the list is in.
enum ChecksumFile {
    struct Line {
        let hash: String
        let path: String
    }

    /// Saves beside the copy as "<name> checksums.sha256", or "<name> checksums 2.sha256"
    /// and so on if that name is taken. Never replaces an existing file.
    static func save(_ text: String, in folder: URL, for name: String) throws -> URL {
        // Synced entries use paths relative to the job root. Keep the list there too.
        let leaf = (name as NSString).lastPathComponent
        let data = Data(text.utf8)
        for number in 1...999 {
            let extra = number == 1 ? "" : " \(number)"
            let url = folder.appendingPathComponent("\(leaf) checksums\(extra).sha256")
            var details = stat()
            if lstat(url.path, &details) == 0 { continue }
            do {
                try data.write(to: url, options: .withoutOverwriting)
                return url
            } catch {
                if lstat(url.path, &details) == 0 { continue }   // appeared in the meantime
                throw error
            }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    /// Lines that are not checksums, or that point outside the list's folder, are skipped
    /// and counted, because each may have been a file that now can't be checked.
    static func read(_ url: URL) throws -> (lines: [Line], skipped: Int) {
        let text = try String(contentsOf: url, encoding: .utf8)
        var lines: [Line] = []
        var skipped = 0
        // Only real line endings count. A name may contain rarer ones, or start
        // with a character that joins on to the space before it, so look at bytes.
        for part in text.utf8.split(separator: UInt8(ascii: "\n")) {
            var raw = Array(part)
            if raw.last == UInt8(ascii: "\r") { raw.removeLast() }
            if raw.starts(with: [0xEF, 0xBB, 0xBF]) { raw.removeFirst(3) }   // some editors add this
            if raw.isEmpty { continue }
            let space = UInt8(ascii: " "), star = UInt8(ascii: "*")
            guard raw.count > 66, raw[64] == space, raw[65] == space || raw[65] == star,
                  raw[..<64].allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
            else { skipped += 1; continue }
            let hash = String(decoding: raw[..<64], as: UTF8.self).lowercased()
            let path = String(decoding: raw[66...], as: UTF8.self)
            if path.hasPrefix("/") || path.split(separator: "/").contains("..") {
                skipped += 1
                continue
            }
            lines.append(Line(hash: hash, path: path))
        }
        return (lines, skipped)
    }
}

/// What a check of a checksums file found.
struct CheckReport {
    var filesOK = 0
    var bytesChecked: Int64 = 0
    var changed: [String] = []
    var missing: [String] = []
    var unreadable: [String] = []
    var skippedLines = 0
    var problems: [String] = []
    var cancelled = false
    var finishedAt = Date()

    var succeeded: Bool {
        problems.isEmpty && changed.isEmpty && missing.isEmpty && unreadable.isEmpty
            && skippedLines == 0 && !cancelled && filesOK > 0
    }
}

/// Reads every file listed in a checksums file back from the drive and
/// compares its SHA-256 with the saved one. It never changes any file.
///
/// Use one checker per check. Only `cancel` may be called from another thread.
final class ChecksumChecker: @unchecked Sendable {
    private static let chunk = 4 * 1024 * 1024
    private static let itemOverhead = 16_384.0

    private let lock = NSLock()
    private var cancelRequested = false
    private let buffer = UnsafeMutableRawPointer.allocate(byteCount: ChecksumChecker.chunk, alignment: 16_384)

    private var notify: ((CopyProgress) -> Void)?
    private var currentName = ""
    private var total = 1.0
    private var done = 0.0
    private var bytesRead = 0.0
    private var startTime = 0.0
    private var lastSent = 0.0

    deinit { buffer.deallocate() }

    func cancel() {
        lock.lock()
        cancelRequested = true
        lock.unlock()
    }

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelRequested
    }

    /// Blocks until finished, so call it from a background queue.
    func run(checksums file: URL, onProgress: @escaping (CopyProgress) -> Void) -> CheckReport {
        notify = onProgress
        defer { notify = nil }
        var report = CheckReport()
        check(file, report: &report)
        report.finishedAt = Date()
        return report
    }

    private func check(_ file: URL, report: inout CheckReport) {
        let parsed: (lines: [ChecksumFile.Line], skipped: Int)
        do {
            parsed = try ChecksumFile.read(file)
        } catch {
            report.problems.append("Could not read \(file.lastPathComponent): \(error.localizedDescription)")
            return
        }
        report.skippedLines = parsed.skipped
        guard !parsed.lines.isEmpty else {
            report.problems.append("\(file.lastPathComponent) has no checksums that Copy Done can use.")
            return
        }

        let folder = file.deletingLastPathComponent()
        var sizes: [Double] = []
        sizes.reserveCapacity(parsed.lines.count)
        for line in parsed.lines {
            if isCancelled { report.cancelled = true; return }
            var details = stat()
            let path = folder.appendingPathComponent(line.path).path
            sizes.append(lstat(path, &details) == 0 ? Double(details.st_size) : 0)
        }
        total = max(1, sizes.reduce(0) { $0 + $1 + ChecksumChecker.itemOverhead })
        startTime = now()
        send()

        for (index, line) in parsed.lines.enumerated() {
            if isCancelled { report.cancelled = true; return }
            let before = done
            defer { done = before + sizes[index] + ChecksumChecker.itemOverhead }
            currentName = (line.path as NSString).lastPathComponent
            if sizes[index] > 10_000_000 || now() - lastSent > 0.1 { send() }

            let path = folder.appendingPathComponent(line.path).path
            var details = stat()
            guard lstat(path, &details) == 0 else {
                report.missing.append(line.path)
                continue
            }
            guard details.st_mode & S_IFMT == S_IFREG else {
                report.unreadable.append("\(line.path): not an ordinary file")
                continue
            }
            do {
                guard let hash = try autoreleasepool(invoking: { try sha256(of: path) }) else {
                    report.cancelled = true
                    return
                }
                if hash == line.hash {
                    report.filesOK += 1
                    report.bytesChecked += Int64(details.st_size)
                } else {
                    report.changed.append(line.path)
                }
            } catch {
                report.unreadable.append("\(line.path): \(error.localizedDescription)")
            }
        }
    }

    /// Nil if cancelled partway.
    private func sha256(of path: String) throws -> String? {
        let file = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { throw lastError() }
        defer { close(file) }

        // Read from the drive, not from the Mac's memory.
        _ = fcntl(file, F_NOCACHE, 1)
        var details = stat()
        if fstat(file, &details) == 0 { forgetCachedPages(file, size: Int(details.st_size)) }

        var hasher = SHA256()
        while true {
            if isCancelled { return nil }
            let count = read(file, buffer, ChecksumChecker.chunk)
            if count < 0 {
                if errno == EINTR { continue }
                throw lastError()
            }
            if count == 0 { break }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: count))
            done += Double(count)
            bytesRead += Double(count)
            if now() - lastSent > 0.1 { send() }
        }
        return hasher.finalize().hex
    }

    private func send() {
        let time = now()
        lastSent = time
        var progress = CopyProgress(phase: "Checking", currentName: currentName,
                                    fraction: min(1, done / total))
        let elapsed = time - startTime
        if elapsed >= 1, bytesRead > 0 { progress.bytesPerSecond = bytesRead / elapsed }
        if elapsed >= 3, done > 0 { progress.secondsLeft = max(0, total - done) / (done / elapsed) }
        notify?(progress)
    }

    private func now() -> Double { ProcessInfo.processInfo.systemUptime }

    private func lastError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

/// Asks macOS to forget its saved copy of a file's contents, so the next read
/// comes from the drive itself.
func forgetCachedPages(_ file: Int32, size: Int) {
    guard size > 0, let map = mmap(nil, size, PROT_READ, MAP_SHARED, file, 0), map != MAP_FAILED
    else { return }
    _ = msync(map, size, MS_INVALIDATE)
    _ = munmap(map, size)
}
