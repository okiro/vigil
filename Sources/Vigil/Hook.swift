import Foundation
import Darwin

/// Entry point for Claude Code and Codex hooks. Must never block or fail the agent: always exits 0, prints nothing.
enum Hook {
    static func run(_ action: String, agent: String?) -> Never {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        let json = ((try? JSONSerialization.jsonObject(with: input)) as? [String: Any]) ?? [:]
        let owner = ownerPID()
        let id = (json["session_id"] as? String) ?? "pid-\(owner)"

        switch action {
        case "start":
            let cwd = (json["cwd"] as? String) ?? FileManager.default.currentDirectoryPath
            // Claude Code sends `agent_type` only for a session started with `--agent <name>`.
            let agentType = (json["agent_type"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let rawPrompt = json["prompt"] as? String
            let prompt = rawPrompt?.split(whereSeparator: \.isNewline).first.map { String($0.prefix(120)) }
            // A background task's report arrives as a "prompt" that starts a turn: it marks the task
            // finished, but it isn't a new prompt, so the timer and the stored prompt stay.
            let notifications = rawPrompt.map(taskNotifications) ?? []
            SessionStore.update(id) { record in
                if !notifications.isEmpty, record != nil {
                    for (taskID, status) in notifications where status != "running" {
                        record?.taskFinished(id: taskID)
                    }
                    record?.waiting = nil
                    return
                }
                // A new turn. Children are kept: background work may still run, and a subagent that
                // paused for its own background work reports `SubagentStop`, then `SubagentStart` again
                // when it resumes — it gets its description and start time back. The panel hides
                // children that finished before this turn.
                record = SessionRecord(id: id, pid: owner, cwd: cwd, started: Date(), agent: agent, agentType: agentType,
                                       children: record?.children, pendingAgents: record?.pendingAgents, prompt: prompt)
            }
        case "stop":
            // A turn that hands off to background work ends with `Stop` while it runs on;
            // keep the session — its report wakes Claude for a new turn that ends with its own `Stop`.
            // (Codex's `Stop` has no `background_tasks`, so it always releases.)
            if json["hook_event_name"] as? String == "Stop" && backgroundWorkRunning(json) {
                SessionStore.update(id) { record in
                    record?.syncBackground(json["background_tasks"] as? [[String: Any]] ?? [])
                    record?.waiting = true
                }
                break
            }
            SessionStore.update(id) { $0 = nil }
        case "tool":
            // `PreToolUse` on the Agent tool: the only place a subagent's description shows up.
            guard ["Agent", "Task"].contains(json["tool_name"] as? String ?? ""),
                  let input = json["tool_input"] as? [String: Any],
                  let description = input["description"] as? String else { break }
            SessionStore.update(id) { $0?.addPendingAgent(type: input["subagent_type"] as? String, description: description) }
        case "subagent-start":
            guard let agentID = json["agent_id"] as? String else { break }
            SessionStore.update(id) { $0?.subagentStarted(id: agentID, type: json["agent_type"] as? String) }
        case "subagent-stop":
            guard let agentID = json["agent_id"] as? String else { break }
            SessionStore.update(id) { $0?.childFinished(id: agentID) }
        default:
            break
        }
        exit(0)
    }

    /// `(task id, status)` of each `<task-notification>` in a prompt Claude Code made from background reports.
    static func taskNotifications(_ prompt: String) -> [(String, String)] {
        guard prompt.hasPrefix("<task-notification>") else { return [] }
        func value(_ tag: String, in block: Substring) -> String? {
            guard let open = block.range(of: "<\(tag)>"),
                  let close = block.range(of: "</\(tag)>", range: open.upperBound..<block.endIndex) else { return nil }
            return String(block[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return prompt.components(separatedBy: "<task-notification>").dropFirst().compactMap { block in
            let block = Substring(block)
            guard let id = value("task-id", in: block) else { return nil }
            return (id, value("status", in: block) ?? "completed")
        }
    }

    /// Any in-flight entry in `Stop`'s `background_tasks`: agents, workflows, shells, monitors.
    /// A shell that never finishes (a dev server) holds the session until Claude exits, the
    /// 6 h safety net, or the user releases it from the menu.
    static func backgroundWorkRunning(_ json: [String: Any]) -> Bool {
        let tasks = json["background_tasks"] as? [[String: Any]] ?? []
        return tasks.contains { ["running", "pending"].contains($0["status"] as? String ?? "") }
    }

    /// The agent process that spawned this hook, skipping any intermediate shells.
    static func ownerPID() -> pid_t {
        let shells: Set<String> = ["sh", "bash", "zsh", "dash", "fish", "env"]
        var pid = getppid()
        for _ in 0..<5 {
            guard let info = processInfo(pid), shells.contains(info.name), info.ppid > 1 else { break }
            pid = info.ppid
        }
        return pid
    }

    static func processInfo(_ pid: pid_t) -> (ppid: pid_t, name: String)? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let raw = withUnsafeBytes(of: info.kp_proc.p_comm) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        let name = raw.trimmingCharacters(in: CharacterSet(charactersIn: "-"))  // login shells: "-zsh"
        return (info.kp_eproc.e_ppid, name)
    }
}
