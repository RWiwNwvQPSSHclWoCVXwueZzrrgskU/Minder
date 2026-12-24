// Core.swift: scanning, name rules and renaming. No user interface in here.
// Scanning only reads folder listings. The ONLY functions that change the disk are `renameItem`
// and the `renameInTwoSteps` it uses on some drives.
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum Issue: String, CaseIterable {
    case clash = "Same name as another item"
    case illegal = "Character exFAT does not allow"
    case tooLong = "Name is longer than 255 characters"
    case path = "Full path is too long"
    case reserved = "Name reserved by Windows"
    case trailing = "Ends in a space or dot (Windows only)"
}

struct Item: Identifiable, Equatable {
    let id = UUID()
    var parent: String          // full path of the containing folder
    let name: String            // current name on disk
    let isFolder: Bool
    let issues: [Issue]
    let note: String?           // extra explanation shown to the user
    var proposed: String        // suggested name, editable before approval
    var path: String { parent + "/" + name }
}

struct ScanResult {
    var items: [Item] = []
    var files = 0
    var folders = 0
    var unreadable: [String] = []
    var packages = 0            // apps and libraries not looked inside
    var longest = 0             // longest file path once copied
}

/// What to check, and how long a full path may be once copied to the new drive.
struct Options: Equatable {
    var windows = true          // also check names and path lengths Windows cannot handle
    var destination = ""        // optional folder on the new drive, for example "Music"

    /// Text in front of every path once copied: "E:\\Music\\" on Windows, "/Volumes/DRIVENAME11/Music/" on a Mac.
    var prefix: String {
        let sub = destination.split(whereSeparator: { $0 == "/" || $0 == "\\" }).joined(separator: "/")
        return (windows ? "E:/" : "/Volumes/ELEVENCHARS/") + (sub.isEmpty ? "" : sub + "/")
    }
    /// Windows allows 259 characters for a file and 247 for a folder. macOS allows 1,023 bytes.
    func limit(isFolder: Bool) -> Int { windows ? (isFolder ? 247 : 259) : 1023 }
    func length(_ relative: String) -> Int {
        windows ? Rules.length(prefix + relative) : (prefix + relative).decomposedStringWithCanonicalMapping.utf8.count
    }
    /// How far over the limit a path would be. Zero or less is fine.
    func excess(_ relative: String, isFolder: Bool) -> Int { length(relative) - limit(isFolder: isFolder) }
}

/// The part of a path that gets copied: the chosen folder's name and everything under it.
/// Choosing a whole drive copies only what is inside it.
func relativePath(_ path: String, root: String) -> String {
    let parts = root.split(separator: "/")
    let wholeDrive = parts.count == 2 && parts[0] == "Volumes"
    let base = wholeDrive ? root : "/" + parts.dropLast().joined(separator: "/")
    let trimmed = path.hasPrefix(base) ? String(path.dropFirst(base.count)) : path
    return String(trimmed.drop { $0 == "/" })
}

struct RenameError: Error, Equatable { let message: String }

// MARK: - Name rules

enum Rules {
    static let illegal: Set<Unicode.Scalar> = ["\"", "*", "/", ":", "<", ">", "?", "\\", "|"]
    static let packages: Set<String> = ["app", "bundle", "framework", "component", "vst", "vst3", "pkg", "logicx",
                                        "band", "musiclibrary", "photoslibrary", "plugin", "kext"]

    static func isIllegal(_ s: Unicode.Scalar) -> Bool { illegal.contains(s) || s.value < 32 }

    static func isReserved(_ name: String) -> Bool {
        let base = name.split(separator: ".", omittingEmptySubsequences: false).first.map(String.init)?.uppercased() ?? ""
        if ["CON", "PRN", "AUX", "NUL"].contains(base) { return true }
        return base.count == 4 && (base.hasPrefix("COM") || base.hasPrefix("LPT")) && ("1"..."9").contains(base.suffix(1))
    }

    /// Longest form, because macOS may store accents as separate characters.
    static func length(_ name: String) -> Int {
        max(name.precomposedStringWithCanonicalMapping.utf16.count, name.decomposedStringWithCanonicalMapping.utf16.count)
    }

    /// Two names with the same key cannot share a folder on exFAT.
    static func key(_ name: String) -> String { name.precomposedStringWithCanonicalMapping.uppercased() }

