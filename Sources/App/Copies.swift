import AppKit

/// One copy or move between drives, run by Copy Done's engine.
@MainActor
final class CopyTask {
    private(set) var record: CopyRecord
    private(set) var progress = CopyProgress(phase: "Starting", currentName: "", fraction: 0)
    private(set) var report: CopyReport?
    private(set) var isStopping = false
    private(set) var began = Date()
    /// Kept apart from the report: the copy itself is still good.
    private(set) var checksumProblems: [String] = []
    var onProgress: (() -> Void)?
    var onDone: (([URL]) -> Void)?
    private(set) var maker: ChecksumMaker?          // while Save Checksums Now is running
    private var engine: CopyEngine?
    private var activity: NSObjectProtocol?

    init(_ record: CopyRecord, interrupted: Bool = false) {
        self.record = record
        if interrupted {
            var r = CopyReport()
            r.interrupted = true; r.started = record.hadStarted; r.finishedAt = record.startedAt
            report = r
        }
    }

    var isRunning: Bool { report == nil }
    var folder: URL { URL(fileURLWithPath: record.destination, isDirectory: true) }
    var sources: [URL] { record.items.map { URL(fileURLWithPath: $0.source) } }
    var workingURLs: [URL] { record.items.map { folder.appendingPathComponent($0.workingName) } }
    var finalURLs: [URL] { record.items.map { folder.appendingPathComponent($0.finalName) } }
    var title: String {
        let what = record.items.count == 1 ? sources[0].lastPathComponent : "\(record.items.count) items"
        return "\(record.isMove ? "Move" : "Copy") \(record.number): \(Naming.toDisplay(what)) → \(Places.displayName(folder))"
    }
    /// Worth remembering if Minder closes now.
    var isUnfinished: Bool {
        guard let report else { return true }
        return !record.items.isEmpty && !report.succeeded && (record.hadStarted || report.interrupted)
    }

    func start() {
        let resume = record.hadStarted || report?.alreadyThere == true
        report = nil; isStopping = false; began = Date()
        progress = CopyProgress(phase: "Starting", currentName: "", fraction: 0)
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Copying files")
        let engine = CopyEngine()
        self.engine = engine
        let (record, sources, folder) = (record, sources, folder)
        let names = Dictionary(record.items.map { ($0.source, $0.workingName) }, uniquingKeysWith: { a, _ in a })
        let listed = Dictionary(record.items.map { ($0.source, $0.finalName) }, uniquingKeysWith: { a, _ in a })
        DispatchQueue.global(qos: .userInitiated).async {
            var result = engine.run(sources: sources, destination: folder, resume: resume,
                                    saveChecksums: record.saveChecksums, newNames: names, checksumNames: listed) { step in
                DispatchQueue.main.async { self.show(step) }
            }
            var landed: [LandedCopy] = [], done = 0
            if result.succeeded {      // checked, so now it's safe to replace things or bin originals
                let end = CopyFinish.apply(record.items, in: folder, move: record.isMove, exists: FileOps.exists, trash: FileOps.trashOne)
                landed = end.landed; done = end.done
                if let error = end.error {
                    // The lists use the final names, so without those names they'd be misleading.
                    if record.items.contains(where: \.replaces) {
                        for name in result.checksumFiles { _ = try? FileOps.trashOne(folder.appendingPathComponent(name)) }
                        if !result.checksumFiles.isEmpty { result.notes = ["The checksums were moved to the Bin, because the copy wasn’t finished."] }
                        result.checksumFiles = []
                    }
                    result.problems.append((record.isMove ? "Everything was copied and checked, but the move couldn’t be finished: " : "Everything was copied and checked, but an item couldn’t be replaced: ") + error.localizedDescription)
                }
            }
            let (finalResult, finalLanded, finalDone) = (result, landed, done)
            DispatchQueue.main.async { self.finish(finalResult, finalLanded, finalDone) }
        }
    }
    func stop() { isStopping = true; engine?.cancel(); maker?.cancel(); onProgress?() }

