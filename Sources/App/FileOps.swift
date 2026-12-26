import AppKit

/// Everything that changes files. Nothing is overwritten in place: a replaced
/// item goes to the Bin first, so it can always be recovered.
@MainActor
final class FileOps {
    static let shared = FileOps()
    static let didFinish = Notification.Name("MinderFilesChanged")
    let undo = UndoManager()

    struct Done { let source: URL; let result: URL; let replacedInBin: URL? }
    /// Set from the main thread, polled by the worker between items.
    private final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }
    }

    // MARK: Copy and move

    /// Checks the names first if they're going to a drive that is fussy about them.
    func transfer(_ sources: [URL], into folder: URL, move: Bool, window: NSWindow?, done: (([URL]) -> Void)? = nil) {
        NameCheck.beforeCopy(sources, into: folder, move: move) { checked in
            self.transferNow(checked, into: folder, move: move, done: done)
        }
    }

    private func transferNow(_ sources: [URL], into folder: URL, move: Bool, done: (([URL]) -> Void)?) {
        guard let steps = plan(sources, into: folder, move: move), !steps.isEmpty else { return }

        // A move within a drive only renames, so it's instant. Everything else is a
        // real copy, which Copy Done's engine makes and checks.
        let here = Self.device(folder.resolvingSymlinksInPath())
        let isRename: (TransferStep) -> Bool = { move && here != nil && Self.device($0.source) == here }
        let copies = steps.filter { !isRename($0) }
        if !copies.isEmpty { CopyCenter.shared.start(copies, into: folder, move: move, done: done) }
        rename(steps.filter(isRename), done: done)
    }

    /// Asks about anything that is already there. Nil if you chose Stop, or it can't be done.
    func plan(_ sources: [URL], into folder: URL, move: Bool, canSkip: Bool = false) -> [TransferStep]? {
        var remembered: ConflictChoice?
        do {
            return try Transfer.plan(
                sources, into: folder, move: move,
                exists: Self.exists, isDirectory: Self.isRealDirectory,
                ask: { source, canReplace in
                    if let r = remembered, !(r == .replace && !canReplace) { return r }
                    let (choice, all) = self.askConflict(source, folder: folder, canReplace: canReplace, many: sources.count > 1, canSkip: canSkip)
                    if all { remembered = choice }
                    return choice
                })
        } catch { show(error); return nil }
    }

    private func rename(_ steps: [TransferStep], title: String = "Moving", undoName: String = "Move", done: (([URL]) -> Void)?) {
        guard !steps.isEmpty else { return }

        run(title: title, count: steps.count, work: { cancelled, progress in
            var finished: [Done] = []
            for (i, step) in steps.enumerated() {
                if cancelled() { break }
                progress(i, step.source.lastPathComponent)
                do { finished.append(try Self.perform(step)) } catch { return (finished, error) }
            }
            return (finished, nil)
        }, finish: { finished in
            if !finished.isEmpty {
                self.registerUndo(undoName) { self.reverse(finished) }
            }
            done?(finished.map(\.result))
        })
    }

    nonisolated private static func perform(_ step: TransferStep) throws -> Done {
        let fm = FileManager.default
        var old: URL?
        if step.replaces { old = try trashOne(step.destination) }
        do {
            try fm.moveItem(at: step.source, to: step.destination)
        } catch {
            // Put the original back if the move never landed.
            if let old, !exists(step.destination) { try? fm.moveItem(at: old, to: step.destination) }
            throw error
        }
        return Done(source: step.source, result: step.destination, replacedInBin: old)
    }

    private func reverse(_ items: [Done]) {
        run(title: "Undoing", count: items.count, work: { _, progress in
            for (i, item) in items.reversed().enumerated() {
                progress(i, item.result.lastPathComponent)
                do {
                    if Self.exists(item.source) {
                        throw Transfer.Refused(errorDescription: "“\(item.source.lastPathComponent)” is already back in its original folder, so this move can’t be undone.")
                    }
                    try FileManager.default.moveItem(at: item.result, to: item.source)
                    if let old = item.replacedInBin { try FileManager.default.moveItem(at: old, to: item.result) }
                } catch { return ([], error) }
            }
            return ([], nil)
        }, finish: { _ in })
    }

    /// Undoes a checked copy, or a move between drives, which is a checked copy
    /// followed by moving the originals to the Bin.
    func registerCopyUndo(_ items: [LandedCopy], move: Bool) {
        guard !items.isEmpty else { return }
        registerUndo(move ? "Move" : "Copy") {
            self.run(title: "Undoing", count: items.count, work: { _, progress in
                for (i, item) in items.enumerated() {
                    progress(i, item.result.lastPathComponent)
                    do {
                        // The original comes back first, so there is never a moment without either.
                        if let binned = item.originalInBin { try FileManager.default.moveItem(at: binned, to: item.source) }
                        _ = try Self.trashOne(item.result)
                        if let old = item.replacedInBin { try FileManager.default.moveItem(at: old, to: item.result) }
                    } catch { return ([], error) }
                }
                return ([], nil)
            }, finish: { _ in })
        }
    }

    /// Which drive something is on, without following a symlink.
    nonisolated static func device(_ url: URL) -> Int? {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.systemNumber] as? NSNumber)?.intValue
    }

    // MARK: Bin

    func trash(_ urls: [URL]) {
        run(title: "Moving to Bin", count: urls.count, work: { cancelled, progress in
            var finished: [Done] = []
            for (i, url) in urls.enumerated() {
                if cancelled() { break }
                progress(i, url.lastPathComponent)
                do { finished.append(Done(source: url, result: try Self.trashOne(url), replacedInBin: nil)) }
                catch { return (finished, error) }
            }
            return (finished, nil)
        }, finish: { finished in
            if !finished.isEmpty { self.registerUndo("Move to Bin") { self.reverse(finished) } }
        })
    }

    nonisolated static func trashOne(_ url: URL) throws -> URL {
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        guard let landed = result as URL? else {
            throw Transfer.Refused(errorDescription: "“\(url.lastPathComponent)” was moved to the Bin, but macOS didn’t say where it went.")
        }
        if !Places.isInBin(url) { binLog.record(original: url, binned: landed) }
        return landed
    }

    // Beside the unfinished copies, in the folder with the app's earlier name.
    nonisolated static let binLog = BinLog(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Mfinder/bin.jsonl"))

    /// Puts things back where they were before Minder binned them. For anything else, or if
    /// that folder isn't there now, it asks where they should go.
    func putBack(_ urls: [URL]) {
        let known = urls.map { (binned: $0, original: Self.binLog.original(of: $0)) }
        let coming = Set(known.compactMap { $0.original?.path })
        var ready: [(binned: URL, original: URL)] = [], homeless: [URL] = []
        for (binned, original) in known {
            guard let original else { homeless.append(binned); continue }
            let parent = original.deletingLastPathComponent().resolvingSymlinksInPath()
            let here = Self.isRealDirectory(parent) && Self.device(parent) == Self.device(binned)
            if here || coming.contains(original.deletingLastPathComponent().path) { ready.append((binned, original)) } else { homeless.append(binned) }
        }
        var remembered: ConflictChoice?
        guard let steps = PutBack.plan(ready, exists: Self.exists, isDirectory: Self.isRealDirectory, ask: { original in
            if let remembered { return remembered }
            let (choice, all) = self.askConflict(original, folder: original.deletingLastPathComponent(), canReplace: true, many: ready.count > 1)
            if all { remembered = choice }
            return choice
        }) else { return }
        rename(steps, title: "Putting back", undoName: "Put Back", done: nil)
        if !homeless.isEmpty { chooseHome(for: homeless) }
    }

    private func chooseHome(for urls: [URL]) {
        let one = urls.count == 1
        let alert = NSAlert()
        alert.messageText = one ? "Where should “\(Naming.toDisplay(urls[0].lastPathComponent))” go?" : "Where should \(urls.count) items go?"
        alert.informativeText = "Minder doesn’t know where \(one ? "it" : "they") came from, or that folder isn’t there now. It only remembers what Minder 1.4 or later moved to the Bin."
        alert.addButton(withTitle: "Choose Folder…"); alert.addButton(withTitle: "Leave in Bin")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.prompt = "Put Here"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        guard !Places.isInBin(folder) else { return NSSound.beep() }
        transfer(urls, into: folder, move: true, window: nil)
    }

    func deleteForever(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let what = urls.count == 1 ? "“\(Naming.toDisplay(urls[0].lastPathComponent))”" : "\(urls.count) items"
        guard confirm("Permanently delete \(what)?", "This can’t be undone.", button: "Delete") else { return }
        remove(urls)
    }

    func emptyBin() {
        do {
            let items = try FileItem.list(Places.bin, showHidden: true).map(\.url)
            guard !items.isEmpty else { return NSSound.beep() }
            guard confirm("Permanently delete the \(items.count) item\(items.count == 1 ? "" : "s") in the Bin?",
                          "This includes the bins on your connected drives. It can’t be undone.", button: "Empty Bin") else { return }
            remove(items)
        } catch { show(error) }
    }

    private func remove(_ urls: [URL]) {
        run(title: "Deleting", count: urls.count, work: { cancelled, progress in
            for (i, url) in urls.enumerated() {
                if cancelled() { break }
                progress(i, url.lastPathComponent)
                do { try FileManager.default.removeItem(at: url) } catch { return ([], error) }
            }
            return ([], nil)
        }, finish: { _ in self.undo.removeAllActions() })
    }

    // MARK: Small operations

    func newFolder(in folder: URL) -> URL? {
        let name = Naming.numbered("untitled folder", isDirectory: true) { Self.exists(folder.appendingPathComponent($0)) }
        let url = folder.appendingPathComponent(name, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            registerUndo("New Folder") { self.trash([url]) }
            changed(); return url
        } catch { show(error); return nil }
    }

    func rename(_ url: URL, to typed: String) -> URL? {
        let name = Naming.toDisk(typed)
        guard name != url.lastPathComponent else { return nil }
        if let problem = Naming.problem(with: name) { show(Transfer.Refused(errorDescription: problem)); return nil }
        let target = url.deletingLastPathComponent().appendingPathComponent(name)
        if Self.exists(target) && !Paths.same(url, target) {   // changing only the case is fine
            show(Transfer.Refused(errorDescription: "“\(typed)” already exists here. Choose a different name.")); return nil
        }
        do {
            try FileManager.default.moveItem(at: url, to: target)
            let old = Naming.toDisplay(url.lastPathComponent)
            registerUndo("Rename") { _ = self.rename(target, to: old) }
            changed(); return target
        } catch { show(error); return nil }
    }

    func batchRename(_ steps: [RenameStep], count: Int) -> Bool {
        do { try BatchRename.run(steps) { try FileManager.default.moveItem(atPath: $0, toPath: $1) } } catch { show(error); changed(); return false }
        registerUndo("Rename of \(count) \(count == 1 ? "Item" : "Items")") { _ = self.batchRename(BatchRename.undo(steps), count: count) }
        changed(); return true
    }

    func duplicate(_ urls: [URL], window: NSWindow?, done: @escaping ([URL]) -> Void) {
        guard let folder = urls.first?.deletingLastPathComponent() else { return }
        transfer(urls, into: folder, move: false, window: window, done: done)
    }

    func makeAlias(_ urls: [URL], in folder: URL) {
        for url in urls {
            let name = Naming.numbered(url.lastPathComponent + " alias", isDirectory: true) { Self.exists(folder.appendingPathComponent($0)) }
            do {
                let data = try url.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
                try URL.writeBookmarkData(data, to: folder.appendingPathComponent(name))
            } catch { show(error); break }
        }
        changed()
    }

    func compress(_ urls: [URL], in folder: URL) {
        guard let first = urls.first else { return }
        let base = urls.count == 1 ? first.lastPathComponent + ".zip" : "Archive.zip"
        let target = folder.appendingPathComponent(Naming.numbered(base, isDirectory: false) { Self.exists(folder.appendingPathComponent($0)) })
        let parent = first.deletingLastPathComponent().path
        let single = urls.count == 1
        if !single && urls.contains(where: { $0.deletingLastPathComponent().path != parent }) {
            return show(Transfer.Refused(errorDescription: "Compress items that are in the same folder."))
        }
        run(title: "Compressing", count: 1, work: { _, progress in
            progress(0, target.lastPathComponent)
            let p = Process()
            p.currentDirectoryURL = URL(fileURLWithPath: parent, isDirectory: true)
            if single {   // ditto keeps Mac metadata
                p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                p.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", first.path, target.path]
            } else {
                p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
                p.arguments = ["-qry", target.path] + urls.map { "./" + $0.lastPathComponent }
            }
            do {
                try p.run(); p.waitUntilExit()
                if p.terminationStatus != 0 { throw Transfer.Refused(errorDescription: "The archive couldn’t be completed.") }
            } catch { return ([], error) }
            return ([], nil)
        }, finish: { _ in })
    }

    func toggleTag(_ tag: String, on items: [FileItem]) {
        let remove = items.allSatisfy { $0.tags.contains(tag) }
        for item in items {
            let tags = remove ? item.tags.filter { $0 != tag } : (item.tags.contains(tag) ? item.tags : item.tags + [tag])
            do { try (item.url as NSURL).setResourceValue(tags as NSArray, forKey: .tagNamesKey) } catch { show(error); break }
        }
        changed()
    }

    func eject(_ url: URL) {
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: Error?
            do { try NSWorkspace.shared.unmountAndEjectDevice(at: url) } catch { failure = error }
            let result = failure
            DispatchQueue.main.async { if let result { FileOps.shared.show(result) } }
        }
    }

    // MARK: Plumbing

    /// True for broken symlinks too, which fileExists reports as missing.
    nonisolated static func exists(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }
    nonisolated static func isRealDirectory(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeDirectory
    }

    func changed() { NotificationCenter.default.post(name: Self.didFinish, object: nil) }

    private func registerUndo(_ name: String, _ action: @escaping () -> Void) {
        guard !undo.isUndoing else { return }
        undo.registerUndo(withTarget: self) { _ in action() }
        undo.setActionName(name)
    }

    private func run(title: String, count: Int,
                     work: @escaping @Sendable (_ cancelled: () -> Bool, _ progress: @escaping (Int, String) -> Void) -> ([Done], Error?),
                     finish: @escaping ([Done]) -> Void) {
        let flag = CancelFlag()
        let panel = ProgressPanel(title: title, count: count) { flag.isSet = true }
        panel.showSoon()
        DispatchQueue.global(qos: .userInitiated).async {
            let (finished, error) = work({ flag.isSet }, { index, name in
                DispatchQueue.main.async { panel.update(index, name) }
            })
            DispatchQueue.main.async {
                panel.finish()
                finish(finished)
                FileOps.shared.changed()
                if let error { FileOps.shared.show(error) }
            }
        }
    }

    func show(_ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = error.localizedDescription
        if let more = (error as NSError).localizedRecoverySuggestion { alert.informativeText = more }
        alert.runModal()
    }

    private func confirm(_ title: String, _ text: String, button: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = title; alert.informativeText = text
        alert.addButton(withTitle: button).hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func askConflict(_ source: URL, folder: URL, canReplace: Bool, many: Bool, canSkip: Bool = false) -> (ConflictChoice, Bool) {
        let alert = NSAlert()
        alert.messageText = "“\(Naming.toDisplay(source.lastPathComponent))” already exists in “\(Places.displayName(folder))”."
        alert.informativeText = canReplace ? "If you replace it, the existing item goes to the Bin." : "It can’t be replaced here, but you can keep both."
        var choices: [ConflictChoice] = [.keepBoth]
        alert.addButton(withTitle: "Keep Both")
        if canReplace { alert.addButton(withTitle: "Replace"); choices.append(.replace) }
        if many || canSkip { alert.addButton(withTitle: canSkip && !many ? "Skip This Drive" : "Skip"); choices.append(.skip) }
        alert.addButton(withTitle: "Stop"); choices.append(.stop)
        alert.showsSuppressionButton = many
        alert.suppressionButton?.title = "Do this for all"
        let index = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return (choices.indices.contains(index) ? choices[index] : .stop, alert.suppressionButton?.state == .on)
    }
}

