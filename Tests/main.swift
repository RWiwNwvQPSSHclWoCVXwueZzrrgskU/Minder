import Foundation
var failures = 0, count = 0
func check(_ ok: Bool, _ what: String, _ more: @autoclosure () -> String = "") { count += 1; if !ok { failures += 1; print("FAIL:", what, more()) } }

// Lock
let suite = "holdfast-tests-\(UUID().uuidString)"
let d = UserDefaults(suiteName: suite)!
let s = SidebarStore(defaults: d, initial: ["/a", "/b", "/c"])
check(s.isLocked, "locked on first launch")
check(!s.remove("/a") && !s.move("/a", to: 3) && !s.add(["/x"], at: 0), "locked refuses changes")
check(s.favourites == ["/a", "/b", "/c"], "locked list untouched")
s.isLocked = false
check(s.move("/a", to: 3) && s.favourites == ["/b", "/c", "/a"], "move down")
check(s.move("/a", to: 0) && s.favourites == ["/a", "/b", "/c"], "move up")
check(s.add(["/x", "/a", "/x"], at: 1) && s.favourites == ["/a", "/x", "/b", "/c"], "add ignores duplicates")
check(s.remove("/b"), "remove")
check(s.setHidden("airdrop", name: "AirDrop", true) && !s.setHidden("airdrop", name: "AirDrop", true) && s.hidden == ["airdrop": "AirDrop"], "hide a location")
s.isLocked = true
check(!s.setHidden("airdrop", name: "AirDrop", false) && !s.setHidden("bin", name: "Bin", true), "locked refuses hiding and showing")
let again = SidebarStore(defaults: d, initial: [])
check(again.hidden == ["airdrop": "AirDrop"], "hidden locations persist")
check(again.isLocked && again.favourites == ["/a", "/x", "/c"], "persists")
d.removePersistentDomain(forName: suite)

// Naming
func cp(_ n: String, dir: Bool = false, _ t: Set<String> = []) -> String { Naming.copyName(for: n, isDirectory: dir) { t.contains($0) } }
check(cp("a.txt") == "a copy.txt", "copy")
check(cp("a.txt", ["a copy.txt"]) == "a copy 2.txt", "copy 2")
check(cp("a copy.txt", ["a copy.txt"]) == "a copy 2.txt", "copy of copy")
check(cp(".zshrc") == ".zshrc copy", "dotfile")
check(cp("v1.2", dir: true) == "v1.2 copy", "folder with dot")
check(Naming.numbered("a.txt", isDirectory: false) { ["a.txt", "a 2.txt"].contains($0) } == "a 3.txt", "numbered")
check(Naming.problem(with: " ") != nil && Naming.problem(with: "..") != nil && Naming.problem(with: "ok") == nil, "valid names")

