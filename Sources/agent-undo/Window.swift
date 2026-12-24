// The app: a menu bar icon that keeps watch, a window with a timeline, and a small panel when many files vanish at once.
import AppKit
import Combine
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
    @Published var restored: [String: Bool] = [:]   // moments already restored: true when completely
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
    @Published var newest: Checkpoint?    // the last copy, with what could not be stored in it
    @Published var size: Int64 = 0
    @Published var showFolders = false
    @Published var changing = false       // the choice of folders is being saved
    @Published var startsAtLogin = true   // stays true where it cannot be changed (not started as an app)
    private var next: (() -> Void)?
    private var settling = false          // the selection is being set together with its lines
    private var newestMoment: String? { (moments.first { !$0.byUndo } ?? moments.first)?.id }  // an undo is a moment too, but nobody wants to be taken to it

    init(_ store: Store) {
        (self.store, watcher) = (store, Watcher(store))
        watcher.report = { made, problem in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.problem = problem
                guard let made else { return }
                self.alarm(made)
                self.load(follow: true)
            }
        }
    }
    var pending: [Line] { lines.filter { $0.state != .restored } }
    /// False once a restore has left only files that changed later: those need the "replace" button instead.
    var canRestore: Bool { !pending.isEmpty && (busy ?? "").isEmpty && !(report?.newer.isEmpty == false && pending.allSatisfy { $0.state == .newer }) }
    /// The time of a moment, with seconds when another one happened in the same minute.
    func time(_ m: Checkpoint, day: Bool = true) -> String {
        let minute = { (d: Date) in Int(d.timeIntervalSince1970 / 60) }
        let shared = moments.contains { $0.id != m.id && minute($0.time) == minute(m.time) }
        return m.time.formatted(date: !day || Calendar.current.isDateInToday(m.time) ? .omitted : .abbreviated, time: shared ? .standard : .shortened)
    }
    /// The moments by day, newest first.
    var days: [(day: Date, moments: [Checkpoint])] {
        var out: [(day: Date, moments: [Checkpoint])] = []
        for m in moments {
            let day = Calendar.current.startOfDay(for: m.time)
            if out.last?.day == day { out[out.count - 1].moments.append(m) } else { out.append((day, [m])) }
        }
        return out
    }
    func name(ofDay d: Date) -> String {
        Calendar.current.isDateInToday(d) ? "Today" : Calendar.current.isDateInYesterday(d) ? "Yesterday" : d.formatted(.dateTime.weekday(.wide).day().month())
    }
    var on: Bool { !config.folders.isEmpty && !config.paused }

    func watch() {
        do {
            let history = try History(store)
            if history.config.folders.isEmpty { try store.locked { try history.recoverConfig() } }
            config = history.config; if !config.folders.isEmpty { try watcher.start() }
        } catch { self.problem = "\(error)" }
        load(follow: true)
    }

    private struct Loaded: @unchecked Sendable { var moments: [Checkpoint] = [], restored: [String: Bool] = [:], files = 0, last: Checkpoint?, size: Int64 = 0, info: Session.Info?, lines: [Line] = [], canUndo = false, report: Report?, selected = Set<String>() }

    /// Runs file work off the main thread, then reloads. `follow`: jump to the newest moment if the newest was selected before.
    private func perform(_ label: String?, follow: Bool = false, _ work: @escaping @Sendable (History) throws -> Report?) {
        guard busy == nil else { next = { self.perform(label, follow: follow, work) }; return }
        if label != nil { error = nil }
        busy = label ?? ""
        let store = store, wanted = selected, jump = follow && (selected.isEmpty || selected == Set([newestMoment].compactMap { $0 }))
        Task {
            let result: Result<Loaded, Error> = await Task.detached {
                Result {
                    let history = try History(store)
                    return try store.locked {
                        var out = Loaded()
                        out.report = try work(history)
                        if let r = try history.recover() { out.report = r }
                        (out.moments, out.restored) = (history.moments(), history.restored())
                        (out.last, out.size) = (history.checkpoints().last, history.size())
                        out.files = out.last?.files ?? 0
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
                (newest, size) = (l.last, l.size); refreshLogin()
                (moments, restored, files, canUndoRestore) = (l.moments, l.restored, l.files, l.canUndo)
                if let r = l.report { report = r } else if label != nil { report = nil }
            }
            if let go = next { next = nil; go() }
        }
    }
    func load(follow: Bool = false) { perform(nil, follow: follow) { _ in nil } }

    /// Protects exactly these folders. What changed until now is recorded first, so that it can still be restored.
    func protect(_ paths: [String]) {
        guard !changing else { return }
        (changing, error) = (true, nil)
        let store = store
        Task {
            let result: Result<Void, Error> = await Task.detached {
                Result {
                    let folders = try store.validated(paths), history = try History(store)
                    guard folders != history.config.folders else { return }
                    try store.locked(patience: 120) {  // a copy of a large folder may be under way
                        _ = try? history.record()
                        var c = history.config; c.folders = folders; try history.set(c)
                    }
                }
            }.value
            changing = false
            switch result {
            case .failure(let e): error = "\(e)"
            case .success: problem = nil; watch()
            }
        }
    }
    func add(_ paths: [String]) { if !paths.isEmpty { protect(config.folders + paths) } }
    func remove(_ path: String) { protect(config.folders.filter { $0 != path }) }
    var folders: [String] { config.folders.sorted { lastName($0).localizedStandardCompare(lastName($1)) == .orderedAscending } }
    /// Everyday folders that are not protected yet.
    var suggestions: [String] {
        ["Desktop", "Documents", "Downloads", "Pictures"].map { NSHomeDirectory() + "/" + $0 }.filter { p in lookup(p) != nil && !config.folders.contains { isInside(p, $0) } }
    }
    func chooseFolders() {
        let panel = NSOpenPanel()
        (panel.canChooseDirectories, panel.canChooseFiles, panel.allowsMultipleSelection) = (true, false, true)
        panel.prompt = "Protect"; panel.message = "Choose a folder to protect. Folders that are already protected stay protected."
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory())
        if panel.runModal() == .OK { add(panel.urls.map(\.path)) }
    }
    static let isApp = Bundle.main.bundlePath.hasSuffix(".app") && ProcessInfo.processInfo.environment["AGENT_UNDO_REHEARSE"] == nil  // a rehearsal must not touch the login items
    func refreshLogin() { startsAtLogin = !Self.isApp || SMAppService.mainApp.status == .enabled }
    func setLogin(_ on: Bool) {
        guard Self.isApp else { return }
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
        catch { self.error = "Could not change the login setting: \(error.localizedDescription)" }
        refreshLogin()
    }
    /// What the green shield would otherwise hide.
    var gaps: String? {
        guard let n = newest else { return nil }
        let parts = [n.skipped.isEmpty ? nil : "\(n.skipped.count) could not be read", n.cloudOnly == 0 ? nil : "\(n.cloudOnly) only in iCloud"].compactMap { $0 }
        return parts.isEmpty ? nil : "Not protected: " + parts.joined(separator: ", ")
    }
    func protectUsual() { add(["Desktop", "Documents"].map { NSHomeDirectory() + "/" + $0 }) }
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
    func undoRestore() { perform("Undoing Restore…") { try $0.undoRestore() } }
}

