// A session: a stored copy of the chosen folders from before the agent started, and another from when it stopped.
import Darwin
import Foundation

struct Store {
    let root: String
    static func open() throws -> Store {
        let raw = ProcessInfo.processInfo.environment["OHPHEW_HOME"] ?? NSHomeDirectory() + "/Library/Application Support/OhPhew"
        do { try FileManager.default.createDirectory(atPath: raw + "/sessions.noindex", withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        catch CocoaError.fileWriteOutOfSpace { throw Failure("Not enough free disk space to start.") }
        return Store(root: try resolve(raw))
    }
    var sessions: String { root + "/sessions.noindex" }
    var undos: String { root + "/undos.noindex" }              // restores made from the automatic history
    var checkpoints: String { root + "/checkpoints.noindex" }  // the automatic history itself
    var commands: Commands { Commands(file: root + "/commands.jsonl") }  // what agents said they ran in the last hour
    private var reserve: String { root + "/reserve" }

    /// Only one change at a time, across the window and the command line.
    func locked<T>(patience seconds: Int = 3, _ body: () throws -> T) throws -> T {
        let fd = Darwin.open(root + "/lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure(errno, root) }
        defer { close(fd) }
        var tries = seconds * 20
        while flock(fd, LOCK_EX | LOCK_NB) != 0, tries > 0 { usleep(50_000); tries -= 1 }
        guard tries > 0 else { throw Failure("OhPhew is already busy in another window. Try again when it finishes.") }
        setOpen(true)
        defer { setOpen(false) }
        return try body()
    }

    /// The copies are closed to everyone, including us, except while we use them: an agent that runs `rm -rf` on the whole
    /// home folder then cannot take them along. This stops accidents, not someone who changes the permissions on purpose.
    private func setOpen(_ open: Bool) {
        for d in [sessions, undos, checkpoints] where lookup(d) != nil {
            if chmod(d, open ? 0o700 : 0) != 0, open, errno == ENOSPC { unlink(reserve); chmod(d, 0o700) }
        }
    }

    /// A little disk space kept aside so that a restore still works when the disk is full.
    func fillReserve() {
        let size = 16 << 20
        guard lookup(reserve) == nil, freeSpace(root) > Int64(size) * 3 else { return }
        FileManager.default.createFile(atPath: reserve, contents: Data(count: size))
    }
    func releaseReserveIfLow() { if freeSpace(root) < 32 << 20 { unlink(reserve) } }

    /// Real paths of the chosen folders, without duplicates, or an explanation why one cannot be protected.
    func validated(_ paths: [String]) throws -> [String] {
        var folders: [String] = []
        for path in try paths.map(resolve).sorted(by: { $0.utf8.count < $1.utf8.count }) where !folders.contains(where: { isInside(path, $0) }) {
            guard lookup(path)?.isDir == true else { throw Failure("\(pretty(path)) is not a folder.") }
            if isInside(root, path) { throw Failure("\(pretty(path)) contains OhPhew's own storage. Choose the folders inside it that matter, such as Documents.") }
            if isInside(path, root) { throw Failure("That is OhPhew's own storage.") }
            var a = stat(), b = stat()
            lstat(path, &a); lstat(root, &b)
            guard a.st_dev == b.st_dev else { throw Failure("\(pretty(path)) is on a different disk from OhPhew's storage (\(pretty(root))), so it cannot be protected without copying everything.") }
            folders.append(path)
        }
        guard !folders.isEmpty else { throw Failure("Choose at least one folder.") }
        return folders
    }

    /// The folders to leave out: only those inside protected ones. They need not exist, a build folder comes and goes.
    func leftOut(_ paths: [String], of folders: [String]) throws -> [String] {
        var out: [String] = []
        for p in try paths.map(resolve).sorted(by: { $0.utf8.count < $1.utf8.count }) where folders.contains(where: { p != $0 && isInside(p, $0) }) && !out.contains(where: { isInside(p, $0) }) { out.append(p) }
        return out
    }

    /// Clones `folders` into the new folder `base`. `entries` is listed before cloning: anything edited in between then has a
    /// newer date than the list and gets compared byte by byte. Returns what could not be read.
    func capture(_ folders: [String], _ entries: [Entry], into base: String, skip: Skip = Skip(), spare: Int64 = 0) throws -> [String] {
        let need = Int64(entries.count) * 1024 + spare
        guard freeSpace(root) > need else { throw Failure("Not enough free disk space: OhPhew needs about \(max(need >> 20, 1)) MB to protect \(entries.count) items.") }
        guard mkdir(base, 0o700) == 0 else { throw Failure(errno, base) }
        var skipped: [String] = []
        for (i, folder) in folders.enumerated() where lookup(folder) != nil { try clone(folder, to: "\(base)/\(i)", skip: skip) { skipped.append($0) } }
        try Data(entries.map(\.line).joined(separator: "\0").utf8).write(to: URL(fileURLWithPath: base + "/list"))
        return skipped
    }

    func all() -> [Session] {
        let ids = (try? FileManager.default.contentsOfDirectory(atPath: sessions)) ?? []
        return ids.sorted().compactMap { Session(store: self, id: $0) }
    }
    func session(_ id: String?) throws -> Session {
        guard let s = id == nil ? all().last : Session(store: self, id: id!) else {
            throw Failure(id == nil ? "Nothing is protected yet. Start with: ohphew start FOLDER" : "No session called \(id!).")
        }
        return s
    }
}

extension Tree {
    static func load(_ base: String, _ folders: [String]) throws -> Tree {
        guard let data = FileManager.default.contents(atPath: base + "/list") else { throw Failure("The stored copy is damaged: \(base)/list is missing.") }
        var entries = String(decoding: data, as: UTF8.self).split(separator: "\0").compactMap(Entry.init(line:))
        // Copies made before libraries were left out still list them.
        let libraries = entries.filter { $0.isDir && !folders.contains($0.path) && ["node_modules", ".venv", "venv"].contains(lastName($0.path)) }.map(\.path)
        if !libraries.isEmpty {
            let python = Set(entries.lazy.filter { $0.path.hasSuffix("/pyvenv.cfg") }.map { parent($0.path) })
            var skip: String?
            let left = Set(libraries.filter { lastName($0) == "node_modules" || python.contains($0) })
            entries.removeAll { e in
                if let s = skip, isInside(e.path, s) { return true }
                skip = left.contains(e.path) ? e.path : nil
                return skip != nil
            }
        }
        return Tree(entries, stored: folders.enumerated().map { ($1, "\(base)/\($0)") })
    }
}

func newID(_ date: Date = Date()) -> String {
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX"); format.dateFormat = "yyyyMMdd-HHmmss-SSS"
    return format.string(from: date)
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
        var skip: Skip?              // folders that were left out on purpose
        var before: String?, after: String?   // set when the two states are checkpoints of the automatic history
    }
    let store: Store
    var info: Info
    var dir: String { (info.before == nil ? store.sessions : store.undos) + "/" + info.id }

    init?(store: Store, id: String) {
        guard let data = FileManager.default.contents(atPath: store.sessions + "/" + id + "/session.json"),
              let info = try? JSONDecoder().decode(Info.self, from: data) else { return nil }
        (self.store, self.info) = (store, info)
    }
    init(store: Store, info: Info) { (self.store, self.info) = (store, info) }
    private func save() throws { try JSONEncoder().encode(info).write(to: URL(fileURLWithPath: dir + "/session.json"), options: .atomic) }

    static func start(_ store: Store, _ paths: [String]) throws -> Session {
        if let open = store.all().last, open.info.stopped == nil { throw Failure("Already protecting \(open.info.folders.map(pretty).joined(separator: ", ")). Stop that first.") }
        let folders = try store.validated(paths)
        // Leftovers of a start that was interrupted before it finished.
        for id in (try? FileManager.default.contentsOfDirectory(atPath: store.sessions)) ?? [] where Session(store: store, id: id) == nil { try destroyStored(store.sessions + "/" + id) }

        let session = Session(store: store, info: Info(id: newID(), folders: folders, started: Date()))
        store.fillReserve()
        guard mkdir(session.dir, 0o700) == 0 else { throw Failure(errno, session.dir) }
        do {
            let entries = try session.info.folders.flatMap { try list($0) }
            session.info.skipped = try store.capture(folders, entries, into: session.dir + "/before", spare: 32 << 20)
            session.info.files = entries.lazy.filter { !$0.isDir }.count
            session.info.cloudOnly = entries.lazy.filter { $0.cloudOnly }.count
            try session.save()
        } catch { try? destroyStored(session.dir); throw error }
        return session
    }

    func stop() throws {
        guard info.stopped == nil else { return }
        store.releaseReserveIfLow()
        try destroyStored(dir + "/after")
        do { _ = try store.capture(info.folders, info.folders.flatMap { try list($0) }, into: dir + "/after") } catch { try? destroyStored(dir + "/after"); throw error }
        info.stopped = Date()
        try save()
    }

    func forget() throws {
        unlink(dir + "/session.json")
        try destroyStored(dir)
    }

    func tree(_ name: String) throws -> Tree {
        try Tree.load((name == "before" ? info.before : info.after) ?? "\(dir)/\(name)", info.folders)
    }
    /// Copies the version from before to the new folder `folder`, so that it can be looked at while the storage is closed again.
    func oldVersion(of c: Change, into folder: String) throws -> [String] {
        let before = try tree("before"), path = c.from ?? c.path, stored = before.content(path)
        guard before[path] != nil, lookup(stored) != nil else { throw Failure("There is no older version of \(lastName(path)).") }
        guard mkdir(folder, 0o700) == 0 else { throw Failure(errno, folder) }
        let copy = folder + "/" + lastName(path)
        try clone(stored, to: copy) { _ in }
        return before.inside(path).lazy.filter { !$0.isDir }.prefix(200).map { copy + $0.path.dropFirst(path.count) }
    }
    func live() throws -> Tree { Tree(try info.folders.flatMap { try list($0, skip: info.skip ?? Skip()) }) }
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
