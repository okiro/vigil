import Foundation
import Darwin

/// One active agent turn (Claude Code or Codex). Written by the hook, read by the app.
struct SessionRecord: Codable, Equatable, Identifiable {
    var id: String
    var pid: Int32        // the agent process that owns the session
    var cwd: String
    var started: Date     // last prompt submitted
    var agent: String?    // "codex", or nil for Claude Code (records written before Codex support have none)
    var agentType: String? // the custom agent the session runs as (`claude --agent <name>`), nil for a plain session
    var children: [ChildTask]? = nil       // subagents and background tasks this session started (Claude Code only)
    var waiting: Bool? = nil               // the turn ended but its background work runs on
    var pendingAgents: [PendingAgent]? = nil  // Agent tool calls not yet matched to their `SubagentStart`
    var prompt: String? = nil              // first line of the last prompt, to label a session nested in another
}

/// Something a session runs under it: a subagent, or a background shell, monitor or workflow.
struct ChildTask: Codable, Equatable, Identifiable {
    var id: String            // `agent_id`, or the background task's id
    var kind: String          // "subagent", "shell", "monitor", "workflow", …
    var type: String?         // a subagent's `agent_type`, e.g. "Explore"
    var description: String?
    var started: Date
    var finished: Date?
}

/// The `description` of an Agent tool call, held until the `SubagentStart` it leads to (which has none).
struct PendingAgent: Codable, Equatable {
    var type: String?         // `subagent_type`; nil when the call left it to the default
    var description: String
    var at: Date
}

extension SessionRecord {
    static let maxFinishedChildren = 20

    mutating func addPendingAgent(type: String?, description: String) {
        let now = Date()
        var pending = (pendingAgents ?? []).filter { now.timeIntervalSince($0.at) < 120 }  // denied calls never start
        pending.append(PendingAgent(type: type, description: description, at: now))
        pendingAgents = pending
    }

    mutating func subagentStarted(id: String, type: String?) {
        var pending = pendingAgents ?? []
        let match = pending.firstIndex { $0.type == type } ?? pending.firstIndex { $0.type == nil }
        let description = match.map { pending.remove(at: $0).description }
        pendingAgents = pending.isEmpty ? nil : pending

        var list = children ?? []
        if let i = list.firstIndex(where: { $0.id == id }) {
            list[i].finished = nil   // resumed
        } else {
            list.append(ChildTask(id: id, kind: "subagent", type: type, description: description, started: Date()))
        }
        children = Self.trimmed(list)
    }

    /// From a task notification. Not for subagents: one that pauses for its own background work
    /// is reported too, and `SubagentStop` / `SubagentStart` already track them.
    mutating func taskFinished(id: String) {
        guard let child = children?.first(where: { $0.id == id }), child.kind != "subagent" else { return }
        childFinished(id: id)
    }

    mutating func childFinished(id: String) {
        guard var list = children, let i = list.firstIndex(where: { $0.id == id }), list[i].finished == nil else { return }
        list[i].finished = Date()
        children = list
    }

    /// From `Stop`'s `background_tasks`: adds tasks we haven't seen (background shells, monitors…)
    /// and marks the ones no longer running as finished.
    mutating func syncBackground(_ tasks: [[String: Any]]) {
        let now = Date()
        var list = children ?? []
        var running = Set<String>()
        for task in tasks {
            guard let id = task["id"] as? String,
                  ["running", "pending"].contains(task["status"] as? String ?? "") else { continue }
            running.insert(id)
            let description = (task["description"] as? String) ?? (task["command"] as? String)
            if let i = list.firstIndex(where: { $0.id == id }) {
                if list[i].description == nil { list[i].description = description }
            } else {
                list.append(ChildTask(id: id, kind: (task["type"] as? String) ?? "task",
                                      type: task["agent_type"] as? String, description: description, started: now))
            }
        }
        for i in list.indices where list[i].finished == nil && !running.contains(list[i].id) {
            list[i].finished = now
        }
        children = list.isEmpty ? nil : Self.trimmed(list)
    }

    /// Keeps every running child and only the most recent finished ones.
    private static func trimmed(_ list: [ChildTask]) -> [ChildTask] {
        let finished = list.filter { $0.finished != nil }
        guard finished.count > maxFinishedChildren else { return list }
        let keep = Set(finished.sorted { $0.finished! > $1.finished! }.prefix(maxFinishedChildren).map(\.id))
        return list.filter { $0.finished == nil || keep.contains($0.id) }
    }
}

enum SessionStore {
    static let directory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Vigil/sessions", isDirectory: true)

    static func ensureDirectory() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    static func url(for id: String) -> URL {
        directory.appendingPathComponent(sanitize(id) + ".json")
    }

    static func save(_ record: SessionRecord) {
        ensureDirectory()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(record) {
            try? data.write(to: url(for: record.id), options: .atomic)
        }
    }

    static func remove(_ id: String) {
        try? FileManager.default.removeItem(at: url(for: id))
    }

    static func load(_ id: String) -> SessionRecord? {
        guard let data = try? Data(contentsOf: url(for: id)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(SessionRecord.self, from: data)
    }

    /// Read-modify-write under a lock: a session's hooks can run at the same moment
    /// (parallel subagents starting). Setting the record to nil removes it.
    static func update(_ id: String, _ change: (inout SessionRecord?) -> Void) {
        ensureDirectory()
        let fd = open(directory.appendingPathComponent(".lock").path, O_CREAT | O_RDWR, 0o644)
        if fd >= 0 { flock(fd, LOCK_EX) }
        defer { if fd >= 0 { close(fd) } }   // closing releases the lock
        var record = load(id)
        change(&record)
        if let record { save(record) } else { remove(id) }
    }

    /// Sessions whose owning process is still alive and that aren't older than `maxAge`.
    /// Dead or stale records are deleted (covers crashes and Esc-interrupted turns).
    static func liveSessions(maxAge: TimeInterval) -> [SessionRecord] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var live: [SessionRecord] = []
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let record = try? decoder.decode(SessionRecord.self, from: data) else {
                try? fm.removeItem(at: file)
                continue
            }
            let alive = record.pid > 1 && (kill(record.pid, 0) == 0 || errno == EPERM)
            let fresh = maxAge <= 0 || Date().timeIntervalSince(record.started) < maxAge
            if alive && fresh {
                live.append(record)
            } else {
                try? fm.removeItem(at: file)
            }
        }
        return live.sorted { $0.started < $1.started }
    }

    /// Sessions started from inside another session (Claude running `codex exec` or `claude -p`):
    /// child id → parent id, the parent being the session whose process is the nearest ancestor.
    static func nesting(_ sessions: [SessionRecord]) -> [String: String] {
        let byPID = Dictionary(sessions.map { ($0.pid, $0.id) }, uniquingKeysWith: { first, _ in first })
        var parents: [String: String] = [:]
        for session in sessions {
            var pid = Hook.processInfo(session.pid)?.ppid ?? 0
            for _ in 0..<12 where pid > 1 {
                if let parent = byPID[pid], parent != session.id { parents[session.id] = parent; break }
                pid = Hook.processInfo(pid)?.ppid ?? 0
            }
        }
        return parents
    }

    private static func sanitize(_ s: String) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: s.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
        })
        let clean = String(String(view).prefix(128))
        return clean.isEmpty ? "unknown" : clean
    }
}
