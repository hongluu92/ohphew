import Foundation

let usage = """
Agent Undo: an undo button for when an AI agent changes your files.

Automatic: keeps a week of history, no need to start anything first
  agent-undo ui                  open the app (menu bar icon and window)
  agent-undo watch [FOLDER...]   the same without a window; Ctrl-C stops it
  agent-undo history             the moments when something changed
  agent-undo changes --at ID     what changed in one moment (ID or "last")
  agent-undo restore --at ID --all | PATH...     undo that moment, keep later work
  agent-undo restore --since ID --all | PATH...  undo that moment and everything after it
  agent-undo undo-restore --at last              undo the last such restore

By hand: one restore point
  agent-undo start FOLDER...     protect folders, then let the agent work
  agent-undo changes             what changed since then (--all for the full list, --json)
  agent-undo stop                the agent is done; later edits are yours and are kept
  agent-undo restore --all       put everything back
  agent-undo restore PATH...     put back only these files or folders
      --replace-newer            also replace files that changed after the session (they are saved first)
  agent-undo undo-restore        changed your mind: undo the last restore
  agent-undo sessions            list past sessions
  agent-undo forget ID           delete a session's stored copies for good

Downloaded libraries (node_modules, Python's .venv) are left out: install them again instead.

  --session ID                   use an older session instead of the latest
"""

func say(_ text: String) { print(text) }

func describe(_ r: Report) {
    let n = "\(r.files) file\(r.files == 1 ? "" : "s")"
    say(r.undoing ? "Restore undone: \(n) back to how the agent left them." : "Restored \(n). Changed your mind? agent-undo undo-restore")
    if !r.newer.isEmpty {
        say("\(r.newer.count) left alone because they changed since. To replace them too (they are saved first), add --replace-newer:")
        for p in r.newer.prefix(20) { say("  \(pretty(p))") }
        if r.newer.count > 20 { say("  … and \(r.newer.count - 20) more") }
    }
    for f in r.failed.prefix(20) { say("Could not restore \(f)") }
    if let why = r.stopped { say(why) }
}

