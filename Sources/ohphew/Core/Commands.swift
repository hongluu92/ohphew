// Which agent did it? macOS does not say who deleted a file, but an agent with hooks can say which commands it runs and when.
// `ohphew note` writes them down, and an accident is then compared with them. Only commands that match one are kept, for as
// long as its moment; the rest is thrown away after an hour.
import Darwin
import Foundation

/// The command that was probably behind a moment.
struct Culprit: Codable {
    var agent: String, command: String, folder: String
    var time: Date
    var likely: Bool  // it deletes or changes files and points at the ones that are gone; otherwise it only ran at that time
    var words: String { "\(likely ? "Likely \(agent)" : "\(agent) was running"): \(short)" }
    /// Agents like to begin with "cd /a/long/path &&", which would hide the part that matters.
    var short: String { command.replacingOccurrences(of: #"^cd\s+("[^"]*"|'[^']*'|(\\.|[^\s;&\\])+)\s*(&&|;)\s*"#, with: "", options: .regularExpression) }
}

struct Commands {
    struct Entry: Codable { var id: String, agent: String, command: String, folder: String, start: Date, end: Date? = nil }
    static let keep: TimeInterval = 3600, longest: TimeInterval = 600  // a command that never reports its end is not blamed forever
    let file: String

    /// One change at a time: hooks of several agents may write at once. Old entries go whenever the file is touched.
    private func edit(create: Bool = true, _ change: (inout [Entry]) -> Void) {
        let fd = open(file, (create ? O_CREAT : 0) | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX) == 0, let old = try? h.readToEnd() ?? Data() else { return }
        var all = old.split(separator: 10).compactMap { try? JSONDecoder().decode(Entry.self, from: $0) }
        all.removeAll { Date().timeIntervalSince($0.end ?? $0.start) > Self.keep }
        change(&all)
        guard let lines = try? all.map({ try JSONEncoder().encode($0) }) else { return }
        let new = Data(lines.joined(separator: [10]))
        if new != old { try? h.truncate(atOffset: 0); try? h.seek(toOffset: 0); try? h.write(contentsOf: new) }
    }
    func tidy() { edit(create: false) { _ in } }

    /// What Claude Code sends to its hooks before and after a command: https://code.claude.com/docs/en/hooks
    func note(claude data: Data) {
        guard let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any], d["tool_name"] as? String == "Bash",
              let id = d["tool_use_id"] as? String, let input = d["tool_input"] as? [String: Any], let command = input["command"] as? String else { return }
        let cwd = d["cwd"] as? String ?? "", now = Date()
        edit { all in
            if d["hook_event_name"] as? String == "PreToolUse" {
                all.append(Entry(id: id, agent: "Claude Code", command: String(command.prefix(4000)), folder: (try? resolve(cwd)) ?? cwd, start: now))
            } else if input["run_in_background"] as? Bool != true, let i = all.lastIndex(where: { $0.id == id }) { all[i].end = now }
        }
    }

    /// The best match for files that went away or were overwritten between two times. Two seconds of slack: file events arrive late.
    func culprit(_ gone: [String], from: Date, to: Date) -> Culprit? {
        var all: [Entry] = []
        edit(create: false) { all = $0 }
        let ran = all.filter { $0.start <= to && ($0.end ?? $0.start.addingTimeInterval(Self.longest)) >= from.addingTimeInterval(-2) }
        let suspects = ran.map { ($0, Self.pointsAt($0, gone)) }
        guard let (e, likely) = suspects.last(where: { $0.1 }) ?? suspects.last else { return nil }
        var line = e.command.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        // Of a long script, show the part that changes files.
        if line.count > 200, likely, let r = line.range(of: Self.changing, options: .regularExpression), line.distance(from: line.startIndex, to: r.upperBound) > 150 { line = "…" + line[r.lowerBound...] }
        return Culprit(agent: e.agent, command: line.count > 200 ? line.prefix(199) + "…" : line, folder: e.folder, time: e.start, likely: likely)
    }

    private static let changing = #"\b(rm|rmdir|unlink|mv|trash|send2trash|osascript|shred|truncate|dd|rsync|rmtree|rmSync|unlinkSync|rimraf|os\.remove)\b|\bgit\b.*\b(clean|reset|checkout|restore|stash|switch)\b|\bfind\b.*-(delete|exec)|\b(sed|perl)\s+-\w*i|(^|[^>&0-9])>\s*[^&\s]"#

    private static func pointsAt(_ e: Entry, _ gone: [String]) -> Bool {
        guard e.command.range(of: changing, options: .regularExpression) != nil else { return false }
        let text = e.command.replacingOccurrences(of: "\\", with: "")
        let absolute = text.range(of: #"(^|[\s"'=])[/~]"#, options: .regularExpression) != nil
        return gone.contains { path in
            let name = lastName(path)
            if name.count > 2, text.range(of: #"(?<![\w-])\#(NSRegularExpression.escapedPattern(for: name))(?![\w-])"#, options: [.regularExpression, .caseInsensitive]) != nil { return true }
            var p = path
            while p.split(separator: "/").count > 2 { if text.contains(p) || text.contains(pretty(p)) { return true }; p = parent(p) }
            // "rm -rf *" names nothing, but works in its folder. With a full path in the command it was probably about something else.
            return !absolute && e.folder.split(separator: "/").count > 2 && isInside(path, e.folder)
        }
    }
}

/// What has to be added to Claude Code's settings.
func claudeHooks(_ program: String) throws -> String {
    // Never in the agent's way: silent, and no error when the app has been deleted.
    let run = "'" + program.replacingOccurrences(of: "'", with: #"'\''"#) + "' note 2>/dev/null || true"
    let entry: [[String: Any]] = [["matcher": "Bash", "hooks": [["type": "command", "command": run, "timeout": 5]]]]
    let all = ["hooks": ["PreToolUse": entry, "PostToolUse": entry, "PostToolUseFailure": entry]]
    return String(decoding: try JSONSerialization.data(withJSONObject: all, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
}
