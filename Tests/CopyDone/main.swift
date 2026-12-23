// Tests the copying code. Run it with test.sh, which passes a scratch folder,
// then the folders to copy into. It only touches those folders.
import Darwin
import Foundation

let fm = FileManager.default
var failures = 0

func check(_ ok: Bool, _ what: String, _ details: @autoclosure () -> String = "") {
    print(ok ? "  pass  \(what)" : "  FAIL  \(what) \(details())")
    if !ok { failures += 1 }
}

func describe(_ r: CopyReport) -> String { "problems: \(r.problems) notes: \(r.notes)" }

func run(_ source: URL, _ destination: URL, resume: Bool = false, cancelIn phase: String? = nil) -> CopyReport {
    let engine = CopyEngine()
    return engine.run(sources: [source], destination: destination, resume: resume) { step in
        if step.phase == phase && !step.currentName.isEmpty { engine.cancel() }
    }
}

func same(_ a: URL, _ b: URL) -> Bool {
    let diff = Process()
    diff.executableURL = URL(fileURLWithPath: "/usr/bin/diff")
    diff.arguments = ["-rq", "-x", "._*", a.path, b.path]
    try? diff.run()
    diff.waitUntilExit()
    return diff.terminationStatus == 0
}

func names(_ folder: URL) -> [String] {
    (fm.enumerator(atPath: folder.path)?.allObjects as? [String]) ?? []
}

func created(_ url: URL) -> Date? {
    (try? fm.attributesOfItem(atPath: url.path))?[.creationDate] as? Date
}

func isLocked(_ url: URL) -> Bool {
    (try? fm.attributesOfItem(atPath: url.path))?[.immutable] as? Bool == true
}

let args = CommandLine.arguments
// The tests start this program again in this mode, to be killed mid-copy.
if args.count == 4 && args[1] == "--crash" {
    _ = CopyEngine().run(sources: [URL(fileURLWithPath: args[2])],
                         destination: URL(fileURLWithPath: args[3]), resume: false) { step in
        if step.phase == "Copying" && step.currentName == "big.bin" { kill(getpid(), SIGKILL) }
    }
    exit(0)
}
guard args.count >= 3 else { print("Use test.sh to run this."); exit(2) }
let scratch = URL(fileURLWithPath: args[1])

// Something to copy, with the awkward cases in it.
let source = scratch.appendingPathComponent("Original")
let inner = source.appendingPathComponent("Folder é/Read only")
try fm.createDirectory(at: inner, withIntermediateDirectories: true)
try Data().write(to: source.appendingPathComponent("empty"))
try Data("hidden".utf8).write(to: source.appendingPathComponent(".hidden"))
try Data("text".utf8).write(to: source.appendingPathComponent("note.txt"))
try Data("inner".utf8).write(to: inner.appendingPathComponent("inner.txt"))
try fm.createSymbolicLink(atPath: source.appendingPathComponent("link").path, withDestinationPath: "note.txt")
let locked = source.appendingPathComponent("locked.txt")
try Data("locked".utf8).write(to: locked)
let old = Date(timeIntervalSince1970: 1_000_000_000)
try fm.setAttributes([.creationDate: old, .modificationDate: old], ofItemAtPath: locked.path)
try fm.setAttributes([.immutable: true], ofItemAtPath: locked.path)
var big = Data(count: 30_000_001)
for i in stride(from: 0, to: big.count, by: 1000) { big[i] = UInt8.random(in: 0...255) }
try big.write(to: source.appendingPathComponent("big.bin"))
try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: inner.path)

print("Remembering unfinished copies")
let store = UnfinishedCopies(file: scratch.appendingPathComponent("Support/unfinished.json"))
check(store.load().isEmpty, "nothing remembered at first")
let remembered = UnfinishedCopy(number: 2, sources: [source.path], destination: "/Volumes/Folder é",
                                hadStarted: true, startedAt: old)
store.save([remembered])
check(store.load() == [remembered], "an unfinished copy is remembered")
store.save([])
check(store.load().isEmpty, "a finished one is forgotten")