    /// Lists checksums for a finished copy, without copying anything again.
    func saveChecksumsNow() {
        guard maker == nil, report?.succeeded == true else { return }
        let maker = ChecksumMaker()
        self.maker = maker
        isStopping = false
        progress = CopyProgress(phase: "Starting", currentName: "", fraction: 0)
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Saving checksums")
        let names = record.items.map(\.finalName), folder = folder
        DispatchQueue.global(qos: .userInitiated).async {
            let result = maker.run(names: names, in: folder) { step in
                DispatchQueue.main.async { self.progress = step; self.onProgress?() }
            }
            DispatchQueue.main.async { self.saved(result) }
        }
    }
    private func saved(_ result: ChecksumMaker.Result) {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil; maker = nil; isStopping = false
        checksumProblems = result.problems
        report?.checksumFiles += result.saved
        report?.notes += result.notes
        if result.cancelled { report?.notes.append("Saving checksums was stopped before it finished.") }
        CopyCenter.shared.checksumsSaved(good: result.problems.isEmpty, stopped: result.cancelled)
    }

    private func show(_ step: CopyProgress) {
        progress = step
        if step.phase == "Copying" && !record.hadStarted { record.hadStarted = true; CopyCenter.shared.remember() }
        onProgress?()
    }
    private func finish(_ result: CopyReport, _ landed: [LandedCopy], _ done: Int) {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil; engine = nil
        if result.started { record.hadStarted = true }
        report = result
        FileOps.shared.registerCopyUndo(landed, move: record.isMove)
        onDone?(landed.map(\.result))
        // After a partial finish, only what's left can be continued.
        if !result.succeeded && done > 0 { record.items.removeFirst(done) }
        CopyCenter.shared.finished(self)
    }
}

@MainActor
final class CheckTask {
    let file: URL
    private(set) var progress = CopyProgress(phase: "Starting", currentName: "", fraction: 0)
    private(set) var report: CheckReport?
    private(set) var isStopping = false
    var onProgress: (() -> Void)?
    private let checker = ChecksumChecker()
    private var activity: NSObjectProtocol?
    init(_ file: URL) { self.file = file }

    func start() {
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Checking files")
        let checker = checker, file = file
        DispatchQueue.global(qos: .userInitiated).async {
            let result = checker.run(checksums: file) { step in
                DispatchQueue.main.async { self.progress = step; self.onProgress?() }
            }
            DispatchQueue.main.async {
                self.finish(result)
            }
        }
    }
    func stop() { isStopping = true; checker.cancel(); onProgress?() }
    private func finish(_ result: CheckReport) {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        report = result
        CopyCenter.shared.checkFinished(result)
    }
}

/// Every copy in Minder, and the window that shows them.
@MainActor
final class CopyCenter: NSObject {
    static let shared = CopyCenter()
    private(set) var copies: [CopyTask] = []
    private(set) var checks: [CheckTask] = []
    private var window: CopiesWindow?
    // The folder keeps the app's earlier name on purpose, so nothing saved there is lost.
    private let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Mfinder/unfinished.json")

    var saveChecksums: Bool {
        get { UserDefaults.standard.bool(forKey: "saveChecksums") }
        set { UserDefaults.standard.set(newValue, forKey: "saveChecksums") }
    }
    var isRunning: Bool { copies.contains(where: \.isRunning) || checks.contains { $0.report == nil } }

    /// Copies cut off last time wait here for Continue.
    func restore() {
        // The app used to be called Holdfast, so bring over any copies it left unfinished.
        let old = file.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Holdfast/unfinished.json")
        if !FileOps.exists(file), FileOps.exists(old) { CopyRecord.save(CopyRecord.load(old), to: file) }
        copies = CopyRecord.load(file).filter { !$0.items.isEmpty }.map { CopyTask($0, interrupted: true) }
        if !copies.isEmpty { showWindow() }
    }
    func remember() { CopyRecord.save(copies.filter(\.isUnfinished).map(\.record), to: file) }

    func start(_ steps: [TransferStep], into folder: URL, move: Bool, done: (([URL]) -> Void)?) {
        start(CopyRecord.items(for: steps, exists: FileOps.exists), into: folder, move: move, checksums: saveChecksums, done: done)
    }

