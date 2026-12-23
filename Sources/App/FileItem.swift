import AppKit

enum SortKey: String { case name, modified, size, kind }

final class FileItem: NSObject {
    let url: URL
    let name: String
    let isFolder: Bool          // a folder you can go into (so not an app or other package)
    let isDirectory: Bool
    let isHiddenFile: Bool
    let size: Int64?
    let modified: Date?
    let kind: String
    let tags: [String]

    static let keys: Set<URLResourceKey> = [
        .localizedNameKey, .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isHiddenKey,
        .fileSizeKey, .contentModificationDateKey, .localizedTypeDescriptionKey, .tagNamesKey
    ]

    init(url: URL) {
        self.url = url
        let v = try? url.resourceValues(forKeys: Self.keys)
        var directory = v?.isDirectory ?? false
        if v?.isSymbolicLink == true {
            var isDir: ObjCBool = false
            directory = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }
        isDirectory = directory
        isFolder = directory && !(v?.isPackage ?? false)
        // Folders get their localised name; files always show their full name with extension.
        name = isFolder ? (v?.localizedName ?? Naming.toDisplay(url.lastPathComponent)) : Naming.toDisplay(url.lastPathComponent)
        isHiddenFile = v?.isHidden ?? false
        size = directory ? nil : v?.fileSize.map(Int64.init)
        modified = v?.contentModificationDate
        kind = v?.localizedTypeDescription ?? ""
        tags = v?.tagNames ?? []
    }

    var icon: NSImage { NSWorkspace.shared.icon(forFile: url.path) }
    var sizeText: String { size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "--" }
    var dateText: String { modified.map { Self.dates.string(from: $0) } ?? "--" }

    private static let dates: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium; f.timeStyle = .short; f.doesRelativeDateFormatting = true
        return f
    }()

    static func list(_ folder: URL, showHidden: Bool) throws -> [FileItem] {
        let options: FileManager.DirectoryEnumerationOptions = showHidden ? [] : [.skipsHiddenFiles]
        if Places.isBin(folder) {
            var all = try contents(folder, options)
            for extra in Places.volumeBins() { all += (try? contents(extra, options)) ?? [] }
            return all.map(FileItem.init)
        }
        return try contents(folder, options).map(FileItem.init)
    }

    private static func contents(_ folder: URL, _ options: FileManager.DirectoryEnumerationOptions) throws -> [URL] {
        // contentsOfDirectory doesn't follow a symlink given as the folder itself.
        try FileManager.default.contentsOfDirectory(at: folder.resolvingSymlinksInPath(),
                                                    includingPropertiesForKeys: Array(keys), options: options)
            .filter { $0.lastPathComponent != ".DS_Store" }
    }

    static func sorted(_ items: [FileItem], by key: SortKey, ascending: Bool, foldersFirst: Bool) -> [FileItem] {
        func order(_ a: FileItem, _ b: FileItem) -> ComparisonResult {
            switch key {
            case .name: return a.name.localizedStandardCompare(b.name)
            case .kind: return a.kind.localizedStandardCompare(b.kind)
            case .size:
                let x = a.size ?? -1, y = b.size ?? -1
                return x == y ? .orderedSame : (x < y ? .orderedAscending : .orderedDescending)
            case .modified: return (a.modified ?? .distantPast).compare(b.modified ?? .distantPast)
            }
        }
        return items.sorted { a, b in
            if foldersFirst && a.isFolder != b.isFolder { return a.isFolder }
            let r = order(a, b)
            if r == .orderedSame { return a.name.localizedStandardCompare(b.name) == .orderedAscending }
            return ascending ? r == .orderedAscending : r == .orderedDescending
        }
    }
}

enum Places {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let bin = home.appendingPathComponent(".Trash", isDirectory: true)
    static let iCloud = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
    static let volumesFolder = URL(fileURLWithPath: "/Volumes", isDirectory: true)

    static func isBin(_ url: URL) -> Bool { Paths.sameFolder(url, bin) }
    static func isInBin(_ url: URL) -> Bool {
        Paths.isInside(url, bin) || url.pathComponents.contains(".Trashes")
    }

    static func volumes() -> [URL] {
        FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeLocalizedNameKey],
                                              options: [.skipHiddenVolumes]) ?? []
    }
    static func volumeBins() -> [URL] {
        volumes().filter { $0.path != "/" }
            .map { $0.appendingPathComponent(".Trashes/\(getuid())", isDirectory: true) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }
    /// Dropbox, Google Drive, OneDrive and so on.
    static func cloudFolders() -> [URL] {
        let folder = home.appendingPathComponent("Library/CloudStorage", isDirectory: true)
        var found = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        let old = home.appendingPathComponent("Dropbox", isDirectory: true)
        if !found.contains(where: { $0.lastPathComponent.hasPrefix("Dropbox") }),
           FileManager.default.fileExists(atPath: old.path) { found.append(old) }
        return found.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    static func defaultFavourites() -> [String] {
        func h(_ s: String) -> String { home.appendingPathComponent(s).path }
        var list = [h("Documents"), h("Music"), h("Movies")]
        if let dropbox = cloudFolders().first(where: { $0.lastPathComponent.hasPrefix("Dropbox") }) { list.append(dropbox.path) }
        list += [h("Pictures"), "/Applications", h("Desktop"), h("Downloads")]
        return list.filter { FileManager.default.fileExists(atPath: $0) }
    }
    static func displayName(_ url: URL) -> String {
        if isBin(url) { return "Bin" }
        if url == iCloud { return "iCloud Drive" }
        if url.path == "/Volumes" { return Host.current().localizedName ?? "Computer" }
        return FileManager.default.displayName(atPath: url.path)
    }
}

/// One folder, two side by side, or two as tabs.
enum WindowLayout: String, CaseIterable { case single, panes, tabs }

/// Settings shared by every pane and window.
enum Prefs {
    private static let d = UserDefaults.standard
    static let sidebar = SidebarStore(defaults: .standard, initial: Places.defaultFavourites())
    static var showHidden: Bool {
        get { d.bool(forKey: "showHidden") } set { d.set(newValue, forKey: "showHidden") }
    }
    static var foldersFirst: Bool {
        get { d.bool(forKey: "foldersFirst") } set { d.set(newValue, forKey: "foldersFirst") }
    }
    static var layout: WindowLayout {
        get {
            if let saved = d.string(forKey: "layout").flatMap(WindowLayout.init) { return saved }
            // Before 0.9 this was a yes or no.
            return d.object(forKey: "twoPanes") == nil || d.bool(forKey: "twoPanes") ? .panes : .single
        }
        set { d.set(newValue.rawValue, forKey: "layout") }
    }
    static func string(_ key: String) -> String? { d.string(forKey: key) }
    static func set(_ value: String, _ key: String) { d.set(value, forKey: key) }
}
