// The app: a menu bar icon that keeps watch, a window with a timeline, and a small panel when many files vanish at once.
import AppKit
import QuickLook
import ServiceManagement
import SwiftUI

@MainActor final class Model: ObservableObject {
    struct Line: Identifiable { let id: Int, change: Change, state: Review.State }
    /// Many similar changes in one place (60 photos renamed) are shown as one line that opens up.
    struct Group: Identifiable { let id: String, lines: [Line] }
    var groups: [Group] {
        var at: [String: Int] = [:], out: [Group] = []
        for l in lines {
            let c = l.change, key = c.isFolder ? "\(l.id)" : "\(c.kind.rawValue)\0\(parent(c.path))\0\(c.from.map(parent) ?? "")"
            if let i = at[key] { out[i] = Group(id: key, lines: out[i].lines + [l]) } else { at[key] = out.count; out.append(Group(id: key, lines: [l])) }
        }
        return out.flatMap { g in g.lines.count > 5 ? [g] : g.lines.map { Group(id: "\($0.id)", lines: [$0]) } }
    }
    let store: Store, watcher: Watcher
    @Published var config = History.Config()
    @Published var moments: [Checkpoint] = []
    @Published var selected = Set<String>() { didSet { if selected != oldValue && !settling { (lines, chosen, report) = ([], [], nil); load() } } }
    @Published var info: Session.Info?
    @Published var lines: [Line] = []
    @Published var chosen = Set<Int>()
    @Published var busy: String?
    @Published var error: String?
    @Published var problem: String?       // the background watch cannot do its job
    @Published var report: Report?
    @Published var canUndoRestore = false
    @Published var files = 0
    @Published var preview: URL? {        // old versions shown in Quick Look; the copies go when it closes
        didSet { if preview == nil, oldValue != nil { previews = []; try? destroyStored(store.root + "/preview.noindex") } }
    }
    @Published var previews: [URL] = []
    var alarm: (Checkpoint) -> Void = { _ in }
    private var next: (() -> Void)?
    private var settling = false          // the selection is being set together with its lines
    private var newest: String? { (moments.first { !$0.byUndo } ?? moments.first)?.id }  // an undo is a moment too, but nobody wants to be taken to it

