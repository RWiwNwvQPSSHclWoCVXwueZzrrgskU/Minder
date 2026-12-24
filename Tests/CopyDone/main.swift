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

/// How Copy Done 1.3.4 and earlier named the temporary file for each file.
func oldPartialName(_ name: String) -> String {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in name.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
    return ".copydone-\(String(hash, radix: 16)).partial"
}

let args = CommandLine.arguments
// The tests start this program again in this mode, to be killed mid-copy.
if args.count == 5 && args[1] == "--crash" {
    let engine = CopyEngine(runID: UUID(uuidString: args[4])!)
    // Copying within one APFS drive shares the data, so there is no writing to interrupt.
    let shares = args[3].contains("/same/")
    var current = ""
    engine.afterWriting = { if current == "big.bin" { kill(getpid(), SIGKILL) } }    // after its first 4 MB
    _ = engine.run(sources: [URL(fileURLWithPath: args[2])],
                   destination: URL(fileURLWithPath: args[3]), resume: false) { step in
        current = step.phase == "Copying" ? step.currentName : ""
        if shares && current == "big.bin" { kill(getpid(), SIGKILL) }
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
let olderList = Data(#"[{"number":3,"sources":["/a"],"destination":"/b","hadStarted":true,"startedAt":0}]"#.utf8)
try olderList.write(to: store.file)
check(store.load().first?.number == 3, "a copy remembered by an older version is still read")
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
    let crashedRun = UUID()
    child.arguments = ["--crash", source.path, crash.path, crashedRun.uuidString]
    try child.run()
    child.waitUntilExit()
    check(child.terminationReason == .uncaughtSignal, "a copy is killed partway through")
    let rescued = crash.appendingPathComponent("Original")
    let leftover = rescued.appendingPathComponent(".copydone-\(crashedRun.uuidString).partial")
    // A file that looks like a temporary one, but isn't from the run being continued.
    let lookalike = rescued.appendingPathComponent(".copydone-\(UUID().uuidString).partial")
    if destination.lastPathComponent != "same" {
        let size = (try? fm.attributesOfItem(atPath: leftover.path))?[.size] as? Int ?? 0
        check(size > 0 && size < 30_000_001, "a big file is left partly written", "\(size) bytes")
        check(!fm.fileExists(atPath: rescued.appendingPathComponent("big.bin").path),
              "a partly written file doesn't have its real name")
    }
    try Data("mine".utf8).write(to: lookalike)
    r = CopyEngine(earlierRuns: [crashedRun]).run(sources: [source], destination: crash, resume: true) { _ in }
    check((try? String(contentsOf: lookalike, encoding: .utf8)) == "mine",
          "a file that only looks like a temporary one is never deleted")
    try? fm.removeItem(at: lookalike)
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

    do {
    // Minder: copying under another name
    let renamed = destination.appendingPathComponent("Original 2")
    r = CopyEngine().run(sources: [source], destination: destination, resume: false,
                         newNames: [source.path: "Original 2"]) { _ in }
    check(r.succeeded && same(source, renamed) && r.original == r.copy, "copying under another name works", describe(r))
    r = CopyEngine().run(sources: [source], destination: destination, resume: false,
                         newNames: [source.path: "Original 2"]) { _ in }
    check(!r.started && r.alreadyThere, "the other name is protected too", describe(r))

    // Minder: one copy reaching into several folders, as a sync does
    let tree = destination.appendingPathComponent("Tree")
    try fm.createDirectory(at: tree.appendingPathComponent("a/b"), withIntermediateDirectories: true)
    let note = source.appendingPathComponent("note.txt"), deep = source.appendingPathComponent("Folder é")
    r = CopyEngine().run(sources: [note, deep], destination: tree, resume: false, saveChecksums: true,
                         newNames: [note.path: "a/b/note 2.txt", deep.path: "a/Folder é"]) { _ in }
    check(r.succeeded && same(note, tree.appendingPathComponent("a/b/note 2.txt")) && same(deep, tree.appendingPathComponent("a/Folder é")),
          "a sync reaches into folders below", describe(r))

    let nestedList = tree.appendingPathComponent("note 2.txt checksums.sha256")
    let nestedCheck = ChecksumChecker().run(checksums: nestedList) { _ in }
    check(nestedCheck.succeeded && nestedCheck.filesOK == 1, "nested sync checksums resolve from the job root")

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

    }
    // The old fixed temporary name for note.txt, used by a file of your own.
    let sameName = destination.appendingPathComponent("Same name")
    try fm.createDirectory(at: sameName.appendingPathComponent("Original"), withIntermediateDirectories: true)
    let mine = sameName.appendingPathComponent("Original/\(oldPartialName("note.txt"))")
    try Data("mine".utf8).write(to: mine)
    r = CopyEngine().run(sources: [source.appendingPathComponent("note.txt")],
                         destination: sameName.appendingPathComponent("Original"), resume: false) { _ in }
    check(r.succeeded && (try? String(contentsOf: mine, encoding: .utf8)) == "mine",
          "your file with an old temporary name is left alone", describe(r))

    for oneStep in [true, false] {
        let how = oneStep ? "in one step" : "in two steps"
        let from = sameName.appendingPathComponent("from"), to = sameName.appendingPathComponent("to")
        try Data("new".utf8).write(to: from)
        try Data("old".utf8).write(to: to)
        var refused = false
        do { try moveWithoutReplacing(from.path, to.path, oneStep: oneStep) } catch { refused = true }
        check(refused && (try? String(contentsOf: to, encoding: .utf8)) == "old"
                && (try? String(contentsOf: from, encoding: .utf8)) == "new",
              "renaming \(how) never replaces a file")
        try fm.removeItem(at: to)
        try moveWithoutReplacing(from.path, to.path, oneStep: oneStep)
        check((try? String(contentsOf: to, encoding: .utf8)) == "new" && !fm.fileExists(atPath: from.path),
              "renaming \(how) works when the name is free")
        refused = false
        do { try moveWithoutReplacing(from.path, from.path + "2", oneStep: oneStep) } catch { refused = true }
        check(refused && !fm.fileExists(atPath: from.path + "2"), "a rename \(how) that fails leaves nothing behind")
        try fm.removeItem(at: to)
    }

    // Names starting with "._": your own files are copied, and only macOS's are left out.
    let dots = destination.appendingPathComponent("Dots")
    try fm.createDirectory(at: dots, withIntermediateDirectories: false)
    try Data("song".utf8).write(to: dots.appendingPathComponent("song.txt"))
    try Data("a real file".utf8).write(to: dots.appendingPathComponent("._song.txt"))
    try Data("other".utf8).write(to: dots.appendingPathComponent("other.txt"))
    let made = Data([0, 5, 0x16, 7, 0, 2, 0, 0] + [UInt8](repeating: 0, count: 18))
    try made.write(to: dots.appendingPathComponent("._other.txt"))
    let dotsCopy = scratch.appendingPathComponent("Dots from \(destination.lastPathComponent)")
    try fm.createDirectory(at: dotsCopy, withIntermediateDirectories: false)
    r = run(dots, dotsCopy)
    check((try? String(contentsOf: dotsCopy.appendingPathComponent("Dots/._song.txt"), encoding: .utf8)) == "a real file"
            && r.filesCopied == (isExFAT ? 3 : 4) && r.original == r.copy,
          "a real file called ._ and a name is copied", "copied \(r.filesCopied), " + describe(r))

    // The same, going onto this drive. exFAT makes its own companion files.
    let tagged = scratch.appendingPathComponent("Tagged for \(destination.lastPathComponent)")
    try fm.createDirectory(at: tagged, withIntermediateDirectories: false)
    try Data("other".utf8).write(to: tagged.appendingPathComponent("other.txt"))
    try made.write(to: tagged.appendingPathComponent("._other.txt"))
    try Data("alone".utf8).write(to: tagged.appendingPathComponent("._alone.txt"))
    r = run(tagged, destination)
    check(r.succeeded && r.filesCopied == (isExFAT ? 2 : 3) && r.original == r.copy
            && r.notes.contains { $0.contains("left out") } == isExFAT,
          "macOS's own ._ files are copied, or it says they were left out", "copied \(r.filesCopied), " + describe(r))

    // Another drive with the same name
    let twin = destination.appendingPathComponent("Twin")
    try fm.createDirectory(at: twin, withIntermediateDirectories: false)
    let note = source.appendingPathComponent("note.txt")
    if CopyEngine.volumeID(of: twin) != nil {
        for wrong in [twin, note] {
            r = CopyEngine(volumes: [wrong.path: "another drive"])
                .run(sources: [note], destination: twin, resume: true) { _ in }
            check(!r.started && !r.alreadyThere && r.problems.count == 1 && r.problems[0].contains("different drive")
                    && names(twin).isEmpty, "a different drive with the same name is refused", describe(r))
        }
    } else {
        print("  note  this drive has no ID of its own")
    }
    r = CopyEngine(volumes: CopyEngine.volumeIDs(of: [note, twin])).run(sources: [note], destination: twin, resume: true) { _ in }
    check(r.succeeded && r.filesCopied == 1 && r.warnings.isEmpty, "the same drive is recognised", describe(r))

    // Checksum lists
    var text = try String(contentsOf: list, encoding: .utf8)
    let damaged = sums.appendingPathComponent("damaged.sha256")
    let stopped = ChecksumChecker()
    stopped.cancel()
    later = stopped.run(checksums: list) { _ in }
    check(later.cancelled && later.filesOK == 0, "a check can be cancelled before it has begun", "\(later)")
    text = text.split(separator: "\n").filter { $0.hasSuffix("/empty") || $0.hasSuffix("/big.bin") }.joined(separator: "\n")
    try Data(text.utf8).write(to: damaged)
    later = ChecksumChecker().run(checksums: damaged) { _ in }
    check(later.succeeded && later.filesOK == 2, "a shorter list still passes", "\(later)")
    try Data((text + "\n12zz  Original/note.txt\n").utf8).write(to: damaged)
    later = ChecksumChecker().run(checksums: damaged) { _ in }
    check(!later.succeeded && later.filesOK == 2 && later.skippedLines == 1,
          "a list with a damaged line doesn't pass", "\(later)")
    try Data(("\u{FEFF}" + text.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n\r\n").utf8).write(to: damaged)
    later = ChecksumChecker().run(checksums: damaged) { _ in }
    check(later.succeeded && later.filesOK == 2, "a list with Windows line endings is read", "\(later)")
    let odd = destination.appendingPathComponent("Odd")
    try fm.createDirectory(at: odd, withIntermediateDirectories: false)
    let oddSource = scratch.appendingPathComponent("Odd names for \(destination.lastPathComponent)")
    try fm.createDirectory(at: oddSource, withIntermediateDirectories: false)
    try Data("1".utf8).write(to: oddSource.appendingPathComponent("line\u{2028}separator.txt"))
    r = CopyEngine().run(sources: [oddSource],
                         destination: odd, resume: false, saveChecksums: true) { _ in }
    var oddOK = 0
    for name in r.checksumFiles {
        let result = ChecksumChecker().run(checksums: odd.appendingPathComponent(name)) { _ in }
        oddOK += result.succeeded ? result.filesOK : -100
    }
    check(oddOK == 1, "names with unusual characters can be checked later", "\(oddOK) " + describe(r))
    if !isExFAT {       // exFAT has no backslashes in names
        let awkward = scratch.appendingPathComponent("Awkward for \(destination.lastPathComponent)")
        try fm.createDirectory(at: awkward, withIntermediateDirectories: false)
        try Data("1".utf8).write(to: awkward.appendingPathComponent("back\\slash.txt"))
        r = CopyEngine().run(sources: [awkward], destination: odd, resume: false, saveChecksums: true) { _ in }
        check(r.succeeded && r.checksumFiles.isEmpty && r.notes.contains { $0.contains("No checksums were saved") },
              "it says so when no checksums could be saved", describe(r))
    }
    let late = destination.appendingPathComponent("Late")
    try fm.createDirectory(at: late, withIntermediateDirectories: false)
    let engine = CopyEngine()
    r = engine.run(sources: [source.appendingPathComponent("note.txt")], destination: late, resume: false,
                   saveChecksums: true) { if $0.phase == "Saving checksums" { engine.cancel() } }
    check(r.cancelled && r.checksumFiles.isEmpty, "cancelling works while checksums are being saved", describe(r))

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

        // Already there and the same size, but different, with no room for a second one.
        let full = destination.appendingPathComponent("Full")
        try fm.createDirectory(at: full, withIntermediateDirectories: false)
        let free = (try? fm.attributesOfFileSystem(forPath: full.path))?[.systemFreeSize] as? Int ?? 0
        let size = free / 10 * 6
        let wide = scratch.appendingPathComponent("wide.bin"), there = full.appendingPathComponent("wide.bin")
        try Data(repeating: 1, count: size).write(to: wide)
        try Data(repeating: 2, count: size).write(to: there)
        r = run(wide, full, resume: true)
        check(r.problems.contains { $0.contains("Not enough free space") } && r.filesCopied == 0
                && names(full).filter { !$0.hasPrefix("._") } == ["wide.bin"]
                && (try? Data(contentsOf: there))?.first == 2,
              "a different file of the same size is left alone if there's no room for both", describe(r))
        try Data(repeating: 1, count: size).write(to: there)
        r = run(wide, full, resume: true)
        check(r.succeeded && r.filesAlreadyThere == 1, "a matching one needs no extra room", describe(r))
        try fm.removeItem(at: wide)
    }
}

print(failures == 0 ? "\nAll tests passed." : "\n\(failures) test(s) FAILED.")
exit(failures == 0 ? 0 : 1)