func run(_ input: [String]) throws -> Int32 {
    var args = input
    func flag(_ name: String) -> Bool { if let i = args.firstIndex(of: name) { args.remove(at: i); return true }; return false }
    func option(_ name: String) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        defer { args.removeSubrange(i...i + 1) }
        return args[i + 1]
    }
    let at = option("--at"), since = option("--since")
    var id: String?
    if let i = args.firstIndex(of: "--session"), i + 1 < args.count { id = args[i + 1]; args.removeSubrange(i...i + 1) }
    let all = flag("--all"), json = flag("--json"), force = flag("--replace-newer")
    let inApp = Bundle.main.bundlePath.hasSuffix(".app")
    let command = args.isEmpty ? (inApp ? "ui" : "help") : args.removeFirst()
    if let bad = args.first(where: { $0.hasPrefix("--") }) { throw Failure("Unknown option \(bad)") }
    if ["help", "-h", "--help"].contains(command) { say(usage); return 0 }
    let store = try Store.open()
    if command == "ui" { MainActor.assumeIsolated { runWindow(store) }; return 0 }

    if command == "watch" { try watch(store, args) }

    let history = try History(store)
    func chosen() throws -> Session {
        guard let word = at ?? since else { return try store.session(id) }
        guard let newest = history.moments().first?.id else { throw Failure("Nothing has changed yet.") }
        let moment = word == "last" ? newest : word
        return try history.session(moment, since == nil ? moment : newest)
    }
    func finishInterrupted(_ s: Session) throws { if let r = try s.recover() { say("Finished a restore that was interrupted."); describe(r) } }
    return try store.locked {
        switch command {
        case "start":
            let s = try Session.start(store, args)
            say("Protected \(s.info.files) files in \(s.info.folders.map(pretty).joined(separator: ", ")). You can let the agent work now.")
            if !s.info.skipped.isEmpty { say("Not protected, because they cannot be read: \(s.info.skipped.map(pretty).joined(separator: ", "))") }
            if s.info.cloudOnly > 0 { say("\(s.info.cloudOnly) files exist only in iCloud and may not be protected. Download them first.") }
        case "stop":
            let s = try store.session(id)
            try s.stop()
            say("Stopped. \(try Review(s).rows.count) changes recorded. See them with: agent-undo changes")
        case "changes":
            let s = try chosen()
            try finishInterrupted(s)
            let r = try Review(s)
            if json {
                struct Line: Encodable { let kind: String, path: String, from: String?, isFolder: Bool, files: Int, detail: String?, state: String }
                let lines = r.rows.map { Line(kind: $0.kind.rawValue, path: $0.path, from: $0.from, isFolder: $0.isFolder, files: $0.files, detail: $0.detail, state: r.state($0).rawValue) }
                say(String(decoding: try JSONEncoder().encode(lines), as: UTF8.self))
                break
            }
            if r.rows.isEmpty { say("Nothing changed."); break }
            say("In \(s.info.folders.map(pretty).joined(separator: ", ")): \(headline(r.rows))")
            for row in all ? r.rows[...] : r.rows.prefix(60) {
                let note = [.restored: "   ✓ restored", .newer: "   ! changed again since"][r.state(row)] ?? ""
                say("  " + row.words(s.info.folders) + note)
            }
            if !all && r.rows.count > 60 { say("  … and \(r.rows.count - 60) more (--all shows them)") }
            say("This lists every change in the folder during the session, including any you made yourself.")
        case "restore":
            guard all != !args.isEmpty else { throw Failure("Say what to restore: --all, or the paths of files or folders.") }
            let s = try chosen()
            try finishInterrupted(s)
            let r = try s.restore(all ? nil : args, replaceNewer: force)
            describe(r)
            return r.failed.isEmpty && r.newer.isEmpty && r.stopped == nil ? 0 : 2
        case "undo-restore":
            let r = at == nil ? try store.session(id).undoRestore(replaceNewer: force) : try history.undoRestore(replaceNewer: force)
            describe(r)
            return r.failed.isEmpty && r.newer.isEmpty && r.stopped == nil ? 0 : 2
        case "history":
            let moments = history.moments(), restored = history.restored()
            if json { say(String(decoding: try JSONEncoder().encode(moments), as: UTF8.self)); break }
            if moments.isEmpty { say("Nothing has changed yet.") }
            for m in moments {
                let who = m.byUndo ? "  (you restored)" : m.agents.isEmpty ? "" : "  (\(m.agents.joined(separator: ", ")) running)"
                say("\(m.id)  \(m.summary): \(m.names.joined(separator: ", "))\(who)\(restored[m.id].map { $0 ? "  ✓ restored" : "  ✓ partly restored" } ?? "")")
            }
        case "sessions":
            for s in store.all() { say("\(s.info.id)  \(s.info.stopped == nil ? "running" : "stopped")  \(s.info.files) files  \(s.info.folders.map(pretty).joined(separator: ", "))") }
        case "forget":
            guard let id = args.first else { throw Failure("Which session? See: agent-undo sessions") }
            try store.session(id).forget()
            say("Deleted the stored copies of session \(id). It can no longer be undone.")
        default: throw Failure("Unknown command \(command). Try: agent-undo help")
        }
        return 0
    }
}

func watch(_ store: Store, _ paths: [String]) throws -> Never {
    let history = try History(store)
    if !paths.isEmpty { try history.set(.init(folders: store.validated(paths))) }
    if history.config.folders.isEmpty { try store.locked { try history.recoverConfig() } }
    guard !history.config.folders.isEmpty else { throw Failure("Which folders? For example: agent-undo watch ~/Documents ~/Desktop") }
    let watcher = Watcher(store)
    watcher.report = { made, problem in
        if let problem { say("Problem: \(problem)") }
        if let m = made { say(m.summary.isEmpty ? "Protected \(m.files) files." : "\(m.id)  \(m.summary)\(m.alarming ? "  <- to undo: agent-undo restore --at last --all" : "")") }
    }
    try watcher.start()
    say("Watching \(history.config.folders.map(pretty).joined(separator: ", ")). Ctrl-C stops.")
    withExtendedLifetime(watcher) { dispatchMain() }
}

neverDownloadFromCloud()
setvbuf(stdout, nil, _IOLBF, 0)
do { exit(try run(Array(CommandLine.arguments.dropFirst()))) } catch {
    if let f = error as? Failure, f.code == ENOSPC || f.code == EDQUOT { say("The disk is full, so nothing was changed. Free some space and try again."); exit(1) }
    FileHandle.standardError.write(Data("agent-undo: \(error)\n".utf8))
    exit(1)
}
