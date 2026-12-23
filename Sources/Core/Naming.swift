import Foundation

/// Pure naming and path rules. No UI, so these are unit tested.
enum Naming {
    static func split(_ name: String, isDirectory: Bool) -> (stem: String, ext: String) {
        guard !isDirectory, let dot = name.lastIndex(of: "."), dot != name.startIndex,
              name.index(after: dot) != name.endIndex else { return (name, "") }
        return (String(name[..<dot]), String(name[dot...]))
    }

    /// "a.txt" -> "a copy.txt" -> "a copy 2.txt"
    static func copyName(for name: String, isDirectory: Bool, isTaken: (String) -> Bool) -> String {
        var (stem, ext) = split(name, isDirectory: isDirectory)
        if let r = stem.range(of: #" copy( \d+)?$"#, options: .regularExpression), r.lowerBound != stem.startIndex {
            stem.removeSubrange(r)
        }
        var candidate = "\(stem) copy\(ext)"
        var n = 2
        while isTaken(candidate) { candidate = "\(stem) copy \(n)\(ext)"; n += 1 }
        return candidate
    }

    /// "a.txt" -> "a 2.txt" (the name used for Keep Both, new folders and archives)
    static func numbered(_ name: String, isDirectory: Bool, isTaken: (String) -> Bool) -> String {
        guard isTaken(name) else { return name }
        let (stem, ext) = split(name, isDirectory: isDirectory)
        var n = 2
        while isTaken("\(stem) \(n)\(ext)") { n += 1 }
        return "\(stem) \(n)\(ext)"
    }

    /// Finder shows ":" on disk as "/" and vice versa.
    static func toDisk(_ s: String) -> String { s.replacingOccurrences(of: "/", with: ":") }
    static func toDisplay(_ s: String) -> String { s.replacingOccurrences(of: ":", with: "/") }

    /// For a whole path, where "/" really does separate folders.
    static func toDisplayPath(_ s: String) -> String { s.split(separator: "/", omittingEmptySubsequences: false).map { toDisplay(String($0)) }.joined(separator: "/") }

    static func problem(with diskName: String) -> String? {
        if diskName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "A name can’t be empty." }
        if diskName == "." || diskName == ".." { return "That name is reserved by the system." }
        if diskName.contains("\0") { return "That name contains an invalid character." }
        if diskName.utf8.count > 255 { return "That name is too long." }
        return nil
    }
}

enum Paths {
    /// Compared without case, because Mac volumes usually ignore it. Where a volume
    /// does respect case this errs towards refusing, never towards overwriting.
    private static func key(_ url: URL) -> [String] {
        url.standardizedFileURL.resolvingSymlinksInPath().pathComponents.map { $0.lowercased() }
    }
    /// The parent is resolved but the last component isn't, so a symlink is itself, not its target.
    private static func itemKey(_ url: URL) -> [String] {
        key(url.deletingLastPathComponent()) + [url.lastPathComponent.lowercased()]
    }
    static func same(_ a: URL, _ b: URL) -> Bool { itemKey(a) == itemKey(b) }
    static func sameFolder(_ a: URL, _ b: URL) -> Bool { key(a) == key(b) }

    /// True if `url` is `folder` or somewhere below it.
    static func isInside(_ url: URL, _ folder: URL) -> Bool {
        let u = key(url), f = itemKey(folder)
        return u.count >= f.count && Array(u.prefix(f.count)) == f
    }
}

/// Back and forward.
struct History {
    private(set) var back: [URL] = []
    private(set) var forward: [URL] = []
    private(set) var current: URL
    init(_ url: URL) { current = url }
    mutating func go(_ url: URL) {
        guard url.path != current.path else { return }
        back.append(current); current = url; forward = []
    }
    mutating func goBack() -> Bool {
        guard let u = back.popLast() else { return false }
        forward.append(current); current = u; return true
    }
    mutating func goForward() -> Bool {
        guard let u = forward.popLast() else { return false }
        back.append(current); current = u; return true
    }
}
