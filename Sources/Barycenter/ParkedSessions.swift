import AppKit

extension Notification.Name {
    static let parkedChanged = Notification.Name("BarycenterParkedChanged")
}

/// A session closed with "remember state": enough to reopen it later — for Claude
/// the exact conversation (`--resume <id>`) — plus the agent's handoff summary.
struct ParkedSession: Codable, Equatable {
    var id = UUID()
    var title: String
    var cwd: String
    var launchCommand: String?
    var profileName: String
    var remoteControl: Bool
    var claudeSessionID: String?
    var summary: String?
    var parkedAt = Date()
}

/// Persists parked sessions in Application Support (survives app restarts), with
/// each one's activity timeline kept beside it.
final class ParkedStore {
    static let shared = ParkedStore()

    let dir: URL
    private var fileURL: URL { dir.appendingPathComponent("parked.json") }
    private(set) var items: [ParkedSession] = []

    init(dir: URL? = nil) {
        self.dir = dir ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Barycenter/Parked")
        try? FileManager.default.createDirectory(at: self.dir, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: fileURL),
           let list = try? Self.decoder.decode([ParkedSession].self, from: data) {
            items = list
        }
    }

    func activityURL(for p: ParkedSession) -> URL { dir.appendingPathComponent("\(p.id.uuidString).activity.log") }

    func add(_ p: ParkedSession) {
        items.insert(p, at: 0)   // newest first
        save()
    }

    func remove(_ id: UUID) {
        guard let p = items.first(where: { $0.id == id }) else { return }
        items.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: activityURL(for: p))
        save()
    }

    func find(title: String) -> ParkedSession? {
        items.first { $0.title == title } ?? items.first { $0.title.localizedCaseInsensitiveContains(title) }
    }

    private func save() {
        if let data = try? Self.encoder.encode(items) { try? data.write(to: fileURL, options: .atomic) }
        NotificationCenter.default.post(name: .parkedChanged, object: nil)
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted]; return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d
    }()
}

/// Reading what Claude's hooks recorded: the conversation id, and the agent's last
/// reply from its transcript (that reply is the handoff summary).
enum ClaudeTranscript {
    /// The Claude conversation id + transcript path from the newest hook line.
    static func sessionInfo(activityLog text: String) -> (sessionID: String, transcript: String?)? {
        for line in text.split(separator: "\n").reversed() {
            let raw = String(line)
            if let sid = ActivityLog.field("session_id", in: raw), !sid.isEmpty {
                return (sid, ActivityLog.field("transcript_path", in: raw))
            }
        }
        return nil
    }

    /// Text of the last assistant message in a Claude Code transcript (JSONL).
    static func lastAssistantText(transcriptPath: String) -> String? {
        guard let data = FileManager.default.contents(atPath: transcriptPath) else { return nil }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        for line in lines.reversed() {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  obj["type"] as? String == "assistant",
                  let msg = obj["message"] as? [String: Any] else { continue }
            let parts: [String]
            if let s = msg["content"] as? String {
                parts = [s]
            } else if let blocks = msg["content"] as? [[String: Any]] {
                parts = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            } else {
                parts = []
            }
            let text = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        return nil
    }
}

// MARK: - Park / unpark

extension SessionManager {
    /// Marker at the start of the handoff prompt, to recognise our own prompt in the log.
    static let parkPromptMarker = "Barycenter:"

    /// Close a worker session but remember it. A Claude session is first asked for a
    /// short handoff summary (read from its transcript once the turn ends); the
    /// conversation id lets `unpark` resume exactly this conversation.
    func park(_ id: UUID, askForSummary: Bool = true) {
        guard let s = sessions.first(where: { $0.id == id }), !s.isManager, !s.isParking else { return }
        let claude = s.launchCommand == "claude" && s.status != .done
        guard claude, askForSummary else { finishPark(s, summary: nil); return }

        s.isParking = true
        NotificationCenter.default.post(name: .sessionsChanged, object: nil)
        let offset = ActivityLog.size(for: id)
        let prompt = Self.parkPromptMarker + " " + L("Diese Session wird gleich gemerkt und geschlossen. Fasse den aktuellen Stand als kurze Übergabe zusammen (höchstens 10 Zeilen): Ziel, erledigt, offen, nächster Schritt. Nutze keine Tools, antworte nur mit der Zusammenfassung.")
        s.terminalView.send(txt: prompt + "\r")
        waitForHandoff(s, offset: offset, deadline: Date().addingTimeInterval(180))
    }