    static func issues(_ name: String, windows: Bool) -> [Issue] {
        var r: [Issue] = []
        if name.unicodeScalars.contains(where: isIllegal) { r.append(.illegal) }
        if length(name) > 255 { r.append(.tooLong) }
        if windows && isReserved(name) { r.append(.reserved) }
        if windows && (name.hasSuffix(" ") || name.hasSuffix(".")) { r.append(.trailing) }
        return r
    }

    /// Splits "Song?.mp3" into ("Song?", ".mp3"). Folders have no extension.
    static func split(_ name: String, isFolder: Bool) -> (stem: String, ext: String) {
        guard !isFolder, let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name, "") }
        let ext = name[name.index(after: dot)...]
        guard (1...8).contains(ext.count), ext.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return (name, "") }
        return (String(name[..<dot]), String(name[dot...]))
    }

    static func trimEnd(_ s: String) -> String {
        var s = s
        while let c = s.last, c == " " || c == "." { s.removeLast() }
        return s
    }

    /// Suggested replacement. `note` is set when the person should look closely.
    static func propose(_ name: String, isFolder: Bool) -> (name: String, note: String?) {
        var (stem, ext) = split(name, isFolder: isFolder)
        var note: String?
        if stem.unicodeScalars.contains(where: isIllegal) {
            stem = stem.replacingOccurrences(of: "[*]", with: "")
            // A single quote mark after a number means inches: 12" mix
            if stem.filter({ $0 == "\"" }).count == 1, let q = stem.firstIndex(of: "\""), q > stem.startIndex,
               stem[stem.index(before: q)].isNumber {
                stem.replaceSubrange(q...q, with: " inch")
            }
            var out = String.UnicodeScalarView()
            for s in stem.unicodeScalars {
                switch s {
                case "?", "*": break
                case "\"": out.append("'")
                case ":", "/", "\\", "|": out.append("-")
                case "<": out.append("(")
                case ">": out.append(")")
                default: if s.value >= 32 { out.append(s) }
                }
            }
            stem = String(out)
            while stem.contains("  ") { stem = stem.replacingOccurrences(of: "  ", with: " ") }
        }
        stem = trimEnd(stem)
        if !stem.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }),
           name.unicodeScalars.contains(where: isIllegal) {
            stem = stem.isEmpty ? "Untitled" : (stem.hasSuffix("-") ? stem + " Untitled" : stem + " - Untitled")
            note = "Nothing useful is left once the symbols are removed. Type a proper name."
        }
        if isReserved(stem + ext) { stem = "_" + stem }
        if length(stem + ext) > 255 {
            while length(stem + ext) > 255 { stem.removeLast() }
            stem = trimEnd(stem)
            note = "The name was cut to fit."
        }
        return (stem + ext, note)
    }

    /// Cuts the end of a name by at least `count` characters, or returns nil when too little would be left.
    static func shorten(_ name: String, isFolder: Bool, by count: Int) -> String? {
        var (stem, ext) = split(name, isFolder: isFolder)
        let target = length(stem) - count
        guard target >= 12 else { return nil }
        while length(stem) > target { stem.removeLast() }
        return trimEnd(stem) + ext
    }

    static func numbered(_ name: String, isFolder: Bool, avoiding taken: Set<String>) -> String {
        if !taken.contains(key(name)) { return name }
        let (stem, ext) = split(name, isFolder: isFolder)
        var n = 2
        while taken.contains(key("\(stem) (\(n))\(ext)")) { n += 1 }
        return "\(stem) (\(n))\(ext)"
    }
}

// MARK: - Reading the disk

enum Kind { case folder, file, other }

func errnoText() -> String { String(cString: strerror(errno)) }

func kindOnDisk(_ path: String) -> Kind? {
    var st = stat()
    guard lstat(path, &st) == 0 else { return nil }
    switch st.st_mode & S_IFMT {
    case S_IFDIR: return .folder
    case S_IFREG: return .file
    default: return .other
    }
}