/// Quiet text that still reads well: the system's own secondary color has a contrast of only 3.9:1 on white.
private extension Text { func quiet() -> some View { foregroundStyle(.primary.opacity(0.75)) } }

/// Shown until there is a folder to protect.
struct WelcomeView: View {
    @ObservedObject var model: Model
    @State private var atLogin = true

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 96, height: 96).accessibilityHidden(true)
            Text("An undo button for AI agents").font(.largeTitle.bold())
            Text("Agent Undo quietly remembers how your folders looked.\nIf an agent deletes or scrambles something, put it back in one click.")
                .quiet().multilineTextAlignment(.center)
            if Model.isApp { Toggle("Open at login, so that protection does not stop when you restart", isOn: $atLogin) }
            Button("Protect Desktop and Documents") { model.setLogin(atLogin); model.protectUsual() }.controlSize(.large).buttonStyle(.borderedProminent).padding(.top, 6)
            Button("Choose Other Folders…") { model.setLogin(atLogin); model.chooseFolders() }
            Text("Everything stays on this Mac. It is not a backup: the history is on the same disk.\nDownloaded libraries (node_modules, .venv) are left out.").font(.caption).quiet().multilineTextAlignment(.center)
            if let e = model.error { Text(e).foregroundStyle(.red).multilineTextAlignment(.center) }
        }.padding(40).frame(maxWidth: .infinity, maxHeight: .infinity)
            .dropDestination(for: URL.self) { urls, _ in model.add(urls.map(\.path)); return true }
    }
}