// Real files
let fm = FileManager.default
let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
func mk(_ p: String) -> URL { let u = root.appendingPathComponent(p); try! fm.createDirectory(at: u, withIntermediateDirectories: true); return u }
func f(_ p: String) -> URL { let u = root.appendingPathComponent(p); try! Data(p.utf8).write(to: u); return u }
let A = mk("A"), B = mk("B"), nest = mk("N/N"), N = root.appendingPathComponent("N")
let a1 = f("A/x.txt"), b1 = f("B/x.txt")
func isDir(_ u: URL) -> Bool { var o: ObjCBool = false; return fm.fileExists(atPath: u.path, isDirectory: &o) && o.boolValue }
func plan(_ s: [URL], _ to: URL, move: Bool, _ c: ConflictChoice = .replace, safe: UnsafeMutablePointer<Bool>? = nil) throws -> [TransferStep]? {
    try Transfer.plan(s, into: to, move: move, exists: { fm.fileExists(atPath: $0.path) }, isDirectory: isDir) { _, ok in safe?.pointee = ok; return c }
}
check((try? plan([a1], B, move: true))??.first?.replaces == true, "replace")
check((try? plan([a1], B, move: true, .keepBoth))??.first?.destination.lastPathComponent == "x 2.txt", "keep both")
check((try? plan([a1], B, move: true, .skip))??.isEmpty == true, "skip")
check((try! plan([a1], B, move: true, .stop)) == nil, "stop")
check((try? plan([a1], A, move: true))??.isEmpty == true, "move to same folder does nothing")
check((try? plan([a1], A, move: false))??.first?.destination.lastPathComponent == "x copy.txt", "copy to same folder")
check((try? plan([N], nest, move: true)) == nil, "folder into itself refused")
check((try? plan([N], N, move: false)) == nil, "folder onto itself refused")
var safe = true
let r = try! plan([nest], root, move: true, .replace, safe: &safe)!
check(!safe && !r[0].replaces, "cannot replace own parent, even if asked")
let C = mk("C")
let two = try! plan([a1, b1], C, move: false, .replace, safe: &safe)!
check(two.count == 2 && two[0].destination != two[1].destination && !two[1].replaces, "same-named sources never clobber each other")
try! fm.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: N)
check((try? plan([N], root.appendingPathComponent("link/N"), move: true)) == nil, "into itself through a symlink refused")
check(!Paths.isInside(URL(fileURLWithPath: "/foobar"), URL(fileURLWithPath: "/foo")), "prefix is not containment")

// Finishing a checked copy
let bin = mk("bin"), D = mk("D")
var binned = 0
func toBin(_ u: URL) throws -> URL { binned += 1; let t = bin.appendingPathComponent("\(binned)"); try fm.moveItem(at: u, to: t); return t }
func text(_ u: URL) -> String? { try? String(contentsOf: u, encoding: .utf8) }
func there(_ u: URL) -> Bool { fm.fileExists(atPath: u.path) }
let src = f("A/r.txt"), dst = f("D/r.txt"), srcText = text(src), dstText = text(dst)
let items = CopyRecord.items(for: [TransferStep(source: src, destination: dst, replaces: true)], exists: there)
check(items[0].workingName == "r 2.txt" && items[0].replaces, "replacement is copied under a spare name")
let working = D.appendingPathComponent(items[0].workingName)
try! fm.copyItem(at: src, to: working)
check(text(dst) == dstText, "old file untouched until the copy is checked")
let end = CopyFinish.apply(items, in: D, move: true, exists: there, trash: toBin)
check(end.error == nil && text(dst) == srcText && !there(working), "replacement takes the real name")
check(end.landed[0].replacedInBin.flatMap(text) == dstText && end.landed[0].originalInBin.flatMap(text) == srcText, "old file and original both recoverable")
let src2 = f("A/s.txt"), dst2 = f("D/s.txt"), old2 = text(dst2)
let lost = CopyFinish.apply([CopyItem(source: src2.path, finalName: "s.txt", workingName: "s 2.txt")], in: D, move: true, exists: there, trash: toBin)
check(lost.error != nil && lost.done == 0 && text(dst2) == old2 && there(src2), "if the copy has vanished, nothing is lost")
// Simulate a drive disappearing between checking the staged and final paths.
do {
    var probes = 0, attemptedTrash = false
    let missing = CopyFinish.apply([CopyItem(source: src2.path, finalName: "s.txt", workingName: "s.txt")],
        in: D, move: true, exists: { url in
            if url.path == dst2.path {
                probes += 1
                if probes == 2 { return false }
            }
            return there(url)
        }, trash: { _ in attemptedTrash = true; throw CocoaError(.fileWriteUnknown) })
    check(probes == 2 && missing.error != nil && !missing.settled && missing.done == 0,
          "a destination lost at the final check stays in the recovery record")
    check(missing.landed.isEmpty && !attemptedTrash && there(src2),
          "a vanished result creates no Undo entry and leaves the source alone")
}
struct Nope: Error {}
let locked = CopyFinish.apply([CopyItem(source: src2.path, finalName: "s.txt", workingName: "s.txt")], in: D, move: true, exists: there, trash: { _ in throw Nope() })
check(locked.error != nil && locked.done == 1 && locked.landed.count == 1 && there(src2), "original that can't be binned stays put")
check(locked.settled && lost.settled, "those leave everything where it was, so they can be continued")
// The checked copy disappears just as the older version is binned: the older one goes back.
let D3 = root.appendingPathComponent("D3"); try! fm.createDirectory(at: D3, withIntermediateDirectories: true)
func put3(_ name: String, _ s: String) { try! Data(s.utf8).write(to: D3.appendingPathComponent(name)) }
let swap = [CopyItem(source: src2.path, finalName: "x.txt", workingName: "x 2.txt")]
put3("x.txt", "older"); put3("x 2.txt", "newer")
let undone = CopyFinish.apply(swap, in: D3, move: false, exists: there) { let t = try toBin($0); try fm.removeItem(at: D3.appendingPathComponent("x 2.txt")); return t }
check(undone.error != nil && undone.settled && text(D3.appendingPathComponent("x.txt")) == "older", "a failed replacement puts the older version back, and can be continued")
// Something else takes the name in that moment: the older one can't go back.
put3("x 2.txt", "newer")
let stuck = CopyFinish.apply(swap, in: D3, move: false, exists: there) { let t = try toBin($0); put3("x.txt", "someone else's"); return t }
check(stuck.error != nil && !stuck.settled && text(D3.appendingPathComponent("x.txt")) == "someone else's" && text(D3.appendingPathComponent("x 2.txt")) == "newer",
      "if the older version can't go back, nothing is replaced and it has to be looked at")
