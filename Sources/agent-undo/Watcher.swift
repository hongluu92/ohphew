// Notices when files change (FSEvents, no admin rights) and records a checkpoint once things calm down.
import CoreServices
import Darwin
import Foundation

final class Watcher: @unchecked Sendable {
    private let store: Store, queue = DispatchQueue(label: "agent-undo.watch")
    private var stream: FSEventStreamRef?, timer: DispatchSourceTimer?, lock: Int32 = -1
    private var first: Date?, last = Date(), removed = 0, agents = Set<String>(), notBefore = Date.distantPast, lastPrune = Date.distantPast
    private let quiet: Double
    /// Called on the watcher's queue: a new moment, or nil plus a problem to show (nil, nil when a problem is over).
    var report: (Checkpoint?, String?) -> Void = { _, _ in }

    init(_ store: Store) {
        self.store = store
        quiet = Double(ProcessInfo.processInfo.environment["AGENT_UNDO_QUIET"] ?? "") ?? 20
    }

    /// Starts watching the configured folders. Also call it after the folders changed.
    func start() throws {
        if lock < 0 {
            lock = open(store.root + "/watch.lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { close(lock); lock = -1; throw Failure("Agent Undo is already running. Look for its icon in the menu bar.") }
        }
        let history = try History(store)
        if history.config.folders.isEmpty { try store.locked { try history.recoverConfig() } }
        let folders = history.config.folders
        queue.sync {
            stopStream()
            guard !folders.isEmpty else { return }
            var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
            let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer
            stream = FSEventStreamCreate(nil, { _, info, count, paths, flags, _ in
                let paths = unsafeBitCast(paths, to: NSArray.self) as! [String]
                Unmanaged<Watcher>.fromOpaque(info!).takeUnretainedValue().noticed(paths, UnsafeBufferPointer(start: flags, count: count))
            }, &context, folders as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3, FSEventStreamCreateFlags(flags))
            FSEventStreamSetDispatchQueue(stream!, queue)
            FSEventStreamStart(stream!)
            // Catches up with whatever happened while nobody was watching.
            (first, last) = (.distantPast, .distantPast)
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: 0.5)
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
        }
    }
    func stop() { queue.sync { stopStream() } }
    private func stopStream() {
        timer?.cancel(); timer = nil
        if let s = stream { FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s); stream = nil }
    }

    private func noticed(_ paths: [String], _ flags: UnsafeBufferPointer<FSEventStreamEventFlags>) {
        for (p, f) in zip(paths, flags) where !p.hasSuffix("/" + ignoredName) && !p.contains("/node_modules/") {
            if first == nil { first = Date(); agents = [] }
            last = Date()
            if f & UInt32(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagMustScanSubDirs) != 0 { removed += 1 }
        }
    }

    private func tick() {
        guard let begun = first else { return }
        let now = Date()
        if agents.isEmpty { agents = runningAgents() }
        // Many removals: do not wait long, someone may want to undo right now.
        let calm = now.timeIntervalSince(last) >= (removed >= 20 ? min(quiet, 2) : quiet)
        guard now >= notBefore, calm || now.timeIntervalSince(begun) > 300 else { return }
        (first, removed) = (nil, 0)
        do {
            let history = try History(store)
            if history.config.paused { return }
            let made = try store.locked {
                _ = try history.recover()
                let made = try history.record(agents: agents.union(runningAgents()).sorted())
                if now.timeIntervalSince(lastPrune) > 600 { try history.prune(); lastPrune = now }
                return made
            }
            notBefore = Date().addingTimeInterval(Date().timeIntervalSince(now) * 20)  // at most about 5% of one core
            report(made, nil)
        } catch {
            first = first ?? now; last = now; notBefore = now.addingTimeInterval(10)
            report(nil, "\(error)")
        }
    }
}

/// Known agents among this user's processes. macOS does not reveal which program changed a file, so this is only a hint.
func runningAgents() -> Set<String> {
    let known = ["claude": "Claude", "codex": "Codex", "chatgpt": "ChatGPT", "cursor": "Cursor", "cursor-agent": "Cursor", "gemini": "Gemini", "omp": "Oh My Pi", "opencode": "OpenCode", "aider": "Aider", "freefall": "freefall", "goose": "Goose"]
    var pids = [pid_t](repeating: 0, count: 8192)
    let n = Int(proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))) / MemoryLayout<pid_t>.size
    var found = Set<String>()
    for pid in pids.prefix(max(n, 0)) where pid > 0 {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { continue }
        var raw = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &raw, &size, nil, 0) == 0 else { continue }
        // argc, program path, padding, then the arguments: "claude ..." or "node /path/to/codex ..."
        for word in raw[4..<min(size, 4096)].split(separator: 0).prefix(3) {
            if let name = known[lastName("/" + String(decoding: word, as: UTF8.self)).lowercased()] { found.insert(name) }
        }
    }
    return found
}
