import CryptoKit
import Darwin
import Foundation

/// Mfinder addition. Writes checksum files for a copy that is already in place,
/// by reading it back from the drive. It never changes the copy, and it saves a
/// list only for an item it could read from start to finish.
///
/// Use one maker per run. Only `cancel` may be called from another thread.
final class ChecksumMaker: @unchecked Sendable {
    struct Result {
        var saved: [String] = []      // names of the checksum files
        var notes: [String] = []
        var problems: [String] = []
        var cancelled = false
    }
    private struct Cancelled: Error {}
    private struct Item { let path: String, listed: String, size: Int64 }

    private let lock = NSLock()
    private var cancelRequested = false
    private var total = 1.0, done = 0.0, started = 0.0, lastSent = 0.0

    func cancel() { lock.lock(); cancelRequested = true; lock.unlock() }
    private func stopIfCancelled() throws {
        lock.lock(); defer { lock.unlock() }
        if cancelRequested { throw Cancelled() }
    }

    /// Blocks until finished, so call it from a background queue.
    func run(names: [String], in folder: URL, onProgress: @escaping (CopyProgress) -> Void) -> Result {
        var result = Result()
        do {
            onProgress(CopyProgress(phase: "Counting files", currentName: "", fraction: 0))
            var lists: [(name: String, items: [Item])] = []
            for name in names {
                do {
                    var items: [Item] = []
                    try list(folder.appendingPathComponent(name).path, as: name, into: &items)
                    lists.append((name, items))
                } catch is Cancelled { throw Cancelled() } catch {
                    result.problems.append("Could not read “\(name)”, so no checksums were saved for it: \(error.localizedDescription)")
                }
            }
            total = max(1, lists.reduce(0.0) { $0 + $1.items.reduce(0.0) { $0 + Double($1.size) } })
            started = now()
            for (name, items) in lists {
                do {
                    var lines: [String] = [], awkward = 0
                    for item in items {
                        try stopIfCancelled()
                        // The standard format has no simple way to write these names.
                        if item.listed.contains(where: { $0 == "\\" || $0.isNewline }) { awkward += 1; continue }
                        lines.append("\(try hash(item, onProgress))  \(item.listed)")
                    }
                    if lines.isEmpty { result.notes.append("“\(name)” has no files to list."); continue }
                    let file = try ChecksumFile.save(lines.joined(separator: "\n") + "\n", in: folder, for: name)
                    result.saved.append(file.lastPathComponent)
                    var note = "Checksums for \(lines.count) \(lines.count == 1 ? "file" : "files") saved in “\(file.lastPathComponent)”. They describe the copy as it is now."
                    if awkward > 0 { note += " \(awkward) file(s) with a backslash or line break in the name were left out." }
                    result.notes.append(note)
                } catch is Cancelled { throw Cancelled() } catch {
                    result.problems.append("No checksums were saved for “\(name)”: \(error.localizedDescription)")
                }
            }
        } catch { result.cancelled = true }
        return result
    }

    private func list(_ path: String, as listed: String, into items: inout [Item]) throws {
        try stopIfCancelled()
        var details = stat()
        guard lstat(path, &details) == 0 else { throw failure() }
        switch details.st_mode & S_IFMT {
        case S_IFREG: items.append(Item(path: path, listed: listed, size: Int64(details.st_size)))
        case S_IFDIR:
            let names = try FileManager.default.contentsOfDirectory(atPath: path).sorted()
            let present = Set(names)
            // "._name" beside "name" is where exFAT keeps a file's details, not a file of its own.
            for name in names where !(name.hasPrefix("._") && present.contains(String(name.dropFirst(2)))) {
                try list(path + "/" + name, as: listed + "/" + name, into: &items)
            }
        default: break      // links have no contents of their own
        }
    }

    private func hash(_ item: Item, _ notify: (CopyProgress) -> Void) throws -> String {
        let file = open(item.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { throw failure() }
        defer { close(file) }
        _ = fcntl(file, F_NOCACHE, 1)
        let size = 4 * 1024 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16_384)
        defer { buffer.deallocate() }
        var hasher = SHA256()
        while true {
            try stopIfCancelled()
            let count = read(file, buffer, size)
            if count < 0 {
                if errno == EINTR { continue }
                throw failure()
            }
            if count == 0 { break }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: count))
            done += Double(count)
            if now() - lastSent > 0.1 {
                lastSent = now()
                var step = CopyProgress(phase: "Reading the copy", currentName: (item.path as NSString).lastPathComponent, fraction: min(1, done / total))
                let seconds = lastSent - started
                if seconds >= 1 {
                    step.bytesPerSecond = done / seconds
                    if seconds >= 3 { step.secondsLeft = max(0, total - done) / (done / seconds) }
                }
                notify(step)
            }
        }
        return hasher.finalize().hex
    }

    private func now() -> Double { ProcessInfo.processInfo.systemUptime }
    private func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