let rec = [CopyRecord(number: 1, items: items, destination: D.path, isMove: true, saveChecksums: false, hadStarted: true, startedAt: Date(timeIntervalSince1970: 5))]
CopyRecord.save(rec, to: root.appendingPathComponent("S/u.json"))
check(CopyRecord.load(root.appendingPathComponent("S/u.json")) == rec, "unfinished copies are remembered")
check(rec[0].canReplay, "older valid records remain readable")
var checkpoint = rec[0]
checkpoint.runs = [UUID()]
checkpoint.volumes = [D.path: UUID().uuidString]
checkpoint.finalizing = true
let checkpointURL = root.appendingPathComponent("S/checkpoint.json")
check(CopyRecord.save([checkpoint], to: checkpointURL), "save the checkpoint before moving originals")
let restored = CopyRecord.load(checkpointURL)
check(restored == [checkpoint] && restored.first?.canReplay == false, "interrupted replacement requires inspection")
checkpoint.finishCheckpoint(settled: false)
check(!checkpoint.canReplay, "an uncertain last step still needs inspection")
checkpoint.finishCheckpoint(settled: true)
check(checkpoint.canReplay && checkpoint.finalizing == nil, "a certain one can be continued")
func plan(_ item: CopyItem, moving: Bool) -> CopyRecord {
    CopyRecord(number: 2, items: [item], destination: D.path, isMove: moving, saveChecksums: false, hadStarted: true, startedAt: Date())
}
let plainItem = CopyItem(source: src.path, finalName: "r.txt", workingName: "r.txt")
check(plan(plainItem, moving: true).mustKeepOriginals(hasWriteWarning: true), "unconfirmed writing stops a move from binning originals")
check(plan(items[0], moving: false).mustKeepOriginals(hasWriteWarning: true), "unconfirmed writing stops a replacement")
check(!plan(plainItem, moving: false).mustKeepOriginals(hasWriteWarning: true), "a plain copy can finish with a warning")
check(!plan(items[0], moving: true).mustKeepOriginals(hasWriteWarning: false), "confirmed writing lets the last step run")
var invalidPlan = rec[0]
invalidPlan.items = [CopyItem(source: src.path, finalName: "../outside", workingName: "temporary")]
check(!invalidPlan.canReplay, "a target outside the folder is refused")
invalidPlan.items = [CopyItem(source: src.path, finalName: "Song", workingName: "Song"),
                     CopyItem(source: src2.path, finalName: "song", workingName: "spare")]