/// The sidebar: the moments when something changed.
struct TimelineView: View {
    @ObservedObject var model: Model
    var body: some View {
        if model.moments.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "clock").font(.system(size: 30)).foregroundStyle(.secondary)
                Text("Nothing has changed yet").quiet()
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { scroll in List(selection: $model.selected) {
                ForEach(model.days, id: \.day) { d in
                    Section { ForEach(d.moments) { row($0) } } header: { Text(model.name(ofDay: d.day)).quiet() }
                }
            }.listStyle(.sidebar)
                .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in model.objectWillChange.send() }  // today becomes yesterday
                // A new moment is added above what is on screen, so bring it into view.
                .onChange(of: model.moments.first?.id) { top in
                    if let top, model.moments.prefix(3).contains(where: { model.selected.contains($0.id) }) { DispatchQueue.main.async { scroll.scrollTo(top, anchor: .top) } }
                }
                .onChange(of: model.selected) { now in if now.count == 1, let id = now.first { DispatchQueue.main.async { scroll.scrollTo(id) } } } }
        }
    }

    func row(_ m: Checkpoint) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(m.summary).fontWeight(.semibold).lineLimit(2).foregroundStyle(.primary.opacity(0.9))  // plain text fades too much in a window that is not in front
                Spacer()
                if model.restored[m.id] == nil, m.alarming { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).accessibilityLabel(m.manyDeleted ? "Many files deleted" : "Many files overwritten") }
            }
            Text(model.time(m, day: false) + (m.byUndo ? " · you restored" : "")).font(.callout).quiet()
            Text(m.names.joined(separator: ", ")).font(.caption).quiet().lineLimit(1)
            if let all = model.restored[m.id] {
                HStack(spacing: 4) { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green); Text(all ? "Restored" : "Partly restored").quiet() }.font(.caption)
            } else if m.alarming, !m.agents.isEmpty { Text(m.agents.joined(separator: ", ") + " running").font(.caption).quiet().lineLimit(2) }
        }.padding(.vertical, 3).help(m.summary + (m.agents.isEmpty ? "" : "\n\(m.agents.joined(separator: ", ")) running at the time. macOS does not reveal which app made a change."))
    }
}

/// The large part of the window: what changed in the chosen moment.
struct DetailView: View {
    @ObservedObject var model: Model
    @State private var showGaps = false

    var body: some View {
        VStack(spacing: 0) {
            if let p = model.problem { banner(.red, "exclamationmark.triangle.fill", p) {} }
            if model.config.paused { banner(.orange, "pause.circle.fill", "Paused. Changes are not being recorded.") { Button("Resume") { model.togglePause() } } }
            if let gaps = model.gaps {
                notice(gaps) { Button("Show…") { showGaps = true }.popover(isPresented: $showGaps) { gapList } }
            }
            if !model.startsAtLogin { notice("Protection stops when you restart.") { Button("Open at Login") { model.setLogin(true) } } }
            detail
        }.sheet(isPresented: $model.showFolders) { folderList }
            .dropDestination(for: URL.self) { urls, _ in model.add(urls.map(\.path)); model.showFolders = true; return true }
            .quickLookPreview($model.preview, in: model.previews)
    }
    /// Something worth knowing that is not an emergency.
    func notice(_ text: String, @ViewBuilder button: () -> some View) -> some View {
        VStack(spacing: 0) {
            HStack { Image(systemName: "info.circle").foregroundStyle(.orange); Text(text).font(.callout); Spacer(); button().controlSize(.small) }.padding(.horizontal, 16).padding(.vertical, 6)
            Divider()
        }
    }

