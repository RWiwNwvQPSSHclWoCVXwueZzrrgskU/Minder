import CryptoKit
import Darwin
import Foundation

/// What is in a set of files and folders. Symbolic links count as files.
struct Tally: Equatable {
    var files = 0
    var folders = 0
    var bytes: Int64 = 0
}

/// What happened, in a form the window can show.
struct CopyReport {
    var filesCopied = 0
    var filesAlreadyThere = 0
    var bytesCopied: Int64 = 0
    var original: Tally?          // counted afresh once the copy is finished
    var copy: Tally?
    var checksumFiles: [String] = []   // names of checksum files saved beside the copy
    var problems: [String] = []
    var notes: [String] = []      // worth knowing, but nothing went wrong
    var alreadyThere = false      // refused only because the items exist
    var cancelled = false
    var started = false
    var interrupted = false       // the app closed before it finished
    var finishedAt = Date()

    var succeeded: Bool { problems.isEmpty && !cancelled && !interrupted }
}

/// Keeps track of the space that running copies still need, so two copies to
/// the same drive cannot both count on the same free space.
final class SpaceLedger: @unchecked Sendable {
    static let shared = SpaceLedger()

    private struct Reservation {
        let volume: NSObjectProtocol
        var bytes: Int64
    }

    private let lock = NSLock()
    private var reservations: [UUID: Reservation] = [:]

    /// Returns nil and reserves the space if it fits, otherwise says why not.
    func reserve(_ bytes: Int64, on destination: URL, for id: UUID) -> String? {
        lock.lock()
        defer { lock.unlock() }

        // If the drive doesn't report its space, let the copy go ahead.
        guard let values = try? destination.resourceValues(forKeys: [
                .volumeIdentifierKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
                .volumeAvailableCapacityForImportantUsageKey]),
              let volume = values.volumeIdentifier,
              let total = values.volumeTotalCapacity, total > 0,
              let basic = values.volumeAvailableCapacity
        else { return nil }

        // The second figure includes space macOS can clear by itself, but some
        // drives report it as zero.
        let free = max(Int64(basic), values.volumeAvailableCapacityForImportantUsage ?? 0)
        let promised = reservations.values
            .filter { $0.volume.isEqual(volume) }
            .reduce(Int64(0)) { $0 + $1.bytes }

        if bytes > free - promised {
            var message = "Not enough free space. This copy needs about \(text(bytes)), but the destination has \(text(free)) free"
            if promised > 0 {
                message += ", and copies still running need up to \(text(promised)) of that. Try again when they finish"
            }
            return message + "."
        }
        reservations[id] = Reservation(volume: volume, bytes: bytes)
        return nil
    }

    func used(_ bytes: Int64, by id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard let left = reservations[id]?.bytes else { return }
        reservations[id]?.bytes = max(0, left - bytes)
    }

    func release(_ id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        reservations[id] = nil
    }