/// Names exactly as stored on disk, or nil when the folder cannot be read.
func listFolder(_ path: String) -> [(name: String, kind: Kind)]? {
    guard let dir = opendir(path) else { return nil }
    defer { closedir(dir) }
    var out: [(name: String, kind: Kind)] = []
    errno = 0
    while let e = readdir(dir) {
        let name = withUnsafePointer(to: &e.pointee.d_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: $0.pointee)) { String(cString: $0) }
        }
        if name != "." && name != ".." {
            switch Int32(e.pointee.d_type) {
            case 4: out.append((name, .folder))     // DT_DIR
            case 8: out.append((name, .file))       // DT_REG
            case 0: out.append((name, kindOnDisk(path + "/" + name) ?? .other))
            default: out.append((name, .other))
            }
        }
        errno = 0
    }
    return errno == 0 ? out : nil
}

/// Read-only walk. Does not look inside apps and libraries, where a rename could break them.
func scan(_ root: String, options: Options = Options(), progress: (Int) -> Void = { _ in }, cancelled: () -> Bool = { false }) -> ScanResult {
    var result = ScanResult()
    // The flag marks folders already reported as too long, so everything inside is not listed again.
    var stack = [(root, false)]
    let system: Set<String> = [".Spotlight-V100", ".Trashes", ".fseventsd", ".DocumentRevisions-V100", ".TemporaryItems"]
    while let (folder, alreadyLong) = stack.popLast() {
        if cancelled() { break }
        guard let entries = listFolder(folder) else { result.unreadable.append(folder); continue }
        var taken = Set(entries.map { Rules.key($0.name) })
        var firstWithKey: [String: String] = [:]
        // Lower case sorts last, so "Nirvana" is kept and "nirvana" is the one offered a new name.
        for e in entries.sorted(by: { $0.name.unicodeScalars.lexicographicallyPrecedes($1.name.unicodeScalars) }) {
            if folder == root && system.contains(e.name) { continue }
            if e.name.hasPrefix("._") || e.name == ".DS_Store" {
                result.files += 1
                continue
            }
            let isFolder = e.kind == .folder
            let relative = relativePath(folder + "/" + e.name, root: root)
            let excess = options.excess(relative, isFolder: isFolder)
            if !isFolder { result.longest = max(result.longest, options.length(relative)) }
            if isFolder {
                result.folders += 1
                let ext = (e.name.split(separator: ".").last.map(String.init) ?? "").lowercased()
                if !(e.name.contains(".") && Rules.packages.contains(ext)) {
                    stack.append((folder + "/" + e.name, alreadyLong || excess > 0))
                } else {
                    result.packages += 1
                }
            } else {
                result.files += 1
            }
            var issues = Rules.issues(e.name, windows: options.windows)
            var suggestion = Rules.propose(e.name, isFolder: isFolder)
            let key = Rules.key(e.name)
            if let other = firstWithKey[key] {
                issues.insert(.clash, at: 0)
                suggestion.note = "exFAT treats this as the same name as \u{201C}\(other)\u{201D} in the same folder. A more descriptive name is a good idea."
            } else {
                firstWithKey[key] = e.name
            }
            if excess > 0 && !alreadyLong {
                issues.append(.path)
                let still = options.excess(relativePath(folder + "/" + suggestion.name, root: root), isFolder: isFolder)
                if still > 0 {
                    // A little extra room, in case a number has to be added to keep the name unique.
                    if let shorter = Rules.shorten(suggestion.name, isFolder: isFolder, by: still + 5) {
                        suggestion.name = shorter
                        suggestion.note = "The path would be \(excess) characters over the limit. The suggested name is cut to fit, so check it still makes sense. Shortening a folder above it may be better."
                    } else {
                        suggestion.note = "The path would be \(excess) characters over the limit, and this name is too short to cut. Shorten a folder above it instead."
                    }
                }
            }
            if !issues.isEmpty {
                // A name that is not changing must not be numbered because of itself.
                let same = Array(suggestion.name.utf8) == Array(e.name.utf8) && !issues.contains(.clash)
                let name = same ? e.name : Rules.numbered(suggestion.name, isFolder: isFolder, avoiding: taken)
                taken.insert(Rules.key(name))
                result.items.append(Item(parent: folder, name: e.name, isFolder: isFolder, issues: issues,
                                         note: suggestion.note, proposed: name))
            }
        }
        progress(result.files + result.folders)
    }
    // Most serious first, then by location.
    let order = Dictionary(uniqueKeysWithValues: Issue.allCases.enumerated().map { ($1, $0) })
    result.items.sort {
        let a = order[$0.issues[0]]!, b = order[$1.issues[0]]!
        return a != b ? a < b : $0.path < $1.path
    }
    return result
}

