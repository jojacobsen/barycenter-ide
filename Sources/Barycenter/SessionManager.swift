import AppKit

extension Notification.Name {
    /// The session list or a status changed -> rebuild the UI.
    static let sessionsChanged = Notification.Name("BarycenterSessionsChanged")
    /// Only the selection changed.
    static let selectionChanged = Notification.Name("BarycenterSelectionChanged")
    /// "New session" was requested (＋ button or Cmd+T) -> show the sheet.
    static let newSessionRequested = Notification.Name("BarycenterNewSessionRequested")
    /// "Start AI manager" was requested -> show the config sheet (folder + AI).
    static let managerRequested = Notification.Name("BarycenterManagerRequested")
    /// Per-session settings were requested (object = session UUID) -> show the sheet.
    static let sessionSettingsRequested = Notification.Name("BarycenterSessionSettingsRequested")
}

enum ViewMode { case grid, focus }

/// Central source of truth: holds all sessions, selection, view, page.
/// The UI (sidebar + content) observes via NotificationCenter.
final class SessionManager {
    static let shared = SessionManager()

    private(set) var sessions: [Session] = []
    var selectedID: UUID?
    var viewMode: ViewMode = .grid
    var page = 0
    /// Max tiles per grid page (user setting: 4, 6 or 8).
    var pageSize: Int { AppSettings.shared.gridPageSize }

    var selectedSession: Session? { sessions.first { $0.id == selectedID } }

    /// Normal sessions (without the manager — it has its own area).
    var workerSessions: [Session] { sessions.filter { !$0.isManager } }
    var managerSession: Session? { sessions.first { $0.isManager } }

    var pageCount: Int { max(1, Int(ceil(Double(workerSessions.count) / Double(pageSize)))) }

    func visibleSessions() -> [Session] {
        let w = workerSessions
        let start = page * pageSize
        guard start < w.count else { return [] }
        return Array(w[start ..< min(start + pageSize, w.count)])
    }

    // MARK: - Mutations

    @discardableResult
    func addSession(title: String, cwd: String, launchCommand: String?, profileName: String,
                    remoteControl: Bool = false, resume: Bool = false,
                    isManager: Bool = false, extraArgs: [String] = []) -> Session {
        let s = Session(title: title, cwd: cwd, launchCommand: launchCommand,
                        profileName: profileName, remoteControl: remoteControl,
                        resume: resume, isManager: isManager, extraArgs: extraArgs)
        sessions.append(s)
        s.start()
        if !isManager {
            selectedID = s.id
            page = (workerSessions.count - 1) / pageSize   // jump to the page of the new session
            // Remember how this project was launched, to pre-fill the next New Session.
            LaunchMemory.remember(cwd: cwd, profileName: profileName,
                                  launchCommand: launchCommand, remoteControl: remoteControl)
        }
        post(.sessionsChanged)
        return s
    }

    @discardableResult
    func addShellSession(title: String? = nil) -> Session {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return addSession(title: title ?? "\(sessions.count + 1) · shell",
                          cwd: home, launchCommand: nil, profileName: "Shell")
    }

    // MARK: - Layouts (which projects/sessions run with which settings)

    var currentLayoutName: String? {
        get { UserDefaults.standard.string(forKey: "currentLayoutName") }
        set { UserDefaults.standard.set(newValue, forKey: "currentLayoutName") }
    }

    /// Specs of the current worker sessions (without the manager).
    func currentSpecs() -> [SessionSpec] {
        workerSessions.map {
            SessionSpec(title: $0.title, cwd: $0.cwd, launchCommand: $0.launchCommand,
                        profileName: $0.profileName, remoteControl: $0.remoteControl, resume: $0.resume)
        }
    }

    func clearWorkers() {
        for s in workerSessions { remove(s.id) }
    }