    init(_ store: Store) {
        (self.store, watcher) = (store, Watcher(store))
        watcher.report = { made, problem in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.problem = problem
                guard let made else { return }
                if made.alarming { self.alarm(made) }
                self.load(follow: true)
            }
        }
    }
    var pending: [Line] { lines.filter { $0.state != .restored } }
    var on: Bool { !config.folders.isEmpty && !config.paused }

    func watch() {
        do {
            let history = try History(store)
            if history.config.folders.isEmpty { try store.locked { try history.recoverConfig() } }
            config = history.config; if !config.folders.isEmpty { try watcher.start() }
        } catch { self.problem = "\(error)" }
        load(follow: true)
    }

    private struct Loaded: @unchecked Sendable { var moments: [Checkpoint] = [], files = 0, info: Session.Info?, lines: [Line] = [], canUndo = false, report: Report?, selected = Set<String>() }

    /// Runs file work off the main thread, then reloads. `follow`: jump to the newest moment if the newest was selected before.
    private func perform(_ label: String?, follow: Bool = false, _ work: @escaping @Sendable (History) throws -> Report?) {
        guard busy == nil else { next = { self.perform(label, follow: follow, work) }; return }
        if label != nil { error = nil }
        busy = label ?? ""
        let store = store, wanted = selected, jump = follow && (selected.isEmpty || selected == Set([newest].compactMap { $0 }))
        Task {
            let result: Result<Loaded, Error> = await Task.detached {
                Result {
                    let history = try History(store)
                    return try store.locked {
                        var out = Loaded()
                        out.report = try work(history)
                        if let r = try history.recover() { out.report = r }
                        out.moments = history.moments()
                        out.files = history.checkpoints().last?.files ?? 0
                        let newest = out.moments.first { !$0.byUndo } ?? out.moments.first
                        out.selected = jump ? Set([newest?.id].compactMap { $0 }) : wanted.intersection(out.moments.map(\.id))
                        let picked = out.moments.filter { out.selected.contains($0.id) }
                        if let last = picked.first, let first = picked.last {
                            let s = try history.session(first.id, last.id), review = try Review(s)
                            out.lines = review.rows.enumerated().map { Line(id: $0, change: $1, state: review.state($1)) }
                            out.info = s.info
                        }
                        out.canUndo = history.canUndoRestore
                        return out
                    }
                }
            }.value
            busy = nil
            switch result {
            case .failure(let e): if label != nil { error = "\(e)" }
            case .success(let l):
                if selected == wanted {
                    let words = { (all: [Line]) in all.map { $0.change.words([]) } }
                    if l.selected != selected { settling = true; selected = l.selected; settling = false; (chosen, report) = ([], nil) }
                    if words(l.lines) != words(lines) { chosen = [] }
                    (info, lines) = (l.info, l.lines)
                }
                (moments, files, canUndoRestore) = (l.moments, l.files, l.canUndo)
                if let r = l.report { report = r } else if label != nil { report = nil }
            }
            if let go = next { next = nil; go() }
        }
    }
    func load(follow: Bool = false) { perform(nil, follow: follow) { _ in nil } }

    func protect(_ paths: [String]) {
        do {
            let history = try History(store)
            try history.set(.init(folders: store.validated(paths)))
            (selected, error, problem) = ([], nil, nil)
            watch()
        } catch { self.error = "\(error)" }
    }
    func chooseFolders() {
        let panel = NSOpenPanel()
        (panel.canChooseDirectories, panel.canChooseFiles, panel.allowsMultipleSelection) = (true, false, true)
        panel.prompt = "Protect"; panel.message = "Choose the folders to protect. You can select several."
        if panel.runModal() == .OK { protect(panel.urls.map(\.path)) }
    }
    func protectUsual() { protect(["Desktop", "Documents"].map { NSHomeDirectory() + "/" + $0 }) }
    func togglePause() {
        do {
            let history = try History(store)
            var c = history.config; c.paused.toggle(); try history.set(c)
            watch()
        } catch { self.error = "\(error)" }
    }
    func restore(replaceNewer: Bool = false) {
        guard let info else { return }
        let picked = replaceNewer ? report?.newer : chosen.isEmpty ? nil : lines.filter { chosen.contains($0.id) }.map(\.change.path)
        perform("Putting things back…") { history in try Session(store: history.store, info: info).restore(picked, replaceNewer: replaceNewer) }
    }
    /// Shows how a file, or everything in a folder, looked before.
    func showOld(_ c: Change) {
        guard let info else { return }
        let store = store
        Task {
            let result: Result<[URL], Error> = await Task.detached {
                Result {
                    try store.locked {
                        let folder = store.root + "/preview.noindex"
                        try destroyStored(folder)
                        return try Session(store: store, info: info).oldVersion(of: c, into: folder).map { URL(fileURLWithPath: $0) }
                    }
                }
            }.value
            switch result {
            case .failure(let e): error = "\(e)"
            case .success(let l): (previews, preview) = (l, l.first)
            }
        }
    }
    func undoRestore() { perform("Undoing the restore…") { try $0.undoRestore() } }
}

struct MainView: View {
    @ObservedObject var model: Model

    var body: some View {
        Group {
            if model.config.folders.isEmpty { welcome } else {
                VStack(spacing: 0) {
                    header; Divider()
                    if let p = model.problem { banner(.red, "exclamationmark.triangle.fill", p) {} }
                    HStack(spacing: 0) { timeline.frame(width: 250); Divider(); detail }
                }
            }
        }.frame(minWidth: 820, minHeight: 500).quickLookPreview($model.preview, in: model.previews)
    }

