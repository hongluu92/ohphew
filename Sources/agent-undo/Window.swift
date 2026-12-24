// The window: a plain list of what changed and one big undo button.
import AppKit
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
    let store: Store
    @Published var info: Session.Info?
    @Published var lines: [Line] = []
    @Published var chosen = Set<Int>()
    @Published var busy: String?
    @Published var error: String?
    @Published var report: Report?
    @Published var canUndoRestore = false
    private var cost = 0.0
    private var next: (() -> Void)?

    init(_ store: Store) { self.store = store }
    var running: Bool { info != nil && info?.stopped == nil }
    var pending: [Line] { lines.filter { $0.state != .restored } }

    private struct Loaded: @unchecked Sendable { var info: Session.Info?, lines: [Line] = [], canUndo = false, report: Report? }

    /// Runs file work off the main thread, then reloads the list.
    func perform(_ label: String?, _ work: @escaping @Sendable (Store) throws -> Report?) {
        guard busy == nil else {
            if label != nil && busy == "" { next = { self.perform(label, work) } }  // clicked during a silent refresh
            return
        }
        if label != nil { error = nil }
        busy = label ?? ""
        let store = store, begun = Date()
        Task {
            let result: Result<Loaded, Error> = await Task.detached {
                Result {
                    try store.locked {
                        var out = Loaded()
                        out.report = try work(store)
                        guard let s = store.all().last else { return out }
                        if let r = try s.recover() { out.report = r }
                        let review = try Review(s)
                        out.lines = review.rows.enumerated().map { Line(id: $0, change: $1, state: review.state($1)) }
                        (out.info, out.canUndo) = (s.info, s.canUndoRestore)
                        return out
                    }
                }
            }.value
            cost = Date().timeIntervalSince(begun)
            busy = nil
            switch result {
            case .failure(let e): if label != nil { error = "\(e)" }
            case .success(let l):
                let words = { (all: [Line]) in all.map { $0.change.words([]) } }
                if words(l.lines) != words(lines) { chosen = [] }
                (info, lines, canUndoRestore) = (l.info, l.lines, l.canUndo)
                if let r = l.report { report = r } else if label != nil { report = nil }
            }
            if let go = next { next = nil; go() }
        }
    }
    func refresh() { if cost < 0.5 { perform(nil) { _ in nil } } }
    func protect() {
        let panel = NSOpenPanel()
        (panel.canChooseDirectories, panel.canChooseFiles, panel.allowsMultipleSelection) = (true, false, true)
        panel.prompt = "Protect"; panel.message = "Choose the folders an AI agent may touch."
        guard panel.runModal() == .OK else { return }
        let paths = panel.urls.map(\.path)
        perform("Protecting…") { _ = try Session.start($0, paths); return nil }
    }
    func protectAgain() { let paths = info?.folders ?? []; perform("Protecting…") { _ = try Session.start($0, paths); return nil } }
    func stop() { perform("Recording…") { try $0.session(nil).stop(); return nil } }
    func restore(replaceNewer: Bool = false) {
        let picked = replaceNewer ? report?.newer : chosen.isEmpty ? nil : lines.filter { chosen.contains($0.id) }.map(\.change.path)
        perform("Putting things back…") { try $0.session(nil).restore(picked, replaceNewer: replaceNewer) }
    }
    func undoRestore() { perform("Undoing the restore…") { try $0.session(nil).undoRestore() } }
}