    /// Drag-to-reorder: move a worker session to `toIndex` in the worker list.
    /// The new order flows into `currentSpecs()`, so it's captured by both the
    /// auto-restore snapshot and any saved layout. Manager sessions are untouched.
    func reorderWorker(_ id: UUID, toIndex: Int) {
        guard let s = sessions.first(where: { $0.id == id }), !s.isManager else { return }
        var workers = workerSessions
        guard let from = workers.firstIndex(where: { $0.id == id }) else { return }
        let to = max(0, min(toIndex, workers.count - 1))
        guard from != to else { return }
        workers.remove(at: from)
        workers.insert(s, at: to)
        // Managers aren't shown in the grid and are excluded from specs; keep them
        // (in their existing order) ahead of the reordered workers.
        sessions = sessions.filter { $0.isManager } + workers
        NotificationCenter.default.post(name: .sessionsChanged, object: nil)
    }

    /// Snapshot the open worker sessions so they can be auto-restored next launch.
    func persistOpenSessions() { LayoutStore.saveLastSession(currentSpecs()) }

    /// Rename a session live (no restart). The new name flows into layouts/restore.
    func rename(_ id: UUID, to newTitle: String) {
        guard let s = sessions.first(where: { $0.id == id }) else { return }
        let t = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t != s.title else { return }
        s.title = t
        post(.sessionsChanged)
    }

    /// Apply new launch settings to a worker session by replacing it in place with a
    /// freshly started session (same grid slot). The old process is terminated; for a
    /// Claude session pass `resume: true` to continue its conversation (`--continue`).
    /// Returns the new session, or nil if the id isn't a worker.
    @discardableResult
    func reconfigure(_ id: UUID, title: String, cwd: String, launchCommand: String?,
                     profileName: String, remoteControl: Bool, resume: Bool) -> Session? {
        guard let idx = sessions.firstIndex(where: { $0.id == id }), !sessions[idx].isManager else { return nil }
        let old = sessions[idx]
        let wasSelected = (selectedID == id)
        let new = Session(title: title, cwd: cwd, launchCommand: launchCommand,
                          profileName: profileName, remoteControl: remoteControl, resume: resume)
        sessions[idx] = new            // keep the same position (grid slot)
        ActivityLog.transfer(from: old.id, to: new.id)   // keep the timeline across the restart
        old.terminate()
        new.start()
        if wasSelected { selectedID = new.id }
        LaunchMemory.remember(cwd: cwd, profileName: profileName,
                              launchCommand: launchCommand, remoteControl: remoteControl)
        post(.sessionsChanged)
        return new
    }

    /// Restart a worker session in place, reusing its current launch config — e.g.
    /// after installing new tools so the fresh process picks them up. A Claude session
    /// resumes its conversation (`--continue`); other AIs/shells just relaunch. Returns
    /// the new session, or nil if the id isn't a worker.
    @discardableResult
    func restart(_ id: UUID) -> Session? {
        guard let s = sessions.first(where: { $0.id == id }), !s.isManager else { return nil }
        let resume = (s.launchCommand == "claude")
        return reconfigure(id, title: s.title, cwd: s.cwd, launchCommand: s.launchCommand,
                           profileName: s.profileName, remoteControl: s.remoteControl, resume: resume)
    }

    /// On launch: re-open the worker sessions from the last run, resuming each one's
    /// conversation (Claude `--continue`). Returns how many were restored.
    @discardableResult
    func restoreLastSessions() -> Int {
        let specs = LayoutStore.loadLastSession()
        guard !specs.isEmpty else { return 0 }
        for var spec in specs {
            spec.resume = true   // continue where each session left off
            spawn(from: spec)
        }
        return specs.count
    }

    private func spawn(from spec: SessionSpec) {
        var cwd = spec.cwd
        if !FileManager.default.fileExists(atPath: cwd) {
            cwd = FileManager.default.homeDirectoryForCurrentUser.path
        }
        addSession(title: spec.title, cwd: cwd, launchCommand: spec.launchCommand,
                   profileName: spec.profileName, remoteControl: spec.remoteControl,
                   resume: spec.resume ?? false)
    }

    /// Replaces the current worker sessions with those of the layout.
    func applyLayout(_ layout: Layout) {
        clearWorkers()
        for spec in layout.sessions { spawn(from: spec) }
        currentLayoutName = layout.name
        LayoutStore.lastName = layout.name
    }