    var welcome: some View {
        VStack(spacing: 14) {
            Image(systemName: "arrow.uturn.backward.circle.fill").font(.system(size: 64)).foregroundStyle(.tint)
            Text("An undo button for AI agents").font(.largeTitle.bold())
            Text("Agent Undo quietly remembers how your folders looked.\nIf an agent deletes or scrambles something, put it back in one click.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            Button("Protect Desktop and Documents") { model.protectUsual() }.controlSize(.large).buttonStyle(.borderedProminent).padding(.top, 6)
            Button("Choose Other Folders…") { model.chooseFolders() }
            Text("Everything stays on this Mac. It is not a backup: the history is on the same disk.\nDownloaded libraries (node_modules, .venv) are left out.").multilineTextAlignment(.center).font(.caption).foregroundStyle(.secondary)
            if let e = model.error { Text(e).foregroundStyle(.red).multilineTextAlignment(.center) }
        }.padding(40).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var header: some View {
        HStack {
            Image(systemName: model.on && model.problem == nil ? "checkmark.shield.fill" : "shield.slash").font(.title2).foregroundStyle(model.on && model.problem == nil ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text((model.on ? "Protecting " : "Paused: ") + model.config.folders.map(lastName).joined(separator: ", ")).font(.headline).lineLimit(1)
                Text("\(model.files) files · a week of history, less if the disk runs low").font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button(model.config.paused ? "Resume" : "Pause") { model.togglePause() }
            Button("Change Folders…") { model.chooseFolders() }
        }.padding(14)
    }

    @ViewBuilder var timeline: some View {
        if model.moments.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "clock").font(.system(size: 30)).foregroundStyle(.secondary)
                Text("Nothing has changed yet").foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(model.moments, selection: $model.selected) { m in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(m.time.formatted(date: Calendar.current.isDateInToday(m.time) ? .omitted : .abbreviated, time: .shortened)).fontWeight(.semibold)
                        Spacer()
                        if m.byUndo { Image(systemName: "arrow.uturn.backward").foregroundStyle(.secondary).help("Includes an undo you made") }
                        else if m.alarming { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).accessibilityLabel(m.manyDeleted ? "Many files deleted" : "Many files overwritten") }
                    }
                    Text(m.summary).lineLimit(1)
                    Text(m.names.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if !m.agents.isEmpty { Text(m.agents.joined(separator: ", ") + " running").font(.caption).foregroundStyle(.secondary).lineLimit(1).help("Running at the time. macOS does not reveal which app made a change.") }
                }.padding(.vertical, 3)
            }.listStyle(.sidebar).help("Shift-click to undo several moments together")
        }
    }

    @ViewBuilder var detail: some View {
        VStack(spacing: 0) {
            if let e = model.error { banner(.red, "exclamationmark.triangle.fill", e) {} }
            if let r = model.report { outcome(r) }
            if model.lines.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.shield").font(.system(size: 40)).foregroundStyle(.secondary)
                    Text(model.moments.isEmpty ? "All quiet. Changes will appear here." : "Choose a moment on the left.").foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if !model.pending.isEmpty { Text(headline(model.pending.map(\.change))).font(.title3.weight(.semibold)).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.top, 12) }
                List(model.groups) { g in
                    if g.lines.count == 1 { row(g.lines[0]) } else { DisclosureGroup { ForEach(g.lines) { row($0) } } label: { groupRow(g.lines) } }
                }.listStyle(.inset)
                Divider(); footer
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder func outcome(_ r: Report) -> some View {
        if let why = r.stopped { banner(.orange, "externaldrive.badge.exclamationmark", why) {} }
        else if r.undoing { banner(.blue, "arrow.uturn.forward.circle.fill", "Restore undone. The files are as they were before it.") {} }
        else if r.files > 0 { banner(.green, "checkmark.circle.fill", (model.pending.isEmpty ? "Everything is back. " : "") + "\(r.files) change\(r.files == 1 ? "" : "s") undone.") { if model.canUndoRestore { Button("Undo the Restore") { model.undoRestore() } } } }
        if !r.newer.isEmpty {
            banner(.orange, "hand.raised.fill", "\(r.newer.count) left alone because they changed again later.") {
                if !r.undoing { Button("Replace Them Too") { model.restore(replaceNewer: true) }.help("Your current versions are saved first.") }
            }
        }
        if let f = r.failed.first { banner(.red, "exclamationmark.triangle.fill", "Could not restore \(f)" + (r.failed.count > 1 ? " and \(r.failed.count - 1) more" : "")) {} }
    }
    func banner(_ color: Color, _ icon: String, _ text: String, @ViewBuilder button: () -> some View) -> some View {
        HStack { Image(systemName: icon).foregroundStyle(color); Text(text).font(.headline); Spacer(); button() }
            .padding(.horizontal, 16).padding(.vertical, 10).background(color.opacity(0.13))
    }

    func short(_ path: String) -> String { shortened(path, model.info?.folders ?? []) }

    func groupRow(_ lines: [Model.Line]) -> some View {
        let c = lines[0].change, ids = Set(lines.filter { $0.state != .restored }.map(\.id)), done = ids.isEmpty, l = look(c)
        return HStack(spacing: 10) {
            Toggle("", isOn: Binding(get: { !done && ids.isSubset(of: model.chosen) }, set: { if $0 { model.chosen.formUnion(ids) } else { model.chosen.subtract(ids) } }))
                .labelsHidden().disabled(done).accessibilityLabel("Select these \(lines.count) files")
            Image(systemName: l.icon).foregroundStyle(done ? .secondary : l.color).font(.title3).frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(lines.count) files in \(lastName(parent(c.path)))").fontWeight(.medium).lineLimit(1)
                Text("\(lastName(c.from ?? c.path)), \(lastName(lines[1].change.from ?? lines[1].change.path)) …").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if done { Label("Undone", systemImage: "checkmark").foregroundStyle(.green) } else { Text(l.word).foregroundStyle(l.color) }
        }.padding(.vertical, 3).opacity(done ? 0.6 : 1)
    }

    func look(_ c: Change) -> (icon: String, color: Color, word: String) {
        let folder = c.isFolder ? " folder" : ""
        return switch c.kind {
        case .deleted: ("trash.fill", .red, "Deleted" + folder)
        case .created: ("plus.circle.fill", .green, "New" + folder)
        case .edited: ("pencil.circle.fill", .orange, c.detail.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? "Edited")
        case .moved: ("arrow.right.circle.fill", .blue, (parent(c.from!) == parent(c.path) ? "Renamed" : "Moved") + folder)
        }
    }

    func row(_ line: Model.Line) -> some View {
        let c = line.change, look = look(c)
        let renamed = c.kind == .moved && parent(c.from!) == parent(c.path)
        let place = c.kind == .moved ? (renamed ? "was \(lastName(c.from!))" : "now in \(short(parent(c.path))), was \(short(c.from!))") : short(parent(c.path))
        return HStack(spacing: 10) {
            Toggle("", isOn: Binding(get: { model.chosen.contains(line.id) }, set: { if $0 { model.chosen.insert(line.id) } else { model.chosen.remove(line.id) } }))
                .labelsHidden().disabled(line.state == .restored).accessibilityLabel("Select \(lastName(c.path))")
            Image(systemName: look.icon).foregroundStyle(line.state == .restored ? .secondary : look.color).font(.title3).frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(lastName(c.path)).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text(place).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if c.kind != .created && (!c.isFolder || c.whole && c.files > 0) {
                Button { model.showOld(c) } label: { Image(systemName: "eye") }.buttonStyle(.borderless)
                    .help("Look at the version from before").accessibilityLabel("Look at the old version of \(lastName(c.from ?? c.path))")
            }
            if c.whole { Text("\(c.files) file\(c.files == 1 ? "" : "s")").foregroundStyle(.secondary) }
            switch line.state {
            case .restored: Label("Undone", systemImage: "checkmark").foregroundStyle(.green)
            case .newer: Text("Changed again since").foregroundStyle(.orange)
            case .changed: Text(look.word).foregroundStyle(look.color)
            }
        }.padding(.vertical, 3).opacity(line.state == .restored ? 0.6 : 1)
    }

    var footer: some View {
        HStack {
            Text("Every change made then, including your own. Later work is kept.").font(.caption).foregroundStyle(.secondary)
            Spacer()
            if let b = model.busy, !b.isEmpty { ProgressView().controlSize(.small); Text(b) }
            Button { model.restore() } label: {
                Label(model.chosen.isEmpty ? "Undo All of This" : "Undo \(model.chosen.count) Selected", systemImage: "arrow.uturn.backward").font(.headline).padding(.horizontal, 6)
            }.controlSize(.large).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(model.pending.isEmpty || model.busy ?? "" != "")
        }.padding(14)
    }
}

