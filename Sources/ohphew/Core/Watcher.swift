// Notices when files change (FSEvents, no admin rights) and records a checkpoint once things calm down.
import CoreServices
import Darwin
import Foundation

final class Watcher: @unchecked Sendable {
    private let store: Store, queue = DispatchQueue(label: "ohphew.watch")
    private var stream: FSEventStreamRef?, timer: DispatchSourceTimer?, lock: Int32 = -1
    private var first: Date?, last = Date(), agents = Set<String>(), notBefore = Date.distantPast, lastPrune = Date.distantPast, lastTidy = Date.distantPast
    // Many different files at once. Counted by path, so one log file that never stops growing cannot hold up the alarm.
    private var seen = Set<String>(), weight = 0, lastNew = Date(), many: Date?, manyNotBefore = Date.distantPast
    private var several: Date?                                   // when the third different file changed: more than a log file
    private var burst: (id: String, start: Date, last: Date)?   // the checkpoint made early during the current accident
    private var leftOut: [String] = []
    private var lowSince: Date?, lastSpace = Date.distantPast   // the disk has been too full since
    private let quiet: Double
    /// Called on the watcher's queue: a new moment, or nil plus a problem to show (nil, nil when a problem is over).
    var report: (Checkpoint?, String?) -> Void = { _, _ in }

    init(_ store: Store) {
        self.store = store
        quiet = Double(ProcessInfo.processInfo.environment["OHPHEW_QUIET"] ?? "") ?? 20
    }

    /// Starts watching the configured folders. Also call it after the folders changed.
    func start() throws {
        if lock < 0 {
            lock = open(store.root + "/watch.lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { close(lock); lock = -1; throw Failure("OhPhew is already running. Look for its icon in the menu bar.") }
        }
        let history = try History(store)
        if history.config.folders.isEmpty { try store.locked { try history.recoverConfig() } }
        let folders = history.config.folders, out = history.config.leftOut ?? []
        queue.sync {
            stopStream()
            leftOut = out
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
        let now = Date()
        for (p, f) in zip(paths, flags) where !p.hasSuffix("/" + ignoredName) && !p.contains("/node_modules/") && !leftOut.contains(where: { isInside(p, $0) }) {
            if first == nil { first = now; agents = [] }
            last = now
            if f & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 { weight += 20; lastNew = now }
            else if !p.contains("/.git/"), seen.count < 100_000 {
                let gone = f & UInt32(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed) != 0 && lookup(p) == nil
                let folder = f & UInt32(kFSEventStreamEventFlagItemIsDir) != 0
                guard gone || !folder, seen.insert(gone ? p + "\0" : p).inserted else { continue }
                weight += folder ? 20 : 1  // a folder that is moved away is a single event, whatever is in it
                lastNew = now
            }
            if weight >= 3, several == nil { several = now }
            if weight >= 20, many == nil { many = now }
        }
    }

    private func tick() {
        let now = Date()
        if now.timeIntervalSince(lastTidy) > 300 { lastTidy = now; store.commands.tidy() }
        if now.timeIntervalSince(lastSpace) > quiet / 4 { lastSpace = now; lowSince = freeSpace(store.root) < History.floor ? lowSince ?? now : nil }
        guard let begun = first else { return }
        if agents.isEmpty { agents = runningAgents() }
        // Many files: do not wait for silence, someone may want to undo right now. Two seconds without another file is enough,
        // and ten seconds at most; if it goes on after that, the next checkpoint joins this one.
        let urgent = many.map { now >= manyNotBefore && (now.timeIntervalSince(lastNew) >= min(quiet, 2) || now.timeIntervalSince($0) > 10) } ?? false
        guard urgent || now >= notBefore && (now.timeIntervalSince(last) >= quiet || now.timeIntervalSince(begun) > 300) else { return }
        let joining = burst.flatMap { urgent && (several ?? now).timeIntervalSince($0.last) < min(quiet / 2, 3) && now.timeIntervalSince($0.start) < 300 ? $0 : nil }
        (first, many, several, weight) = (nil, nil, nil, 0); seen.removeAll()
        do {
            let history = try History(store)
            if history.config.paused { return }
            let made = try store.locked {
                _ = try history.recover()
                let made = try history.record(agents: agents.union(runningAgents()).sorted(), since: begun, joining: joining?.id)
                if now.timeIntervalSince(lastPrune) > 600 {
                    // Free space can drop by a gigabyte for some seconds. Below a third of the limit there is no time to wait.
                    let patient = lowSince.map { now.timeIntervalSince($0) < quiet * 3 } ?? true && freeSpace(store.root) > History.floor / 3
                    if !patient || lowSince == nil { lastPrune = now }
                    // Old copies that cannot be deleted are no reason to hold back an alarm or to stop protecting.
                    do { try history.prune(patient: patient) } catch { NSLog("OhPhew could not delete old copies: %@", "\(error)") }
                }
                return made
            }
            let end = Date(), cost = end.timeIntervalSince(now)
            (notBefore, manyNotBefore) = (end.addingTimeInterval(cost * 20), end.addingTimeInterval(cost * 4))  // at most about 5% of one core, 20% in an accident
            if let made { burst = urgent ? (made.id, joining?.start ?? now, end) : nil }
            report(made, nil)
        } catch {
            first = first ?? begun; last = now; notBefore = now.addingTimeInterval(10); manyNotBefore = notBefore
            if urgent { many = now }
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