    /// Poll the activity log for the Stop that ends our handoff turn.
    private func waitForHandoff(_ s: Session, offset: UInt64, deadline: Date) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self, weak s] in
            guard let self, let s, self.sessions.contains(where: { $0.id == s.id }) else { return }
            let fresh = Self.logTail(for: s.id, from: offset)
            var sawPrompt = false
            var stopLine: String?
            for line in fresh.split(separator: "\n") {
                let raw = String(line)
                let event = ActivityLog.field("hook_event_name", in: raw)
                if event == "UserPromptSubmit",
                   ActivityLog.field("prompt", in: raw)?.hasPrefix(Self.parkPromptMarker) == true {
                    sawPrompt = true
                } else if event == "Stop", sawPrompt {
                    stopLine = raw
                }
            }
            if let stopLine {
                let summary = ActivityLog.field("transcript_path", in: stopLine)
                    .flatMap { ClaudeTranscript.lastAssistantText(transcriptPath: $0) }
                self.finishPark(s, summary: summary)
            } else if Date() > deadline || s.status == .done {
                self.finishPark(s, summary: nil)   // no reply in time: keep the session, skip the summary
            } else {
                self.waitForHandoff(s, offset: offset, deadline: deadline)
            }
        }
    }

    private static func logTail(for id: UUID, from offset: UInt64) -> String {
        guard let h = FileHandle(forReadingAtPath: ActivityLog.path(for: id)) else { return "" }
        defer { try? h.close() }
        try? h.seek(toOffset: offset)
        return String(decoding: h.readDataToEndOfFile(), as: UTF8.self)
    }

    private func finishPark(_ s: Session, summary: String?) {
        let log = (try? String(contentsOfFile: ActivityLog.path(for: s.id), encoding: .utf8)) ?? ""
        let info = s.launchCommand == "claude" ? ClaudeTranscript.sessionInfo(activityLog: log) : nil
        let p = ParkedSession(title: s.title, cwd: s.cwd, launchCommand: s.launchCommand,
                              profileName: s.profileName, remoteControl: s.remoteControl,
                              claudeSessionID: info?.sessionID, summary: summary)
        // Keep the timeline with the parked entry (the runtime dir is temporary).
        try? FileManager.default.copyItem(atPath: ActivityLog.path(for: s.id),
                                          toPath: ParkedStore.shared.activityURL(for: p).path)
        ParkedStore.shared.add(p)
        s.isParking = false
        remove(s.id)
    }

    /// Reopen a parked session: Claude resumes exactly its conversation.
    @discardableResult
    func unpark(_ parkedID: UUID, window: NSWindow? = nil) -> Session? {
        guard let p = ParkedStore.shared.items.first(where: { $0.id == parkedID }) else { return nil }
        guard FileManager.default.fileExists(atPath: p.cwd) else {
            let alert = NSAlert()
            alert.messageText = L("Ordner nicht gefunden")
            alert.informativeText = String(format: L("„%@“ existiert nicht mehr. Der gemerkte Eintrag bleibt erhalten."), p.cwd)
            alert.runModal()
            return nil
        }
        let extra = (p.launchCommand == "claude" ? p.claudeSessionID.map { ["--resume", $0] } : nil) ?? []
        let s = addSession(title: p.title, cwd: p.cwd, launchCommand: p.launchCommand,
                           profileName: p.profileName, remoteControl: p.remoteControl,
                           extraArgs: extra)   // no id (never prompted): a fresh start, not --continue
        // Bring the timeline back: the parked history first, then this run's start.
        let parkedLog = ParkedStore.shared.activityURL(for: p)
        if let old = try? Data(contentsOf: parkedLog) {
            let current = FileManager.default.contents(atPath: ActivityLog.path(for: s.id)) ?? Data()
            FileManager.default.createFile(atPath: ActivityLog.path(for: s.id), contents: old + current)
        }
        ParkedStore.shared.remove(p.id)
        return s
    }
}