check(!invalidPlan.canReplay, "colliding targets are refused")
check(isInside("/Music/Album", "/Music") && !isInside("/Music2", "/Music"), "undo distinguishes similarly named folders")
try? fm.removeItem(at: root)

// Name Fixer
let nf = fm.temporaryDirectory.appendingPathComponent("nf-\(UUID().uuidString)")
func put(_ p: String) { let u = nf.appendingPathComponent(p); try! fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true); try! Data("x".utf8).write(to: u) }
put("Live: 1999/Where?.mp3"); put("Live: 1999/ok.mp3"); put("Fine/good.mp3"); put("What?.txt"); put("What.txt")
let live = nf.appendingPathComponent("Live: 1999").path, what = nf.appendingPathComponent("What?.txt").path, fine = nf.appendingPathComponent("Fine").path
var found = scanSelection([live, what, fine], options: Options())
check(found.items.map(\.name).sorted() == ["Live: 1999", "What?.txt", "Where?.mp3"], "chosen items and their contents are checked", "\(found.items.map(\.name))")
check(found.items.first { $0.name == "What?.txt" }?.proposed == "What (2).txt", "suggestion avoids a neighbour's name")
check(scanSelection([fine], options: Options()).items.isEmpty, "good names pass")
check(found.files == 4 && found.folders == 2, "counts", "\(found.files) \(found.folders)")
var roots = [live, what]
let folderItem = found.items.first { $0.name == "Live: 1999" }!
check(problem(with: folderItem.proposed, for: folderItem, options: Options(), root: rootOf(folderItem.path, in: roots)) == nil, "suggested folder name is usable")
try! renameItem(parent: folderItem.parent, from: folderItem.name, to: folderItem.proposed)
updateRoots(&roots, from: folderItem.path, to: folderItem.parent + "/" + folderItem.proposed)
updateParents(&found.items, from: folderItem.path, to: folderItem.parent + "/" + folderItem.proposed)
let song = found.items.first { $0.name == "Where?.mp3" }!
check(roots[0].hasSuffix("/" + folderItem.proposed) && fm.fileExists(atPath: song.path) && rootOf(song.path, in: roots) == roots[0], "the copy follows a renamed folder")
check((try? renameItem(parent: nf.path, from: "What?.txt", to: "What.txt")) == nil && fm.fileExists(atPath: what), "renaming never replaces a file")
var deep = Options(); deep.destination = String(repeating: "d", count: 250)
check(scanSelection([fine], options: deep).items.first?.issues == [.path], "the destination folder counts towards path length")
try? fm.removeItem(at: nf)

// Compare and sync
let cr = fm.temporaryDirectory.appendingPathComponent("cmp-\(UUID().uuidString)")
func file(_ p: String, _ t: String, _ date: Double = 1_000_000) {
    let u = cr.appendingPathComponent(p)
    try! fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data(t.utf8).write(to: u); try! fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: date)], ofItemAtPath: u.path)
}
func at(_ p: String) -> String { cr.appendingPathComponent(p).path }
file("L/same.txt", "a"); file("R/same.txt", "a", 1_000_001.5)
file("L/new/one.txt", "1"); file("L/new/two.txt", "22")
file("L/deep/er/left.txt", "newer", 2_000_000); file("R/deep/er/left.txt", "older")
file("L/right.txt", "old"); file("R/right.txt", "new!", 2_000_000)
file("R/extra.txt", "x")
file("L/sneaky.txt", "AAAA"); file("R/sneaky.txt", "BBBB")
file("L/touched.txt", "same", 1_000_000); file("R/touched.txt", "same", 3_000_000)
file("L/Thing", "file"); file("R/Thing/in.txt", "folder")
file("L/App.app/a", "1", 5_000_000); file("R/App.app/a", "0"); file("R/App.app/b", "0")
file("L/.DS_Store", "junk"); file("L/CASE.txt", "c"); file("R/case.txt", "c")
var cmp = FolderComparer(isPackage: { $0.hasSuffix(".app") })
func states(_ r: CompareResult) -> [String: CompareRow.State] { Dictionary(uniqueKeysWithValues: r.rows.map { ($0.leftPath, $0.state) }) }
var res = cmp.run(at("L"), at("R"))
check(states(res) == ["new": .onlyLeft, "deep/er/left.txt": .newerLeft, "right.txt": .newerRight, "extra.txt": .onlyRight,
                      "touched.txt": .newerRight, "Thing": .clash, "App.app": .newerLeft], "quick comparison", "\(states(res))")