    /// Returns false if it couldn't start because it overlaps with a running copy.
    @discardableResult
    func start(_ items: [CopyItem], into folder: URL, move: Bool, checksums: Bool, done: (([URL]) -> Void)?) -> Bool {
        let number = (copies.map(\.record.number).max() ?? 0) + 1
        let task = CopyTask(CopyRecord(number: number, items: items, destination: folder.path, isMove: move,
                                       saveChecksums: checksums, hadStarted: false, startedAt: Date()))
        task.onDone = done
        guard launch(task) else { return false }
        copies.insert(task, at: 0); remember(); window?.rebuild()
        return true
    }
    @discardableResult private func launch(_ task: CopyTask) -> Bool {
        if let other = copies.first(where: { $0 !== task && $0.isRunning && overlaps(task, $0) }) {
            FileOps.shared.show(Transfer.Refused(errorDescription: "This overlaps with a copy that’s still running (\(other.title)). Start it when that one finishes."))
            return false
        }
        task.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak task] in
            if task?.isRunning == true { CopyCenter.shared.showWindow() }
        }
        return true
    }
    /// Two copies may share originals, but neither may write to what the other reads or writes.
    private func overlaps(_ a: CopyTask, _ b: CopyTask) -> Bool {
        func hit(_ x: [URL], _ y: [URL]) -> Bool { x.contains { p in y.contains { Paths.isInside(p, $0) || Paths.isInside($0, p) } } }
        let ta = a.workingURLs + a.finalURLs, tb = b.workingURLs + b.finalURLs
        // Moves also take their originals away.
        return hit(ta, tb) || hit(a.sources, tb) || hit(ta, b.sources) || ((a.record.isMove || b.record.isMove) && hit(a.sources, b.sources))
    }

    func finished(_ task: CopyTask) {
        guard let report = task.report else { return }
        // Small copies that go well come and go without a fuss.
        if report.succeeded && report.notes.isEmpty && Date().timeIntervalSince(task.began) < 2 {
            copies.removeAll { $0 === task }
        } else {
            showWindow()
            if !report.cancelled { announce(report.succeeded) }
        }
        remember()
        window?.rebuild()
        FileOps.shared.changed()
    }
    func checkFinished(_ report: CheckReport) {
        showWindow()
        if !report.cancelled { announce(report.succeeded) }
    }
    func checksumsSaved(good: Bool, stopped: Bool) {
        window?.rebuild()
        FileOps.shared.changed()
        if !stopped { announce(good) }
    }
    private func announce(_ good: Bool) {
        NSSound(named: NSSound.Name(good ? "Glass" : "Basso"))?.play()
        NSApp.requestUserAttention(.informationalRequest)       // bounces the Dock icon if you're in another app
    }

    func resume(_ task: CopyTask) { launch(task); window?.rebuild() }
    func dismiss(_ task: CopyTask) { task.maker?.cancel(); copies.removeAll { $0 === task }; remember(); window?.rebuild() }
    func dismiss(_ task: CheckTask) { checks.removeAll { $0 === task }; window?.rebuild() }
    /// Everything at the working names was made by this copy: they were free when it was planned.
    func discard(_ task: CopyTask) {
        let made = task.workingURLs.filter(FileOps.exists)
        dismiss(task)
        if !made.isEmpty { FileOps.shared.trash(made) }
    }
    func check(_ file: URL) {
        let task = CheckTask(file)
        checks.insert(task, at: 0)
        task.start()
        showWindow()
    }
    func chooseCheck() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.message = "Choose the checksums file (.sha256) saved with a copy"
        if panel.runModal() == .OK, let file = panel.url { check(file) }
    }
    func showWindow(front: Bool = false) {
        if window == nil { window = CopiesWindow(title: "Copies") }
        window?.rebuild()
        if front { window?.panel.makeKeyAndOrderFront(nil) } else { window?.panel.orderFront(nil) }
    }
}

private final class TopDownView: NSView { override var isFlipped: Bool { true } }

/// A button that carries its action, so each card can make its own.
final class ActionButton: NSButton {
    private var run: (() -> Void)?
    static func make(_ title: String, _ run: @escaping () -> Void) -> ActionButton {
        let b = ActionButton(title: title, target: nil, action: nil)
        b.bezelStyle = .rounded
        b.run = run
        b.target = b
        b.action = #selector(ActionButton.fire(_:))
        return b
    }
    @objc private func fire(_ sender: Any?) { run?() }
}

