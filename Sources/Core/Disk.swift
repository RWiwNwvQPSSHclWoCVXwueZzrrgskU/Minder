import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Facts about one item, without following a link.
struct DiskInfo {
    enum Kind { case file, folder, link, other }
    let kind: Kind
    let size: Int64
    let allocated: Int64        // what it really takes up
    let modified: Double
    let device: UInt64
    let inode: UInt64
    let cloudOnly: Bool         // reading it would download it

    init?(_ path: String) {
        var s = stat()
        guard lstat(path, &s) == 0 else { return nil }
        switch s.st_mode & S_IFMT {
        case S_IFREG: kind = .file
        case S_IFDIR: kind = .folder
        case S_IFLNK: kind = .link
        default: kind = .other
        }
        size = Int64(s.st_size)
        allocated = Int64(s.st_blocks) * 512
        device = UInt64(truncatingIfNeeded: s.st_dev)
        inode = UInt64(s.st_ino)
        #if canImport(Darwin)
        modified = Double(s.st_mtimespec.tv_sec) + Double(s.st_mtimespec.tv_nsec) / 1e9
        cloudOnly = s.st_flags & 0x4000_0000 != 0       // SF_DATALESS
        #else
        modified = Double(s.st_mtim.tv_sec) + Double(s.st_mtim.tv_nsec) / 1e9
        cloudOnly = false
        #endif
    }
    var id: String { "\(device):\(inode)" }
}

enum Disk {
    /// Kept by macOS or Windows for itself, on every drive.
    private static let system: Set<String> = [".DS_Store", ".Spotlight-V100", ".Trashes", ".fseventsd", ".DocumentRevisions-V100",
                                              ".TemporaryItems", "$RECYCLE.BIN", "System Volume Information"]

    static func join(_ a: String, _ b: String) -> String { a.isEmpty ? b : a.hasSuffix("/") ? a + b : a + "/" + b }

    /// The names worth comparing, or nil if the folder can't be read. An unreadable
    /// folder must never be mistaken for an empty one.
    static func names(_ folder: String) -> [String]? {
        guard let all = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return nil }
        let present = Set(all)
        return all.filter { n in
            !system.contains(n) && !(n.hasPrefix("._") && present.contains(String(n.dropFirst(2))))
                && !(n.hasPrefix(".copydone-") && n.hasSuffix(".partial"))
        }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Compares two files byte for byte. Nil if either can't be read, or if it was stopped.
    static func sameContents(_ a: String, _ b: String, cancelled: () -> Bool = { false }) -> Bool? {
        let x = open(a, O_RDONLY | O_NOFOLLOW), y = open(b, O_RDONLY | O_NOFOLLOW)
        defer { if x >= 0 { close(x) }; if y >= 0 { close(y) } }
        guard x >= 0, y >= 0 else { return nil }
        #if canImport(Darwin)
        _ = fcntl(x, F_NOCACHE, 1); _ = fcntl(y, F_NOCACHE, 1)
        #endif
        let size = 1024 * 1024
        let p = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16_384)
        let q = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16_384)
        defer { p.deallocate(); q.deallocate() }
        func fill(_ f: Int32, _ to: UnsafeMutableRawPointer) -> Int? {
            var total = 0
            while total < size {
                let n = read(f, to + total, size - total)
                if n < 0 { if errno == EINTR { continue }; return nil }
                if n == 0 { break }
                total += n
            }
            return total
        }
        while true {
            if cancelled() { return nil }
            guard let n = fill(x, p), let m = fill(y, q) else { return nil }
            if n != m || memcmp(p, q, n) != 0 { return false }
            if n == 0 { return true }
        }
    }
}
