import Foundation

/// A folder and everything it takes up.
final class SpaceNode {
    let name: String
    weak var parent: SpaceNode?
    var children: [SpaceNode] = []
    var bytes: Int64 = 0
    var files = 0
    init(_ name: String, _ parent: SpaceNode?) { self.name = name; self.parent = parent }
    var path: String { parent.map { Disk.join($0.path, name) } ?? name }
}

/// Adds up folder sizes. Stays on one drive, and counts a file with two names once.
struct SpaceScanner {
    var progress: (Int, Int64) -> Void = { _, _ in }
    var cancelled: () -> Bool = { false }
    /// The startup disk is really two volumes shown as one, and these would count things twice.
    private static let skipped: Set<String> = ["/System/Volumes", "/Volumes", "/dev", "/net", "/home"]

    func run(_ root: String) -> (tree: SpaceNode, unreadable: [String])? {
        guard let info = DiskInfo(root), info.kind == .folder else { return nil }
        var devices: Set<UInt64> = [info.device]
        if root == "/", let data = DiskInfo("/System/Volumes/Data") { devices.insert(data.device) }
        let top = SpaceNode(root, nil)
        var seen = Set<String>(), unreadable: [String] = [], count = 0, bytes: Int64 = 0
        fill(top, root, devices, &seen, &unreadable, &count, &bytes)
        return cancelled() ? nil : (top, unreadable)
    }

    private func fill(_ node: SpaceNode, _ path: String, _ devices: Set<UInt64>, _ seen: inout Set<String>,
                      _ unreadable: inout [String], _ count: inout Int, _ bytes: inout Int64) {
        if cancelled() { return }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { unreadable.append(path); return }
        for n in names {
            let p = Disk.join(path, n)
            guard let i = DiskInfo(p), devices.contains(i.device) else { continue }
            if i.kind == .folder {
                if Self.skipped.contains(p) { continue }
                let child = SpaceNode(n, node)
                child.bytes = i.allocated
                fill(child, p, devices, &seen, &unreadable, &count, &bytes)
                node.children.append(child)
                node.bytes += child.bytes; node.files += child.files
            } else {
                count += 1
                if count % 1000 == 0 { progress(count, bytes) }
                node.files += 1
                if i.allocated > 0 && !seen.insert(i.id).inserted { continue }
                node.bytes += i.allocated; bytes += i.allocated
            }
        }
        node.children.sort { $0.bytes > $1.bytes }
    }
}