/// "132 files were just deleted" (or overwritten) in the corner of the screen. A plain panel, so it needs no notification permission.
struct AlarmView: View {
    let moment: Checkpoint, undo: () -> Void, show: () -> Void, close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: moment.manyDeleted ? "trash.circle.fill" : "pencil.circle.fill").font(.system(size: 34)).foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text(moment.manyDeleted ? "\(moment.deleted) files were just deleted" : "\(moment.edited ?? 0) files were just overwritten").font(.headline)
                    Text(moment.names.joined(separator: ", ")).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    if !moment.agents.isEmpty { Text(moment.agents.joined(separator: ", ") + " running").font(.callout).foregroundStyle(.secondary).lineLimit(2) }
                }
            }
            Text("Undo reverses all of it: \(moment.summary). Later work is kept.").font(.callout).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("It Was Me", action: close); Spacer()
                Button("Show", action: show)
                // Drawn by hand: a system button would be grey because this panel never takes the keyboard.
                Button(action: undo) { Label("Undo", systemImage: "arrow.uturn.backward").fontWeight(.semibold).foregroundStyle(.white).padding(.horizontal, 12).padding(.vertical, 5).background(Color.accentColor, in: Capsule()) }.buttonStyle(.plain)
            }
        }.padding(16).frame(width: 360).ignoresSafeArea()
    }
}