/// Appears only if the work takes more than a moment.
@MainActor
final class ProgressPanel: NSObject {
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 96),
                                styleMask: [.titled, .utilityWindow], backing: .buffered, defer: true)
    private let label = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()
    private let title: String, count: Int
    private let onCancel: () -> Void
    private var isFinished = false

    init(title: String, count: Int, canStop: Bool = false, onCancel: @escaping () -> Void) {
        self.title = title; self.count = count; self.onCancel = onCancel
        super.init()
        panel.title = title
        panel.isReleasedWhenClosed = false
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bar.isIndeterminate = count < 2
        bar.minValue = 0; bar.maxValue = Double(count)
        bar.startAnimation(nil)
        let cancel = NSButton(title: "Stop", target: self, action: #selector(stop(_:)))
        cancel.isHidden = count < 2 && !canStop
        let row = NSStackView(views: [bar, cancel])
        let stack = NSStackView(views: [label, row])
        stack.orientation = .vertical; stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        panel.contentView = stack
        stack.widthAnchor.constraint(equalToConstant: 400).isActive = true
    }
    func showSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, !self.isFinished else { return }
            self.panel.center(); self.panel.orderFront(nil)
        }
    }
    func update(_ index: Int, _ name: String) {
        label.stringValue = count > 1 ? "\(title) \(index + 1) of \(count): \(name)" : "\(title) \(name)"
        bar.doubleValue = Double(index)
    }
    func update(_ text: String) { label.stringValue = text }
    func finish() { isFinished = true; panel.close() }
    @objc private func stop(_ sender: Any?) { onCancel(); label.stringValue = "Stopping after this item…" }
}