check(res.same == 3 && res.rows.first { $0.leftPath == "new" }!.left!.files == 2, "same count and folder totals", "\(res.same)")
cmp.contents = true
let full = cmp.run(at("L"), at("R"))
check(states(full)["sneaky.txt"] == .different && states(full)["touched.txt"] == nil, "comparing contents finds hidden changes and ignores dates")
check(full.rows.first { $0.leftPath == "sneaky.txt" }!.flow(.toRight)?.ticked == false, "unclear differences start unticked")
check(res.rows.first { $0.state == .newerRight }!.flow(.toRight)?.ticked == false && res.rows.first { $0.state == .newerRight }!.flow(.both)?.toRight == false, "a newer file is never replaced by default")
check(res.rows.first { $0.state == .onlyRight }!.flow(.toRight) == nil, "extra items are left alone")
check(cmp.run(at("L"), at("nowhere")).failure != nil, "a missing drive is an error, not an empty folder")
let chosen = res.rows.filter { $0.flow(.toRight)?.ticked == true }
let sync = CopyRecord.syncItems(chosen, from: at("L"), to: at("R"), toRight: true) { fm.fileExists(atPath: $0.path) }
check(sync.first { $0.finalName == "deep/er/left.txt" }?.workingName == "deep/er/left 2.txt" && sync.first { $0.finalName == "new" }?.workingName == "new", "updates use a spare name, additions don't", "\(sync)")
for i in sync { try! fm.copyItem(atPath: i.source, toPath: at("R") + "/" + i.workingName) }
let syncBin = cr.appendingPathComponent("bin"); try! fm.createDirectory(at: syncBin, withIntermediateDirectories: true)
var k = 0
let fin = CopyFinish.apply(sync, in: URL(fileURLWithPath: at("R")), move: false, exists: { fm.fileExists(atPath: $0.path) }) { k += 1; let t = syncBin.appendingPathComponent("\(k)"); try fm.moveItem(at: $0, to: t); return t }
cmp.contents = false
let after = cmp.run(at("L"), at("R"))
check(fin.error == nil && k == 2 && !after.rows.contains { $0.flow(.toRight)?.ticked == true }, "after a sync nothing is left to copy", "\(states(after))")
check(fm.fileExists(atPath: at("R/extra.txt")) && (try? String(contentsOfFile: at("R/right.txt"), encoding: .utf8)) == "new!", "extra and newer files survive a sync")

// Duplicates
let bigA = String(repeating: "z", count: 100_000) + "1", bigB = String(repeating: "z", count: 100_000) + "2"
file("D/a.mp3", bigA); file("D/sub/b.mp3", bigA); file("E/c.mp3", bigA); file("D/almost.mp3", bigB); file("D/empty1", ""); file("D/empty2", "")
file("D/s1", "tiny"); file("E/s2", "tiny"); file("D/X.app/in", "tiny")
try! fm.linkItem(atPath: at("D/a.mp3"), toPath: at("D/hard.mp3"))
func fake(_ p: String, _ quick: Bool) -> String? { (try? Data(contentsOf: URL(fileURLWithPath: p))).map { String(decoding: quick ? $0.prefix(65_536) : $0, as: UTF8.self) } }
var finder = DuplicateFinder(isPackage: { $0.hasSuffix(".app") }, digest: fake)
var dup = finder.run([at("D"), at("E"), at("D/sub")])
check(dup.groups.count == 2 && dup.groups[0].files.count == 3 && dup.groups[1].files.count == 2, "finds copies by contents", "\(dup.groups)")
finder.minimum = 1000
check(finder.run([at("D"), at("E")]).groups.count == 1, "smallest size respected")
let g = dup.groups[0], paths = g.files.map(\.path)
check(DuplicateFinder.verified([g], removing: Set(paths), same: { Disk.sameContents($0, $1) }).remove.isEmpty, "never removes every copy")
file("E/c.mp3", bigB)
let v = DuplicateFinder.verified([g], removing: [paths[1], at("E/c.mp3")], same: { Disk.sameContents($0, $1) })
check(v.remove == [paths[1]] && v.refused == [at("E/c.mp3")], "a file changed since the scan is refused", "\(v)")

