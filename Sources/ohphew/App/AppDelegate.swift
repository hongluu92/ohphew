// The app: a menu bar icon that keeps watch, a window with a timeline, and a small panel when many files vanish at once.
import AppKit
import Combine
import ServiceManagement
import SwiftUI

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate, NSMenuItemValidation, NSToolbarDelegate {
    let model: Model
    var window: NSWindow!, spacePanel: NSPanel?, panel: NSPanel?, panelMoment: Checkpoint?, status: NSStatusItem!
    private var changes: AnyCancellable?
    var bar: NSToolbar?
    init(_ store: Store) { model = Model(store) }

    func applicationDidFinishLaunching(_ n: Notification) {
        buildMenus()

        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.image = NSImage(systemSymbolName: "arrow.uturn.backward.circle", accessibilityDescription: "OhPhew")
        status.menu = NSMenu(); status.menu!.delegate = self
        status.isVisible = true  // macOS remembers a hidden icon, and without it the app cannot be found

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 580), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "OhPhew"; window.isReleasedWhenClosed = false; window.delegate = self
        window.contentMinSize = NSSize(width: 820, height: 500); window.toolbarStyle = .unified
        NSWindow.allowsAutomaticWindowTabbing = false
        refresh(); window.center()
        // The model announces a change just before it happens, so look at it a moment later.
        changes = model.objectWillChange.receive(on: RunLoop.main).sink { [weak self] in self?.refresh() }
        model.alarm = { [weak self] in self?.alarm($0) }
        model.lowOnSpace = { [weak self] in self?.warnAboutSpace() }
        let minute = Timer(timeInterval: 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.model.checkSpace() } }
        minute.tolerance = 10; RunLoop.main.add(minute, forMode: .common)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(open), name: showYourself, object: model.store.root, suspensionBehavior: .deliverImmediately)
        model.watch()
        // Opened at login: stay out of the way.
        if model.config.folders.isEmpty || !ProcessInfo.processInfo.arguments.contains("--quiet") { open() }
        #if TESTHOOKS
        rehearse()
        #endif
    }

    // MARK: The window. AppKit builds the sidebar and toolbar, so that they look and behave as in every other app of that macOS.
    private static let status = NSToolbarItem.Identifier("status"), pauseItem = NSToolbarItem.Identifier("pause"), foldersItem = NSToolbarItem.Identifier("folders")

    private func host(_ view: some View) -> NSViewController {
        let c = NSHostingController(rootView: view); c.sizingOptions = []
        if #available(macOS 14, *) { c.sceneBridgingOptions = [] }  // title and toolbar are not SwiftUI's
        return c
    }

    /// Shows the welcome page or the history, and keeps the title and the toolbar up to date.
    private func refresh() {
        let empty = model.config.folders.isEmpty
        if window.contentViewController == nil || empty != (bar == nil) {
            let size = window.contentLayoutRect.isEmpty ? NSSize(width: 900, height: 580) : window.frame.size
            if empty { bar = nil; window.contentViewController = host(WelcomeView(model: model)) } else {
                let split = NSSplitViewController()
                let side = NSSplitViewItem(sidebarWithViewController: host(TimelineView(model: model))), main = NSSplitViewItem(viewController: host(DetailView(model: model)))
                (side.minimumThickness, side.maximumThickness, main.minimumThickness) = (240, 420, 500)
                split.addSplitViewItem(side); split.addSplitViewItem(main)
                split.splitView.autosaveName = "history"
                window.contentViewController = split
                bar = NSToolbar(identifier: "main"); bar!.delegate = self; bar!.displayMode = .iconOnly
            }
            window.toolbar = bar
            window.setFrame(NSRect(origin: window.frame.origin, size: size), display: true)
        }
        guard !empty else { window.title = "OhPhew"; window.subtitle = ""; return }
        let title = (model.config.paused ? "Paused: " : model.problem != nil ? "Not protecting " : model.waiting ? "Checking " : "Protecting ") + model.folders.map(lastName).joined(separator: ", ")
        let subtitle = model.waiting ? "Not protecting yet" : "\(model.files.formatted()) files · history uses about \(ByteCountFormatter.string(fromByteCount: model.size, countStyle: .file))"
        if window.title != title { window.title = title }
        if window.subtitle != subtitle { window.subtitle = subtitle }
        for i in bar?.items ?? [] {
            if i.itemIdentifier == Self.status { showStatus(i) }
            if i.itemIdentifier == Self.pauseItem { showPause(i) }
        }
    }
    private func showStatus(_ i: NSToolbarItem) {
        let stopped = !model.on || model.problem != nil
        let words = stopped ? "Not protecting" : model.waiting ? "Not protecting yet: checking your folders" : model.gaps ?? (model.free != nil ? "Disk almost full, old history may be deleted" : "Everything is protected") + (model.leftOut.isEmpty ? "" : " except " + model.leftOut.map(lastName).joined(separator: ", "))
        guard let view = i.view as? NSImageView else { return }
        view.image = NSImage(systemSymbolName: stopped ? "shield.slash" : model.waiting ? "shield" : model.gaps == nil && model.free == nil ? "checkmark.shield.fill" : "exclamationmark.shield.fill", accessibilityDescription: words)
        view.contentTintColor = model.waiting ? .secondaryLabelColor : stopped || model.gaps != nil || model.free != nil ? .systemOrange : .systemGreen
        i.toolTip = words + ". Up to a week of history is kept; the oldest goes first when the disk runs low."
    }
    private func showPause(_ i: NSToolbarItem) {
        let title = model.config.paused ? "Resume" : "Pause"
        guard i.label != title else { return }
        (i.label, i.toolTip) = (title, model.config.paused ? "Record changes again" : "Stop recording changes for a while. What you do meanwhile raises no warning.")
        i.image = NSImage(systemSymbolName: model.config.paused ? "play.fill" : "pause.fill", accessibilityDescription: title)
    }
    func toolbarDefaultItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] { [.toggleSidebar, .sidebarTrackingSeparator, Self.status, .flexibleSpace, Self.pauseItem, Self.foldersItem] }
    func toolbarAllowedItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(t) }
    func toolbar(_ t: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar: Bool) -> NSToolbarItem? {
        let i = NSToolbarItem(itemIdentifier: id)
        switch id {
        case Self.status:
            let view = NSImageView(); view.symbolConfiguration = .init(pointSize: 17, weight: .medium)
            i.view = view; i.label = "Status"; i.isNavigational = true; i.isBordered = false; showStatus(i)
        case Self.pauseItem: i.isBordered = true; i.target = self; i.action = #selector(pause); showPause(i)
        case Self.foldersItem: i.isBordered = true; i.target = self; i.action = #selector(changeFolders); i.title = "Folders…"; i.label = "Folders"; i.toolTip = "Choose which folders are protected"
        default: return nil
        }
        return i
    }

    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool { open(); return true }
    func applicationDidBecomeActive(_ n: Notification) { if window?.isVisible == true { model.load() } }

    private func buildMenus() {
        let bar = NSMenu()
        func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let top = NSMenuItem(), sub = NSMenu(title: title)
            items.forEach(sub.addItem); top.submenu = sub; bar.addItem(top)
            return sub
        }
        func item(_ title: String, _ action: Selector, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command, mine: Bool = false) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = modifiers; if mine { i.target = self }
            return i
        }
        _ = menu("OhPhew", [
            item("About OhPhew", #selector(NSApplication.orderFrontStandardAboutPanel(_:))), .separator(),
            item("Protected Folders…", #selector(changeFolders), ",", mine: true), item("Pause", #selector(pause), mine: true), .separator(),
            item("Hide OhPhew", #selector(NSApplication.hide(_:)), "h"), item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))), .separator(),
            item("Quit OhPhew", #selector(NSApplication.terminate(_:)), "q")])
        _ = menu("File", [item("Restore All", #selector(restore), mine: true), .separator(), item("Close Window", #selector(NSWindow.performClose(_:)), "w")])
        _ = menu("Edit", [item("Undo Restore", #selector(undoRestore), "z", mine: true)])
        _ = menu("View", [item("Show Sidebar", #selector(NSSplitViewController.toggleSidebar(_:)), "s", [.command, .control])])
        NSApp.windowsMenu = menu("Window", [item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"), item("Zoom", #selector(NSWindow.performZoom(_:))), .separator(), item("Show OhPhew", #selector(open), "0", mine: true)])
        NSApp.mainMenu = bar
    }
    func validateMenuItem(_ i: NSMenuItem) -> Bool {
        switch i.action {
        case #selector(restore):
            i.title = model.chosen.isEmpty ? "Restore All" : "Restore \(model.chosen.count) Selected"
            return window.isVisible && model.canRestore
        case #selector(undoRestore): return window.isVisible && model.canUndoRestore && (model.busy ?? "").isEmpty
        case #selector(pause): i.title = model.config.paused ? "Resume" : "Pause"; return !model.config.folders.isEmpty
        default: return true
        }
    }
    @objc func restore() { model.restore() }
    @objc func undoRestore() { model.undoRestore() }
    @objc func changeFolders() { open(); model.error = nil; if model.config.folders.isEmpty { model.chooseFolders() } else { model.showFolders = true } }

    @objc func open() { NSApp.setActivationPolicy(.regular); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    func windowWillClose(_ n: Notification) { if n.object as? NSWindow === window { NSApp.setActivationPolicy(.accessory) } }  // keeps watching

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector?, on: Bool = false) { let i = menu.addItem(withTitle: title, action: action, keyEquivalent: ""); i.target = self; i.state = on ? .on : .off }
        let names = model.folders.map(lastName).joined(separator: ", ")
        add(model.problem != nil ? "Not protecting: open for details" : model.config.folders.isEmpty ? "Not set up yet" : model.config.paused ? "Paused" : model.waiting ? "Not protecting yet: checking folders" : "Protecting \(names)", nil)
        menu.addItem(.separator())
        if let f = model.free { add("Disk almost full (\(Model.size(f)) free): Free Up Space…", #selector(freeUpSpace)); menu.addItem(.separator()) }
        for m in model.moments.prefix(5) {
            let i = menu.addItem(withTitle: "\(model.time(m))  \(m.summary)\(model.restored[m.id] == nil ? "" : " ✓")", action: #selector(showMoment(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = m.id
        }
        if !model.moments.isEmpty { menu.addItem(.separator()) }
        add("Open OhPhew…", #selector(open))
        if !model.config.folders.isEmpty { add("Protected Folders…", #selector(changeFolders)) }
        if !model.config.folders.isEmpty { add(model.config.paused ? "Resume" : "Pause", #selector(pause)) }
        if Model.isApp { add("Open at Login", #selector(login), on: SMAppService.mainApp.status == .enabled) }
        menu.addItem(.separator())
        add("Quit (stops protecting)", #selector(quit))
    }
    @objc func showMoment(_ item: NSMenuItem) { if let id = item.representedObject as? String { model.selected = [id] }; open() }
    @objc func freeUpSpace() { Model.openStorage() }
    @objc func pause() { model.togglePause() }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func login() { model.refreshLogin(); model.setLogin(!model.startsAtLogin); if model.error != nil { open() } }

    /// Called for every new moment.
    func alarm(_ m: Checkpoint) {
        // The moment in the panel may since have become part of this one.
        guard m.alarming else { if m.since ?? m.time <= panelMoment?.time ?? .distantPast { panel?.close(); panel = nil }; return }
        panel?.close(); spacePanel?.close(); spacePanel = nil; panelMoment = m
        let close = { [weak self] in self?.panel?.close(); self?.panel = nil }
        let mine = { [weak self] in
            close()
            guard let self, let p = model.itWasMe(m) else { return }
            panel = float(StopView(folder: p, stop: { [weak self] in close(); self?.model.stopProtecting(p) }, keep: { [weak self] in close(); self?.model.keepProtecting(p) }))
        }
        let show = { [weak self] in close(); self?.model.selected = [m.id]; self?.open() }
        panel = float(AlarmView(moment: m, undo: { [weak self] in show(); self?.undoWhenLoaded(m.id) }, show: show, close: mine))
    }
    /// Shows a small panel in the corner of the screen that does not take the keyboard.
    private func float(_ content: some View) -> NSPanel {
        let view = NSHostingView(rootView: content)
        if #available(macOS 13.3, *) { view.safeAreaRegions = [] }
        let size = view.fittingSize
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
        (p.titleVisibility, p.titlebarAppearsTransparent, p.level, p.hidesOnDeactivate, p.isReleasedWhenClosed) = (.hidden, true, .floating, false, false)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.contentView = view
        if let s = NSScreen.main?.visibleFrame { p.setFrameTopLeftPoint(NSPoint(x: s.maxX - size.width - 16, y: s.maxY - 12)) }
        p.orderFrontRegardless()
        return p
    }
    private func warnAboutSpace() {
        guard panel == nil, let free = model.free else { return }  // an alarm matters more, and the window says it too
        spacePanel?.close()
        let close = { [weak self] in self?.spacePanel?.close(); self?.spacePanel = nil }
        spacePanel = float(SpaceView(free: free, manage: { close(); Model.openStorage() }, close: { close() }))
    }
    /// The undo button of the panel: waits until that moment is on screen, then does what the big button does.
    func undoWhenLoaded(_ id: String) {
        Task {
            for _ in 0..<600 where model.busy != nil || model.selected != [id] || model.lines.isEmpty { try? await Task.sleep(for: .seconds(0.05)) }
            if model.selected == [id] { model.restore() }
        }
    }
}

private let showYourself = Notification.Name("local.ohphew.show")

/// Only one app per history, wherever the copies of it lie. A second one brings up the window of the first and ends.
private func isOnlyApp(_ store: Store) -> Bool {
    let fd = Darwin.open(store.root + "/app.lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)  // stays open, and so locked, until the app ends
    guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) != 0, errno == EWOULDBLOCK else { return true }
    DistributedNotificationCenter.default().postNotificationName(showYourself, object: store.root, userInfo: nil, deliverImmediately: true)
    // The other one may be on its way out, as in an update.
    for _ in 0..<20 { usleep(50_000); if flock(fd, LOCK_EX | LOCK_NB) == 0 { return true } }
    return false
}

@MainActor func runWindow(_ store: Store) {
    guard isOnlyApp(store) else { say("OhPhew is already open."); return }
    let app = NSApplication.shared, delegate = AppDelegate(store)
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