@MainActor private final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    let model: Model
    var window: NSWindow!, panel: NSPanel?, status: NSStatusItem!
    init(_ store: Store) { model = Model(store) }

    func applicationDidFinishLaunching(_ n: Notification) {
        let bar = NSMenu(), item = NSMenuItem(), sub = NSMenu()
        sub.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        sub.addItem(withTitle: "Quit Agent Undo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.submenu = sub; bar.addItem(item); NSApp.mainMenu = bar

        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.image = NSImage(systemSymbolName: "arrow.uturn.backward.circle", accessibilityDescription: "Agent Undo")
        status.menu = NSMenu(); status.menu!.delegate = self

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 580), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Agent Undo"; window.isReleasedWhenClosed = false; window.delegate = self
        window.contentView = NSHostingView(rootView: MainView(model: model))
        window.center()
        model.alarm = { [weak self] in self?.alarm($0) }
        model.watch()
        // Opened at login: stay out of the way.
        if model.config.folders.isEmpty || !ProcessInfo.processInfo.arguments.contains("--quiet") { open() }
        #if TESTHOOKS
        rehearse()
        #endif
    }
    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool { open(); return true }
    func applicationDidBecomeActive(_ n: Notification) { if window?.isVisible == true { model.load() } }

    @objc func open() { NSApp.setActivationPolicy(.regular); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    func windowWillClose(_ n: Notification) { if n.object as? NSWindow === window { NSApp.setActivationPolicy(.accessory) } }  // keeps watching

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector?, on: Bool = false) { let i = menu.addItem(withTitle: title, action: action, keyEquivalent: ""); i.target = self; i.state = on ? .on : .off }
        let names = model.config.folders.map(lastName).joined(separator: ", ")
        add(model.problem != nil ? "Not protecting: open for details" : model.config.folders.isEmpty ? "Not set up yet" : model.config.paused ? "Paused" : "Protecting \(names)", nil)
        menu.addItem(.separator())
        for m in model.moments.prefix(5) {
            let i = menu.addItem(withTitle: "\(m.time.formatted(date: .omitted, time: .shortened))  \(m.summary)", action: #selector(showMoment(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = m.id
        }
        if !model.moments.isEmpty { menu.addItem(.separator()) }
        add("Open Agent Undo…", #selector(open))
        if !model.config.folders.isEmpty { add(model.config.paused ? "Resume" : "Pause", #selector(pause)) }
        if Bundle.main.bundlePath.hasSuffix(".app") { add("Open at Login", #selector(login), on: SMAppService.mainApp.status == .enabled) }
        menu.addItem(.separator())
        add("Quit (stops protecting)", #selector(quit))
    }
    @objc func showMoment(_ item: NSMenuItem) { if let id = item.representedObject as? String { model.selected = [id] }; open() }
    @objc func pause() { model.togglePause() }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func login() {
        do { if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() } }
        catch { model.error = "Could not change the login setting: \(error.localizedDescription)"; open() }
    }

    func alarm(_ m: Checkpoint) {
        panel?.close()
        let close = { [weak self] in self?.panel?.close(); self?.panel = nil }
        let show = { [weak self] in close(); self?.model.selected = [m.id]; self?.open() }
        let view = NSHostingView(rootView: AlarmView(moment: m, undo: { [weak self] in show(); self?.undoWhenLoaded(m.id) }, show: show, close: { close() }))
        if #available(macOS 13.3, *) { view.safeAreaRegions = [] }
        let size = view.fittingSize
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
        (p.titleVisibility, p.titlebarAppearsTransparent, p.level, p.hidesOnDeactivate, p.isReleasedWhenClosed) = (.hidden, true, .floating, false, false)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.contentView = view
        if let s = NSScreen.main?.visibleFrame { p.setFrameTopLeftPoint(NSPoint(x: s.maxX - size.width - 16, y: s.maxY - 12)) }
        p.orderFrontRegardless()
        panel = p
    }
    /// The undo button of the panel: waits until that moment is on screen, then does what the big button does.
    func undoWhenLoaded(_ id: String) {
        Task {
            for _ in 0..<600 where model.busy != nil || model.selected != [id] || model.lines.isEmpty { try? await Task.sleep(for: .seconds(0.05)) }
            if model.selected == [id] { model.restore() }
        }
    }

    #if TESTHOOKS
    /// AGENT_UNDO_REHEARSE="protect:DIR run:SCRIPT alarm:a.png panelundo shot:b.png undo quit": uses the app's own buttons and draws it to files.
    func rehearse() {
        guard let script = ProcessInfo.processInfo.environment["AGENT_UNDO_REHEARSE"] else { return }
        func draw(_ w: NSWindow?, _ file: String) {
            guard let view = w?.contentView, let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { print("nothing to draw for \(file)"); return }
            view.cacheDisplay(in: view.bounds, to: image)
            try? image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: file))
        }
        Task {
            for step in script.split(separator: ";").map(String.init) {
                try? await Task.sleep(for: .seconds(1))
                while model.busy != nil { try? await Task.sleep(for: .seconds(0.05)) }
                let part = step.split(separator: ":", maxSplits: 1).map(String.init), arg = part.count > 1 ? part[1] : ""
                switch part[0] {
                case "protect": model.protect([arg]); while model.files == 0 { try? await Task.sleep(for: .seconds(0.05)) }
                case "run": let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", arg]; try? p.run()
                case "alarm": for _ in 0..<200 where panel == nil { try? await Task.sleep(for: .seconds(0.05)) }; try? await Task.sleep(for: .seconds(0.5)); draw(panel, arg)
                case "panelundo": (panel?.contentView as? NSHostingView<AlarmView>)?.rootView.undo()
                case "everything": model.restore()
                case "undo": model.undoRestore()
                case "old":
                    guard let c = model.lines.first(where: { lastName($0.change.path) == arg })?.change else { print("no line \(arg)"); break }
                    model.showOld(c)
                    for _ in 0..<100 where model.preview == nil && model.error == nil { try? await Task.sleep(for: .seconds(0.05)) }
                    try? await Task.sleep(for: .seconds(1))
                    print("old \(arg):", model.previews.count, model.preview.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "none", model.error ?? "", "panel:", NSApp.windows.contains { $0.className.contains("QLPreview") && $0.isVisible })
                    model.preview = nil
                case "pick": model.selected = Set(model.moments.prefix(Int(arg)!).map(\.id))
                case "shot": draw(window, arg)
                default: print("unknown step \(step)")
                }
            }
            NSApp.terminate(nil)
        }
    }
    #endif
}

@MainActor func runWindow(_ store: Store) {
    let app = NSApplication.shared, delegate = AppDelegate(store)
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