    var folderList: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Protected Folders").font(.title3.bold())
            VStack(spacing: 0) {
                ForEach(model.folders, id: \.self) { f in
                    if f != model.folders.first { Divider() }
                    HStack(spacing: 10) {
                        Image(systemName: "folder.fill").foregroundStyle(.blue).font(.title3)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(lastName(f)).fontWeight(.medium)
                            Text(pretty(f)).font(.caption).quiet().lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        Button("Remove") { model.remove(f) }.disabled(model.changing || model.config.folders.count == 1)
                            .help(model.config.folders.count == 1 ? "At least one folder is needed. To stop for a while, use Pause." : "Stop protecting this folder. The files stay where they are.")
                            .accessibilityLabel("Stop protecting \(lastName(f))")
                    }.padding(.horizontal, 12).padding(.vertical, 8)
                }
            }.background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Button { model.chooseFolders() } label: { Label("Add Folder…", systemImage: "plus") }
                if model.changing { ProgressView().controlSize(.small); Text("Saving…").quiet() }
            }.disabled(model.changing)
            if !model.suggestions.isEmpty {
                HStack {
                    Text("Often used:").quiet()
                    ForEach(model.suggestions, id: \.self) { p in Button("+ " + lastName(p)) { model.add([p]) }.accessibilityLabel("Protect \(lastName(p))") }
                }.controlSize(.small).disabled(model.changing)
            }
            if let e = model.error { Text(e).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            Text("You can also drag folders from Finder into this window. Removing a folder deletes nothing: its files stay, and past changes can still be restored while they are in the history.").font(.caption).quiet().fixedSize(horizontal: false, vertical: true)
            HStack { Spacer(); Button("Done") { model.showFolders = false }.keyboardShortcut(.defaultAction) }
        }.padding(20).frame(width: 520)
            .dropDestination(for: URL.self) { urls, _ in model.add(urls.map(\.path)); return true }
    }

    var gapList: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let n = model.newest, n.cloudOnly > 0 { Text("\(n.cloudOnly) files exist only in iCloud. Open or download them in Finder, and they are protected from the next change on.") }
            if let n = model.newest, !n.skipped.isEmpty {
                Text("macOS does not let Agent Undo read these:")
                ForEach(n.skipped.prefix(12), id: \.self) { Text(pretty($0)).font(.caption).textSelection(.enabled) }
                if n.skipped.count > 12 { Text("… and \(n.skipped.count - 12) more").font(.caption) }
            }
        }.frame(width: 360, alignment: .leading).padding(16)
    }

    @ViewBuilder var detail: some View {
        VStack(spacing: 0) {
            if let e = model.error { banner(.red, "exclamationmark.triangle.fill", e) {} }
            if let r = model.report { outcome(r) }
            if model.lines.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.shield").font(.system(size: 40)).foregroundStyle(.secondary)
                    Text(model.moments.isEmpty ? "All quiet. Changes will appear here." : "Choose a moment on the left.").quiet()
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
        else if r.files > 0 { banner(.green, "checkmark.circle.fill", (model.pending.isEmpty ? "Everything is back. " : "") + "\(r.files) change\(r.files == 1 ? "" : "s") reversed.") { if model.canUndoRestore { Button("Undo Restore") { model.undoRestore() } } } }
        if !r.newer.isEmpty {
            banner(.orange, "hand.raised.fill", r.newer.count == 1 ? "1 file was left alone because it changed again later." : "\(r.newer.count) files were left alone because they changed again later.") {
                if !r.undoing { Button(r.newer.count == 1 ? "Replace It Too" : "Replace Them Too") { model.restore(replaceNewer: true) }.help("Your current versions are saved first.") }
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
                Text("\(lastName(c.from ?? c.path)), \(lastName(lines[1].change.from ?? lines[1].change.path)) …").font(.caption).quiet().lineLimit(1)
            }
            Spacer()
            if done { restoredMark } else { Text(l.word) }
        }.padding(.vertical, 3).alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    }

    /// Status words are in the normal text color, only the icon is colored: green or orange letters are too faint to read.
    var restoredMark: some View { Label { Text("Restored") } icon: { Image(systemName: "checkmark").foregroundStyle(.green) } }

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
                Text(place).font(.caption).quiet().lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if c.kind != .created && (!c.isFolder || c.whole && c.files > 0) {
                Button { model.showOld(c) } label: { Image(systemName: "eye") }.buttonStyle(.borderless)
                    .help("Look at the version from before").accessibilityLabel("Look at the old version of \(lastName(c.from ?? c.path))")
            }
            if c.whole { Text("\(c.files) file\(c.files == 1 ? "" : "s")").quiet() }
            switch line.state {
            case .restored: restoredMark
            case .newer: Label { Text("Changed again since") } icon: { Image(systemName: "hand.raised.fill").foregroundStyle(.orange) }
            case .changed: Text(look.word)
            }
        }.padding(.vertical, 3).alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    }

    var footer: some View {
        HStack {
            Text("Every change made then, including your own. Later work is kept.").font(.caption).quiet()
            Spacer()
            if let b = model.busy, !b.isEmpty { ProgressView().controlSize(.small); Text(b) }
            Button { model.restore() } label: {
                Label(model.chosen.isEmpty ? "Restore All" : "Restore \(model.chosen.count) Selected", systemImage: "arrow.uturn.backward").font(.headline).padding(.horizontal, 6)
            }.controlSize(.large).buttonStyle(.borderedProminent).disabled(!model.canRestore)
        }.padding(14)
    }
}