// Disk space
file("S/a/big", String(repeating: "q", count: 200_000)); file("S/b/small", "s")
try! fm.linkItem(atPath: at("S/a/big"), toPath: at("S/b/again"))
let space = SpaceScanner().run(at("S"))!
let kids = space.tree.children
check(space.tree.files == 3 && kids.count == 2 && space.tree.bytes >= 200_000 && space.tree.bytes < 400_000, "a file with two names counts once", "\(space.tree.bytes)")
check(kids[0].bytes >= kids[1].bytes && kids[0].path.hasPrefix(at("S") + "/"), "biggest first")
try? fm.removeItem(at: cr)

// Saved places
let sea = Drive(id: "AAA", path: "/Volumes/Backup", name: "Backup"), wd = Drive(id: "BBB", path: "/Volumes/Blue", name: "Blue"), boot = Drive(id: "ZZZ", path: "/", name: "Macintosh HD")
let music = SavedPlace("/Volumes/Backup/Music", drives: [boot, sea, wd]), local = SavedPlace("/Users/me/Music", drives: [boot, sea])
check(music.locate([boot, sea]) == "/Volumes/Backup/Music" && music.locate([boot, wd]) == nil, "a saved folder is found, or known to be missing")
check(music.locate([Drive(id: "AAA", path: "/Volumes/Renamed", name: "Renamed")]) == "/Volumes/Renamed/Music", "found after the drive is renamed")
check(music.locate([Drive(id: "CCC", path: "/Volumes/Backup", name: "Backup")]) == nil, "a different drive with the same name isn't used")
check(music.locate([Drive(id: "AAA", path: "/Volumes/Clone", name: "c"), sea]) == "/Volumes/Backup/Music" && music.locate([Drive(id: "AAA", path: "/Volumes/X", name: "x"), Drive(id: "AAA", path: "/Volumes/Y", name: "y")]) == nil, "cloned drives aren't guessed between")
check(local.locate([boot]) == "/Users/me/Music", "folders on the Mac are always found")
let noID = SavedPlace("/Volumes/USB/a", drives: [Drive(id: nil, path: "/Volumes/USB", name: "USB")])
check(noID.locate([Drive(id: nil, path: "/Volumes/USB", name: "USB")]) == "/Volumes/USB/a" && noID.locate([boot]) == nil, "a drive without an ID goes by its path")
check(SavedPlace("/Volumes/Backup", drives: [sea]).locate([sea]) == "/Volumes/Backup", "a whole drive can be saved")
var saved = SavedItems()
saved.syncs = [SavedSync(name: "Music", left: local, right: music, direction: 0, contents: false, offer: true), SavedSync(name: "Quiet", left: local, right: music, direction: 0, contents: false, offer: false)]
check(saved.offers(for: sea, drives: [boot, sea]).map(\.name) == ["Music"] && saved.offers(for: wd, drives: [boot, wd]).isEmpty, "offered only for its own drive")
let sf = fm.temporaryDirectory.appendingPathComponent("sv-\(UUID().uuidString)/saved.json")
try! saved.save(sf)
check(SavedItems.load(sf) == saved, "saved items persist")
try! Data("junk".utf8).write(to: sf)
check(SavedItems.load(sf) == SavedItems() && (try! fm.contentsOfDirectory(atPath: sf.deletingLastPathComponent().path)).count == 1, "a damaged file is kept aside")
try? fm.removeItem(at: sf.deletingLastPathComponent())