// MARK: - Checking and renaming

/// Returns a reason the name cannot be used, or nil when it is fine.
func problem(with newName: String, for item: Item, options: Options = Options(), root: String? = nil) -> String? {
    if newName.isEmpty { return "Type a name." }
    if newName == "." || newName == ".." { return "That name cannot be used." }
    if Array(newName.utf8) == Array(item.name.utf8) { return "This is the same as the current name." }
    if let bad = newName.unicodeScalars.first(where: Rules.isIllegal) {
        return bad.value < 32 ? "The name contains a hidden character." : "\u{201C}\(bad)\u{201D} is not allowed on exFAT."
    }
    if options.windows && (newName.hasSuffix(" ") || newName.hasSuffix(".")) { return "The name ends in a space or dot." }
    if options.windows && Rules.isReserved(newName) { return "Windows reserves that name." }
    if Rules.length(newName) > 255 { return "The name is longer than 255 characters." }
    if let root {
        let over = options.excess(relativePath(item.parent + "/" + newName, root: root), isFolder: item.isFolder)
        let before = options.excess(relativePath(item.path, root: root), isFolder: item.isFolder)
        // Fixing a bad character is still allowed when the path is long because of the folders above.
        if over > 0 && (item.issues == [.path] || over > before) { return "The full path is still \(over) characters too long." }
    }
    guard let siblings = listFolder(item.parent) else { return "The folder cannot be read. Is the drive connected?" }
    let current = Array(item.name.utf8)
    guard siblings.contains(where: { Array($0.name.utf8) == current && ($0.kind == .folder) == item.isFolder }) else { return "This item has moved or been renamed. Scan again." }
    let key = Rules.key(newName)
    if let other = siblings.first(where: { Rules.key($0.name) == key && Array($0.name.utf8) != current }) {
        return "\u{201C}\(other.name)\u{201D} is already in this folder."
    }
    return nil
}

/// Renames one item. Refuses to replace anything that already exists.
func renameItem(parent: String, from: String, to: String) throws {
    let old = parent + "/" + from, new = parent + "/" + to
    guard !to.isEmpty, !to.contains("/"), to != ".", to != ".." else { throw RenameError(message: "That name cannot be used.") }
    #if canImport(Darwin)
    if renamex_np(old, new, UInt32(RENAME_EXCL)) == 0 { return }
    guard errno == ENOTSUP || errno == EINVAL || errno == ENOSYS else { throw RenameError(message: errnoText()) }
    #endif
    try renameInTwoSteps(old, new)
}

/// For drives without the "never replace" rename.
func renameInTwoSteps(_ old: String, _ new: String) throws {
    let exists = RenameError(message: "Something with that name already exists.")
    guard let kind = kindOnDisk(old) else { throw RenameError(message: errnoText()) }
    if kindOnDisk(new) != nil { throw exists }
    if kind == .folder {
        // Renaming a folder can never replace a file, or a folder with anything in it.
        guard rename(old, new) == 0 else { throw RenameError(message: errnoText()) }
        return
    }
    // Take the name first with an empty file. That fails if anything has the name
    // already, even if another app made it a moment ago.
    let claim = open(new, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard claim >= 0 else { throw errno == EEXIST ? exists : RenameError(message: errnoText()) }
    close(claim)
    guard isEmptyFile(new) else { throw exists }       // something has used it since, so leave it alone
    if rename(old, new) != 0 {
        let why = errnoText()
        if isEmptyFile(new) { unlink(new) }            // only the empty one made above
        throw RenameError(message: why)
    }
}

private func isEmptyFile(_ path: String) -> Bool {
    var st = stat()
    return lstat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG && st.st_size == 0
}

/// True when `path` is the folder `root` or anywhere inside it.
func isInside(_ path: String, _ root: String) -> Bool {
    let base = root.hasSuffix("/") ? root : root + "/"
    return (path + "/").hasPrefix(base)
}

/// After a folder is renamed, updates the location of items inside it.
func updateParents(_ items: inout [Item], from old: String, to new: String) {
    for i in items.indices {
        if items[i].parent == old { items[i].parent = new }
        else if items[i].parent.hasPrefix(old + "/") { items[i].parent = new + items[i].parent.dropFirst(old.count) }
    }
}
