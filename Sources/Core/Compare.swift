import Foundation

struct CompareRow {
    enum State { case onlyLeft, onlyRight, newerLeft, newerRight, different, clash }
    struct Side { var bytes: Int64 = 0; var files = 0; var modified = 0.0 }
    /// Where the item is, or would go, below each folder. Spellings can differ in case or accents.
    let leftPath: String, rightPath: String
    let isFolder: Bool
    let left: Side?, right: Side?
    let state: State
}

struct CompareResult {
    var rows: [CompareRow] = []
    var same = 0
    var unreadable: [String] = []
    var failure: String?
    var cancelled = false
}

enum CompareDirection: Int { case toRight, toLeft, both }

extension CompareRow {
    /// Which way this item would be copied, and whether to tick it to begin with.
    /// Anything that would replace a newer file starts unticked.
    func flow(_ d: CompareDirection) -> (toRight: Bool, ticked: Bool)? {
        switch (state, d) {
        case (.clash, _): return nil
        case (.onlyLeft, .toRight), (.onlyLeft, .both), (.newerLeft, .toRight), (.newerLeft, .both): return (true, true)
        case (.onlyRight, .toLeft), (.onlyRight, .both), (.newerRight, .toLeft), (.newerRight, .both): return (false, true)
        case (.newerRight, .toRight), (.different, .toRight): return (true, false)
        case (.newerLeft, .toLeft), (.different, .toLeft): return (false, false)
        default: return nil
        }
    }
    var replaces: Bool { left != nil && right != nil }
}

/// Finds what differs between two folders. Only reads.
struct FolderComparer {
    var contents = false                                    // compare bytes, not just size and date
    var isPackage: (String) -> Bool = { _ in false }        // apps and libraries are treated as one item
    var progress: (Int, String) -> Void = { _, _ in }
    var cancelled: () -> Bool = { false }
    private static let tolerance = 2.0                      // FAT drives keep dates to 2 seconds

    func run(_ left: String, _ right: String) -> CompareResult {
        var r = CompareResult()
        for p in [left, right] where Disk.names(p) == nil {
            r.failure = "“\((p as NSString).lastPathComponent)” can’t be read. Is the drive still connected?"
            return r
        }
        var seen = 0
        walk(left, right, "", "", &r, &seen)
        r.cancelled = cancelled()
        return r
    }

    private func key(_ s: String) -> String { s.precomposedStringWithCanonicalMapping.lowercased() }