// Batch rename
func rn(_ names: [String], _ rule: RenameRule, also: [String] = []) -> [RenameRow] { BatchRename.preview(names.map { ("/f/" + $0, false) }, rule) { _ in names + also } }
check(rn(["IMG_1.jpg", "img_2.jpg"], .replace(find: "img_", with: "Trip ", matchCase: false)).map(\.newName) == ["Trip 1.jpg", "Trip 2.jpg"], "find and replace")
check(rn(["jpg.jpg"], .replace(find: "jpg", with: "x", matchCase: true)).map(\.newName) == ["x.jpg"], "extension left alone")
check(rn(["a.txt", "b.txt"], .number(name: "Day", start: 9, digits: 2)).map(\.newName) == ["Day 09.txt", "Day 10.txt"], "numbering")
check(rn(["a.txt"], .add(before: "old ", after: " v2")).map(\.newName) == ["old a v2.txt"], "adding text")
check(rn(["a1.txt", "a2.txt"], .replace(find: "1", with: "2", matchCase: true)).allSatisfy { $0.problem != nil }, "two items can't end up the same")
check(rn(["a.txt"], .replace(find: "a", with: "B", matchCase: true), also: ["b.TXT"])[0].problem != nil, "can't land on another file, whatever the case")
check(rn(["a.txt"], .replace(find: "a", with: "A", matchCase: true))[0].problem == nil, "changing only the case is fine")
check(rn(["a.txt"], .replace(find: "a", with: "", matchCase: true))[0].problem != nil, "emptied names are refused")
let bd = fm.temporaryDirectory.appendingPathComponent("rn-\(UUID().uuidString)"); try! fm.createDirectory(at: bd.appendingPathComponent("dir"), withIntermediateDirectories: true)
func w(_ n: String) { try! Data(n.utf8).write(to: bd.appendingPathComponent(n)) }
func rd(_ n: String) -> String? { try? String(contentsOf: bd.appendingPathComponent(n), encoding: .utf8) }
["1", "2", "3", "A", "B", "dir/in"].forEach(w)
func rr(_ a: String, _ b: String) -> RenameRow { RenameRow(path: bd.appendingPathComponent(a).path, newName: b, problem: nil) }
let mv: (String, String) throws -> Void = { try fm.moveItem(atPath: $0, toPath: $1) }
let st = BatchRename.steps([rr("1", "2"), rr("2", "3"), rr("3", "4"), rr("A", "B"), rr("B", "A"), rr("dir", "box"), rr("dir/in", "out")])
try! BatchRename.run(st, move: mv)
check(rd("2") == "1" && rd("3") == "2" && rd("4") == "3" && rd("A") == "B" && rd("B") == "A" && rd("box/out") == "dir/in", "chains, swaps and folders all land correctly")
check(st.count == 8, "only the swap needs a temporary name", "\(st.count)")
try! BatchRename.run(BatchRename.undo(st), move: mv)
check(rd("1") == "1" && rd("A") == "A" && rd("dir/in") == "dir/in" && rd("4") == nil, "undo puts everything back")
var moves = 0
check((try? BatchRename.run(st) { a, b in moves += 1; if moves == 4 { throw Nope() }; try mv(a, b) }) == nil && rd("1") == "1" && rd("2") == "2" && rd("dir/in") == "dir/in", "a failure puts everything back")
try? fm.removeItem(at: bd)