    func saveCurrentLayout(name: String) {
        LayoutStore.save(Layout(name: name, sessions: currentSpecs()))
        currentLayoutName = name
        LayoutStore.lastName = name
    }

    var managerIsRunning: Bool { managerSession != nil }

    /// Whether a manager ("Control Center") session was running — persisted so it can
    /// be auto-started on the next launch.
    private var managerWasRunning: Bool {
        get { UserDefaults.standard.bool(forKey: "managerWasRunning") }
        set { UserDefaults.standard.set(newValue, forKey: "managerWasRunning") }
    }

    /// `claude --continue` with no prior conversation prints "No conversation found to
    /// continue" and leaves a dead session. Detect that shortly after start and fall
    /// back to a fresh manager (no resume), informing the user.
    private func scheduleResumeFallback(for s: Session) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self, weak s] in
            guard let self, let s, s.isManager, self.managerSession?.id == s.id else { return }
            guard s.terminalText(maxLines: 60).contains("No conversation found to continue") else { return }
            self.remove(s.id)   // tear down the dead resumed session
            let alert = NSAlert()
            alert.messageText = L("Keine vorherige Unterhaltung gefunden.")
            alert.informativeText = L("Der KI-Verwalter wird ohne Fortsetzen neu gestartet.")
            alert.addButton(withTitle: L("OK"))
            alert.runModal()
            self.spawnManagerFromSettings(resume: false)
        }
    }

    /// On launch: re-start the manager if it was running last time (and still enabled),
    /// resuming its previous conversation so the Control Center picks up where it left off.
    func restoreManagerIfNeeded() {
        guard managerWasRunning, AppSettings.shared.showManager, managerSession == nil else { return }
        spawnManagerFromSettings(resume: true)
    }

    /// Starts the AI manager with the chosen folder + AI (or focuses it if it's already running).
    /// `launchCommand == "claude"` gets the task as a system-prompt file; other AIs
    /// (Codex/Gemini/Aider/Custom) get it as a first message "read this file".
    func spawnManager(dir: String, profileName: String, launchCommand: String?, resume: Bool = false) {
        if let existing = managerSession {
            select(existing.id); setViewMode(.focus); return
        }
        var cwd = dir
        if !FileManager.default.fileExists(atPath: cwd) {
            cwd = FileManager.default.homeDirectoryForCurrentUser.path
        }
        let promptPath = writeManagerPrompt()
        var extra: [String] = []
        if launchCommand == "claude" {
            extra = ["--append-system-prompt-file", promptPath]
        }
        let s = addSession(title: L("KI-Verwalter"), cwd: cwd, launchCommand: launchCommand,
                           profileName: profileName, resume: resume, isManager: true, extraArgs: extra)
        managerWasRunning = true   // remember so it auto-starts next launch
        if resume, launchCommand == "claude" { scheduleResumeFallback(for: s) }
        if launchCommand != "claude" {
            // Other AIs don't know --append-system-prompt-file: feed the task via a first message.
            let msg = String(format: L("Lies die Datei %@ — sie beschreibt deine Aufgabe als Barycenter-Verwalter und die Steuerbefehle (baryctl)."), promptPath)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                s.terminalView.send(txt: msg + "\r")
            }
        }
    }

    /// Convenient start using the saved manager settings. `resume` continues the
    /// manager's last conversation (Claude `--continue`), used on auto-restore.
    func spawnManagerFromSettings(resume: Bool = false) {
        let st = AppSettings.shared
        let launch: String?
        if st.managerProfile == Profile.customName {
            let c = st.managerCommand.trimmingCharacters(in: .whitespaces)
            launch = c.isEmpty ? "claude" : c
        } else {
            launch = Profile.builtins.first { $0.name == st.managerProfile }?.command ?? "claude"
        }
        spawnManager(dir: st.managerDir, profileName: st.managerProfile, launchCommand: launch, resume: resume)
    }

    private func writeManagerPrompt() -> String {
        let ctl = ControlServer.shared.baryctlPath
        let text = """
        You are the "AI manager" of Barycenter — a mission control for many parallel Claude Code / CLI sessions.
        You control Barycenter through your Bash tool with this command:
          \(ctl)

        Commands:
          \(ctl) list
              -> JSON of all sessions with status (busy/waiting/idle), folder, profile, RC.
          \(ctl) spawn --profile "Claude Code" --dir <folder> [--name <name>] [--rc] [--prompt "<task>"]
              -> starts a new session (with --prompt the task is sent after it has started up).
          \(ctl) send --title <name> --text "<text>"
              -> sends text to a session (submitted with Enter). Alternatively --id <uuid>.
          \(ctl) read --title <name> [--lines <n>]
              -> reads the current terminal content (scrollback) of a session, the last <n>
                 lines (default 200). This is how you see what a session is doing/asking. Alternatively --id <uuid>.
          \(ctl) focus --title <name>     -> show a session large.
          \(ctl) close --title <name>     -> close a session.
          \(ctl) diff --title <name> [--staged]
              -> git status + git diff of that session's folder, so you can SEE its
                 uncommitted changes (not just the terminal). Alternatively --id <uuid>.
          \(ctl) files --title <name> [--path <relative/file>]
              -> without --path: the changed files (git status --short) in the session's
                 folder. With --path: that file's current content. Alternatively --id <uuid>.
          \(ctl) activity --title <name> [--limit <n>]
              -> the session's activity timeline, newest first (default 50 entries): prompts,
                 tool calls (Bash commands, edited files, …), waiting/done. The quickest way to
                 see what a session did since you last looked. Alternatively --id <uuid>.
          \(ctl) park --title <name> [--no-summary]
              -> "remember & close": the session writes a short handoff, then closes and is
                 listed under GEMERKT; Claude resumes exactly that conversation later.
          \(ctl) parked                   -> the remembered sessions, each with its handoff summary.
          \(ctl) unpark --title <name>    -> reopen a remembered session where it left off.
          \(ctl) notes                    -> reads the global todo/notes list (Markdown).
          \(ctl) note-add --text "<todo>" -> appends a new todo (- [ ] …) to the list.
          \(ctl) notes-set --text "<md>"  -> replaces the whole list (Markdown, checkboxes - [ ]/- [x]).

        The todo/notes list is the central, overarching list that the user also sees in the
        sidebar. Maintain it proactively: add open points as `- [ ]` and check off
        finished ones as `- [x]`, so the user does not have to keep it themselves.

        Profiles: "Claude Code", "Codex (OpenAI)", "Gemini CLI", "Aider", "Shell".
        Any CLI: spawn --command "<cmd>" --dir <folder>.

        How to work: when the user asks you to start/monitor/control sessions, use these commands
        and summarize the state via `list`. Do NOT spawn many sessions unprompted; ask when in doubt.
        You are a session yourself (profile "Manager") — do not close yourself.
        """
        let path = NSTemporaryDirectory() + "barycenter-manager-prompt.txt"
        try? text.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    /// Close a session — with a confirmation prompt if the process is running or notes exist.
    func requestClose(_ id: UUID, window: NSWindow?) {
        guard let s = sessions.first(where: { $0.id == id }) else { return }
        let needsConfirm = (s.status == .running) || !s.notes.isEmpty
        guard needsConfirm else { remove(id); return }

        // A running worker can also be "remembered": closed now, reopened later where it left off.
        let canPark = !s.isManager && s.status != .done && !s.isParking
        let alert = NSAlert()
        alert.messageText = String(format: L("Session %@ schließen?"), s.title)
        var info = L("Der laufende Prozess wird beendet.")
        if !s.notes.isEmpty { info += " " + L("Die Notizen dieser Session gehen verloren.") }
        if canPark {
            info += " " + (s.launchCommand == "claude"
                ? L("„Stand merken“ lässt den Agenten vorher eine kurze Übergabe schreiben; die Session erscheint dann unter GEMERKT und setzt genau diese Unterhaltung fort.")
                : L("„Stand merken“ legt die Session unter GEMERKT ab, um sie später im selben Ordner wieder zu starten."))
        } else {
            info += " " + L("Ist alles gespeichert?")
        }
        alert.informativeText = info
        alert.alertStyle = .warning
        if canPark { alert.addButton(withTitle: L("Stand merken & schließen")) }
        alert.addButton(withTitle: L("Schließen"))
        alert.addButton(withTitle: L("Abbrechen"))

        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard let self else { return }
            let idx = resp.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            switch (canPark, idx) {
            case (true, 0):         self.requestPark(id, window: window)
            case (true, 1), (false, 0): self.remove(id)
            default:                break
            }
        }
        if let win = window ?? NSApp.keyWindow {
            alert.beginSheetModal(for: win, completionHandler: handle)
        } else {
            handle(alert.runModal())
        }
    }

    /// Park, but never type the handoff prompt into a pending permission prompt —
    /// the text would be taken as an answer there. Offer parking without summary.
    func requestPark(_ id: UUID, window: NSWindow?) {
        guard let s = sessions.first(where: { $0.id == id }) else { return }
        let blocked = s.launchCommand == "claude" && AgentsMonitor.shared.info(forPID: s.pid)?.status == "waiting"
        guard blocked else { park(id); return }
        let alert = NSAlert()
        alert.messageText = L("Die Session wartet gerade auf eine Antwort.")
        alert.informativeText = L("Um keine Rückfrage versehentlich zu beantworten, schreibt der Agent jetzt keine Übergabe. Die Unterhaltung lässt sich trotzdem später fortsetzen.")
        alert.addButton(withTitle: L("Ohne Übergabe merken"))
        alert.addButton(withTitle: L("Abbrechen"))
        let go: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            if resp == .alertFirstButtonReturn { self?.park(id, askForSummary: false) }
        }
        // The first sheet is still closing; show this one right after.
        DispatchQueue.main.async {
            if let win = window ?? NSApp.keyWindow { alert.beginSheetModal(for: win, completionHandler: go) }
            else { go(alert.runModal()) }
        }
    }

    /// Set a session's status (from hooks/bell). On "attention": sound + Dock bounce.
    func setStatus(_ status: SessionStatus, for id: UUID) {
        guard let s = sessions.first(where: { $0.id == id }), s.status != status else { return }
        s.status = status
        if status == .attention, AppSettings.shared.notificationsEnabled {
            AppSettings.shared.playNotificationSound()          // chosen tone (or silent if "off")
            NSApp.requestUserAttention(.informationalRequest)   // Dock bounce
            Notifier.attention(sessionTitle: s.title)           // macOS banner (only as .app)
        }
        post(.sessionsChanged)
    }

    func select(_ id: UUID) {
        selectedID = id
        // Clear attention when viewing.
        var cleared = false
        if let s = sessions.first(where: { $0.id == id }), s.status == .attention {
            s.status = .running
            cleared = true
        }
        // In the grid, automatically jump to the session's page (e.g. to get back to page 1).
        if let idx = workerSessions.firstIndex(where: { $0.id == id }) {
            let target = idx / pageSize
            if target != page {
                page = target
                post(.sessionsChanged)
                return
            }
        }
        post(cleared ? .sessionsChanged : .selectionChanged)
    }

    func remove(_ id: UUID) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        let s = sessions.remove(at: idx)
        if s.isManager { managerWasRunning = false }   // don't auto-start it next launch
        s.terminate()
        s.terminalView.removeFromSuperview()
        if selectedID == id { selectedID = sessions.first?.id }
        if page >= pageCount { page = pageCount - 1 }
        post(.sessionsChanged)
    }

    func setViewMode(_ m: ViewMode) {
        guard viewMode != m else { return }
        viewMode = m
        post(.sessionsChanged)
    }

    func nextPage() { if page < pageCount - 1 { page += 1; post(.sessionsChanged) } }
    func prevPage() { if page > 0 { page -= 1; post(.sessionsChanged) } }

    private func post(_ name: Notification.Name) {
        NotificationCenter.default.post(name: name, object: nil)
    }
}
