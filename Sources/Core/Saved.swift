import Foundation

struct Drive: Equatable {
    let id: String?      // stays with the drive, whatever it's called
    let path: String     // where it's connected now
    let name: String
}

/// A folder that can be found again even if its drive is renamed or connects
/// under another path, and that never matches a different drive.
struct SavedPlace: Codable, Equatable {
    let path: String
    let drive: String?
    let driveName: String?
    let inside: String?

    private static func holds(_ d: Drive, _ path: String) -> Bool { d.path != "/" && (path == d.path || path.hasPrefix(d.path + "/")) }

    init(_ path: String, drives: [Drive]) {
        self.path = path
        let d = drives.filter { Self.holds($0, path) }.max { $0.path.count < $1.path.count }
        drive = d?.id
        driveName = d?.name
        inside = d.map { String(path.dropFirst($0.path.count).drop { $0 == "/" }) }
    }

    /// Where the folder is now, or nil if its drive isn't connected.
    func locate(_ drives: [Drive]) -> String? {
        if let drive {
            let found = drives.filter { $0.id == drive }
            // Two drives can share an ID if one was cloned from the other. Then only the same path will do.
            guard let d = found.count == 1 ? found[0] : found.first(where: { Self.holds($0, path) }) else { return nil }
            return inside?.isEmpty == false ? Disk.join(d.path, inside!) : d.path
        }
        if path.hasPrefix("/Volumes/") { return drives.contains { Self.holds($0, path) } ? path : nil }
        return path
    }
    func isOn(_ d: Drive) -> Bool { drive != nil ? d.id == drive : Self.holds(d, path) }
}

struct SavedSync: Codable, Equatable {
    var id = UUID()
    var name: String
    let left: SavedPlace, right: SavedPlace
    var direction: Int
    var contents: Bool
    var offer: Bool             // ask when one of its drives is connected
    var lastInSync: Date?
}

struct SavedLayout: Codable, Equatable {
    var id = UUID()
    var name: String
    let left: SavedPlace, right: SavedPlace
    let layout: String
    let leftMode: String, rightMode: String
}

struct SavedItems: Codable, Equatable {
    var syncs: [SavedSync] = []
    var layouts: [SavedLayout] = []

    static func load(_ file: URL) -> SavedItems {
        guard let data = try? Data(contentsOf: file) else { return SavedItems() }
        if let items = try? JSONDecoder().decode(SavedItems.self, from: data) { return items }
        // Can't be understood, so keep it aside instead of writing over it later.
        try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))"))
        return SavedItems()
    }
    func save(_ file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
    }
    /// The syncs to offer now that `drive` has been connected: only those with both sides there.
    func offers(for drive: Drive, drives: [Drive]) -> [SavedSync] {
        syncs.filter { $0.offer && ($0.left.isOn(drive) || $0.right.isOn(drive)) && $0.left.locate(drives) != nil && $0.right.locate(drives) != nil }
    }
}