extension Checkpoint {
    /// "from 14:02 to 14:05"; with seconds when that is the same minute.
    var span: String {
        let start = since ?? time, day = Calendar.current.isDate(start, inSameDayAs: time)
        let show = { (d: Date, s: Date.FormatStyle.TimeStyle) in d.formatted(date: day ? .omitted : .abbreviated, time: s) }
        let short = (show(start, .shortened), show(time, .shortened))
        return short.0 == short.1 ? "from \(show(start, .standard)) to \(show(time, .standard))" : "from \(short.0) to \(short.1)"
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
                    Text(moment.manyDeleted ? "\(moment.lost ?? moment.deleted) files were just deleted" : "\(moment.rewritten ?? moment.edited ?? 0) files were just overwritten").font(.headline)
                    Text(moment.names.joined(separator: ", ")).font(.callout).quiet().lineLimit(1)
                }
            }
            Text("Restore reverses everything that changed \(moment.span), including your own edits: \(moment.summary). Later work is kept.").font(.callout).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("It Was Me", action: close); Spacer()
                Button("Show", action: show)
                // Drawn by hand: a system button would be grey because this panel never takes the keyboard.
                Button(action: undo) { Label("Restore", systemImage: "arrow.uturn.backward").fontWeight(.semibold).foregroundStyle(.white).padding(.horizontal, 12).padding(.vertical, 5).background(Color.accentColor, in: Capsule()) }.buttonStyle(.plain)
            }
        }.padding(16).frame(width: 360).ignoresSafeArea()
    }
}

