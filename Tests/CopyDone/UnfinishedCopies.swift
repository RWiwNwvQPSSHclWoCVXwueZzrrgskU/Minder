import Foundation

/// Enough to carry on with a copy after the app or the Mac has restarted.
struct UnfinishedCopy: Codable, Equatable {
    var number: Int
    var sources: [String]
    var destination: String
    var hadStarted: Bool      // false if nothing had been copied yet
    var startedAt: Date
    var saveChecksums: Bool?  // missing in copies remembered by Copy Done 1.0
    var runs: [UUID]?         // name its temporary files; missing before Copy Done 1.3.5
    var volumes: [String: String]?   // which drive each path was on; missing before Copy Done 1.4
}

/// Keeps the list of unfinished copies in a small file.
struct UnfinishedCopies {
    let file: URL

    static var standard: UnfinishedCopies {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return UnfinishedCopies(file: folder.appendingPathComponent("Copy Done/unfinished.json"))
    }

    func load() -> [UnfinishedCopy] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        return (try? JSONDecoder().decode([UnfinishedCopy].self, from: data)) ?? []
    }

    func save(_ copies: [UnfinishedCopy]) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try JSONEncoder().encode(copies).write(to: file, options: .atomic)
        } catch {
            NSLog("Copy Done could not save its unfinished copies: %@", error.localizedDescription)
        }
    }
}