/// Calls back when any watched folder gains, loses or renames something.
@MainActor
final class FolderWatcher {
    private var sources: [String: DispatchSourceFileSystemObject] = [:]
    private var pending = false
    private var generation = 0
    private let onChange: () -> Void
    init(onChange: @escaping () -> Void) { self.onChange = onChange }

    func watch(_ urls: [URL]) {
        let wanted = Set(urls.map(\.path))
        for (path, source) in sources where !wanted.contains(path) { source.cancel(); sources[path] = nil }
        for path in wanted where sources[path] == nil {
            let fd = open(path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .delete, .rename], queue: .main)
            let token = generation
            source.setEventHandler { [weak self] in
                DispatchQueue.main.async {
                    guard let self, self.generation == token, self.sources[path] != nil else { return }
                    self.fire()
                }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            sources[path] = source
        }
    }
    private func fire() {
        guard !pending else { return }
        pending = true
        let token = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.generation == token else { return }
            self.pending = false; self.onChange()
        }
    }
    func stop() { generation &+= 1; pending = false; sources.values.forEach { $0.cancel() }; sources = [:] }
}

/// Drag rules, the same as Finder: move within a drive, copy between drives,
/// Option to force a copy, Command to force a move.
@MainActor
enum Drop {
    static func urls(_ info: NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }
    static func operation(_ info: NSDraggingInfo, into folder: URL) -> NSDragOperation {
        let files = urls(info), mask = info.draggingSourceOperationMask
        guard !files.isEmpty else { return [] }
        for f in files where Paths.sameFolder(f, folder) || (FileOps.isRealDirectory(f) && Paths.isInside(folder, f)) { return [] }
        let alreadyHere = files.allSatisfy { Paths.sameFolder($0.deletingLastPathComponent(), folder) }
        if mask == .copy { return .copy }
        if alreadyHere { return [] }
        if Places.isBin(folder) { return mask.contains(.move) ? .move : .generic }
        if mask == .generic { return .generic }
        if mask.contains(.move) && sameVolume(files[0], folder) { return .move }
        return mask.contains(.copy) ? .copy : []
    }
    static func perform(_ info: NSDraggingInfo, into folder: URL, window: NSWindow?) -> Bool {
        let op = operation(info, into: folder)
        guard op != [] else { return false }
        let files = urls(info)
        // Let the drag finish before any question is asked.
        DispatchQueue.main.async {
            if Places.isBin(folder) { FileOps.shared.trash(files) }
            else { FileOps.shared.transfer(files, into: folder, move: op != .copy, window: window) }
        }
        return true
    }
    private static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        func id(_ u: URL) -> NSObject? { (try? u.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject }
        guard let x = id(a), let y = id(b) else { return false }
        return x.isEqual(y)
    }
}
