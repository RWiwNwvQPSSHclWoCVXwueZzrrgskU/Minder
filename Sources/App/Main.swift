import AppKit

@main
@MainActor
enum Main {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private var openedURL = false

    func applicationWillFinishLaunching(_ notification: Notification) { NSApp.mainMenu = buildMenu() }
    func applicationDidFinishLaunching(_ notification: Notification) {
        if !openedURL && BrowserWindowController.all.isEmpty { BrowserWindowController.open() }
        NSApp.activate(ignoringOtherApps: true)
        CopyCenter.shared.restore()
        SavedStore.shared.watchDrives()
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard CopyCenter.shared.isRunning else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "A copy is still running"
        alert.informativeText = "If you quit now it will be incomplete. You can continue it the next time you open Minder."
        alert.addButton(withTitle: "Keep Copying"); alert.addButton(withTitle: "Quit Anyway")
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }
    @objc func showCopies(_ sender: Any?) { CopyCenter.shared.showWindow(front: true) }
    @objc func toggleNameCheck(_ sender: Any?) { NameCheck.isOn.toggle() }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(toggleNameCheck(_:)) { item.state = NameCheck.isOn ? .on : .off }
        return true
    }
    @objc func checkCopy(_ sender: Any?) { CopyCenter.shared.chooseCheck() }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { BrowserWindowController.open() }
        return true
    }
    /// Folders sent here by other apps, or dropped on the Dock icon.
    func application(_ application: NSApplication, open urls: [URL]) {
        openedURL = true
        for url in urls where url.isFileURL {
            BrowserWindowController.open(FileItem(url: url).isFolder ? url : url.deletingLastPathComponent())
        }
    }
    @objc func newWindow(_ sender: Any?) { BrowserWindowController.open(Places.home) }

    private func buildMenu() -> NSMenu {
        typealias P = PaneController
        typealias W = BrowserWindowController
        let bar = NSMenu()
        func menu(_ title: String, _ fill: (NSMenu) -> Void) {
            let m = NSMenu(title: title); fill(m)
            let i = NSMenuItem(title: title, action: nil, keyEquivalent: ""); i.submenu = m
            bar.addItem(i)
        }
        @discardableResult
        func add(_ m: NSMenu, _ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command, _ object: Any? = nil) -> NSMenuItem {
            let i = m.addItem(withTitle: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods; i.representedObject = object
            return i
        }
        func function(_ n: Int) -> String { String(Character(UnicodeScalar(UInt32(NSF1FunctionKey + n - 1))!)) }
        func arrow(_ n: Int) -> String { String(Character(UnicodeScalar(UInt32(n))!)) }

        menu("Minder") { m in
            add(m, "About Minder", #selector(NSApplication.orderFrontStandardAboutPanel(_:)))
            m.addItem(.separator())
            add(m, "Hide Minder", #selector(NSApplication.hide(_:)), "h")
            add(m, "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option])
            m.addItem(.separator())
            add(m, "Quit Minder", #selector(NSApplication.terminate(_:)), "q")
        }
        menu("File") { m in
            add(m, "New Window", #selector(newWindow(_:)), "n")
            add(m, "New Tab", #selector(W.newWindowForTab(_:)), "t")
            add(m, "New Folder", #selector(P.newFolder(_:)), "n", [.command, .shift])
            m.addItem(.separator())
            add(m, "Open", #selector(P.openSelection(_:)), "o")
            add(m, "Open in New Tab", #selector(P.openInNewTab(_:)))
            add(m, "Open in Other Pane", #selector(P.openInOtherPane(_:)), "o", [.command, .option])
            add(m, "Quick Look", #selector(P.quickLook(_:)), "y")
            add(m, "Get Info", #selector(P.getInfo(_:)), "i")
            m.addItem(.separator())
            add(m, "Rename", #selector(P.renameSelection(_:)))
            add(m, "Duplicate", #selector(P.duplicateSelection(_:)), "d")
            add(m, "Compress", #selector(P.compressSelection(_:)))
            add(m, "Make Alias", #selector(P.aliasSelection(_:)), "a", [.command, .control])
            add(m, "Check Names…", #selector(P.checkNames(_:)))
            add(m, "Check Names Before Copying", #selector(toggleNameCheck(_:)))
            add(m, "Share…", #selector(P.share(_:)))
            add(m, "Add to Sidebar", #selector(P.addToSidebar(_:)), "t", [.command, .control])
            add(m, "Tags", nil).submenu = P.tagMenu(target: nil)
            m.addItem(.separator())
            add(m, "Copy to Other Pane", #selector(P.copyToOtherPane(_:)), function(5), [])
            add(m, "Move to Other Pane", #selector(P.moveToOtherPane(_:)), function(6), [])
            add(m, "Copy to Several Drives…", #selector(P.copyToDrives(_:)))
            m.addItem(.separator())
            add(m, "Move to Bin", #selector(P.trashSelection(_:)), "\u{8}")
            add(m, "Put Back", #selector(P.putBack(_:)))
            add(m, "Delete Immediately…", #selector(P.deleteSelection(_:)), "\u{8}", [.command, .option])
            add(m, "Empty Bin…", #selector(P.emptyBin(_:)), "\u{8}", [.command, .shift])
            m.addItem(.separator())
            add(m, "Find", #selector(W.find(_:)), "f")
            add(m, "Close", #selector(NSWindow.performClose(_:)), "w")
        }
        menu("Edit") { m in
            add(m, "Undo", Selector(("undo:")), "z")
            m.addItem(.separator())
            add(m, "Cut", #selector(NSText.cut(_:)), "x")
            add(m, "Copy", #selector(NSText.copy(_:)), "c")
            add(m, "Copy as Pathname", #selector(P.copyPath(_:)), "c", [.command, .option])
            add(m, "Paste", #selector(NSText.paste(_:)), "v")
            add(m, "Move Items Here", #selector(P.pasteMoving(_:)), "v", [.command, .option])
            add(m, "Select All", #selector(NSText.selectAll(_:)), "a")
        }
        menu("View") { m in
            add(m, "as Icons", #selector(P.viewAsIcons(_:)), "1")
            add(m, "as List", #selector(P.viewAsList(_:)), "2")
            add(m, "as Columns", #selector(P.viewAsColumns(_:)), "3")
            add(m, "as Gallery", #selector(P.viewAsGallery(_:)), "4")
            m.addItem(.separator())
            let sort = NSMenu(title: "Sort By")
            for (k, t) in [(SortKey.name, "Name"), (.modified, "Date Modified"), (.size, "Size"), (.kind, "Kind")] {
                add(sort, t, #selector(P.sortBy(_:)), "", .command, k.rawValue)
            }
            add(m, "Sort By", nil).submenu = sort
            add(m, "Folders First", #selector(W.toggleFoldersFirst(_:)))
            add(m, "Show Hidden Files", #selector(W.toggleHidden(_:)), ".", [.command, .shift])
            m.addItem(.separator())
            add(m, "One Pane", #selector(W.showOnePane(_:)), "1", [.command, .option])
            add(m, "Two Panes", #selector(W.showTwoPanes(_:)), "2", [.command, .option])
            add(m, "Two Tabs", #selector(W.showTwoTabs(_:)), "3", [.command, .option])
            add(m, "Swap Panes", #selector(W.swapPanes(_:)))
            add(m, "Reset View", #selector(W.resetView(_:)))
            m.addItem(.separator())
            add(m, "Customise Sidebar…", #selector(W.customiseSidebar(_:)))
            add(m, "Lock Sidebar", #selector(W.toggleSidebarLock(_:)), "l", [.command, .option])
            add(m, "Show or Hide Sidebar", #selector(NSSplitViewController.toggleSidebar(_:)), "s", [.command, .control])
        }
        menu("Go") { m in
            add(m, "Back", #selector(P.goBack(_:)), "[")
            add(m, "Forward", #selector(P.goForward(_:)), "]")
            add(m, "Enclosing Folder", #selector(P.goUp(_:)), arrow(NSUpArrowFunctionKey))
            add(m, "Open Selection", #selector(P.openSelection(_:)), arrow(NSDownArrowFunctionKey))
            m.addItem(.separator())
            @MainActor func place(_ t: String, _ u: URL, _ k: String) { add(m, t, #selector(P.goToPlace(_:)), k, [.command, .shift], u) }
            let h = Places.home
            place("Documents", h.appendingPathComponent("Documents", isDirectory: true), "o")
            place("Desktop", h.appendingPathComponent("Desktop", isDirectory: true), "d")
            add(m, "Downloads", #selector(P.goToPlace(_:)), "l", [.command, .shift], h.appendingPathComponent("Downloads", isDirectory: true))
            place("Home", h, "h")
            place("Computer", Places.volumesFolder, "c")
            place("iCloud Drive", Places.iCloud, "i")
            place("Applications", URL(fileURLWithPath: "/Applications", isDirectory: true), "a")
            m.addItem(.separator())
            add(m, "Go to Folder…", #selector(P.goToFolder(_:)), "g", [.command, .shift])
            add(m, "Connect to Server…", #selector(P.connectToServer(_:)), "k")
        }
        menu("Tools") { m in
            add(m, "Compare Panes…", #selector(W.comparePanes(_:)), "k", [.command, .option])
            add(m, "Find Duplicates…", #selector(W.findDuplicates(_:)))
            add(m, "Disk Space…", #selector(W.diskSpace(_:)))
        }
        let saved = NSMenuItem(title: "Saved", action: nil, keyEquivalent: "")
        saved.submenu = SavedStore.menu()
        bar.addItem(saved)
        menu("Window") { m in
            add(m, "Minimise", #selector(NSWindow.performMiniaturize(_:)), "m")
            add(m, "Zoom", #selector(NSWindow.performZoom(_:)))
            m.addItem(.separator())
            add(m, "Copies", #selector(showCopies(_:)), "0", [.command, .option])
            add(m, "Check a Copy…", #selector(checkCopy(_:)))
            NSApp.windowsMenu = m
        }
        return bar
    }
}