struct MainView: View {
    @ObservedObject var model: Model
    let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 0) {
            if model.info == nil { welcome } else {
                header; Divider(); banners
                if !model.pending.isEmpty { Text(headline(model.pending.map(\.change))).font(.title3.weight(.semibold)).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.top, 12) }
                list; Divider(); footer
            }
        }
        .frame(minWidth: 680, minHeight: 480)
        .onAppear { model.perform(nil) { _ in nil } }
        .onReceive(tick) { _ in if NSApp.isActive { model.refresh() } }
    }

    var welcome: some View {
        VStack(spacing: 14) {
            Image(systemName: "arrow.uturn.backward.circle.fill").font(.system(size: 64)).foregroundStyle(.tint)
            Text("An undo button for AI agents").font(.largeTitle.bold())
            Text("Choose the folders an agent may touch, then let it work.\nIf it breaks something, put everything back in one click.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            Button("Choose Folders…") { model.protect() }.controlSize(.large).buttonStyle(.borderedProminent).padding(.top, 6)
            if let e = model.error { Text(e).foregroundStyle(.red) }
        }.padding(40).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle().fill(model.running ? .green : .secondary).frame(width: 9, height: 9)
                    Text(model.running ? "Protecting" : "Last session").font(.headline)
                    Text(model.info!.folders.map(pretty).joined(separator: ", ")).font(.headline).lineLimit(1).truncationMode(.middle)
                }
                Text("\(model.info!.files) files · since \(model.info!.started.formatted(date: .abbreviated, time: .shortened))" + (model.info!.stopped.map { " until \($0.formatted(date: .omitted, time: .shortened))" } ?? ""))
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if model.running { Button("Agent Is Done") { model.stop() }.help("Edits after this point count as yours and are kept.") }
            else { Button("Protect Again") { model.protectAgain() }; Button("Other Folders…") { model.protect() } }
        }.padding(16).disabled(model.busy ?? "" != "")
    }

    @ViewBuilder var banners: some View {
        if let e = model.error { banner(.red, "exclamationmark.triangle.fill", e) {} }
        if let r = model.report {
            if let why = r.stopped { banner(.orange, "externaldrive.badge.exclamationmark", why) {} }
            else if r.undoing { banner(.blue, "arrow.uturn.forward.circle.fill", "Restore undone. The files are how the agent left them again.") {} }
            else if r.files > 0 { banner(.green, "checkmark.circle.fill", (model.pending.isEmpty ? "Everything is back. " : "") + "\(r.files) change\(r.files == 1 ? "" : "s") undone.") { if model.canUndoRestore { Button("Undo the Restore") { model.undoRestore() } } } }
            if !r.newer.isEmpty {
                banner(.orange, "hand.raised.fill", "\(r.newer.count) left alone because they changed after the agent finished.") {
                    if !r.undoing { Button("Replace Them Too") { model.restore(replaceNewer: true) }.help("Your current versions are saved first.") }
                }
            }
            if let f = r.failed.first { banner(.red, "exclamationmark.triangle.fill", "Could not restore \(f)" + (r.failed.count > 1 ? " and \(r.failed.count - 1) more" : "")) {} }
        }
    }
    func banner(_ color: Color, _ icon: String, _ text: String, @ViewBuilder button: () -> some View) -> some View {
        HStack { Image(systemName: icon).foregroundStyle(color); Text(text).font(.headline); Spacer(); button() }
            .padding(.horizontal, 16).padding(.vertical, 10).background(color.opacity(0.13))
    }

    @ViewBuilder var list: some View {
        if model.lines.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "checkmark.shield").font(.system(size: 40)).foregroundStyle(.secondary)
                Text("Nothing has changed").font(.title3)
                if model.running { Text("Let the agent work. Changes appear here.").foregroundStyle(.secondary) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(model.groups) { g in
                if g.lines.count == 1 { row(g.lines[0]) } else { DisclosureGroup { ForEach(g.lines) { row($0) } } label: { groupRow(g.lines) } }
            }.listStyle(.inset)
        }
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
            Text("Shows every change in these folders during the session, including any you made yourself.").font(.caption).foregroundStyle(.secondary)
            Spacer()
            if let b = model.busy, !b.isEmpty { ProgressView().controlSize(.small); Text(b) }
            Button { model.restore() } label: {
                Label(model.chosen.isEmpty ? "Undo Everything" : "Undo \(model.chosen.count) Selected", systemImage: "arrow.uturn.backward").font(.headline).padding(.horizontal, 6)
            }.controlSize(.large).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(model.pending.isEmpty || model.busy ?? "" != "")
        }.padding(16)
    }
}

@MainActor private final class Delegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
}

@MainActor func runWindow(_ store: Store) {
    let app = NSApplication.shared, delegate = Delegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    let menu = NSMenu(), item = NSMenuItem(), sub = NSMenu()
    sub.addItem(withTitle: "Quit Agent Undo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    item.submenu = sub; menu.addItem(item); app.mainMenu = menu
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 560), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    window.title = "Agent Undo"
    let model = Model(store)
    window.contentView = NSHostingView(rootView: MainView(model: model))
    #if TESTHOOKS
    rehearse(model, window)
    #endif
    window.center(); window.makeKeyAndOrderFront(nil)
    app.activate(ignoringOtherApps: true)
    withExtendedLifetime(delegate) { app.run() }
}

#if TESTHOOKS
/// AGENT_UNDO_REHEARSE="shot:a.png everything shot:b.png undo": presses the window's own buttons and draws it to files, then quits.
@MainActor private func rehearse(_ model: Model, _ window: NSWindow) {
    guard let script = ProcessInfo.processInfo.environment["AGENT_UNDO_REHEARSE"] else { return }
    Task {
        for step in script.split(separator: " ") {
            try? await Task.sleep(for: .seconds(1.5))
            while model.busy != nil { try? await Task.sleep(for: .seconds(0.1)) }
            switch step {
            case "everything": model.restore()
            case "undo": model.undoRestore()
            case "stop": model.stop()
            default:
                guard let view = window.contentView, let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                view.cacheDisplay(in: view.bounds, to: image)
                try? image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: String(step.dropFirst(5))))
            }
        }
        NSApp.terminate(nil)
    }
}
#endif