    private func walk(_ L: String, _ R: String, _ lp: String, _ rp: String, _ out: inout CompareResult, _ seen: inout Int) {
        if cancelled() { return }
        guard let ln = Disk.names(Disk.join(L, lp)) else { out.unreadable.append(Disk.join(L, lp)); return }
        guard let rn = Disk.names(Disk.join(R, rp)) else { out.unreadable.append(Disk.join(R, rp)); return }
        // Exact names pair up first, then ones that differ only in case or accents.
        var rest = Set(rn), pairs: [(String?, String?)] = []
        var later: [String] = []
        for n in ln { if rest.remove(n) != nil { pairs.append((n, n)) } else { later.append(n) } }
        var byKey: [String: String] = [:]
        for n in rest { byKey[key(n)] = n }
        for n in later {
            if let m = byKey.removeValue(forKey: key(n)) { rest.remove(m); pairs.append((n, m)) } else { pairs.append((n, nil)) }
        }
        for n in rest { pairs.append((nil, n)) }
        pairs.sort { ($0.0 ?? $0.1!).localizedStandardCompare($1.0 ?? $1.1!) == .orderedAscending }

        for (l, r) in pairs {
            if cancelled() { return }
            seen += 1
            progress(seen, l ?? r!)
            let a = Disk.join(lp, l ?? r!), b = Disk.join(rp, r ?? l!)
            let A = Disk.join(L, a), B = Disk.join(R, b)
            let ai = l == nil ? nil : DiskInfo(A), bi = r == nil ? nil : DiskInfo(B)
            // It was listed a moment ago, so failing to read it doesn't mean it's missing.
            if l != nil && ai == nil { out.unreadable.append(A); continue }
            if r != nil && bi == nil { out.unreadable.append(B); continue }
            func row(_ s: CompareRow.State, _ x: CompareRow.Side?, _ y: CompareRow.Side?) {
                out.rows.append(CompareRow(leftPath: a, rightPath: b, isFolder: (ai ?? bi)!.kind == .folder, left: x, right: y, state: s))
            }
            guard let ai else { if bi!.kind != .other { row(.onlyRight, nil, tally(B, bi!, &out)) }; continue }
            guard let bi else { if ai.kind != .other { row(.onlyLeft, tally(A, ai, &out), nil) }; continue }
            if ai.kind != bi.kind { row(.clash, tally(A, ai, &out), tally(B, bi, &out)); continue }

            switch ai.kind {
            case .folder where !isPackage(A) && !isPackage(B): walk(L, R, a, b, &out, &seen)
            case .folder:
                var inside = CompareResult(), count = 0
                walk(A, B, "", "", &inside, &count)
                out.unreadable += inside.unreadable
                if !inside.unreadable.isEmpty { continue }
                if inside.rows.isEmpty { out.same += 1 } else {
                    let x = tally(A, ai, &out), y = tally(B, bi, &out)
                    row(newer(x.modified, y.modified), x, y)
                }
            case .link:
                let fm = FileManager.default
                if (try? fm.destinationOfSymbolicLink(atPath: A)) == (try? fm.destinationOfSymbolicLink(atPath: B)) { out.same += 1 }
                else { row(newer(ai.modified, bi.modified), side(ai), side(bi)) }
            case .file:
                if ai.size == bi.size {
                    if contents && !ai.cloudOnly && !bi.cloudOnly {
                        guard let same = Disk.sameContents(A, B, cancelled: cancelled) else {
                            if !cancelled() { out.unreadable.append(A) }
                            continue
                        }
                        if same { out.same += 1; continue }
                    } else if abs(ai.modified - bi.modified) <= Self.tolerance { out.same += 1; continue }
                }
                row(newer(ai.modified, bi.modified), side(ai), side(bi))
            case .other: break
            }
        }
    }

    private func newer(_ l: Double, _ r: Double) -> CompareRow.State {
        abs(l - r) <= Self.tolerance ? .different : l > r ? .newerLeft : .newerRight
    }
    private func side(_ i: DiskInfo) -> CompareRow.Side { .init(bytes: i.kind == .file ? i.size : 0, files: 1, modified: i.modified) }
    private func tally(_ path: String, _ info: DiskInfo, _ out: inout CompareResult) -> CompareRow.Side {
        guard info.kind == .folder else { return side(info) }
        var total = CompareRow.Side(modified: info.modified), newest = 0.0
        if cancelled() { return total }
        guard let names = Disk.names(path) else { out.unreadable.append(path); return total }
        for n in names {
            guard let i = DiskInfo(path + "/" + n) else { continue }
            let s = tally(path + "/" + n, i, &out)
            total.bytes += s.bytes; total.files += s.files; newest = max(newest, s.modified)
        }
        if newest > 0 { total.modified = newest }      // the newest file inside says more than the folder's own date
        return total
    }
}

extension CopyRecord {
    /// Items for a sync: names are paths below the destination, so one copy can
    /// reach many folders. An item being updated keeps its old version until the end.
    static func syncItems(_ rows: [CompareRow], from: String, to: String, toRight: Bool, exists: (URL) -> Bool) -> [CopyItem] {
        var claimed = Set(rows.map { (toRight ? $0.rightPath : $0.leftPath).lowercased() })
        return rows.map { row in
            let source = Disk.join(from, toRight ? row.leftPath : row.rightPath)
            let final = toRight ? row.rightPath : row.leftPath
            var working = final
            if row.replaces {
                let parent = (final as NSString).deletingLastPathComponent, name = (final as NSString).lastPathComponent
                working = Disk.join(parent, Naming.numbered(name, isDirectory: false) {
                    let candidate = Disk.join(parent, $0)
                    return $0 == name || claimed.contains(candidate.lowercased()) || exists(URL(fileURLWithPath: Disk.join(to, candidate)))
                })
                claimed.insert(working.lowercased())
            }
            return CopyItem(source: source, finalName: final, workingName: working)
        }
    }
}
