import AppKit
import SwiftUI

/// Runs Name Fixer's check before a copy, and opens its window.
@MainActor
enum NameCheck {
    private static let defaults = UserDefaults.standard
    static var isOn: Bool {
        get { defaults.object(forKey: "checkNames") == nil ? true : defaults.bool(forKey: "checkNames") }
        set { defaults.set(newValue, forKey: "checkNames") }
    }
    /// Remembered from the window's "Check Windows rules too".
    static var windowsRules: Bool {
        get { defaults.object(forKey: "windowsRules") == nil ? true : defaults.bool(forKey: "windowsRules") }
        set { defaults.set(newValue, forKey: "windowsRules") }
    }
    private static var windows: [NameFixerWindow] = []
    static func closed(_ w: NameFixerWindow) { windows.removeAll { $0 === w } }

    /// A drive's own top folder must never be offered for renaming.
    nonisolated static func isDrive(_ path: String) -> Bool {
        path == "/" || (path as NSString).deletingLastPathComponent == "/Volumes"
    }

    static func review(_ urls: [URL]) {
        var options = Options(); options.windows = windowsRules
        let items = urls.filter { $0.path != "/" && $0 != Places.volumesFolder }
        guard !items.isEmpty else { return NSSound.beep() }
        show(NameFixerModel(roots: items.map(\.path), options: options))
    }

    private static func show(_ model: NameFixerModel) {
        model.onRename = { FileOps.shared.changed() }
        let w = NameFixerWindow(model)
        windows.append(w)
        w.window.makeKeyAndOrderFront(nil)
    }

    /// `thenCopies` is false when the copy can't follow a rename, as with a comparison:
    /// there, reviewing the names ends it, and you compare again afterwards.
    ///
    /// Calls `go` with the items to copy: straight away, after a clean check, or once you say so.
    static func beforeCopy(_ sources: [URL], into folder: URL, move: Bool, thenCopies: Bool = true, go: @escaping ([URL]) -> Void) {
        let here = FileOps.device(folder.resolvingSymlinksInPath())
        // Names already on the drive are fine there.
        let coming = sources.filter { FileOps.device($0) != here }
        guard isOn, !coming.isEmpty, let type = fussyDriveType(folder) else { return go(sources) }

        var options = Options()
        options.windows = windowsRules
        let place = folder.standardizedFileURL.pathComponents.dropFirst(3)      // after "/", "Volumes" and the drive
        options.destination = place.joined(separator: "/")
        let drive = folder.standardizedFileURL.pathComponents.dropFirst(2).first ?? folder.lastPathComponent
        let flag = StopFlag()
        let panel = ProgressPanel(title: "Checking names", count: 1, canStop: true) { flag.stop() }
        panel.update("Checking names before copying to “\(drive)”")
        panel.showSoon()
        let checked = options, paths = sources.map(\.path)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = scanSelection(paths, options: checked, cancelled: { flag.isSet })
            DispatchQueue.main.async {
                panel.finish()
                if flag.isSet { return }        // Stop here means don't copy
                if result.items.isEmpty { return go(sources) }
                ask(result, checked, paths, drive: drive, type: type, move: move, thenCopies: thenCopies, go: go)
            }
        }
    }

    private static func ask(_ result: ScanResult, _ options: Options, _ paths: [String], drive: String, type: String, move: Bool, thenCopies: Bool, go: @escaping ([URL]) -> Void) {
        let n = result.items.count
        let counts = Issue.allCases.compactMap { issue -> String? in
            let c = result.items.filter { $0.issues.contains(issue) }.count
            return c == 0 ? nil : "\(c) × \(issue.rawValue)"
        }
        let alert = NSAlert()
        alert.messageText = n == 1 ? "1 name could cause trouble on “\(drive)”" : "\(n) names could cause trouble on “\(drive)”"
        alert.informativeText = "This is \(type == "exfat" ? "an exFAT" : type == "ntfs" ? "an NTFS" : "a FAT") drive.\n\n" + counts.joined(separator: "\n")
            + "\n\nReviewing lets you rename the originals, one at a time. Nothing is renamed until you approve it."
            + (thenCopies ? "" : " Compare the folders again afterwards.")
        alert.addButton(withTitle: "Review Names…")
        alert.addButton(withTitle: move ? "Move Anyway" : "Copy Anyway")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let model = NameFixerModel(roots: paths, options: options, result: result)
            if thenCopies { model.copyNow = { [weak model] roots in
                windows.first { $0.model === model }?.window.close()
                go(roots.map { URL(fileURLWithPath: $0) })
            } }
            show(model)
        case .alertSecondButtonReturn: go(paths.map { URL(fileURLWithPath: $0) })
        default: break
        }
    }

    /// "exfat", "msdos" or "ntfs", or nil for drives that take any Mac name.
    private static func fussyDriveType(_ folder: URL) -> String? {
        var volume = statfs()
        guard statfs(folder.path, &volume) == 0 else { return nil }
        let type = withUnsafeBytes(of: &volume.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }.lowercased()
        return ["exfat", "msdos", "ntfs"].first { type.contains($0) }
    }
}

final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func stop() { lock.lock(); value = true; lock.unlock() }
}

@MainActor
final class NameFixerWindow: NSObject, NSWindowDelegate {
    let model: NameFixerModel
    let window: NSWindow
    init(_ model: NameFixerModel) {
        self.model = model
        window = NSWindow(contentViewController: NSHostingController(rootView: NameFixerView().environmentObject(model).frame(minWidth: 860, minHeight: 500)))
        super.init()
        window.title = "Name Fixer"
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 940, height: 580))
        window.center()
        window.delegate = self
    }
    func windowWillClose(_ notification: Notification) { NameCheck.closed(self) }
}