@MainActor
final class CopiesWindow: NSObject {
    let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 420),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
    private let list = NSStackView()
    private let checksums = NSButton(checkboxWithTitle: "Save checksums with each copy", target: nil, action: nil)

    init(title: String) {
        super.init()
        panel.title = title
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 420, height: 240)
        checksums.target = self; checksums.action = #selector(checksumsChanged(_:))
        checksums.toolTip = "Saves a SHA-256 list beside the copy, so you can check it again later without the original"
        let check = NSButton(title: "Check a Copy…", target: self, action: #selector(checkClicked(_:)))
        check.bezelStyle = .rounded

        list.orientation = .vertical; list.alignment = .leading; list.spacing = 18
        list.edgeInsets = NSEdgeInsets(top: 4, left: 16, bottom: 16, right: 16)
        let document = TopDownView(), scroll = NSScrollView(), root = NSView()
        document.addSubview(list)
        scroll.documentView = document
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.drawsBackground = false
        for v in [list, document, scroll, checksums, check] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false }
        for v in [scroll, checksums, check] as [NSView] { root.addSubview(v) }
        NSLayoutConstraint.activate([
            checksums.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16), checksums.centerYAnchor.constraint(equalTo: check.centerYAnchor),
            check.topAnchor.constraint(equalTo: root.topAnchor, constant: 12), check.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            scroll.topAnchor.constraint(equalTo: check.bottomAnchor, constant: 12), scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor), document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            list.topAnchor.constraint(equalTo: document.topAnchor), list.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            list.leadingAnchor.constraint(equalTo: document.leadingAnchor), list.trailingAnchor.constraint(equalTo: document.trailingAnchor)
        ])
        panel.contentView = root
        panel.setContentSize(NSSize(width: 520, height: 420))
        panel.center()
        panel.setFrameAutosaveName("Copies")
    }

    @objc private func checksumsChanged(_ sender: Any?) { CopyCenter.shared.saveChecksums = checksums.state == .on; rebuild() }
    @objc private func checkClicked(_ sender: Any?) { CopyCenter.shared.chooseCheck() }

    func rebuild() {
        checksums.state = CopyCenter.shared.saveChecksums ? .on : .off
        for v in list.arrangedSubviews { v.removeFromSuperview() }
        let center = CopyCenter.shared
        if center.copies.isEmpty && center.checks.isEmpty { add(text("No copies running. Results stay here until you dismiss them.", secondary: true)) }
        for check in center.checks { add(card(check)) }
        for copy in center.copies { add(card(copy)) }
    }
    private func add(_ v: NSView) {
        list.addArrangedSubview(v)
        v.widthAnchor.constraint(equalTo: list.widthAnchor, constant: -32).isActive = true
    }

    // MARK: Cards

    private func text(_ s: String, bold: Bool = false, secondary: Bool = false) -> NSTextField {
        let t = NSTextField(wrappingLabelWithString: s)
        t.font = bold ? .boldSystemFont(ofSize: 13) : .systemFont(ofSize: 12)
        t.textColor = secondary ? .secondaryLabelColor : .labelColor
        t.isSelectable = true
        t.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return t
    }
    private func column(_ views: [NSView]) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .vertical; s.alignment = .leading; s.spacing = 6
        return s
    }
    private func buttons(_ list: [ActionButton]) -> NSStackView {
        let s = NSStackView(views: list)
        s.orientation = .horizontal; s.spacing = 8
        return s
    }
    private func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    private func running(_ title: String, stop: @escaping () -> Void) -> (NSStackView, (CopyProgress, Bool) -> Void) {
        let status = text("", secondary: true), bar = NSProgressIndicator()
        let name = text("", secondary: true)
        name.lineBreakMode = .byTruncatingMiddle
        bar.isIndeterminate = false; bar.minValue = 0; bar.maxValue = 1
        let button = ActionButton.make("Stop", stop)
        let s = column([text(title, bold: true), status, bar, name, button])
        bar.widthAnchor.constraint(equalTo: s.widthAnchor).isActive = true
        let time = DateComponentsFormatter()
        time.unitsStyle = .short; time.maximumUnitCount = 2; time.allowedUnits = [.hour, .minute, .second]
        return (s, { step, stopping in
            var parts = [stopping ? "Stopping" : step.phase]
            if !stopping {
                parts.append("\(Int(min(max(step.fraction, 0), 1) * 100))%")
                if let speed = step.bytesPerSecond { parts.append(self.bytes(Int64(speed)) + "/s") }
                if let left = step.secondsLeft, left.isFinite, let t = time.string(from: max(1, left)) { parts.append("about \(t) left") }
            }
            status.stringValue = parts.joined(separator: ", ")
            name.stringValue = step.currentName
            bar.doubleValue = step.fraction
            button.isEnabled = !stopping
        })
    }

    private func result(_ title: String, _ color: NSColor, _ symbol: String) -> NSStackView {
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = color
        let s = NSStackView(views: [icon, text(title, bold: true)])
        s.orientation = .horizontal; s.spacing = 6
        return s
    }
    private func messages(_ list: [String], secondary: Bool = false) -> [NSView] {
        list.prefix(8).map { text($0, secondary: secondary) }
            + (list.count > 8 ? [text("And \(list.count - 8) more.", secondary: true)] : [])
    }

    private func card(_ task: CopyTask) -> NSView {
        guard let r = task.report else {
            let (view, update) = running(task.title) { task.stop() }
            task.onProgress = { update(task.progress, task.isStopping) }
            update(task.progress, task.isStopping)
            if CopyCenter.shared.saveChecksums && !task.record.saveChecksums {
                let outer = column([view, text("Checksums were off when this started, so it won’t save them. You can save them when it finishes.", secondary: true)])
                view.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
                return outer
            }
            return view
        }
        task.onProgress = nil
        let word = task.record.isMove ? "Move" : "Copy"
        let heading = r.interrupted ? "\(word) interrupted" : r.cancelled ? "\(word) stopped" : !r.started ? "\(word) not started"
            : r.succeeded ? "\(word) finished and checked" : "\(word) finished with problems"
        var views: [NSView] = [
            result(heading, r.succeeded ? .systemGreen : r.cancelled ? .systemGray : .systemOrange,
                   r.succeeded ? "checkmark.circle.fill" : r.cancelled ? "minus.circle.fill" : "exclamationmark.triangle.fill"),
            text(task.title)
        ]
        if let a = r.original, let b = r.copy {
            func line(_ t: Tally) -> String { "\(t.files.formatted()) files, \(t.folders.formatted()) folders, \(bytes(t.bytes))" }
            views.append(text("Original: \(line(a))\nCopy: \(line(b))\n" + (a == b ? "Totals are the same." : "Totals are different."), secondary: true))
        }
        views += messages(r.problems) + messages(r.notes, secondary: true)
        if task.record.isMove {
            if r.succeeded { views.append(text("The originals are in the Bin. Empty it to free up the space.", secondary: true)) }
            else if !task.record.items.isEmpty { views.append(text("Originals not yet in the Bin are still where they were.", secondary: true)) }
        }
        views += messages(task.checksumProblems)
        if r.succeeded && r.checksumFiles.isEmpty && task.maker == nil && task.checksumProblems.isEmpty {
            if task.record.saveChecksums { views.append(text("Checksums weren’t saved, because there were no files to list.", secondary: true)) }
            else if CopyCenter.shared.saveChecksums { views.append(text("Checksums weren’t saved, because the setting was off when this copy started.", secondary: true)) }
        }
        var wide: NSView?
        if task.maker != nil {
            let (view, update) = running("Saving checksums") { task.stop() }
            task.onProgress = { update(task.progress, task.isStopping) }
            update(task.progress, task.isStopping)
            views.append(view)
            wide = view
        }
        var row: [ActionButton] = []
        let center = CopyCenter.shared
        if r.succeeded {
            row.append(.make("Show") { if let u = task.finalURLs.first { BrowserWindowController.reveal(u) } })
            if r.checksumFiles.isEmpty && task.maker == nil && !task.record.saveChecksums {
                row.append(.make("Save Checksums Now") { task.saveChecksumsNow(); center.showWindow() })
            }
            if !r.checksumFiles.isEmpty {
                row.append(.make("Check This Copy") { r.checksumFiles.forEach { center.check(task.folder.appendingPathComponent($0)) } })
            }
        } else if !task.record.items.isEmpty {
            row.append(.make(task.record.hadStarted || r.alreadyThere ? "Continue" : "Try Again") { center.resume(task) })
            if task.record.hadStarted { row.append(.make("Move Partial Copy to Bin") { center.discard(task) }) }
        }
        row.append(.make("Dismiss") { center.dismiss(task) })
        views.append(buttons(row))
        let outer = column(views)
        wide?.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
        return outer
    }

    private func card(_ task: CheckTask) -> NSView {
        let title = "Check: \(task.file.lastPathComponent)"
        guard let r = task.report else {
            let (view, update) = running(title) { task.stop() }
            task.onProgress = { update(task.progress, task.isStopping) }
            update(task.progress, task.isStopping)
            return view
        }
        task.onProgress = nil
        let heading = r.cancelled ? "Check stopped" : r.succeeded ? "Every file matches its checksum" : "Check found problems"
        var views: [NSView] = [
            result(heading, r.succeeded ? .systemGreen : r.cancelled ? .systemGray : .systemOrange, r.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"),
            text(title), text("\(r.filesOK.formatted()) files match, \(bytes(r.bytesChecked)) read.", secondary: true)
        ]
        views += messages(r.problems) + messages(r.changed.map { "Changed: \($0)" })
            + messages(r.missing.map { "Missing: \($0)" }) + messages(r.unreadable.map { "Couldn’t read: \($0)" })
        views.append(buttons([.make("Dismiss") { CopyCenter.shared.dismiss(task) }]))
        return column(views)
    }
}
