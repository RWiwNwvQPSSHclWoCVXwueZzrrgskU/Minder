import AppKit

/// Shared by Compare, Duplicates and Disk Space: a window with controls, a table,
/// a status line, and background work that can be stopped.
@MainActor
class ToolWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private static var open: [ToolWindow] = []
    let window: NSWindow
    let table = NSTableView()
    let status = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private var stopButton: NSButton!
    private var flag: StopFlag?
    private(set) var isBusy = false

    init(title: String, size: NSSize) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: size.width, height: size.height),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        super.init()
        window.title = title
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 640, height: 320)
        window.delegate = self
        stopButton = ActionButton.make("Stop") { [weak self] in self?.stop() }
        Self.open.append(self)
    }

    func build(top: [NSView], columns: [(id: String, title: String, width: CGFloat)], bottom: [NSView], size: NSSize) {
        for (id, title, width) in columns {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title; c.width = width; c.minWidth = min(width, 40)
            table.addTableColumn(c)
        }
        table.rowHeight = 24
        table.style = .inset
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self; table.delegate = self
        table.target = self; table.doubleAction = #selector(rowDoubleClicked(_:))

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true; scroll.autohidesScrollers = true

        spinner.isSpinning()
        status.lineBreakMode = .byTruncatingMiddle
        status.textColor = .secondaryLabelColor
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: top)
        header.orientation = .vertical; header.alignment = .leading; header.spacing = 8
        let footer = NSStackView(views: [spinner, status, stopButton] + bottom)
        footer.orientation = .horizontal; footer.spacing = 10

        let root = NSView()
        for v in [header, scroll, footer] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(v) }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            header.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -16),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -10),
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12)
        ])
        window.contentView = root
        window.setContentSize(size)
        window.center()
        setBusy(false)
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: Background work

    func busyChanged() {}       // for subclasses to enable and disable their controls

    private func setBusy(_ on: Bool) {
        isBusy = on
        spinner.isHidden = !on; stopButton.isHidden = !on
        if on { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        busyChanged()
    }
    func stop() { flag?.stop() }

    /// Runs `job` in the background. `done` isn't called if the window closed in the meantime.
    func work<T>(_ text: String, _ job: @escaping @Sendable (_ flag: StopFlag, _ say: @escaping (String) -> Void) -> T, done: @escaping (T) -> Void) {
        guard !isBusy else { return }
        let flag = StopFlag()
        self.flag = flag
        status.stringValue = text
        setBusy(true)
        let activity = Awake()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var last = 0.0
            let result = job(flag) { message in
                let now = ProcessInfo.processInfo.systemUptime
                guard now - last > 0.1 else { return }      // the window can't show more than this anyway
                last = now
                DispatchQueue.main.async { [weak self] in if self?.flag === flag { self?.status.stringValue = message } }
            }
            DispatchQueue.main.async { [weak self] in
                activity.end()
                guard let self, self.flag === flag else { return }
                self.flag = nil
                self.setBusy(false)
                done(result)
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        stop(); flag = nil
        NotificationCenter.default.removeObserver(self)
        Self.open.removeAll { $0 === self }
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { 0 }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? { nil }
    func opened(row: Int) {}
    @objc private func rowDoubleClicked(_ sender: Any?) { if table.clickedRow >= 0 { opened(row: table.clickedRow) } }

    func textCell(_ id: String, _ text: String, bold: Bool = false, dim: Bool = false, right: Bool = false, icon: NSImage? = nil) -> NSView {
        let key = NSUserInterfaceItemIdentifier(id + (icon == nil ? "" : ".icon"))
        let cell = table.makeView(withIdentifier: key, owner: nil) as? ToolCell ?? ToolCell(id: key, icon: icon != nil)
        cell.label.stringValue = text
        cell.label.toolTip = text
        cell.label.font = bold ? .boldSystemFont(ofSize: 13) : .systemFont(ofSize: 13)
        cell.label.textColor = dim ? .secondaryLabelColor : .labelColor
        cell.label.alignment = right ? .right : .left
        cell.picture.image = icon
        return cell
    }
    func tickCell(_ on: Bool, enabled: Bool = true, _ changed: @escaping (Bool) -> Void) -> NSView {
        let key = NSUserInterfaceItemIdentifier("tick")
        let box = table.makeView(withIdentifier: key, owner: nil) as? TickBox ?? TickBox.make(key)
        box.state = on ? .on : .off
        box.isEnabled = enabled
        box.changed = changed
        return box
    }
    func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
    func date(_ t: Double) -> String { DateFormatter.localizedString(from: Date(timeIntervalSince1970: t), dateStyle: .short, timeStyle: .short) }
    func label(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.lineBreakMode = .byTruncatingMiddle
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return l
    }
    func row(_ views: [NSView]) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .horizontal; s.spacing = 10
        return s
    }
    func popup(_ titles: [String], _ changed: @escaping (Int) -> Void) -> ActionPopup {
        let p = ActionPopup.make(titles)
        p.changed = changed
        return p
    }
    nonisolated static func isPackage(_ path: String) -> Bool {
        Rules.packages.contains((path as NSString).pathExtension.lowercased())
            || (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isPackageKey]))?.isPackage == true
    }
}

private extension NSProgressIndicator {
    func isSpinning() { style = .spinning; controlSize = .small; isDisplayedWhenStopped = false }
}

/// Keeps the Mac awake until told otherwise.
private final class Awake: @unchecked Sendable {
    private let token = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Reading files")
    func end() { ProcessInfo.processInfo.endActivity(token) }
}

final class ToolCell: NSTableCellView {
    let label = NSTextField(labelWithString: ""), picture = NSImageView()
    init(id: NSUserInterfaceItemIdentifier, icon: Bool) {
        super.init(frame: .zero)
        identifier = id
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        textField = label
        if icon {
            picture.translatesAutoresizingMaskIntoConstraints = false
            addSubview(picture)
            NSLayoutConstraint.activate([
                picture.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2), picture.centerYAnchor.constraint(equalTo: centerYAnchor),
                picture.widthAnchor.constraint(equalToConstant: 18), picture.heightAnchor.constraint(equalToConstant: 18),
                label.leadingAnchor.constraint(equalTo: picture.trailingAnchor, constant: 5)
            ])
        } else { label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2).isActive = true }
        label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2).isActive = true
        label.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }
}

final class TickBox: NSButton {
    var changed: ((Bool) -> Void)?
    static func make(_ id: NSUserInterfaceItemIdentifier) -> TickBox {
        let b = TickBox(checkboxWithTitle: "", target: nil, action: nil)
        b.identifier = id
        b.target = b
        b.action = #selector(TickBox.clicked(_:))
        return b
    }
    @objc private func clicked(_ sender: Any?) { changed?(state == .on) }
}

final class ActionPopup: NSPopUpButton {
    var changed: ((Int) -> Void)?
    static func make(_ titles: [String]) -> ActionPopup {
        let p = ActionPopup(frame: .zero, pullsDown: false)
        p.addItems(withTitles: titles)
        p.target = p
        p.action = #selector(ActionPopup.picked(_:))
        return p
    }
    @objc private func picked(_ sender: Any?) { changed?(indexOfSelectedItem) }
}