for path in args.dropFirst(2) {
    let destination = URL(fileURLWithPath: path)
    let copy = destination.appendingPathComponent("Original")
    let isExFAT = path.contains("exfat")
    print("\nCopying into \(destination.lastPathComponent)")

    var r = run(source, destination)
    check(r.succeeded && r.filesCopied == 7, "new copy succeeds", describe(r))
    check(same(source, copy), "copy matches the original")
    check(r.original == r.copy && r.copy?.files == 7 && r.copy?.folders == 3 && (r.copy?.bytes ?? 0) > 30_000_001,
          "totals match", "original \(String(describing: r.original)), copy \(String(describing: r.copy))")
    check(!names(copy).contains { $0.contains(".copydone-") }, "no temporary files left")
    if !isExFAT {
        check(r.notes.isEmpty, "all file details kept", describe(r))
        let lockedCopy = copy.appendingPathComponent("locked.txt")
        check(isLocked(lockedCopy), "locked file stays locked")
        check(created(lockedCopy) == old, "creation date kept")
        let mode = (try? fm.attributesOfItem(atPath: copy.appendingPathComponent("Folder é/Read only").path))?[.posixPermissions] as? Int
        check(mode == 0o555, "read-only folder stays read-only")
    }

    r = run(source, destination)
    check(!r.started && r.alreadyThere, "second copy is refused", describe(r))

    try fm.removeItem(at: copy.appendingPathComponent(".hidden"))
    try Data("TEXT".utf8).write(to: copy.appendingPathComponent("note.txt"))
    r = run(source, destination, resume: true)
    check(r.succeeded && r.filesCopied == 2 && r.filesAlreadyThere == 5,
          "carrying on copies only what's missing or different", "copied \(r.filesCopied), there \(r.filesAlreadyThere), " + describe(r))
    check(r.copy?.files == 8 && r.original?.files == 7, "totals show the extra older file",
          "original \(String(describing: r.original)), copy \(String(describing: r.copy))")
    let kept = names(copy).first { $0.hasPrefix("note (older copy") }
    check(kept.flatMap { try? String(contentsOf: copy.appendingPathComponent($0), encoding: .utf8) } == "TEXT",
          "the different file is kept beside the new one")

    let second = destination.appendingPathComponent("Second")
    try fm.createDirectory(at: second, withIntermediateDirectories: false)
    r = run(source.appendingPathComponent("big.bin"), second, cancelIn: "Copying")
    check(r.cancelled, "cancelling stops the copy", describe(r))
    if destination.lastPathComponent != "same" {
        check(names(second).isEmpty, "a cancelled file leaves nothing behind", "\(names(second))")
    }
    r = run(source.appendingPathComponent("big.bin"), second, resume: true)
    check(r.succeeded, "carrying on after cancelling finishes it", describe(r))

    let crash = destination.appendingPathComponent("Crash")
    try fm.createDirectory(at: crash, withIntermediateDirectories: false)
    let child = Process()
    child.executableURL = URL(fileURLWithPath: args[0])
    child.arguments = ["--crash", source.path, crash.path]
    try child.run()
    child.waitUntilExit()
    check(child.terminationReason == .uncaughtSignal, "a copy is killed partway through")
    r = run(source, crash, resume: true)
    let rescued = crash.appendingPathComponent("Original")
    check(r.succeeded && r.filesAlreadyThere > 0 && r.filesCopied > 0
            && r.filesAlreadyThere + r.filesCopied == 7 && same(source, rescued),
          "carrying on after a crash finishes it", describe(r))
    check(!names(rescued).contains { $0.contains(".copydone-") }, "no temporary files left after a crash")

    let sums = destination.appendingPathComponent("Sums")
    try fm.createDirectory(at: sums, withIntermediateDirectories: false)
    r = CopyEngine().run(sources: [source], destination: sums, resume: false, saveChecksums: true) { _ in }
    let list = sums.appendingPathComponent("Original checksums.sha256")
    check(r.succeeded && fm.fileExists(atPath: list.path), "checksums are saved", describe(r))
    check(r.original == r.copy, "the checksums file is left out of the totals")
    let shasum = Process()
    shasum.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
    shasum.arguments = ["-a", "256", "-c", "-s", list.lastPathComponent]
    shasum.currentDirectoryURL = sums
    try shasum.run()
    shasum.waitUntilExit()
    check(shasum.terminationStatus == 0, "shasum agrees with the saved checksums")
    var later = ChecksumChecker().run(checksums: list) { _ in }
    check(later.succeeded && later.filesOK == 6, "checking later finds every file matches", "\(later)")
    try Data("CHANGED".utf8).write(to: sums.appendingPathComponent("Original/note.txt"))
    try fm.removeItem(at: sums.appendingPathComponent("Original/.hidden"))
    later = ChecksumChecker().run(checksums: list) { _ in }
    check(later.changed == ["Original/note.txt"] && later.missing == ["Original/.hidden"] && later.filesOK == 4,
          "checking later finds changed and missing files", "\(later)")
    r = CopyEngine().run(sources: [source], destination: sums, resume: true, saveChecksums: true) { _ in }
    check(r.succeeded && fm.fileExists(atPath: sums.appendingPathComponent("Original checksums 2.sha256").path),
          "a new checksums file never replaces an old one", describe(r))
    r = run(source, sums, resume: true)
    check(r.checksumFiles.isEmpty, "no checksums are saved with the option off", describe(r))

    // Mfinder: copying under another name
    let renamed = destination.appendingPathComponent("Original 2")
    r = CopyEngine().run(sources: [source], destination: destination, resume: false,
                         newNames: [source.path: "Original 2"]) { _ in }
    check(r.succeeded && same(source, renamed) && r.original == r.copy, "copying under another name works", describe(r))
    r = CopyEngine().run(sources: [source], destination: destination, resume: false,
                         newNames: [source.path: "Original 2"]) { _ in }
    check(!r.started && r.alreadyThere, "the other name is protected too", describe(r))

    // Mfinder: one copy reaching into several folders, as a sync does
    let tree = destination.appendingPathComponent("Tree")
    try fm.createDirectory(at: tree.appendingPathComponent("a/b"), withIntermediateDirectories: true)
    let note = source.appendingPathComponent("note.txt"), deep = source.appendingPathComponent("Folder é")
    r = CopyEngine().run(sources: [note, deep], destination: tree, resume: false,
                         newNames: [note.path: "a/b/note 2.txt", deep.path: "a/Folder é"]) { _ in }
    check(r.succeeded && same(note, tree.appendingPathComponent("a/b/note 2.txt")) && same(deep, tree.appendingPathComponent("a/Folder é")),
          "a sync reaches into folders below", describe(r))

    r = CopyEngine().run(sources: [source], destination: sums, resume: false, saveChecksums: true,
                         newNames: [source.path: "Spare"], checksumNames: [source.path: "Final"]) { _ in }
    try fm.moveItem(at: sums.appendingPathComponent("Spare"), to: sums.appendingPathComponent("Final"))
    later = ChecksumChecker().run(checksums: sums.appendingPathComponent("Final checksums.sha256")) { _ in }
    check(r.succeeded && later.succeeded && later.filesOK == 6, "checksums for a replacement use its final name", describe(r) + " \(later)")

    let made = ChecksumMaker().run(names: ["Final"], in: sums) { _ in }
    check(made.saved == ["Final checksums 2.sha256"] && made.problems.isEmpty, "checksums can be saved afterwards", "\(made)")
    let texts = ["Final checksums.sha256", "Final checksums 2.sha256"].map { try? String(contentsOf: sums.appendingPathComponent($0), encoding: .utf8) }
    let sets = texts.map { Set(($0 ?? "").split(separator: "\n")) }
    check(sets[0] == sets[1] && sets[0].count == 6, "they match the ones saved while copying", "\(sets)")
    let stopped = ChecksumMaker()
    stopped.cancel()
    let none = stopped.run(names: ["Final"], in: sums) { _ in }
    check(none.cancelled && none.saved.isEmpty, "stopping saves nothing")
    check(!ChecksumMaker().run(names: ["Gone"], in: sums, onProgress: { _ in }).problems.isEmpty, "a missing copy is reported")

    r = run(source, source.appendingPathComponent("Folder é"))
    check(!r.started && !r.alreadyThere, "copying a folder into itself is refused", describe(r))

    if destination.lastPathComponent != "same" {
        let huge = scratch.appendingPathComponent("huge.bin")
        if !fm.fileExists(atPath: huge.path) {
            fm.createFile(atPath: huge.path, contents: nil)
            truncate(huge.path, 2_000_000_000)      // takes no real space on APFS
        }
        r = run(huge, destination)
        check(!r.started && !r.cancelled && !names(destination).contains("huge.bin"),
              "a copy that won't fit is refused", describe(r))
    }
}

print(failures == 0 ? "\nAll tests passed." : "\n\(failures) test(s) FAILED.")
exit(failures == 0 ? 0 : 1)