    private func text(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

struct CopyProgress {
    var phase: String
    var currentName: String
    var fraction: Double
    var bytesPerSecond: Double?
    var secondsLeft: Double?
}

/// Copies files and folders, then reads every copy back and compares it with
/// the original.
///
/// It never overwrites or deletes your files. Each file is written under a
/// temporary hidden name and only gets its real name once it is complete, so a
/// file with its proper name is always a whole one. The only files it removes
/// are its own unfinished temporary ones.
///
/// Use one engine per copy. Only `cancel` may be called from another thread.
final class CopyEngine: @unchecked Sendable {
    private enum Kind { case folder, file, link }

    private struct Entry {
        let source: URL
        let target: URL
        let kind: Kind
        let size: Int64
        let sharesData: Bool     // same APFS drive, so macOS can share the data
        let spaceNeeded: Int64
    }

    private struct Cancelled: Error {}

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private struct Preflight {
        var problems: [String] = []
        var onlyAlreadyThere = true
    }

    private struct Sample {
        let time: Double
        let bytes: Double
        let work: Double
    }

    private static let chunk = 4 * 1024 * 1024
    private static let itemOverhead = 16_384.0   // stands for the time a tiny file takes

    private let id = UUID()
    private let fm = FileManager.default
    private let lock = NSLock()
    private var cancelRequested = false

    // SHA-256 of each copy as read back from the drive, by its path.
    private var collectHashes = false
    private var hashes: [String: String] = [:]

    // Mfinder addition: names to copy items under, by the original's path.
    private var newNames: [String: String] = [:]
    private func copyName(_ source: URL) -> String { newNames[source.path] ?? source.lastPathComponent }
    // Names to use in checksum files, for items that will be renamed afterwards.
    private var checksumNames: [String: String] = [:]

    private let bufferA = UnsafeMutableRawPointer.allocate(byteCount: CopyEngine.chunk, alignment: 16_384)
    private let bufferB = UnsafeMutableRawPointer.allocate(byteCount: CopyEngine.chunk, alignment: 16_384)

    // Progress. "Work" is bytes plus the overhead for each item, counted once
    // for copying and once for checking. "Paced" work is the part that took
    // real time, which is what the time remaining is based on.
    private var notify: ((CopyProgress) -> Void)?
    private var phase = ""
    private var currentName = ""
    private var workTotal = 1.0
    private var workDone = 0.0
    private var pacedDone = 0.0
    private var bytesMoved = 0.0
    private var itemLeft = 0.0
    private var samples: [Sample] = []
    private var lastSent = 0.0

    deinit {
        bufferA.deallocate()
        bufferB.deallocate()
    }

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
    ///
    /// With `resume`, items already in the destination are compared with the
    /// originals. Matching files are left alone, missing ones are copied, and
    /// one that differs is renamed and kept beside the new copy.
    ///
    /// `newNames` gives an item a different name in the destination, by its original path.
    func run(sources: [URL], destination: URL, resume: Bool, saveChecksums: Bool = false,
             newNames: [String: String] = [:], checksumNames: [String: String] = [:],
             onProgress: @escaping (CopyProgress) -> Void) -> CopyReport {
        notify = onProgress
        self.newNames = newNames
        self.checksumNames = checksumNames
        collectHashes = saveChecksums
        hashes = [:]
        defer {
            notify = nil
            SpaceLedger.shared.release(id)
        }
        var report = CopyReport()
        do {
            try copyAndCheck(sources: sources, destination: destination, resume: resume, report: &report)
        } catch is Cancelled {
            report.cancelled = true
        } catch {
            report.problems.append(error.localizedDescription)
        }
        report.finishedAt = Date()
        return report
    }

    private func copyAndCheck(sources: [URL], destination: URL, resume: Bool,
                              report: inout CopyReport) throws {
        // 1. Refuse unsafe copies before touching anything.
        let preflight = self.preflight(sources: sources, destination: destination, resume: resume)
        if !preflight.problems.isEmpty {
            report.problems = preflight.problems
            report.alreadyThere = preflight.onlyAlreadyThere
            return
        }

        // 2. List everything that has to be copied.
        setPhase("Counting files")
        let volume = try? freshURL(destination).resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        let ignoresCase = volume?.volumeSupportsCaseSensitiveNames != true
        var entries: [Entry] = []
        for source in sources {
            try scan(source, destination.appendingPathComponent(copyName(source)),
                     sharesData: canShareData(from: source, to: destination),
                     ignoresCase: ignoresCase, resume: resume,
                     skipCompanions: usesCompanions(source),
                     into: &entries, problems: &report.problems)
        }

        // 3. Stop now if it will not fit.
        let needed = entries.reduce(Int64(0)) { $0 + $1.spaceNeeded }
        if needed > 0,
           let problem = SpaceLedger.shared.reserve(needed, on: freshURL(destination), for: id) {
            report.problems.append(problem)
            return
        }
        report.started = true
        workTotal = max(1, entries.reduce(0.0) { $0 + weight($1) } * 2)

        // 4. Copy. Parents come before their contents in the list.
        setPhase("Copying")
        var toCheck: [Entry] = []
        var folders: [Entry] = []
        var changedFolders = Set<String>()
        var detailFailures: [String] = []
        var failedFolder: String?

        for entry in entries {
            try stopIfCancelled()
            beginItem(entry)
            // Never put files into a folder that could not be created.
            if let failed = failedFolder, entry.target.path.hasPrefix(failed + "/") {
                SpaceLedger.shared.used(entry.spaceNeeded, by: id)
                endItem(paced: false)
                workDone += weight(entry)
                continue
            }
            do {
                let alreadyDone = try autoreleasepool { () -> Bool in
                    switch entry.kind {
                    case .folder:
                        if try makeFolder(entry, resume: resume) {
                            changedFolders.insert(entry.target.path)
                        }
                        return false
                    case .link, .file:
                        return try copyItem(entry, resume: resume,
                                            report: &report, detailFailures: &detailFailures)
                    }
                }
                if entry.kind == .folder {
                    folders.append(entry)
                    toCheck.append(entry)
                } else if alreadyDone {
                    report.filesAlreadyThere += 1
                    workDone += weight(entry)      // it has just been checked
                } else {
                    changedFolders.insert(entry.target.deletingLastPathComponent().path)
                    toCheck.append(entry)
                    report.filesCopied += 1
                    report.bytesCopied += entry.size
                }
            } catch is Cancelled {
                throw Cancelled()
            } catch {
                if entry.kind == .folder {
                    failedFolder = entry.target.path
                    report.problems.append("Could not create the folder for \(entry.source.path), so nothing inside it was copied: \(error.localizedDescription)")
                } else {
                    report.problems.append("Could not copy \(entry.source.path): \(error.localizedDescription)")
                }
                if let reason = reasonToStop(after: error, sources: sources, destination: destination) {
                    report.problems.append("Stopped: \(reason) The files already copied were not checked.")
                    return
                }
            }
            SpaceLedger.shared.used(entry.spaceNeeded, by: id)
            let shared = entry.kind == .file && entry.sharesData
            endItem(paced: !shared)
        }

        // 5. Folder dates, tags and permissions go on last, deepest first,
        //    because adding files to a folder changes its date.
        for entry in folders.reversed() {
            if !copyFolderDetails(entry, everything: changedFolders.contains(entry.target.path)) {
                detailFailures.append(entry.source.path)
            }
        }
        if let first = detailFailures.first {
            report.notes.append("The contents were copied, but some details (such as tags or permissions) could not be kept for \(detailFailures.count) item(s), including \(first)")
        }

        // 6. Make the drive finish writing, so the check reads what it stored.
        setPhase("Finishing writing")
        _ = sync_volume_np(destination.path, Int32(SYNC_VOLUME_FULLSYNC) | Int32(SYNC_VOLUME_WAIT))

        // 7. Read both sides back and compare.
        setPhase("Checking")
        for entry in toCheck {
            try stopIfCancelled()
            beginItem(entry)
            do {
                if try !autoreleasepool(invoking: { try matches(entry) }) {
                    report.problems.append("Copy does not match the original: \(entry.source.path)")
                }
            } catch is Cancelled {
                throw Cancelled()
            } catch {
                report.problems.append("Could not check \(entry.source.path): \(error.localizedDescription)")
                if let reason = reasonToStop(after: error, sources: sources, destination: destination) {
                    report.problems.append("Stopped: \(reason) The remaining files were not checked.")
                    return
                }
            }
            endItem(paced: true)
        }

        // 8. Count both sides again from scratch, as a separate overall check.
        setPhase("Comparing totals")
        try compareTotals(sources: sources, destination: destination, report: &report)

        // 9. With the option on, save each file's checksum beside the copy.
        if collectHashes {
            writeChecksums(sources: sources, destination: destination, entries: entries, report: &report)
        }
    }

    private func writeChecksums(sources: [URL], destination: URL, entries: [Entry],
                                report: inout CopyReport) {
        setPhase("Saving checksums")
        for source in sources {
            let top = destination.appendingPathComponent(copyName(source)).path
            let listedTop = checksumNames[source.path] ?? copyName(source)
            var lines: [String] = []
            var unchecked = 0, awkward = 0
            for entry in entries where entry.kind == .file
                && (entry.target.path == top || entry.target.path.hasPrefix(top + "/")) {
                guard let hash = hashes[entry.target.path] else { unchecked += 1; continue }
                let relative = listedTop + entry.target.path.dropFirst(top.count)
                // The standard format has no simple way to write these names.
                if relative.contains("\\") || relative.contains("\n") || relative.contains("\r") {
                    awkward += 1
                    continue
                }
                lines.append("\(hash)  \(relative)")
            }
            guard !lines.isEmpty else { continue }
            do {
                let file = try ChecksumFile.save(lines.joined(separator: "\n") + "\n",
                                                 in: destination, for: listedTop)
                report.checksumFiles.append(file.lastPathComponent)
                var note = "Checksums for \(lines.count.formatted()) files saved in \"\(file.lastPathComponent)\". Use Check a Copy to check them later."
                if unchecked > 0 { note += " \(unchecked) file(s) that did not pass the check were left out." }
                if awkward > 0 { note += " \(awkward) file(s) with a backslash or line break in the name were left out." }
                report.notes.append(note)
            } catch {
                report.problems.append("Could not save the checksums file: \(error.localizedDescription)")
            }
        }
    }

    private func compareTotals(sources: [URL], destination: URL, report: inout CopyReport) throws {
        var original = Tally(), copy = Tally()
        let copyUsesCompanions = usesCompanions(destination)
        for source in sources {
            let skip = copyUsesCompanions || usesCompanions(source)
            try count(source.path, skipCompanions: skip, into: &original)
            try count(destination.appendingPathComponent(copyName(source)).path,
                      skipCompanions: skip, into: &copy)
        }
        report.original = original
        report.copy = copy
        if original == copy { return }

        if copy.files < original.files || copy.folders < original.folders {
            report.problems.append("The copy has fewer files or folders than the original.")
        } else if copy.files == original.files && copy.folders == original.folders {
            report.problems.append("The copy and the original have the same number of items, but different total sizes.")
        } else {
            report.notes.append("The copy has more in it than the original: items that were already there, or older copies that were kept.")
        }
    }

    private func count(_ path: String, skipCompanions: Bool, into tally: inout Tally) throws {
        try stopIfCancelled()
        guard let details = info(path) else { return }
        guard details.st_mode & S_IFMT == S_IFDIR else {
            tally.files += 1
            if details.st_mode & S_IFMT == S_IFREG { tally.bytes += Int64(details.st_size) }
            return
        }
        tally.folders += 1
        for name in try names(in: path, skipCompanions: skipCompanions) {
            try autoreleasepool {
                try count(path + "/" + name, skipCompanions: skipCompanions, into: &tally)
            }
        }
    }

    /// FAT and exFAT drives can't store tags and similar details with a file,
    /// so macOS keeps them in a second, hidden file called "._" plus the name.
    private func usesCompanions(_ url: URL) -> Bool {
        var volume = statfs()
        guard statfs(url.path, &volume) == 0 else { return false }
        let type = withUnsafeBytes(of: &volume.f_fstypename) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        return ["exfat", "msdos", "nfs"].contains(type)
    }

    /// The details in companion files are copied along with the files they
    /// belong to, so the companions themselves are left out.
    private func names(in path: String, skipCompanions: Bool) throws -> [String] {
        let all = try fm.contentsOfDirectory(atPath: path).sorted()
        guard skipCompanions else { return all }
        let present = Set(all)
        return all.filter { !($0.hasPrefix("._") && present.contains(String($0.dropFirst(2)))) }
    }

    // MARK: - Before copying

    private func preflight(sources: [URL], destination: URL, resume: Bool) -> Preflight {
        var result = Preflight()
        func refuse(_ message: String) {
            result.problems.append(message)
            result.onlyAlreadyThere = false
        }

        guard isFolder(destination) else {
            refuse("The destination folder is not available. Is the drive still connected?")
            return result
        }
        var names = Set<String>()
        let destinationPath = destination.resolvingSymlinksInPath().path

        for source in sources {
            let name = copyName(source)
            let sourcePath = source.resolvingSymlinksInPath().path
            let target = destination.appendingPathComponent(name)

            guard let original = info(source.path) else {
                refuse("\"\(name)\" is no longer available.")
                continue
            }
            if !names.insert(comparable(name)).inserted {
                refuse("Two of the chosen items are both called \"\(name)\". Copy them separately.")
            }
            if destinationPath == sourcePath || destinationPath.hasPrefix(sourcePath + "/") {
                refuse("\"\(name)\" cannot be copied into itself.")
            }
            if let existing = info(target.path) {
                if existing.st_dev == original.st_dev && existing.st_ino == original.st_ino {
                    refuse("\"\(name)\" is already in that folder. Choose a different one.")
                } else if !resume {
                    result.problems.append("\"\(name)\" already exists in the destination. Nothing was copied.")
                }
            }
        }
        return result
    }

    private func scan(_ source: URL, _ target: URL, sharesData: Bool, ignoresCase: Bool, resume: Bool,
                      skipCompanions: Bool, into entries: inout [Entry], problems: inout [String]) throws {
        try stopIfCancelled()
        guard let details = info(source.path) else {
            problems.append("Could not read \(source.path): \(lastError().localizedDescription)")
            return
        }
        switch details.st_mode & S_IFMT {
        case S_IFDIR:
            entries.append(Entry(source: source, target: target, kind: .folder, size: 0,
                                 sharesData: false, spaceNeeded: 0))
            let names: [String]
            do {
                names = try self.names(in: source.path, skipCompanions: skipCompanions)
            } catch {
                problems.append("Could not read \(source.path): \(error.localizedDescription)")
                return
            }
            var seen = Set<String>()
            for name in names {
                let child = source.appendingPathComponent(name)
                if ignoresCase && !seen.insert(comparable(name)).inserted {
                    problems.append("Skipped, because the destination cannot tell its name apart from another item's: \(child.path)")
                    continue
                }
                try autoreleasepool {   // keeps memory down in huge folders
                    try scan(child, target.appendingPathComponent(name), sharesData: sharesData,
                             ignoresCase: ignoresCase, resume: resume, skipCompanions: skipCompanions,
                             into: &entries, problems: &problems)
                }
            }
        case S_IFLNK:
            entries.append(Entry(source: source, target: target, kind: .link, size: 0,
                                 sharesData: false, spaceNeeded: 0))
        case S_IFREG:
            let size = Int64(details.st_size)
            // Drives store files in whole blocks, usually 4 KB each.
            var needed = (size + 4095) / 4096 * 4096
            if sharesData { needed = 0 }
            if resume, let existing = info(target.path), Int64(existing.st_size) == size { needed = 0 }
            entries.append(Entry(source: source, target: target, kind: .file, size: size,
                                 sharesData: sharesData, spaceNeeded: needed))
        default:
            problems.append("Skipped, not an ordinary file: \(source.path)")
        }
    }

    /// On an APFS drive, a copy to the same drive shares the original's data
    /// until one of them changes, so it needs almost no extra space.
    private func canShareData(from source: URL, to destination: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.volumeIdentifierKey, .volumeSupportsFileCloningKey]
        guard let a = try? freshURL(source).resourceValues(forKeys: keys),
              let b = try? freshURL(destination).resourceValues(forKeys: keys),
              let from = a.volumeIdentifier, let to = b.volumeIdentifier
        else { return false }
        return from.isEqual(to) && b.volumeSupportsFileCloning == true
    }

    // MARK: - Copying

    /// Returns true if it created the folder, false if it was already there.
    private func makeFolder(_ entry: Entry, resume: Bool) throws -> Bool {
        if resume, let existing = info(entry.target.path) {
            guard existing.st_mode & S_IFMT == S_IFDIR else {
                throw Failure(message: "something that is not a folder already has that name.")
            }
            return false
        }
        try fm.createDirectory(at: entry.target, withIntermediateDirectories: false)
        return true
    }

    /// Returns true if a matching copy was already there.
    private func copyItem(_ entry: Entry, resume: Bool, report: inout CopyReport,
                          detailFailures: inout [String]) throws -> Bool {
        var replacing = false
        if resume, let existing = info(entry.target.path) {
            let type = existing.st_mode & S_IFMT
            if type == S_IFDIR {
                throw Failure(message: "a folder already has that name in the destination.")
            }
            if type == (entry.kind == .link ? S_IFLNK : S_IFREG), try matches(entry) {
                return true
            }
            replacing = true
        }

        let folder = entry.target.deletingLastPathComponent()
        let partial = folder.appendingPathComponent(partialName(for: entry.target.lastPathComponent)).path
        try removePartial(partial)     // left by a copy that was cut off
        do {
            var detailsKept = true
            if entry.kind == .link {
                try fm.copyItem(atPath: entry.source.path, toPath: partial)
            } else if !(entry.sharesData && shareData(entry, partial)) {
                detailsKept = try copyContents(entry, to: partial)
            }

            // A locked file can't be renamed, so lock it again afterwards.
            let flags = entry.kind == .file ? unlock(partial) : nil
            if entry.kind == .file { copyCreationDate(from: entry.source, to: partial) }

            if replacing {
                let kept = try setAside(entry.target)
                do {
                    try giveRealName(partial, entry.target.path)
                } catch {
                    _ = rename(kept.path, entry.target.path)
                    throw error
                }
                report.notes.append("\(entry.target.path) was different from the original. It was replaced, and the older one was kept as \"\(kept.lastPathComponent)\"")
            } else {
                try giveRealName(partial, entry.target.path)
            }
            if let flags = flags { _ = chflags(entry.target.path, flags) }
            if !detailsKept { detailFailures.append(entry.source.path) }
        } catch {
            try? removePartial(partial)
            throw error
        }
        return false
    }

    private func shareData(_ entry: Entry, _ partial: String) -> Bool {
        copyfile(entry.source.path, partial, nil, copyfile_flags_t(COPYFILE_CLONE_FORCE)) == 0
    }

    /// Returns false if the data was copied but not all of the file's details.
    private func copyContents(_ entry: Entry, to partial: String) throws -> Bool {
        let input = open(entry.source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { throw lastError() }
        defer { close(input) }
        let output = open(partial, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw lastError() }
        var isOpen = true
        defer { if isOpen { close(output) } }
        _ = fcntl(input, F_NOCACHE, 1)
        _ = fcntl(output, F_NOCACHE, 1)

        while true {
            try stopIfCancelled()
            let count = try fill(bufferA, from: input)
            if count == 0 { break }
            var written = 0
            while written < count {
                let result = write(output, bufferA + written, count - written)
                if result < 0 {
                    if errno == EINTR { continue }
                    throw lastError()
                }
                if result == 0 { throw POSIXError(.EIO) }
                written += result
            }
            advance(count)
        }
        let detailsKept = fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0
        // Network drives can report a failed write only when the file is closed.
        isOpen = false
        if close(output) != 0 { throw lastError() }
        return detailsKept
    }

    private func giveRealName(_ partial: String, _ target: String) throws {
        if renamex_np(partial, target, UInt32(RENAME_EXCL)) == 0 { return }
        guard errno == ENOTSUP || errno == EINVAL || errno == ENOSYS else { throw lastError() }
        // Some drives can't check and rename in one step.
        if info(target) != nil { throw POSIXError(.EEXIST) }
        if rename(partial, target) != 0 { throw lastError() }
    }

    /// Renames an item that differs from the original, so nothing is lost.
    private func setAside(_ url: URL) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let ending = url.pathExtension.isEmpty ? "" : "." + url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        let folder = url.deletingLastPathComponent()
        var number = 1
        while true {
            let extra = number == 1 ? "" : " \(number)"
            let name = "\(base) (older copy \(formatter.string(from: Date()))\(extra))\(ending)"
            let kept = folder.appendingPathComponent(name)
            if info(kept.path) == nil {
                try giveRealName(url.path, kept.path)
                return kept
            }
            number += 1
        }
    }

    /// The same every time for a given file, so a later run can tidy up.
    private func partialName(for name: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in name.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        return ".copydone-\(String(hash, radix: 16)).partial"
    }

    private func removePartial(_ path: String) throws {
        guard info(path) != nil else { return }
        _ = unlock(path)
        if unlink(path) != 0 { throw lastError() }
    }

    /// Returns the original flags if the item was locked.
    private func unlock(_ path: String) -> UInt32? {
        guard let details = info(path), details.st_mode & S_IFMT != S_IFLNK else { return nil }
        let locks = UInt32(UF_IMMUTABLE) | UInt32(UF_APPEND)
        guard details.st_flags & locks != 0 else { return nil }
        _ = chflags(path, details.st_flags & ~locks)
        return details.st_flags
    }

    private func copyCreationDate(from source: URL, to path: String) {
        guard let date = (try? fm.attributesOfItem(atPath: source.path))?[.creationDate] else { return }
        try? fm.setAttributes([.creationDate: date], ofItemAtPath: path)
    }

    private func copyFolderDetails(_ entry: Entry, everything: Bool) -> Bool {
        let what = everything ? COPYFILE_METADATA : COPYFILE_STAT
        let kept = copyfile(entry.source.path, entry.target.path, nil, copyfile_flags_t(what)) == 0
        let flags = unlock(entry.target.path)
        copyCreationDate(from: entry.source, to: entry.target.path)
        if let flags = flags { _ = chflags(entry.target.path, flags) }
        return kept
    }

    // MARK: - Checking

    private func matches(_ entry: Entry) throws -> Bool {
        switch entry.kind {
        case .folder:
            return isFolder(entry.target)
        case .link:
            return try fm.destinationOfSymbolicLink(atPath: entry.source.path)
                == fm.destinationOfSymbolicLink(atPath: entry.target.path)
        case .file:
            return try sameContents(entry.source.path, entry.target.path)
        }
    }

    private func sameContents(_ original: String, _ copy: String) throws -> Bool {
        let first = open(original, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard first >= 0 else { throw lastError() }
        defer { close(first) }
        let second = open(copy, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard second >= 0 else { throw lastError() }
        defer { close(second) }

        var a = stat(), b = stat()
        guard fstat(first, &a) == 0, fstat(second, &b) == 0 else { throw lastError() }
        if a.st_size != b.st_size { return false }
        var hasher: SHA256? = collectHashes ? SHA256() : nil

        // Ask macOS to read the copy from the drive, not from its own memory.
        _ = fcntl(first, F_NOCACHE, 1)
        _ = fcntl(second, F_NOCACHE, 1)
        forgetCached(second, size: Int(b.st_size))

        while true {
            try stopIfCancelled()
            let countA = try fill(bufferA, from: first)
            let countB = try fill(bufferB, from: second)
            if countA != countB || memcmp(bufferA, bufferB, countA) != 0 { return false }
            if countA == 0 {
                if let hasher = hasher { hashes[copy] = hasher.finalize().hex }
                return true
            }
            hasher?.update(bufferPointer: UnsafeRawBufferPointer(start: bufferB, count: countB))
            advance(countA)
        }
    }

    private func forgetCached(_ file: Int32, size: Int) {
        guard size > 0, let map = mmap(nil, size, PROT_READ, MAP_SHARED, file, 0), map != MAP_FAILED
        else { return }
        _ = msync(map, size, MS_INVALIDATE)
        _ = munmap(map, size)
    }

    // MARK: - Progress

    private func weight(_ entry: Entry) -> Double { Double(entry.size) + CopyEngine.itemOverhead }

    private func setPhase(_ name: String) {
        phase = name
        currentName = ""
        samples = []
        send()
    }

    private func beginItem(_ entry: Entry) {
        currentName = entry.source.lastPathComponent
        itemLeft = weight(entry)
        // Always show a large file, since it will be on screen for a while.
        if entry.size > 10_000_000 || now() - lastSent > 0.1 { send() }
    }

    private func advance(_ bytes: Int) {
        let step = min(Double(bytes), itemLeft)
        itemLeft -= step
        workDone += step
        pacedDone += step
        bytesMoved += Double(bytes)
        if now() - lastSent > 0.1 { send() }
    }

    private func endItem(paced: Bool) {
        workDone += itemLeft
        if paced { pacedDone += itemLeft }
        itemLeft = 0
    }

    private func now() -> Double { ProcessInfo.processInfo.systemUptime }

    private func send() {
        let time = now()
        lastSent = time
        samples.append(Sample(time: time, bytes: bytesMoved, work: pacedDone))
        samples.removeAll { time - $0.time > 10 }

        var progress = CopyProgress(phase: phase, currentName: currentName,
                                    fraction: workDone / workTotal)
        if let first = samples.first {
            let seconds = time - first.time
            if seconds >= 1, bytesMoved > first.bytes {
                progress.bytesPerSecond = (bytesMoved - first.bytes) / seconds
            }
            if seconds >= 3, pacedDone > first.work {
                progress.secondsLeft = max(0, workTotal - workDone) / ((pacedDone - first.work) / seconds)
            }
        }
        notify?(progress)
    }

    // MARK: - Helpers

    private func stopIfCancelled() throws {
        if isCancelled { throw Cancelled() }
    }

    /// Reads until the buffer is full or the file ends.
    private func fill(_ buffer: UnsafeMutableRawPointer, from file: Int32) throws -> Int {
        var total = 0
        while total < CopyEngine.chunk {
            let count = read(file, buffer + total, CopyEngine.chunk - total)
            if count < 0 {
                if errno == EINTR { continue }
                throw lastError()
            }
            if count == 0 { break }
            total += count
        }
        return total
    }

    /// One clear message instead of an error for every remaining file.
    private func reasonToStop(after error: Error, sources: [URL], destination: URL) -> String? {
        if !isFolder(destination) { return "the destination is no longer available." }
        if sources.contains(where: { info($0.path) == nil }) { return "an original is no longer available." }
        if (error as? CocoaError)?.code == .fileWriteOutOfSpace { return "the destination is full." }
        if let code = (error as? POSIXError)?.code, code == .ENOSPC || code == .EDQUOT {
            return "the destination is full."
        }
        return nil
    }

    private func lastError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    /// Describes the item itself, without following a symbolic link.
    private func info(_ path: String) -> stat? {
        var details = stat()
        return lstat(path, &details) == 0 ? details : nil
    }

    private func isFolder(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// Names that most Mac drives treat as the same come out equal.
    private func comparable(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// URLs remember old answers, so ask through a new one.
    private func freshURL(_ url: URL) -> URL { URL(fileURLWithPath: url.path) }
}
