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
    var warnings: [String] = []   // every file matched, but there is something you should do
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
        let promised = reservations
            .filter { $0.key != id && $0.value.volume.isEqual(volume) }
            .reduce(Int64(0)) { $0 + $1.value.bytes }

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

    /// Adds to what a running copy still needs, if there is room. Otherwise says why not.
    func reserveMore(_ bytes: Int64, on destination: URL, for id: UUID) -> String? {
        lock.lock()
        let already = reservations[id]?.bytes ?? 0
        lock.unlock()
        // Its own reservation is replaced only if the new one fits.
        return reserve(already + bytes, on: destination, for: id)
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
/// are its own unfinished temporary ones, which it knows by a name that is
/// different for every run.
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

    /// Names this run's temporary files, so a later run can tell they are Copy Done's.
    // A replacement is staged separately but its checksum must refer to the final path.
    private var newNames: [String:String] = [:]
    private var checksumNames: [String:String] = [:]
    private func copyName(_ source: URL) -> String { newNames[source.path] ?? source.lastPathComponent }
    let runID: UUID
    /// The runs this one carries on from, whose leftovers it may remove.
    private let earlierRuns: [UUID]
    /// Which drive each item and the destination were on when this copy was first
    /// set up, by path. Two drives can have the same name, and so the same path.
    private let volumes: [String: String]
    private var tidiedFolders = Set<String>()
    private var notingCompanions = false
    private var companionsLeftOut = 0
    /// Called after each piece of a file is written. Used by the self-test.
    var afterWriting: (() -> Void)?

    private var id: UUID { runID }
    private let fm = FileManager.default
    private let lock = NSLock()
    private var cancelRequested = false

    // SHA-256 of each copy as read back from the drive, by its path.
    private var collectHashes = false
    private var hashes: [String: String] = [:]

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

    init(runID: UUID = UUID(), earlierRuns: [UUID] = [], volumes: [String: String] = [:]) {
        self.volumes = volumes
        self.runID = runID
        self.earlierRuns = earlierRuns
    }

    /// Tells drives with the same name apart. Nil if it isn't there, or doesn't say.
    static func volumeID(of url: URL) -> String? {
        // A new URL, because URLs remember old answers.
        let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.volumeUUIDStringKey])
        return values?.volumeUUIDString
    }

    static func volumeIDs(of urls: [URL]) -> [String: String] {
        var found: [String: String] = [:]
        for url in urls { found[url.path] = volumeID(of: url) }
        return found
    }

    private func isOnAnotherDrive(_ url: URL) -> Bool {
        guard let before = volumes[url.path] else { return false }
        let current = CopyEngine.volumeID(of: url)
        return before != current
    }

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
    func run(sources: [URL], destination: URL, resume: Bool, saveChecksums: Bool = false,
             newNames: [String:String] = [:], checksumNames: [String:String] = [:],
             onProgress: @escaping (CopyProgress) -> Void) -> CopyReport {
        self.newNames = newNames
        self.checksumNames = checksumNames
        notify = onProgress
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
        let copyUsesCompanions = usesCompanions(destination)
        for source in sources {
            // Two files can't both be kept as the companion of one, so on a
            // drive that needs companions, leftover ones make way for its own.
            let sourceUsesCompanions = usesCompanions(source)
            notingCompanions = copyUsesCompanions && !sourceUsesCompanions
            try scan(source, destination.appendingPathComponent(copyName(source)),
                     sharesData: canShareData(from: source, to: destination),
                     ignoresCase: ignoresCase, resume: resume,
                     skipCompanions: copyUsesCompanions || sourceUsesCompanions,
                     into: &entries, problems: &report.problems)
        }

        notingCompanions = false
        if companionsLeftOut > 0 {
            report.notes.append("\(companionsLeftOut) hidden file(s) that macOS made to hold tags and similar details, with names starting \"._\", were left out, because this drive makes its own.")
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
                        return try copyItem(entry, resume: resume, destination: destination,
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
        //    A run that was cut off may not have got this far, so carrying on
        //    from it does them all.
        let carryingOn = resume && !earlierRuns.isEmpty
        for entry in folders.reversed() {
            try stopIfCancelled()
            if !copyFolderDetails(entry, everything: carryingOn || changedFolders.contains(entry.target.path)) {
                detailFailures.append(entry.source.path)
            }
        }
        if let first = detailFailures.first {
            report.notes.append("The contents were copied, but some details (such as tags or permissions) could not be kept for \(detailFailures.count) item(s), including \(first)")
        }

        // 6. Make the drive finish writing, so the check reads what it stored.
        setPhase("Finishing writing")
        if let code = try finishWriting(to: destination) {
            let reason = POSIXError(code).localizedDescription
            if [.EIO, .ENOSPC, .EDQUOT, .ENXIO, .ENODEV, .EROFS].contains(code) {
                report.problems.append("The drive could not finish writing: \(reason)")
            } else {
                report.warnings.append("The drive could not confirm that it had finished writing (\(reason)). Eject it before you unplug it, and use Copy What's Missing if you want to check it again.")
            }
        }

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
            try writeChecksums(sources: sources, destination: destination, entries: entries, report: &report)
        }
    }

    /// Returns nil once the drive has stored everything, or what went wrong.
    /// It can take a while and can't be interrupted, so it runs to one side and
    /// Cancel doesn't have to wait for it.
    private func finishWriting(to destination: URL) throws -> POSIXErrorCode? {
        final class Outcome: @unchecked Sendable { var code: Int32 = 0 }
        let outcome = Outcome()
        let done = DispatchSemaphore(value: 0)
        let path = destination.path
        DispatchQueue.global(qos: .userInitiated).async {
            let result = sync_volume_np(path, Int32(SYNC_VOLUME_FULLSYNC) | Int32(SYNC_VOLUME_WAIT))
            if result != 0 { outcome.code = result > 0 ? result : errno }
            done.signal()
        }
        while done.wait(timeout: .now() + 0.1) == .timedOut { try stopIfCancelled() }
        return outcome.code == 0 ? nil : POSIXErrorCode(rawValue: outcome.code) ?? .EIO
    }

    private func writeChecksums(sources: [URL], destination: URL, entries: [Entry],
                                report: inout CopyReport) throws {
        setPhase("Saving checksums")
        for source in sources {
            let listedTop = checksumNames[source.path] ?? copyName(source)
            let top = destination.appendingPathComponent(copyName(source)).path
            var lines: [String] = []
            var unchecked = 0, awkward = 0
            for entry in entries where entry.kind == .file
                && (entry.target.path == top || entry.target.path.hasPrefix(top + "/")) {
                try stopIfCancelled()
                guard let hash = hashes[entry.target.path] else { unchecked += 1; continue }
                let relative = listedTop + entry.target.path.dropFirst(top.count)
                // The standard format has no simple way to write these names.
                if relative.contains("\\") || relative.contains("\n") || relative.contains("\r") {
                    awkward += 1
                    continue
                }
                lines.append("\(hash)  \(relative)")
            }
            guard !lines.isEmpty else {
                // Say so, or it would look as if they had been saved.
                if awkward > 0 {
                    report.notes.append("No checksums were saved for \"\(source.lastPathComponent)\": \(awkward) file(s) have a backslash or line break in the name.")
                }
                continue
            }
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
        let all = try everyName(in: path).sorted()
        guard skipCompanions else { return all }
        let present = Set(all)
        let kept = all.filter {
            !($0.hasPrefix("._") && present.contains(String($0.dropFirst(2))) && isCompanion(path + "/" + $0))
        }
        if notingCompanions { companionsLeftOut += all.count - kept.count }
        return kept
    }

    /// Reads the folder directly. FileManager leaves out names starting with
    /// "._" on every kind of drive, without saying so.
    private func everyName(in path: String) throws -> [String] {
        guard let folder = opendir(path) else { throw lastError() }
        defer { closedir(folder) }
        let start = MemoryLayout<dirent>.offset(of: \dirent.d_name)!
        var names: [String] = []
        while true {
            errno = 0
            guard let item = readdir(folder) else {
                if errno != 0 { throw lastError() }
                return names
            }
            let name = String(cString: (UnsafeRawPointer(item) + start).assumingMemoryBound(to: CChar.self))
            if name != "." && name != ".." { names.append(name) }
        }
    }

    /// Your own files can have names like that too. One that macOS made starts
    /// with these eight bytes; anything else is copied and counted as usual.
    private func isCompanion(_ path: String) -> Bool {
        guard let details = info(path), details.st_mode & S_IFMT == S_IFREG else { return false }
        let file = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { return false }
        defer { close(file) }
        var start = [UInt8](repeating: 0, count: 8)
        return read(file, &start, 8) == 8 && start == [0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00]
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
        if isOnAnotherDrive(destination) {
            refuse("This is a different drive or its identity could not be confirmed. Connect the other drive and try again. To copy onto this one instead, dismiss this and start a new copy.")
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
            if isOnAnotherDrive(source) {
                refuse("\"\(name)\" is on a different drive or its identity could not be confirmed. Connect the other drive and try again, or start a new copy.")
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
    private func copyItem(_ entry: Entry, resume: Bool, destination: URL, report: inout CopyReport,
                          detailFailures: inout [String]) throws -> Bool {
        let folder = entry.target.deletingLastPathComponent()
        if resume { tidy(folder) }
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

        // A file of the same size was expected to match, so no space was set
        // aside. It doesn't, and the older one is kept, so make sure of it now.
        var extra: Int64 = 0
        if replacing && entry.kind == .file && entry.spaceNeeded == 0 && !entry.sharesData && entry.size > 0 {
            extra = (entry.size + 4095) / 4096 * 4096
            if let problem = SpaceLedger.shared.reserveMore(extra, on: freshURL(destination), for: id) {
                throw Failure(message: problem)
            }
        }
        defer { if extra > 0 { SpaceLedger.shared.used(extra, by: id) } }

        let partial = folder.appendingPathComponent(partialName(for: runID)).path
        try removePartial(partial)     // only if this run could not remove it before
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
                    try moveWithoutReplacing(partial, entry.target.path)
                } catch {
                    // Put the older one back, unless something has taken its place.
                    do {
                        try moveWithoutReplacing(kept.path, entry.target.path)
                    } catch {
                        report.notes.append("The older \(entry.target.path) was kept as \"\(kept.lastPathComponent)\"")
                    }
                    throw error
                }
                report.notes.append("\(entry.target.path) was different from the original. It was replaced, and the older one was kept as \"\(kept.lastPathComponent)\"")
            } else {
                try moveWithoutReplacing(partial, entry.target.path)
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
            afterWriting?()
        }
        let detailsKept = fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0
        // Network drives can report a failed write only when the file is closed.
        isOpen = false
        if close(output) != 0 { throw lastError() }
        return detailsKept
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
                try moveWithoutReplacing(url.path, kept.path)
                return kept
            }
            number += 1
        }
    }

    /// One name for each run. It works on one file at a time, so one is enough,
    /// and nothing but that run can have made a file with this name.
    private func partialName(for run: UUID) -> String { ".copydone-\(run.uuidString).partial" }

    /// Removes what the runs before this one left in a folder when they were cut off.
    private func tidy(_ folder: URL) {
        guard !earlierRuns.isEmpty, tidiedFolders.insert(folder.path).inserted else { return }
        for run in earlierRuns {
            try? removePartial(folder.appendingPathComponent(partialName(for: run)).path)
        }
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
        samples.removeAll { time - $0.time > 60 }

        var progress = CopyProgress(phase: phase, currentName: currentName,
                                    fraction: workDone / workTotal)
        // The speed is how fast it is going now. The time left goes by the last
        // minute, so a run of small or large files doesn't make it jump about.
        if let recent = samples.first(where: { time - $0.time <= 10 }) {
            let seconds = time - recent.time
            if seconds >= 1, bytesMoved > recent.bytes {
                progress.bytesPerSecond = (bytesMoved - recent.bytes) / seconds
            }
        }
        if let first = samples.first {
            let seconds = time - first.time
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

/// Renames a file or link, but never onto something that is already there.
/// `oneStep` is false only in the self-test, to try what is done for drives
/// that can't check and rename in one step.
func moveWithoutReplacing(_ from: String, _ to: String, oneStep: Bool = true) throws {
    func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    if oneStep {
        if renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 { return }
        guard errno == ENOTSUP || errno == EINVAL || errno == ENOSYS else { throw failure() }
    }
    // Take the name first, with an empty file. That fails if anything has the
    // name already, even if it appeared this instant.
    let claim = open(to, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard claim >= 0 else { throw failure() }
    close(claim)
    var details = stat()
    guard lstat(to, &details) == 0, details.st_mode & S_IFMT == S_IFREG, details.st_size == 0 else {
        throw POSIXError(.EEXIST)      // something has used it since, so leave it alone
    }
    if rename(from, to) != 0 {
        let error = failure()
        if lstat(to, &details) == 0, details.st_mode & S_IFMT == S_IFREG, details.st_size == 0 { unlink(to) }
        throw error
    }
}
