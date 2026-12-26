import AppKit

/// Copies the same things to more than one drive, one after another.
@MainActor
enum SeveralDrives {
    static func choose(_ sources: [URL]) {
        guard !sources.isEmpty else { return NSSound.beep() }
        let from = Set(sources.compactMap { FileOps.device($0) })
        let keys: Set<URLResourceKey> = [.volumeIsReadOnlyKey, .volumeAvailableCapacityKey, .volumeLocalizedFormatDescriptionKey]
        let drives = Places.volumes().compactMap { url -> (url: URL, label: String)? in
            guard url.path != "/", let device = FileOps.device(url), !from.contains(device),
                  let v = try? url.resourceValues(forKeys: keys), v.volumeIsReadOnly != true else { return nil }
            var label = Places.displayName(url)
            if let free = v.volumeAvailableCapacity { label += "  ·  " + ByteCountFormatter.string(fromByteCount: Int64(free), countStyle: .file) + " free" }
            if let format = v.volumeLocalizedFormatDescription { label += "  ·  " + format }
            return (url, label)
        }
        let alert = NSAlert()
        guard !drives.isEmpty else {
            alert.messageText = "No other drives are connected"
            alert.informativeText = "Connect the drives you want to copy to, then try again."
            alert.runModal()
            return
        }
        let what = sources.count == 1 ? "“\(Naming.toDisplay(sources[0].lastPathComponent))”" : "\(sources.count) items"
        alert.messageText = "Copy \(what) to which drives?"
        alert.informativeText = "It goes at the top level of each drive you tick. The copies run one after another, and each is checked."
        let picker = Picker(drives.map(\.label), button: alert.addButton(withTitle: "Copy"))
        alert.addButton(withTitle: "Cancel")
        alert.accessoryView = picker.view
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let picked = picker.ticked.map { drives[$0].url }
        checkNames(sources, picked, 0)
    }

    /// Every question is asked before the first copy starts, so you can walk away after that.
    private static func checkNames(_ sources: [URL], _ drives: [URL], _ i: Int) {
        guard i < drives.count else { return start(sources, drives) }
        NameCheck.beforeCopy(sources, into: drives[i], move: false) { checked in checkNames(checked, drives, i + 1) }
    }

    private static func start(_ sources: [URL], _ drives: [URL]) {
        var jobs: [(steps: [TransferStep], drive: URL)] = []
        for drive in drives {
            guard FileOps.exists(drive) else {
                return FileOps.shared.show(Transfer.Refused(errorDescription: "“\(drive.lastPathComponent)” isn’t connected any more, so nothing was copied."))
            }
            guard let steps = FileOps.shared.plan(sources, into: drive, move: false, canSkip: true) else { return }
            if !steps.isEmpty { jobs.append((steps, drive)) }
        }
        guard !jobs.isEmpty else { return }
        let center = CopyCenter.shared
        if jobs.count > 1 && !center.queueCopies { center.queueCopies = true }
        for job in jobs { center.start(job.steps, into: job.drive, move: false, done: nil) }
        center.showWindow(front: true)
    }

    @MainActor
    private final class Picker: NSObject {
        let view: NSView
        private let boxes: [NSButton]
        private let button: NSButton
        var ticked: [Int] { boxes.indices.filter { boxes[$0].state == .on } }

        init(_ labels: [String], button: NSButton) {
            boxes = labels.map { NSButton(checkboxWithTitle: $0, target: nil, action: nil) }
            self.button = button
            let stack = NSStackView(views: boxes)
            stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
            stack.frame = NSRect(origin: .zero, size: stack.fittingSize)
            view = stack
            super.init()
            for box in boxes { box.target = self; box.action = #selector(changed(_:)) }
            changed(nil)
        }
        @objc private func changed(_ sender: Any?) {
            button.isEnabled = !ticked.isEmpty
            button.title = ticked.count > 1 ? "Copy to \(ticked.count) Drives" : "Copy"
        }
    }
}