@MainActor private final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate, NSMenuItemValidation, NSToolbarDelegate {
    let model: Model
    var window: NSWindow!, panel: NSPanel?, panelMoment: Checkpoint?, status: NSStatusItem!
    private var changes: AnyCancellable?, bar: NSToolbar?
    init(_ store: Store) { model = Model(store) }

    func applicationDidFinishLaunching(_ n: Notification) {
        buildMenus()

        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.image = NSImage(systemSymbolName: "arrow.uturn.backward.circle", accessibilityDescription: "Agent Undo")
        status.menu = NSMenu(); status.menu!.delegate = self

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 580), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Agent Undo"; window.isReleasedWhenClosed = false; window.delegate = self
        window.contentMinSize = NSSize(width: 820, height: 500); window.toolbarStyle = .unified
        NSWindow.allowsAutomaticWindowTabbing = false
        refresh(); window.center()
        // The model announces a change just before it happens, so look at it a moment later.
        changes = model.objectWillChange.receive(on: RunLoop.main).sink { [weak self] in self?.refresh() }
        model.alarm = { [weak self] in self?.alarm($0) }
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
        guard !empty else { window.title = "Agent Undo"; window.subtitle = ""; return }
        let title = (model.config.paused ? "Paused: " : "Protecting ") + model.folders.map(lastName).joined(separator: ", ")
        let subtitle = "\(model.files.formatted()) files · history uses about \(ByteCountFormatter.string(fromByteCount: model.size, countStyle: .file))"
        if window.title != title { window.title = title }
        if window.subtitle != subtitle { window.subtitle = subtitle }
        for i in bar?.items ?? [] {
            if i.itemIdentifier == Self.status { showStatus(i) }
            if i.itemIdentifier == Self.pauseItem { showPause(i) }
        }
    }
    private func showStatus(_ i: NSToolbarItem) {
        let stopped = !model.on || model.problem != nil
        let words = stopped ? "Not protecting" : model.gaps ?? "Everything is protected"
        guard let view = i.view as? NSImageView else { return }
        view.image = NSImage(systemSymbolName: stopped ? "shield.slash" : model.gaps == nil ? "checkmark.shield.fill" : "exclamationmark.shield.fill", accessibilityDescription: words)
        view.contentTintColor = stopped || model.gaps != nil ? .systemOrange : .systemGreen
        i.toolTip = words + ". Up to a week of history is kept; the oldest goes first when the disk runs low."
    }
    private func showPause(_ i: NSToolbarItem) {
        let title = model.config.paused ? "Resume" : "Pause"
        guard i.label != title else { return }
        (i.label, i.toolTip) = (title, model.config.paused ? "Record changes again" : "Stop recording changes for a while")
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
        _ = menu("Agent Undo", [
            item("About Agent Undo", #selector(NSApplication.orderFrontStandardAboutPanel(_:))), .separator(),
            item("Protected Folders…", #selector(changeFolders), ",", mine: true), item("Pause", #selector(pause), mine: true), .separator(),
            item("Hide Agent Undo", #selector(NSApplication.hide(_:)), "h"), item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))), .separator(),
            item("Quit Agent Undo", #selector(NSApplication.terminate(_:)), "q")])
        _ = menu("File", [item("Restore All", #selector(restore), mine: true), .separator(), item("Close Window", #selector(NSWindow.performClose(_:)), "w")])
        _ = menu("Edit", [item("Undo Restore", #selector(undoRestore), "z", mine: true)])
        _ = menu("View", [item("Show Sidebar", #selector(NSSplitViewController.toggleSidebar(_:)), "s", [.command, .control])])
        NSApp.windowsMenu = menu("Window", [item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"), item("Zoom", #selector(NSWindow.performZoom(_:))), .separator(), item("Show Agent Undo", #selector(open), "0", mine: true)])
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
        add(model.problem != nil ? "Not protecting: open for details" : model.config.folders.isEmpty ? "Not set up yet" : model.config.paused ? "Paused" : "Protecting \(names)", nil)
        menu.addItem(.separator())
        for m in model.moments.prefix(5) {
            let i = menu.addItem(withTitle: "\(model.time(m))  \(m.summary)\(model.restored[m.id] == nil ? "" : " ✓")", action: #selector(showMoment(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = m.id
        }
        if !model.moments.isEmpty { menu.addItem(.separator()) }
        add("Open Agent Undo…", #selector(open))
        if !model.config.folders.isEmpty { add("Protected Folders…", #selector(changeFolders)) }
        if !model.config.folders.isEmpty { add(model.config.paused ? "Resume" : "Pause", #selector(pause)) }
        if Model.isApp { add("Open at Login", #selector(login), on: SMAppService.mainApp.status == .enabled) }
        menu.addItem(.separator())
        add("Quit (stops protecting)", #selector(quit))
    }
    @objc func showMoment(_ item: NSMenuItem) { if let id = item.representedObject as? String { model.selected = [id] }; open() }
    @objc func pause() { model.togglePause() }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func login() { model.refreshLogin(); model.setLogin(!model.startsAtLogin); if model.error != nil { open() } }

    /// Called for every new moment.
    func alarm(_ m: Checkpoint) {
        // The moment in the panel may since have become part of this one.
        guard m.alarming else { if m.since ?? m.time <= panelMoment?.time ?? .distantPast { panel?.close(); panel = nil }; return }
        panel?.close(); panelMoment = m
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
        /// Asks the window server, which also draws the toolbar and materials. An app may do that for its own windows without permission.
        func photo(_ w: NSWindow?, _ file: String) {
            typealias Take = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
            guard let w, let f = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage"),
                  let image = unsafeBitCast(f, to: Take.self)(.null, 1 << 3, UInt32(w.windowNumber), 1 << 0 | 1 << 4)?.takeRetainedValue() else { print("no photo for \(file)"); return }
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: file))
        }
        func draw(_ w: NSWindow?, _ file: String) {
            guard let view = w?.contentView, let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { print("nothing to draw for \(file)"); return }
            // The window's own background is not part of its content, so paint it first.
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
            view.effectiveAppearance.performAsCurrentDrawingAppearance { NSColor.windowBackgroundColor.setFill(); view.bounds.fill() }
            NSGraphicsContext.restoreGraphicsState()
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
                case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
                case "gaps": model.newest?.cloudOnly = 3; model.newest?.skipped = ["/private.key"]; model.startsAtLogin = false
                case "folders": model.showFolders = arg != "off"; try? await Task.sleep(for: .seconds(0.6))
                case "add": model.add([arg])
                case "remove": model.remove(arg)
                case "sheet": photo(window.attachedSheet, arg)
                case "pause": pause()
                case "status": while model.changing { try? await Task.sleep(for: .seconds(0.05)) }; print(model.config.folders.map(lastName), model.error ?? "ok")
                case "size": let p = arg.split(separator: "x").compactMap { Double($0) }; window.setContentSize(NSSize(width: p[0], height: p[1]))
                case "return": if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) { _ = window.performKeyEquivalent(with: e); window.sendEvent(e) }
                case "menus":
                    for m in NSApp.mainMenu!.items { m.submenu!.update(); print(m.submenu!.title, m.submenu!.items.filter { !$0.isSeparatorItem }.map { "\($0.title)\($0.isEnabled ? "" : " (off)")" }) }
                case "old":
                    guard let c = model.lines.first(where: { lastName($0.change.path) == arg })?.change else { print("no line \(arg)"); break }
                    model.showOld(c)
                    for _ in 0..<100 where model.preview == nil && model.error == nil { try? await Task.sleep(for: .seconds(0.05)) }
                    try? await Task.sleep(for: .seconds(1))
                    print("old \(arg):", model.previews.count, model.preview.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "none", model.error ?? "", "panel:", NSApp.windows.contains { $0.className.contains("QLPreview") && $0.isVisible })
                    model.preview = nil
                case "pick": model.selected = Set(model.moments.prefix(Int(arg)!).map(\.id))
                case "shot": photo(window, arg)
                case "sidebar": NSApp.sendAction(#selector(NSSplitViewController.toggleSidebar(_:)), to: window.contentViewController, from: nil)
                case "front": open()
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