// Put Back
let pb = fm.temporaryDirectory.appendingPathComponent("pb-\(UUID().uuidString)").resolvingSymlinksInPath()
func pu(_ p: String) -> URL { pb.appendingPathComponent(p) }
func pw(_ p: String) { try! fm.createDirectory(at: pu(p).deletingLastPathComponent(), withIntermediateDirectories: true); try! Data(p.utf8).write(to: pu(p)) }
["home/a.txt", "home/F/in/x.txt", "home/b.txt"].forEach(pw); try! fm.createDirectory(at: pu("bin"), withIntermediateDirectories: true)
let logFile = pu("log/bin.jsonl"), log = BinLog(logFile)
func bin(_ from: String, _ to: String) { try! fm.moveItem(at: pu(from), to: pu(to)); log.record(original: pu(from), binned: pu(to)) }
bin("home/a.txt", "bin/a 2.txt"); bin("home/F", "bin/F"); bin("home/b.txt", "bin/b.txt")
check(log.original(of: pu("bin/a 2.txt"))?.path == pu("home/a.txt").path, "remembers where it came from, and its old name")
check(log.original(of: pu("bin/F/in/x.txt"))?.path == pu("home/F/in/x.txt").path, "something inside a binned folder")
check(log.original(of: pu("bin/other")) == nil, "says so if it doesn't know")
if let h = try? FileHandle(forWritingTo: logFile) { _ = try? h.seekToEnd(); try? h.write(contentsOf: Data("\n{\"binned\":\"/x".utf8)); try? h.close() }
pw("home/c.txt"); bin("home/c.txt", "bin/c.txt")
let reread = BinLog(logFile)
check(reread.original(of: pu("bin/c.txt"))?.path == pu("home/c.txt").path && reread.original(of: pu("bin/F")) != nil, "survives a restart and a half-written line")
try! fm.removeItem(at: pu("bin/b.txt"))
check(BinLog(logFile).original(of: pu("bin/b.txt")) == nil && !(try! String(contentsOf: logFile, encoding: .utf8)).contains("b.txt"), "forgets what has left the Bin")
try! fm.removeItem(at: pu("bin/c.txt")); usleep(20000); pw("bin/keep"); pw("bin/c.txt")
try! fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: pu("bin/c.txt").path)
let sameNumber = DiskInfo(pu("bin/c.txt").path).map { i in (try! String(contentsOf: logFile, encoding: .utf8)).contains("\"inode\":\(i.inode),") } ?? false
check(sameNumber || reread.original(of: pu("bin/c.txt")) == nil, "a different file with the same name isn't mistaken for it")
func back(_ i: [(String, String)], _ there: Set<String>, _ c: ConflictChoice) -> [String]? {
    PutBack.plan(i.map { (binned: URL(fileURLWithPath: $0.0), original: URL(fileURLWithPath: $0.1)) }, exists: { there.contains($0.path) },
                 isDirectory: { _ in false }, ask: { _ in c })?.map { $0.destination.path + ($0.replaces ? " R" : "") }
}
check(back([("/b/x", "/h/F/x"), ("/b/F", "/h/F")], [], .stop)! == ["/h/F", "/h/F/x"], "folders go back before what was in them")
check(back([("/b/a", "/h/a.txt")], ["/h/a.txt"], .keepBoth)! == ["/h/a 2.txt"] && back([("/b/a", "/h/a.txt")], ["/h/a.txt"], .replace)! == ["/h/a.txt R"], "keeps both, or replaces")
check(back([("/b/a", "/h/a.txt")], ["/h/a.txt"], .stop) == nil && back([("/b/a", "/h/a.txt"), ("/b/c", "/h/c")], ["/h/a.txt"], .skip)! == ["/h/c"], "stops, or skips one")
check(back([("/b/a", "/h/a.txt"), ("/b/a 2", "/h/A.txt")], [], .replace)! == ["/h/a.txt", "/h/A 2.txt"], "two from the same place never land on each other")
try? fm.removeItem(at: pb)

var h = History(URL(fileURLWithPath: "/1"))
h.go(URL(fileURLWithPath: "/2")); _ = h.goBack()
check(h.current.path == "/1" && h.goForward() && h.current.path == "/2" && !h.goForward(), "history")
print("\(count - failures)/\(count) passed"); exit(failures == 0 ? 0 : 1)
