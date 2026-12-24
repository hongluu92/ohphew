// A session: a stored copy of the chosen folders from before the agent started, and another from when it stopped.
import Darwin
import Foundation

struct Store {
    let root: String
    static func open() throws -> Store {
        let raw = ProcessInfo.processInfo.environment["AGENT_UNDO_HOME"] ?? NSHomeDirectory() + "/Library/Application Support/AgentUndo"
        do { try FileManager.default.createDirectory(atPath: raw + "/sessions.noindex", withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        catch CocoaError.fileWriteOutOfSpace { throw Failure("Not enough free disk space to start.") }
        return Store(root: try resolve(raw))
    }
    var sessions: String { root + "/sessions.noindex" }
    private var reserve: String { root + "/reserve" }

    /// Only one change at a time, across the window and the command line.
    func locked<T>(_ body: () throws -> T) throws -> T {
        let fd = Darwin.open(root + "/lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure(errno, root) }
        defer { close(fd) }
        var tries = 60
        while flock(fd, LOCK_EX | LOCK_NB) != 0, tries > 0 { usleep(50_000); tries -= 1 }
        guard tries > 0 else { throw Failure("Agent Undo is already busy in another window. Try again when it finishes.") }
        return try body()
    }

    /// A little disk space kept aside so that a restore still works when the disk is full.
    func fillReserve() {
        let size = 16 << 20
        guard lookup(reserve) == nil, freeSpace(root) > Int64(size) * 3 else { return }
        FileManager.default.createFile(atPath: reserve, contents: Data(count: size))
    }
    func releaseReserveIfLow() { if freeSpace(root) < 32 << 20 { unlink(reserve) } }

    func all() -> [Session] {
        let ids = (try? FileManager.default.contentsOfDirectory(atPath: sessions)) ?? []
        return ids.sorted().compactMap { Session(store: self, id: $0) }
    }
    func session(_ id: String?) throws -> Session {
        guard let s = id == nil ? all().last : Session(store: self, id: id!) else {
            throw Failure(id == nil ? "Nothing is protected yet. Start with: agent-undo start FOLDER" : "No session called \(id!).")
        }
        return s
    }
}

/// Real path without symlinks; the last parts may no longer exist (a deleted file).
func resolve(_ path: String) throws -> String {
    var head = path.hasPrefix("/") ? path : FileManager.default.currentDirectoryPath + "/" + path
    while head.count > 1 && head.hasSuffix("/") { head.removeLast() }
    var tail = ""
    while true {
        if let real = realpath(head, nil) { defer { free(real) }; return String(cString: real) + tail }
        guard head.count > 1 else { throw Failure("Cannot find \(path)") }
        tail = "/" + lastName(head) + tail
        head = parent(head)
    }
}

final class Session {
    struct Info: Codable {
        var id: String
        var folders: [String]
        var started: Date
        var stopped: Date?
        var skipped: [String] = []   // could not be read, so there is no copy of these
        var cloudOnly = 0
        var files = 0
    }
    let store: Store
    var info: Info
    var dir: String { store.sessions + "/" + info.id }

    init?(store: Store, id: String) {
        guard let data = FileManager.default.contents(atPath: store.sessions + "/" + id + "/session.json"),
              let info = try? JSONDecoder().decode(Info.self, from: data) else { return nil }
        (self.store, self.info) = (store, info)
    }
    private init(store: Store, info: Info) { (self.store, self.info) = (store, info) }
    private func save() throws { try JSONEncoder().encode(info).write(to: URL(fileURLWithPath: dir + "/session.json"), options: .atomic) }

    static func start(_ store: Store, _ paths: [String]) throws -> Session {
        if let open = store.all().last, open.info.stopped == nil { throw Failure("Already protecting \(open.info.folders.map(pretty).joined(separator: ", ")). Stop that first.") }
        var folders: [String] = []
        for path in try paths.map(resolve).sorted(by: { $0.utf8.count < $1.utf8.count }) where !folders.contains(where: { isInside(path, $0) }) {
            guard lookup(path)?.isDir == true else { throw Failure("\(pretty(path)) is not a folder.") }
            if isInside(store.root, path) { throw Failure("\(pretty(path)) contains Agent Undo's own storage. Choose the folders inside it that matter, such as Documents.") }
            if isInside(path, store.root) { throw Failure("That is Agent Undo's own storage.") }
            var a = stat(), b = stat()
            lstat(path, &a); lstat(store.root, &b)
            guard a.st_dev == b.st_dev else { throw Failure("\(pretty(path)) is on a different disk from Agent Undo's storage (\(pretty(store.root))), so it cannot be protected without copying everything.") }
            folders.append(path)
        }
        guard !folders.isEmpty else { throw Failure("Choose at least one folder.") }
        // Leftovers of a start that was interrupted before it finished.
        for id in (try? FileManager.default.contentsOfDirectory(atPath: store.sessions)) ?? [] where Session(store: store, id: id) == nil { try destroyStored(store.sessions + "/" + id) }

        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX"); format.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let session = Session(store: store, info: Info(id: format.string(from: Date()), folders: folders, started: Date()))
        store.fillReserve()
        guard mkdir(session.dir, 0o700) == 0 else { throw Failure(errno, session.dir) }
        do {
            let entries = try session.capture("before")
            session.info.files = entries.lazy.filter { !$0.isDir }.count
            session.info.cloudOnly = entries.lazy.filter { $0.flags & UInt32(SF_DATALESS) != 0 }.count
            try session.save()
        } catch { try? destroyStored(session.dir); throw error }
        return session
    }

    func stop() throws {
        guard info.stopped == nil else { return }
        store.releaseReserveIfLow()
        try destroyStored(dir + "/after")
        do { _ = try capture("after") } catch { try? destroyStored(dir + "/after"); throw error }
        info.stopped = Date()
        try save()
    }

    func forget() throws {
        unlink(dir + "/session.json")
        try destroyStored(dir)
    }

    /// Lists first, clones second: anything edited in between shows a newer date than the list and is then compared byte by byte.
    private func capture(_ name: String) throws -> [Entry] {
        let base = dir + "/" + name
        guard mkdir(base, 0o700) == 0 else { throw Failure(errno, base) }
        var skipped: [String] = []
        let entries = try info.folders.flatMap { try list($0) }
        let need = Int64(entries.count) * 1024 + (name == "before" ? 32 << 20 : 0)
        guard freeSpace(base) > need else { throw Failure("Not enough free disk space: Agent Undo needs about \(need >> 20) MB to protect \(entries.count) items.") }
        for (i, folder) in info.folders.enumerated() where lookup(folder) != nil { try clone(folder, to: "\(base)/\(i)") { skipped.append($0) } }
        try Data(entries.map(\.line).joined(separator: "\0").utf8).write(to: URL(fileURLWithPath: base + "/list"))
        if name == "before" { info.skipped = skipped }
        return entries
    }

    func tree(_ name: String) throws -> Tree {
        guard let data = FileManager.default.contents(atPath: "\(dir)/\(name)/list") else { throw Failure("The stored copy is damaged: \(dir)/\(name)/list is missing.") }
        let entries = String(decoding: data, as: UTF8.self).split(separator: "\0").compactMap(Entry.init(line:))
        return Tree(entries, stored: info.folders.enumerated().map { ($1, "\(dir)/\(name)/\($0)") })
    }
    func live() throws -> Tree { Tree(try info.folders.flatMap { try list($0) }) }
}

/// What the agent's session changed, and how each of those things looks right now.
struct Review {
    enum State: String, Codable { case changed, restored, newer }
    let before: Tree, after: Tree, live: Tree
    let changes: [Change]          // item by item
    let rows: [Change]             // summarized for people
    let differs: Set<String>       // paths where the folder now differs from before the session
    let newer: Set<String>         // paths touched after the session stopped and not simply restored

    init(_ s: Session) throws {
        before = try s.tree("before")
        live = try s.live()
        after = s.info.stopped == nil ? live : try s.tree("after")
        changes = compare(before, after)
        rows = summarize(changes, before, after)
        let paths = { (c: [Change]) in Set(c.flatMap { [$0.path, $0.from].compactMap { $0 } }) }
        let sinceStop = s.info.stopped == nil ? [] : paths(compare(after, live))
        differs = sinceStop.isEmpty ? paths(changes) : paths(compare(before, live))
        newer = sinceStop.intersection(differs)  // a restored item also differs from `after`, but is no conflict
    }
    private func hit(_ set: Set<String>, _ path: String, inside: Bool) -> Bool {
        set.contains(path) || inside && set.contains { isInside($0, path) }
    }
    func touchedSince(_ path: String, inside: Bool) -> Bool { hit(newer, path, inside: inside) }
    func state(_ row: Change) -> State {
        let places = [row.path, row.from].compactMap { $0 }
        if !places.contains(where: { hit(differs, $0, inside: row.whole) }) { return .restored }
        return places.contains(where: { hit(newer, $0, inside: row.whole) }) ? .newer : .changed
    }
}
