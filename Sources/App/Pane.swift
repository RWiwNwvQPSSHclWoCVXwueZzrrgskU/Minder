import AppKit
import Quartz

enum ViewMode: String {
    case list, icons, columns, gallery
    /// The order they appear in the toolbar.
    static let order: [ViewMode] = [.icons, .list, .columns, .gallery]
}

/// One browsing pane. The window holds one or two of these, each with its own
/// folder, history, view, sort order and search.
@MainActor
final class PaneController: NSViewController, FileViewHost, NSMenuItemValidation, NSMenuDelegate,
                            @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    var onActivate: ((PaneController) -> Void)?
    var onChange: ((PaneController) -> Void)?
    var otherPane: (() -> PaneController?)?
    /// Brings a pane into view, which matters when they're tabs, and puts the focus in it.
    var switchTo: ((PaneController) -> Void)?
    var layout = WindowLayout.panes
    let tabs = TabStrip.make()
    private var tabsHeight: NSLayoutConstraint!
    /// Closes one of the two tabs (0 or 1) and keeps the other.
    var closeTab: ((Int) -> Void)?
    private var tabClosers: [NSButton] = []
    private var otherWord: String { layout == .tabs ? "Other Tab" : "Other Pane" }
    var openTab: ((URL) -> Void)?

    private(set) var history: History
    private(set) var mode: ViewMode
    private(set) var searchText = ""
    private let slot: String
    private var sortKey: SortKey, ascending: Bool
    private var items: [FileItem] = []
    private var fileView: FileView!
    private var watcher: FolderWatcher!
    private var loadID = 0
    private var search: SearchJob?
    private var pendingSelect: [URL] = [], pendingRename: URL?
    private var isLoading = false
    let clickMenu = NSMenu()

    private let strip = NSView(), titleLabel = NSTextField(labelWithString: ""), header = NSStackView()
    private let body = NSView(), pathBar = NSPathControl(), status = NSTextField(labelWithString: "")
    private let message = NSTextField(wrappingLabelWithString: ""), accessButton = NSButton()

    var location: URL { history.current }
    var selection: [FileItem] { fileView.selection }
    /// Where new and pasted items go: the pane's folder, or the active column's.
    private var workingFolder: URL { fileView.workingFolder ?? location }
    var isSearching: Bool { !searchText.isEmpty }

    init(slot: String, start: URL) {
        self.slot = slot
        history = History(start)
        mode = ViewMode(rawValue: Prefs.string("\(slot).mode") ?? "") ?? .list
        sortKey = SortKey(rawValue: Prefs.string("\(slot).sort") ?? "") ?? .name
        ascending = Prefs.string("\(slot).ascending") != "no"
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: Layout

    override func loadView() {
        let back = NSButton(image: NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Back") ?? NSImage(), target: self, action: #selector(goBack(_:)))
        let forward = NSButton(image: NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Forward") ?? NSImage(), target: self, action: #selector(goForward(_:)))
        let up = NSButton(image: NSImage(systemSymbolName: "chevron.up", accessibilityDescription: "Enclosing folder") ?? NSImage(), target: self, action: #selector(goUp(_:)))
        for b in [back, forward, up] { b.isBordered = false }
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for v in [back, forward, up, titleLabel] as [NSView] { header.addArrangedSubview(v) }
        header.orientation = .horizontal; header.spacing = 10
        header.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        strip.wantsLayer = true

        pathBar.pathStyle = .standard
        pathBar.isEditable = false
        pathBar.focusRingType = .none
        pathBar.target = self; pathBar.action = #selector(pathClicked(_:))
        pathBar.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.font = .systemFont(ofSize: 11); status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        message.alignment = .center; message.textColor = .secondaryLabelColor
        message.isSelectable = false
        accessButton.title = "Open Privacy Settings…"; accessButton.bezelStyle = .rounded
        message.isHidden = true; accessButton.isHidden = true
        accessButton.target = self; accessButton.action = #selector(openPrivacy(_:))

        // A click anywhere on this side makes it the active one, even on a big picture.
        let root = ClickNoticingView()
        root.clicked = { [weak self] in
            guard let self else { return }
            let already = (self.view.window?.firstResponder as? NSView)?.isDescendant(of: self.view) == true
            self.becameActive()
            if !already { self.focus() }
        }
        tabs.isHidden = true
        tabClosers = (0..<2).map { i in
            let b = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close tab") ?? NSImage(),
                             target: self, action: #selector(closeTabClicked(_:)))
            b.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
            b.isBordered = false; b.tag = i; b.isHidden = true
            b.toolTip = "Close this tab and keep the other folder"
            return b
        }
        tabsHeight = tabs.heightAnchor.constraint(equalToConstant: 0)
        let parts: [NSView] = [strip, tabs, header, body, pathBar, status, message, accessButton]
        for v in parts + (tabClosers as [NSView]) {
            v.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(v)
        }
        let top = root.safeAreaLayoutGuide.topAnchor
        NSLayoutConstraint.activate([
            strip.topAnchor.constraint(equalTo: top), strip.heightAnchor.constraint(equalToConstant: 2),
            strip.leadingAnchor.constraint(equalTo: root.leadingAnchor), strip.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            tabs.topAnchor.constraint(equalTo: strip.bottomAnchor, constant: 4), tabsHeight,
            tabs.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10), tabs.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            tabClosers[0].leadingAnchor.constraint(equalTo: tabs.leadingAnchor, constant: 6),
            tabClosers[1].leadingAnchor.constraint(equalTo: tabs.centerXAnchor, constant: 6),
            tabClosers[0].centerYAnchor.constraint(equalTo: tabs.centerYAnchor), tabClosers[1].centerYAnchor.constraint(equalTo: tabs.centerYAnchor),
            tabClosers[0].widthAnchor.constraint(equalToConstant: 20), tabClosers[1].widthAnchor.constraint(equalToConstant: 20),
            tabClosers[0].heightAnchor.constraint(equalToConstant: 20), tabClosers[1].heightAnchor.constraint(equalToConstant: 20),
            header.topAnchor.constraint(equalTo: tabs.bottomAnchor),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor), header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            body.topAnchor.constraint(equalTo: header.bottomAnchor),
            body.leadingAnchor.constraint(equalTo: root.leadingAnchor), body.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            pathBar.topAnchor.constraint(equalTo: body.bottomAnchor, constant: 4),
            pathBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8), pathBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            status.topAnchor.constraint(equalTo: pathBar.bottomAnchor, constant: 2),
            status.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            status.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -16),
            status.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -6),
            message.centerXAnchor.constraint(equalTo: body.centerXAnchor), message.centerYAnchor.constraint(equalTo: body.centerYAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo: body.widthAnchor, constant: -40),
            accessButton.topAnchor.constraint(equalTo: message.bottomAnchor, constant: 10), accessButton.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            root.widthAnchor.constraint(greaterThanOrEqualToConstant: 260)
        ])
        // Nothing here should pull the side narrower to fit what it says.
        for v in [tabs, header, titleLabel, pathBar, status, message] as [NSView] {
            v.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        }
        header.setHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        clickMenu.delegate = self
        watcher = FolderWatcher { [weak self] in self?.reload() }
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(refreshNow(_:)), name: FileOps.didFinish, object: nil)
        nc.addObserver(self, selector: #selector(refreshNow(_:)), name: NSApplication.didBecomeActiveNotification, object: nil)
        installView()
        load(keepState: false)
    }

    private func installView() {
        fileView?.closeView()
        fileView?.root.removeFromSuperview()
        switch mode {
        case .list: fileView = ListFileView(host: self, key: sortKey, ascending: ascending)
        case .icons: fileView = IconFileView(host: self)
        case .columns: fileView = ColumnFileView(host: self)
        case .gallery: fileView = GalleryFileView(host: self)
        }
        let v = fileView.root
        v.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(v)
        NSLayoutConstraint.activate([v.topAnchor.constraint(equalTo: body.topAnchor), v.bottomAnchor.constraint(equalTo: body.bottomAnchor),
                                     v.leadingAnchor.constraint(equalTo: body.leadingAnchor), v.trailingAnchor.constraint(equalTo: body.trailingAnchor)])
    }

    func setLayout(_ new: WindowLayout) {
        layout = new
        tabs.isHidden = new != .tabs
        tabsHeight.constant = new == .tabs ? 26 : 0
        for b in tabClosers { b.isHidden = new != .tabs }
    }
    func showTabs(_ titles: [String], selected: Int) {
        tabs.show(titles, selected: selected)
        for b in tabClosers { b.contentTintColor = b.tag == selected ? .alternateSelectedControlTextColor : .secondaryLabelColor }
    }
    @objc private func closeTabClicked(_ sender: NSButton) { closeTab?(sender.tag) }
    func setActive(_ active: Bool, showStrip: Bool) {
        strip.layer?.backgroundColor = active && showStrip ? NSColor.controlAccentColor.cgColor : NSColor.clear.cgColor
        titleLabel.textColor = active || !showStrip ? .labelColor : .secondaryLabelColor
    }
    func focus() { view.window?.makeFirstResponder(fileView.focusView) }
    func tearDown() {
        loadID &+= 1
        endSearch()
        watcher?.stop(); fileView?.closeView()
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: Loading

    @objc private func refreshNow(_ note: Any?) { reload() }

    func reload() {
        // Don't pull the rug out from under a rename; the commit triggers its own reload.
        if let editor = view.window?.firstResponder as? NSTextView, (editor.delegate as AnyObject?) is NameField { return }
        if isSearching {
            items = items.filter { FileOps.exists($0.url) }.map { FileItem(url: $0.url) }
            present(keepState: true)
        } else { load(keepState: true) }
    }

    private func load(keepState: Bool) {
        loadID &+= 1
        if !keepState {
            // History has already changed. Do not let the previous rows receive commands.
            watcher.stop()
            items = []
            fileView.show([], keepState: false)
            message.isHidden = true
            accessButton.isHidden = true
            updateChrome()
            isLoading = true
            // Most folders open at once, so only say it's loading if it takes a moment.
            let id = loadID
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, self.loadID == id, self.isLoading else { return }
                self.message.stringValue = "Loading…"
                self.message.isHidden = false
            }
        }
        let id = loadID, folder = location, hidden = Prefs.showHidden
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try FileItem.list(folder, showHidden: hidden) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.loadID == id else { return }
                if case .failure = result, !FileManager.default.fileExists(atPath: folder.path), folder.path != "/" {
                    // The folder was deleted or its drive ejected: step out to the nearest one that exists.
                    var parent = folder.deletingLastPathComponent()
                    while !FileManager.default.fileExists(atPath: parent.path) && parent.path != "/" { parent = parent.deletingLastPathComponent() }
                    return self.navigate(parent)
                }
                self.finishLoad(result, keepState: keepState)
            }
        }
    }
    private func finishLoad(_ result: Result<[FileItem], Error>, keepState: Bool) {
        var note = "", denied = false
        isLoading = false
        switch result {
        case .success(let list):
            items = list
            if list.isEmpty { note = Places.isBin(location) ? "The Bin is empty." : "This folder is empty." }
        case .failure(let error):
            items = []
            let e = error as NSError
            denied = e.code == NSFileReadNoPermissionError || (e.userInfo[NSUnderlyingErrorKey] as? NSError)?.code == Int(EPERM)
            note = denied ? "macOS is blocking access to this folder. Turn on Minder under Full Disk Access, then reopen it." : error.localizedDescription
        }
        message.stringValue = note; message.isHidden = note.isEmpty
        accessButton.isHidden = !denied
        present(keepState: keepState)
    }
    private func present(keepState: Bool) {
        items = FileItem.sorted(items, by: sortKey, ascending: ascending, foldersFirst: Prefs.foldersFirst)
        fileView.show(items, keepState: keepState)
        if !pendingSelect.isEmpty { fileView.select(pendingSelect); pendingSelect = [] }
        if let url = pendingRename { pendingRename = nil; fileView.beginRename(FileItem(url: url)) }
        watchedFoldersChanged()
        updateChrome()
    }

    private func updateChrome() {
        titleLabel.stringValue = isSearching ? "Searching “\(Places.displayName(location))”" : Places.displayName(location)
        let selection = self.selection
        pathBar.url = selection.count == 1 ? (selection.first?.url ?? location) : location
        let n = items.count, s = selection.count
        var text = s > 0 ? "\(s) of \(n) selected" : "\(n) item\(n == 1 ? "" : "s")"
        if s > 0 {
            let bytes = selection.compactMap(\.size).reduce(Int64(0)) { sum, next in
                let (value, overflow) = sum.addingReportingOverflow(next)
                return overflow ? Int64.max : value
            }
            if bytes > 0 { text += ", " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        }
        if let free = try? location.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity {
            text += ", " + ByteCountFormatter.string(fromByteCount: Int64(free), countStyle: .file) + " available"
        }
        if let search, search.isRunning { text = "Searching… " + text }
        status.stringValue = text
        onChange?(self)
    }

    // MARK: Navigation

    func navigate(_ url: URL, select: [URL] = []) {
        endSearch()
        pendingSelect = select
        let moved = url.path != location.path
        history.go(url)
        load(keepState: !moved)
    }
    func reveal(_ url: URL) { navigate(url.deletingLastPathComponent(), select: [url]) }

    @objc func goBack(_ sender: Any?) {
        becameActive()
        if isSearching { endSearch(); return load(keepState: false) }
        let from = location
        if history.goBack() { pendingSelect = [from]; load(keepState: false) }
    }
    @objc func goForward(_ sender: Any?) { becameActive(); if history.goForward() { endSearch(); load(keepState: false) } }
    @objc func goUp(_ sender: Any?) {
        becameActive()
        guard location.path != "/" else { return }
        navigate(location.deletingLastPathComponent(), select: [location])
    }
    @objc private func pathClicked(_ sender: Any?) {
        guard let url = pathBar.clickedPathItem?.url else { return }
        becameActive()
        FileOps.isRealDirectory(url) ? navigate(url) : reveal(url)
    }
    @objc func goToPlace(_ sender: NSMenuItem) { if let u = sender.representedObject as? URL { navigate(u) } }
    @objc func goToFolder(_ sender: Any?) {
        guard let text = ask("Go to folder:", value: location.path, button: "Go"), !text.isEmpty else { return }
        let path = (text as NSString).expandingTildeInPath
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : location.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return FileOps.shared.show(Transfer.Refused(errorDescription: "There’s nothing at “\(text)”."))
        }
        FileItem(url: url).isFolder ? navigate(url) : reveal(url)
    }
    @objc func connectToServer(_ sender: Any?) {
        guard let text = ask("Server address:", value: "smb://", button: "Connect"), let url = URL(string: text),
              ["smb", "afp", "nfs", "ftp", "http", "https", "vnc"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return }
        NSWorkspace.shared.open(url)
    }
    @objc private func openPrivacy(_ sender: Any?) {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") { NSWorkspace.shared.open(u) }
    }
    private func ask(_ title: String, value: String, button: String) -> String? {
        let alert = NSAlert(); alert.messageText = title
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = value
        alert.accessoryView = field
        alert.addButton(withTitle: button); alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue.trimmingCharacters(in: .whitespaces) : nil
    }

    // MARK: Search

    func setSearch(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard text != searchText else { return }
        search?.cancel(); search = nil
        guard !text.isEmpty else { searchText = ""; return load(keepState: false) }
        searchText = text
        loadID += 1
        items = []
        message.isHidden = true; accessButton.isHidden = true
        present(keepState: false)
        let job = SearchJob(folder: location, text: text, showHidden: Prefs.showHidden)
        search = job
        job.start { [weak self, weak job] found, finished in
            guard let self, let job, self.search === job else { return }
            self.items += found
            if finished && self.items.isEmpty { self.message.stringValue = "Nothing here has “\(text)” in its name."; self.message.isHidden = false }
            if !found.isEmpty { self.present(keepState: true) } else { self.updateChrome() }
        }
    }
    private func endSearch() { search?.cancel(); search = nil; searchText = "" }

    // MARK: FileViewHost

    func children(of folder: URL) -> [FileItem] {
        FileItem.sorted((try? FileItem.list(folder, showHidden: Prefs.showHidden)) ?? [], by: sortKey, ascending: ascending, foldersFirst: Prefs.foldersFirst)
    }
    func selectionChanged() {
        updateChrome()
        if QLPreviewPanel.sharedPreviewPanelExists(), let p = QLPreviewPanel.shared(), p.isVisible { p.reloadData() }
    }
    func becameActive() { onActivate?(self) }
    func watchedFoldersChanged() { watcher.watch(isSearching ? [] : [location] + fileView.extraFolders) }
    func sortChanged(_ key: SortKey, ascending: Bool) {
        sortKey = key; self.ascending = ascending
        Prefs.set(key.rawValue, "\(slot).sort"); Prefs.set(ascending ? "yes" : "no", "\(slot).ascending")
        present(keepState: true)
    }
    func renamed(_ item: FileItem, to name: String) {
        let landed = FileOps.shared.rename(item.url, to: name)
        focus()
        if let landed { pendingSelect = [landed] }
        reload()
    }
    func handleKey(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard mods.isEmpty else { return false }
        switch event.keyCode {
        case 36, 76: renameSelection(nil); return true          // Return, Enter
        case 49: quickLook(nil); return true                    // Space
        case 48:                                                // Tab
            guard let other = otherPane?() else { return false }
            switchTo?(other); return true
        default: return false
        }
    }

    func openItems(_ items: [FileItem]) {
        if items.count == 1, let one = items.first {
            if one.isFolder { return navigate(one.url) }
            // An alias to a folder opens here too.
            if (try? one.url.resourceValues(forKeys: [.isAliasFileKey]))?.isAliasFile == true,
               let target = try? URL(resolvingAliasFileAt: one.url), FileItem(url: target).isFolder { return navigate(target) }
        }
        for item in items {
            if item.isFolder { openTab?(item.url) } else { NSWorkspace.shared.open(item.url) }
        }
    }

    // MARK: Menu commands

    @objc func openSelection(_ sender: Any?) { openItems(selection) }
    @objc func openInNewTab(_ sender: Any?) { selection.filter(\.isFolder).forEach { openTab?($0.url) } }
    @objc func openInOtherPane(_ sender: Any?) {
        guard let other = otherPane?() else { return }
        let folder = selection.first(where: \.isFolder)?.url ?? location
        other.navigate(folder)
        if layout == .tabs { switchTo?(other) }
    }
    @objc func showPackage(_ sender: Any?) { if let i = selection.first { navigate(i.url) } }
    @objc func revealInFolder(_ sender: Any?) { if let i = selection.first { reveal(i.url) } }

    @objc func newFolder(_ sender: Any?) {
        guard let url = FileOps.shared.newFolder(in: workingFolder) else { return }
        pendingSelect = [url]; pendingRename = url
        load(keepState: true)
    }
    @objc func renameSelection(_ sender: Any?) {
        if selection.count == 1 { fileView.beginRename(selection[0]) } else if selection.count > 1 { BatchRenameWindow.open(selection) }
    }
    @objc func duplicateSelection(_ sender: Any?) {
        FileOps.shared.duplicate(selection.map(\.url), window: view.window) { [weak self] in self?.pendingSelect = $0 }
    }
    @objc func aliasSelection(_ sender: Any?) { FileOps.shared.makeAlias(selection.map(\.url), in: workingFolder) }
    @objc func compressSelection(_ sender: Any?) { FileOps.shared.compress(selection.map(\.url), in: workingFolder) }
    @objc func trashSelection(_ sender: Any?) {
        let urls = selection.map(\.url)
        guard !urls.isEmpty else { return }
        if urls.allSatisfy(Places.isInBin) { FileOps.shared.deleteForever(urls) } else { FileOps.shared.trash(urls) }
    }
    @objc func deleteSelection(_ sender: Any?) { FileOps.shared.deleteForever(selection.map(\.url)) }
    @objc func emptyBin(_ sender: Any?) { FileOps.shared.emptyBin() }

    @objc func copy(_ sender: Any?) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(selection.map { $0.url as NSURL })
    }
    @objc func copyPath(_ sender: Any?) {
        let text = (selection.isEmpty ? [location.path] : selection.map(\.url.path)).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    private var pasteboardFiles: [URL] {
        NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }
    @objc func paste(_ sender: Any?) { bring(pasteboardFiles, move: false) }
    @objc func pasteMoving(_ sender: Any?) { bring(pasteboardFiles, move: true) }
    private func bring(_ urls: [URL], move: Bool) {
        guard !urls.isEmpty else { return }
        FileOps.shared.transfer(urls, into: workingFolder, move: move, window: view.window) { [weak self] in self?.pendingSelect = $0 }
    }
    @objc func copyToDrives(_ sender: Any?) { SeveralDrives.choose(selection.map(\.url)) }
    @objc func putBack(_ sender: Any?) { FileOps.shared.putBack(selection.map(\.url)) }
    @objc func copyToOtherPane(_ sender: Any?) { otherPane?()?.bring(selection.map(\.url), move: false) }
    @objc func moveToOtherPane(_ sender: Any?) { otherPane?()?.bring(selection.map(\.url), move: true) }

    @objc func addToSidebar(_ sender: Any?) {
        let folders = selection.filter(\.isFolder).map(\.url.path)
        Prefs.sidebar.add(folders.isEmpty ? [location.path] : folders, at: Prefs.sidebar.favourites.count)
    }
    @objc func getInfo(_ sender: Any?) {
        for i in selection.isEmpty ? [FileItem(url: location)] : Array(selection.prefix(10)) { InfoPanel.show(i) }
    }
    @objc func checkNames(_ sender: Any?) {
        NameCheck.review(selection.isEmpty ? [location] : selection.map(\.url))
    }
    @objc func toggleTag(_ sender: NSMenuItem) { FileOps.shared.toggleTag(sender.representedObject as? String ?? "", on: selection) }
    @objc func share(_ sender: Any?) {
        guard !selection.isEmpty else { return }
        NSSharingServicePicker(items: selection.map(\.url)).show(relativeTo: header.bounds, of: header, preferredEdge: .minY)
    }
    @objc private func openWith(_ sender: NSMenuItem) {
        guard let app = sender.representedObject as? URL else { return }
        NSWorkspace.shared.open(selection.map(\.url), withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error { DispatchQueue.main.async { FileOps.shared.show(error) } }
        }
    }

    func setMode(_ new: ViewMode) {
        guard new != mode else { return }
        let keep = selection.map(\.url)
        mode = new
        Prefs.set(new.rawValue, "\(slot).mode")
        installView()
        pendingSelect = keep
        present(keepState: false)
        focus()
    }
    /// Back to a plain list, sorted by name. The folder stays as it is.
    func resetView() {
        let keep = selection.map(\.url)
        mode = .list; sortKey = .name; ascending = true
        Prefs.set(mode.rawValue, "\(slot).mode")
        Prefs.set(sortKey.rawValue, "\(slot).sort"); Prefs.set("yes", "\(slot).ascending")
        installView()
        pendingSelect = keep
        present(keepState: false)
    }
    @objc func viewAsList(_ sender: Any?) { setMode(.list) }
    @objc func viewAsIcons(_ sender: Any?) { setMode(.icons) }
    @objc func viewAsColumns(_ sender: Any?) { setMode(.columns) }
    @objc func viewAsGallery(_ sender: Any?) { setMode(.gallery) }
    @objc func sortBy(_ sender: NSMenuItem) {
        guard let key = SortKey(rawValue: sender.representedObject as? String ?? "") else { return }
        sortChanged(key, ascending: key == sortKey ? !ascending : true)
        if mode == .list { let keep = selection.map(\.url); installView(); pendingSelect = keep; present(keepState: false) }   // redraw the header arrow
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let one = selection.count == 1, any = !selection.isEmpty, folders = selection.contains(where: \.isFolder)
        let two = otherPane?() != nil
        // While text is being edited, Command-Delete belongs to the text, never to the files.
        let destructive = [#selector(trashSelection(_:)), #selector(deleteSelection(_:)), #selector(emptyBin(_:))]
        if let action = item.action, destructive.contains(action), view.window?.firstResponder is NSText { return false }
        switch item.action {
        case #selector(goBack(_:)): return isSearching || !history.back.isEmpty
        case #selector(goForward(_:)): return !history.forward.isEmpty
        case #selector(goUp(_:)): return location.path != "/"
        case #selector(renameSelection(_:)): item.title = selection.count > 1 ? "Rename \(selection.count) Items…" : "Rename"; return any
        case #selector(revealInFolder(_:)): return one
        case #selector(showPackage(_:)): return one && selection[0].isDirectory && !selection[0].isFolder
        case #selector(openInNewTab(_:)): return folders
        case #selector(openInOtherPane(_:)): item.title = "Open in \(otherWord)"; return two
        case #selector(putBack(_:)): return any && selection.allSatisfy { Places.isInBin($0.url) }
        case #selector(copyToDrives(_:)): return any && !selection.contains { Places.isInBin($0.url) }
        case #selector(copyToOtherPane(_:)): item.title = "Copy to \(otherWord)"; return two && any
        case #selector(moveToOtherPane(_:)): item.title = "Move to \(otherWord)"; return two && any
        case #selector(paste(_:)), #selector(pasteMoving(_:)): return !pasteboardFiles.isEmpty && !isSearching
        case #selector(newFolder(_:)): return !isSearching && !Places.isBin(location)
        case #selector(addToSidebar(_:)): return !Prefs.sidebar.isLocked
        case #selector(openSelection(_:)), #selector(duplicateSelection(_:)), #selector(aliasSelection(_:)), #selector(compressSelection(_:)),
             #selector(trashSelection(_:)), #selector(deleteSelection(_:)), #selector(copy(_:)), #selector(share(_:)), #selector(quickLook(_:)): return any
        case #selector(toggleTag(_:)):
            let tag = item.representedObject as? String ?? ""
            item.state = any && selection.allSatisfy { $0.tags.contains(tag) } ? .on : .off
            return any
        case #selector(viewAsList(_:)): item.state = mode == .list ? .on : .off
        case #selector(viewAsIcons(_:)): item.state = mode == .icons ? .on : .off
        case #selector(viewAsGallery(_:)): item.state = mode == .gallery ? .on : .off
        case #selector(viewAsColumns(_:)): item.state = mode == .columns ? .on : .off
        case #selector(sortBy(_:)): item.state = item.representedObject as? String == sortKey.rawValue ? .on : .off
        default: break
        }
        return true
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector, _ object: Any? = nil) {
            let i = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            i.target = self; i.representedObject = object
        }
        let two = otherPane?() != nil
        guard let first = selection.first else {
            add("New Folder", #selector(newFolder(_:))); add("Paste", #selector(paste(_:)))
            menu.addItem(.separator())
            add("Get Info", #selector(getInfo(_:)))
            if Places.isBin(location) { add("Empty Bin…", #selector(emptyBin(_:))) }
            return
        }
        add("Open", #selector(openSelection(_:)))
        if first.isFolder {
            add("Open in New Tab", #selector(openInNewTab(_:)))
            if two { add("Open in \(otherWord)", #selector(openInOtherPane(_:))) }
        } else {
            let apps = NSWorkspace.shared.urlsForApplications(toOpen: first.url)
            if !apps.isEmpty {
                let sub = NSMenu()
                for app in apps.prefix(20) {
                    let i = sub.addItem(withTitle: FileManager.default.displayName(atPath: app.path), action: #selector(openWith(_:)), keyEquivalent: "")
                    i.target = self; i.representedObject = app
                    let icon = NSWorkspace.shared.icon(forFile: app.path); icon.size = NSSize(width: 16, height: 16); i.image = icon
                }
                menu.addItem(withTitle: "Open With", action: nil, keyEquivalent: "").submenu = sub
            }
            if first.isDirectory { add("Show Package Contents", #selector(showPackage(_:))) }
        }
        if isSearching { add("Show in Enclosing Folder", #selector(revealInFolder(_:))) }
        menu.addItem(.separator())
        if Places.isInBin(first.url) { add("Put Back", #selector(putBack(_:))); add("Delete Immediately…", #selector(deleteSelection(_:))) } else { add("Move to Bin", #selector(trashSelection(_:))) }
        menu.addItem(.separator())
        add("Get Info", #selector(getInfo(_:))); add("Rename", #selector(renameSelection(_:)))
        add("Compress", #selector(compressSelection(_:))); add("Duplicate", #selector(duplicateSelection(_:)))
        add("Check Names…", #selector(checkNames(_:)))
        add("Make Alias", #selector(aliasSelection(_:))); add("Quick Look", #selector(quickLook(_:)))
        menu.addItem(.separator())
        add("Copy", #selector(copy(_:))); add("Copy as Pathname", #selector(copyPath(_:)))
        if two { add("Copy to \(otherWord)", #selector(copyToOtherPane(_:))); add("Move to \(otherWord)", #selector(moveToOtherPane(_:))) }
        if !Places.isInBin(first.url) { add("Copy to Several Drives…", #selector(copyToDrives(_:))) }
        add("Share…", #selector(share(_:)))
        menu.addItem(.separator())
        menu.addItem(withTitle: "Tags", action: nil, keyEquivalent: "").submenu = Self.tagMenu(target: self)
        if first.isFolder { add("Add to Sidebar", #selector(addToSidebar(_:))) }
    }
    static func tagMenu(target: AnyObject?) -> NSMenu {
        let menu = NSMenu(title: "Tags")
        for tag in ["Red", "Orange", "Yellow", "Green", "Blue", "Purple", "Gray"] {
            let i = menu.addItem(withTitle: tag, action: #selector(PaneController.toggleTag(_:)), keyEquivalent: "")
            i.target = target; i.representedObject = tag
            i.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?.withSymbolConfiguration(.init(paletteColors: [tagColor(tag)]))
        }
        return menu
    }

    // MARK: Quick Look

    @objc func quickLook(_ sender: Any?) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible { panel.orderOut(nil) } else if !selection.isEmpty { panel.makeKeyAndOrderFront(nil) }
    }
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = self; panel.delegate = self }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = nil; panel.delegate = nil }
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { selection.count }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        let s = selection
        return s.indices.contains(index) ? s[index].url as NSURL : nil
    }
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown, (123...126).contains(event.keyCode) else { return false }
        fileView.focusView.keyDown(with: event)     // arrows keep moving through the files
        return true
    }
}

/// Finds names containing the text, below a folder, on any kind of drive.
final class SearchJob: @unchecked Sendable {
    private let folder: URL, text: String, showHidden: Bool
    private var cancelled = false
    private(set) var isRunning = false
    private let lock = NSLock()
    static let limit = 5000

    init(folder: URL, text: String, showHidden: Bool) { self.folder = folder; self.text = text; self.showHidden = showHidden }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    private var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    @MainActor func start(_ report: @escaping @MainActor ([FileItem], Bool) -> Void) {
        isRunning = true
        let (folder, text, showHidden) = (folder, text, showHidden)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.25) {
            var batch: [FileItem] = [], total = 0, last = Date()
            var options: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
            if !showHidden { options.insert(.skipsHiddenFiles) }
            let walk = FileManager.default.enumerator(at: folder.resolvingSymlinksInPath(), includingPropertiesForKeys: nil, options: options) { _, _ in true }
            while total < Self.limit, !self.isCancelled, let url = walk?.nextObject() as? URL {
                if Naming.toDisplay(url.lastPathComponent).localizedStandardContains(text) { batch.append(FileItem(url: url)); total += 1 }
                if !batch.isEmpty && Date().timeIntervalSince(last) > 0.4 {
                    let send = batch; batch = []; last = Date()
                    DispatchQueue.main.async { report(send, false) }
                }
            }
            let rest = batch
            DispatchQueue.main.async { self.isRunning = false; report(rest, true) }
        }
    }
}

/// Notices clicks on anything inside it, without getting in their way.
final class ClickNoticingView: NSView {
    var clicked: (() -> Void)?
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if hit != nil, let event = NSApp.currentEvent, event.type == .leftMouseDown, event.window === window, event.eventNumber != lastClick {
            lastClick = event.eventNumber
            DispatchQueue.main.async { [weak self] in self?.clicked?() }     // after the click has done its own work
        }
        return hit
    }
    private var lastClick = -1
}
