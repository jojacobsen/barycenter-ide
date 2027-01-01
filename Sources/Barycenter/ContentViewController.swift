import AppKit

/// Container that positions its tiles in a grid via frames.
final class TileContainerView: NSView {
    var columns: Int = 1
    /// Suppresses the grid relayout while a tile is being dragged (so the dragged
    /// tile can follow the cursor without the others snapping around).
    var isReordering = false
    override var isFlipped: Bool { true }   // (0,0) at top left

    override func layout() {
        super.layout()
        guard !isReordering else { return }
        let tiles = subviews
        guard !tiles.isEmpty else { return }
        let cols = max(1, columns)
        let rows = Int(ceil(Double(tiles.count) / Double(cols)))
        let gap: CGFloat = 8
        let w = (bounds.width  - gap * CGFloat(cols + 1)) / CGFloat(cols)
        let h = (bounds.height - gap * CGFloat(rows + 1)) / CGFloat(rows)
        for (i, tile) in tiles.enumerated() {
            let c = i % cols, r = i / cols
            tile.frame = NSRect(x: gap + CGFloat(c) * (w + gap),
                                y: gap + CGFloat(r) * (h + gap),
                                width: max(1, w), height: max(1, h))
        }
    }

    /// The tile slot (0-based, row-major) whose cell contains `p` (container coords).
    func slotIndex(for p: NSPoint) -> Int {
        let n = subviews.count
        guard n > 0 else { return 0 }
        let cols = max(1, columns)
        let rows = Int(ceil(Double(n) / Double(cols)))
        let gap: CGFloat = 8
        let w = (bounds.width  - gap * CGFloat(cols + 1)) / CGFloat(cols)
        let h = (bounds.height - gap * CGFloat(rows + 1)) / CGFloat(rows)
        let col = max(0, min(cols - 1, Int((p.x - gap) / (w + gap))))
        let row = max(0, min(rows - 1, Int((p.y - gap) / (h + gap))))
        return min(row * cols + col, n - 1)
    }
}

/// A tile = header + page switcher at the bottom (Terminal / Status / Notes).
/// Click selects, double-click focuses (= large).
final class SessionTileView: NSView, NSTextViewDelegate, NSGestureRecognizerDelegate {
    let session: Session
    private let dot = NSTextField(labelWithString: "●")
    private let nameLabel = NSTextField(labelWithString: "")
    private let closeButton = NSButton(title: "✕", target: nil, action: nil)
    private var selected = false

    private let contentContainer = NSView()
    private var headerStack: NSStackView!
    /// Left accent stripe used for the "distinct" tile style (0 width when off).
    private let stripe = NSView()
    private var stripeWidthConstraint: NSLayoutConstraint!
    private let pageControl = NSSegmentedControl(labels: [L("Terminal"), L("Status"), L("Notizen"), L("Diff"), L("Dateien")],
                                                 trackingMode: .selectOne, target: nil, action: nil)
    private let pagePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private static let pageTitles = [L("Terminal"), L("Status"), L("Notizen"), L("Diff"), L("Dateien")]
    private let statusView = SessionStatusView(frame: .zero)
    private let notesScroll = NSScrollView()
    private let notesTextView = NSTextView()
    private lazy var diffView = SessionDiffView(session: session)
    private lazy var filesView = SessionFilesView(session: session)
    private var page = 0
    private var statusTimer: Timer?
    private var dragStartFrame: NSRect = .zero
    private var isDragging = false

    init(session: Session) {
        self.session = session
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        layer?.masksToBounds = true   // so a tinted header fill follows the rounded corners

        dot.textColor = session.displayState.color
        dot.font = .systemFont(ofSize: 10)

        nameLabel.stringValue = session.title
        nameLabel.font = .systemFont(ofSize: 12, weight: .medium)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        closeButton.target = self
        closeButton.action = #selector(onClose)
        closeButton.isBordered = false
        closeButton.font = .systemFont(ofSize: 13)
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.setContentHuggingPriority(.required, for: .horizontal)
        closeButton.toolTip = L("Session schließen")

        headerStack = NSStackView(views: [dot, nameLabel, closeButton])
        headerStack.orientation = .horizontal
        headerStack.distribution = .fill
        headerStack.spacing = 6
        headerStack.edgeInsets = NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 8)
        headerStack.translatesAutoresizingMaskIntoConstraints = false
        headerStack.wantsLayer = true   // for the per-session distinct-color tint

        // Page switcher at the bottom
        pageControl.selectedSegment = 0
        pageControl.controlSize = .small
        pageControl.segmentDistribution = .fillEqually
        pageControl.target = self
        pageControl.action = #selector(pageChanged)
        pageControl.translatesAutoresizingMaskIntoConstraints = false

        // Compact dropdown for narrow tiles (shown/hidden adaptively)
        pagePopup.addItems(withTitles: Self.pageTitles)
        pagePopup.controlSize = .small
        pagePopup.target = self
        pagePopup.action = #selector(popupChanged)
        pagePopup.isHidden = true
        pagePopup.translatesAutoresizingMaskIntoConstraints = false

        // Notes editor
        notesTextView.isRichText = false
        notesTextView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        notesTextView.isAutomaticQuoteSubstitutionEnabled = false
        notesTextView.isAutomaticDashSubstitutionEnabled = false
        notesTextView.delegate = self
        notesTextView.textContainerInset = NSSize(width: 6, height: 6)
        notesTextView.minSize = NSSize(width: 0, height: 0)
        notesTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        notesTextView.isVerticallyResizable = true
        notesTextView.isHorizontallyResizable = false
        notesTextView.autoresizingMask = [.width]
        notesTextView.textContainer?.widthTracksTextView = true
        notesScroll.documentView = notesTextView
        notesScroll.hasVerticalScroller = true
        notesScroll.borderType = .noBorder

        contentContainer.translatesAutoresizingMaskIntoConstraints = false

        // Left accent stripe (hidden until "distinct"): everything else is anchored to
        // its trailing edge, so a non-zero width simply shifts the content to the right.
        stripe.wantsLayer = true
        stripe.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stripe)
        stripeWidthConstraint = stripe.widthAnchor.constraint(equalToConstant: 0)

        addSubview(headerStack)
        addSubview(contentContainer)
        addSubview(pageControl)
        addSubview(pagePopup)
        NSLayoutConstraint.activate([
            stripe.leadingAnchor.constraint(equalTo: leadingAnchor),
            stripe.topAnchor.constraint(equalTo: topAnchor),
            stripe.bottomAnchor.constraint(equalTo: bottomAnchor),
            stripeWidthConstraint,

            headerStack.topAnchor.constraint(equalTo: topAnchor),
            headerStack.leadingAnchor.constraint(equalTo: stripe.trailingAnchor),
            headerStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerStack.heightAnchor.constraint(equalToConstant: 24),

            contentContainer.topAnchor.constraint(equalTo: headerStack.bottomAnchor),
            contentContainer.leadingAnchor.constraint(equalTo: stripe.trailingAnchor, constant: 1),
            contentContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -1),

            pageControl.topAnchor.constraint(equalTo: contentContainer.bottomAnchor, constant: 3),
            pageControl.leadingAnchor.constraint(equalTo: stripe.trailingAnchor, constant: 6),
            pageControl.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            pageControl.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),

            pagePopup.leadingAnchor.constraint(equalTo: stripe.trailingAnchor, constant: 6),
            pagePopup.centerYAnchor.constraint(equalTo: pageControl.centerYAnchor),
        ])

        let single = NSClickGestureRecognizer(target: self, action: #selector(onClick))
        single.delegate = self
        headerStack.addGestureRecognizer(single)
        let double = NSClickGestureRecognizer(target: self, action: #selector(onDouble))
        double.numberOfClicksRequired = 2
        double.delegate = self
        headerStack.addGestureRecognizer(double)

        // Drag the header to reorder tiles within the grid page.
        let pan = NSPanGestureRecognizer(target: self, action: #selector(onPan(_:)))
        pan.delegate = self
        headerStack.addGestureRecognizer(pan)

        showPage(0)
        refresh()
    }

    deinit { statusTimer?.invalidate() }
    required init?(coder: NSCoder) { fatalError() }

    func setSelected(_ v: Bool) { selected = v; refresh() }

    func refresh() {
        let st = session.displayState
        let s = AppSettings.shared
        let statusBG = (s.statusDisplay == .background)

        // Re-read the title: a reused tile (rename posts .sessionsChanged -> rebuild
        // -> refresh) keeps the old name otherwise, since it's only set once in init.
        nameLabel.stringValue = session.title

        // Border: selection / attention always win; otherwise the status color in
        // "background" mode, or the neutral separator in "border" (default) mode.
        let borderColor: NSColor
        let borderWidth: CGFloat
        if st.needsYou           { borderColor = .systemRed;          borderWidth = 2 }
        else if selected         { borderColor = .controlAccentColor; borderWidth = 2 }
        else if statusBG         { borderColor = st.color;            borderWidth = 1 }
        else                     { borderColor = .separatorColor;     borderWidth = 1 }
        layer?.borderColor = borderColor.cgColor
        layer?.borderWidth = borderWidth
        layer?.backgroundColor = nil

        // "Background" mode: fill the whole header bar with the status color — the
        // most visible chrome, since the terminal below is opaque. The dot/title/close
        // switch to a readable contrast color. "Border" mode keeps the classic look.
        if statusBG {
            headerStack.layer?.backgroundColor = st.color.cgColor
            let txt = Self.readableText(on: st.color)
            dot.textColor = txt
            nameLabel.textColor = txt
            closeButton.contentTintColor = txt
        } else {
            headerStack.layer?.backgroundColor = nil
            dot.textColor = st.color
            nameLabel.textColor = .labelColor
            closeButton.contentTintColor = .secondaryLabelColor
        }

        // Distinct tile style: a stable per-session color as a left stripe. It sits
        // apart from the header, so it coexists with a status-colored header.
        if s.gridTileStyle == .distinct && !session.isManager {
            stripe.layer?.backgroundColor = s.distinctColor(for: session.id).cgColor
            stripeWidthConstraint.constant = 4
        } else {
            stripe.layer?.backgroundColor = NSColor.clear.cgColor
            stripeWidthConstraint.constant = 0
        }
    }

    /// Black or white, whichever is more legible on top of `bg`.
    private static func readableText(on bg: NSColor) -> NSColor {
        guard let c = bg.usingColorSpace(.deviceRGB) else { return .white }
        let lum = 0.299 * c.redComponent + 0.587 * c.greenComponent + 0.114 * c.blueComponent
        return lum > 0.6 ? .black : .white
    }

    /// Put the keyboard into the terminal when this tile is selected and the terminal
    /// page is showing -> you can type straight after selecting a tile.
    func focusTerminalIfVisible() {
        guard selected, page == 0, let w = window else { return }
        w.makeFirstResponder(session.terminalView)
    }

    @objc private func onClick()  { SessionManager.shared.select(session.id) }

    /// Drag the header to reorder this tile within the current grid page. Only grid
    /// tiles (not the sidebar manager tile) participate; dropping computes the target
    /// slot and reorders the worker list, which persists into layouts + auto-restore.
    @objc private func onPan(_ g: NSPanGestureRecognizer) {
        guard let container = superview as? TileContainerView,
              SessionManager.shared.viewMode == .grid, !session.isManager else { return }
        switch g.state {
        case .began:
            isDragging = true
            container.isReordering = true
            dragStartFrame = frame
            layer?.zPosition = 1              // draw above neighbors (keeps subview order intact)
            alphaValue = 0.9
        case .changed:
            guard isDragging else { return }
            let t = g.translation(in: container)
            setFrameOrigin(NSPoint(x: dragStartFrame.origin.x + t.x,
                                   y: dragStartFrame.origin.y + t.y))
        case .ended, .cancelled, .failed:
            guard isDragging else { return }
            isDragging = false
            alphaValue = 1
            layer?.zPosition = 0
            container.isReordering = false
            let local = container.slotIndex(for: NSPoint(x: frame.midX, y: frame.midY))
            let absolute = SessionManager.shared.page * SessionManager.shared.pageSize + local
            // On a real change this triggers .sessionsChanged -> rebuild re-lays the
            // grid. Force a relayout too, so a no-op drop snaps the tile back.
            SessionManager.shared.reorderWorker(session.id, toIndex: absolute)
            container.needsLayout = true
            container.layoutSubtreeIfNeeded()
        default:
            break
        }
    }

    @objc private func onDouble() {
        SessionManager.shared.select(session.id)
        // The manager tile lives in the Control Center; don't drag it into the
        // main area's focus mode (that would steal its terminal view).
        guard !session.isManager else { return }
        SessionManager.shared.setViewMode(.focus)
    }

    // Don't let the header click swallow clicks on the ✕ button.
    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
        let p = closeButton.convert(event.locationInWindow, from: nil)
        return !closeButton.bounds.contains(p)
    }

    @objc private func onClose() {
        SessionManager.shared.requestClose(session.id, window: window)
    }

    // MARK: Context menu (rename / settings)

    /// Right-click on the header -> rename / per-session settings / close.
    override func menu(for event: NSEvent) -> NSMenu? {
        let p = convert(event.locationInWindow, from: nil)
        guard headerStack.frame.contains(p) else { return super.menu(for: event) }  // let the terminal keep its own menu
        let m = NSMenu()
        let rename = NSMenuItem(title: L("Umbenennen…"), action: #selector(renameSession), keyEquivalent: "")
        m.addItem(rename)
        if !session.isManager {
            m.addItem(NSMenuItem(title: L("Session-Einstellungen…"), action: #selector(editSessionSettings), keyEquivalent: ""))
        }
        m.addItem(.separator())
        if !session.isManager, session.status != .done, !session.isParking {
            m.addItem(NSMenuItem(title: L("Stand merken & schließen"), action: #selector(parkSession), keyEquivalent: ""))
        }
        m.addItem(NSMenuItem(title: L("Session schließen"), action: #selector(onClose), keyEquivalent: ""))
        for it in m.items where it.action != nil { it.target = self }
        return m
    }

    @objc private func renameSession() {
        let alert = NSAlert()
        alert.messageText = L("Session umbenennen")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = session.title
        alert.accessoryView = field
        alert.addButton(withTitle: L("Umbenennen"))
        alert.addButton(withTitle: L("Abbrechen"))
        alert.window.initialFirstResponder = field
        let apply = { SessionManager.shared.rename(self.session.id, to: field.stringValue) }
        if let win = window {
            alert.beginSheetModal(for: win) { if $0 == .alertFirstButtonReturn { apply() } }
        } else if alert.runModal() == .alertFirstButtonReturn {
            apply()
        }
    }

    @objc private func parkSession() {
        SessionManager.shared.requestPark(session.id, window: window)
    }

    @objc private func editSessionSettings() {
        NotificationCenter.default.post(name: .sessionSettingsRequested, object: session.id)
    }

    // MARK: Page switcher

    private func showPage(_ p: Int) {
        page = p
        pageControl.selectedSegment = p
        pagePopup.selectItem(at: p)
        contentContainer.subviews.forEach { $0.removeFromSuperview() }

        let v: NSView
        switch p {
        case 1:
            statusView.refresh(for: session)
            startStatusTimer()
            v = statusView
        case 2:
            notesTextView.string = session.notes   // take the terminal out (keeps running), show notes
            stopStatusTimer()
            v = notesScroll
        case 3:
            diffView.refresh()
            stopStatusTimer()
            v = diffView
        case 4:
            filesView.reload()
            stopStatusTimer()
            v = filesView
        default:
            stopStatusTimer()
            v = session.terminalView
            // Switching back to the terminal tab on the selected tile -> focus it.
            DispatchQueue.main.async { [weak self] in self?.focusTerminalIfVisible() }
        }
        v.translatesAutoresizingMaskIntoConstraints = false
        // Content must never "inflate" the tile: otherwise e.g. the terminal view, when
        // shrinking (focus→grid), pushes the bottom bar out of the tile. It must always yield.
        v.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        v.setContentHuggingPriority(.defaultLow, for: .vertical)
        v.setContentHuggingPriority(.defaultLow, for: .horizontal)
        contentContainer.addSubview(v)
        NSLayoutConstraint.activate([
            v.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            v.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            v.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            v.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
        ])
    }

    private func startStatusTimer() {
        stopStatusTimer()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.page == 1 else { return }
            self.statusView.refresh(for: self.session)
        }
    }
    private func stopStatusTimer() { statusTimer?.invalidate(); statusTimer = nil }

    @objc private func pageChanged() { showPage(pageControl.selectedSegment) }
    @objc private func popupChanged() { showPage(pagePopup.indexOfSelectedItem) }

    // Narrow tile (many terminals) -> hide tabs, show compact dropdown.
    override func layout() {
        super.layout()
        let narrow = bounds.width < 440
        pageControl.isHidden = narrow
        pagePopup.isHidden = !narrow
    }

    // Save notes live (kept until the session is closed).
    func textDidChange(_ notification: Notification) { session.notes = notesTextView.string }
}

/// Main area: top bar (grid/focus, pagination, + session) + tile grid.
final class ContentViewController: NSViewController {
    private let container = TileContainerView()
    private var segmented: NSSegmentedControl!
    private var prevButton: NSButton!
    private var nextButton: NSButton!
    private var pageLabel: NSTextField!

    /// Reusable tiles per session -> no unnecessary re-parenting of the terminals.
    private var tiles: [UUID: SessionTileView] = [:]
    /// Last selection we moved the keyboard focus to -> only refocus on real changes.
    private var lastFocusedID: UUID?

    override func loadView() {
        let root = NSView()

        segmented = NSSegmentedControl(labels: [L("▦ Grid"), L("◻ Fokus")],
                                       trackingMode: .selectOne,
                                       target: self, action: #selector(modeChanged))
        segmented.selectedSegment = 0

        prevButton = NSButton(title: "‹", target: self, action: #selector(prevPage))
        prevButton.bezelStyle = .rounded
        nextButton = NSButton(title: "›", target: self, action: #selector(nextPage))
        nextButton.bezelStyle = .rounded

        pageLabel = NSTextField(labelWithString: String(format: L("Seite %d/%d"), 1, 1))
        pageLabel.font = .systemFont(ofSize: 11)
        pageLabel.textColor = .secondaryLabelColor

        let addButton = NSButton(title: L("＋ Neue Session"), target: self, action: #selector(addSession))
        addButton.bezelStyle = .rounded
        addButton.keyEquivalent = "t"
        addButton.keyEquivalentModifierMask = .command

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let bar = NSStackView(views: [segmented, spacer, prevButton, pageLabel, nextButton, addButton])
        bar.orientation = .horizontal
        bar.spacing = 8
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        bar.translatesAutoresizingMaskIntoConstraints = false

        // Visible toolbar strip (own background + separator) so ＋ is clearly recognizable.
        let barBackground = NSVisualEffectView()
        barBackground.material = .titlebar
        barBackground.blendingMode = .withinWindow
        barBackground.translatesAutoresizingMaskIntoConstraints = false
        barBackground.addSubview(bar)

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        container.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(barBackground)
        root.addSubview(separator)
        root.addSubview(container)
        NSLayoutConstraint.activate([
            barBackground.topAnchor.constraint(equalTo: root.topAnchor),
            barBackground.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            barBackground.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            bar.topAnchor.constraint(equalTo: barBackground.topAnchor),
            bar.leadingAnchor.constraint(equalTo: barBackground.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: barBackground.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: barBackground.bottomAnchor),

            separator.topAnchor.constraint(equalTo: barBackground.bottomAnchor),
            separator.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1),

            container.topAnchor.constraint(equalTo: separator.bottomAnchor),
            container.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        self.view = root

        NotificationCenter.default.addObserver(self, selector: #selector(rebuild), name: .sessionsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(rebuild), name: .selectionChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(agentsUpdated), name: .agentsUpdated, object: nil)
        // Settings (e.g. tiles-per-page or tile styling) can change pagination -> full rebuild.
        NotificationCenter.default.addObserver(self, selector: #selector(rebuild), name: .settingsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(presentNewSession), name: .newSessionRequested, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(presentManager), name: .managerRequested, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(presentSessionSettings(_:)), name: .sessionSettingsRequested, object: nil)
        rebuild()
    }

    private func columnsFor(_ n: Int) -> Int { n <= 1 ? 1 : (n <= 4 ? 2 : (n <= 6 ? 3 : 4)) }

    @objc private func rebuild() {
        let mgr = SessionManager.shared
        // Keep the current page in range (tiles-per-page may have shrunk it).
        if mgr.page >= mgr.pageCount { mgr.page = max(0, mgr.pageCount - 1) }
        // The manager lives in the Control Center (sidebar) and owns a single
        // terminal view. It must never be hosted as a main-area tile, or focusing
        // it would re-parent that terminal out of the Control Center (leaving it
        // blank). So in focus mode the manager is not a valid focus target.
        let desired: [Session]
        switch mgr.viewMode {
        case .focus:
            if let sel = mgr.selectedSession, !sel.isManager {
                desired = [sel]
            } else {
                desired = mgr.workerSessions.first.map { [$0] } ?? []
            }
        case .grid:
            desired = mgr.visibleSessions()
        }
        let desiredIDs = Set(desired.map { $0.id })

        // Remove worker tiles that are no longer visible (terminals stay kept in their tile)
        for (id, tile) in tiles where !desiredIDs.contains(id) {
            tile.removeFromSuperview()
            tiles[id] = nil
        }

        // Worker tiles in the desired order (reuse existing ones)
        var ordered: [SessionTileView] = []
        for s in desired {
            let tile = tiles[s.id] ?? SessionTileView(session: s)
            tiles[s.id] = tile
            tile.setSelected(s.id == mgr.selectedID)
            tile.refresh()
            ordered.append(tile)
        }
        container.subviews = ordered
        container.columns = columnsFor(desired.count)
        container.needsLayout = true
        container.layoutSubtreeIfNeeded()   // sets the new tile frames (focus→grid: smaller)

        // Second, synchronous pass per tile: container.layout() marks the tiles as needing
        // layout only DURING its own layout — too late for the same run. Without this pass a
        // reused (previously focused) tile keeps its too-wide tab bar (NSSegmentedControl does
        // not recompute the segment widths) until you touch the window.
        for tile in ordered {
            tile.needsLayout = true
            tile.layoutSubtreeIfNeeded()
            tile.needsDisplay = true
        }

        updateTopBar()

        // When the selection actually changed, move the keyboard into that tile's
        // terminal so you can type right away (periodic status refreshes won't refocus).
        if mgr.selectedID != lastFocusedID {
            lastFocusedID = mgr.selectedID
            if let id = mgr.selectedID, let tile = tiles[id] {
                DispatchQueue.main.async { tile.focusTerminalIfVisible() }
            }
        }
    }

    /// Live status from `claude agents --json`: refresh each tile's dot + border
    /// (no rebuild, no focus change) so the frame matches the sidebar at all times.
    @objc private func agentsUpdated() {
        for tile in tiles.values { tile.refresh() }
    }

    private func updateTopBar() {
        let mgr = SessionManager.shared
        segmented.selectedSegment = (mgr.viewMode == .grid) ? 0 : 1
        pageLabel.stringValue = String(format: L("Seite %d/%d"), mgr.page + 1, mgr.pageCount)
        let showPaging = mgr.pageCount > 1 && mgr.viewMode == .grid
        prevButton.isHidden = !showPaging
        nextButton.isHidden = !showPaging
        pageLabel.isHidden = !showPaging
        prevButton.isEnabled = mgr.page > 0
        nextButton.isEnabled = mgr.page < mgr.pageCount - 1
    }

    @objc private func modeChanged() {
        SessionManager.shared.setViewMode(segmented.selectedSegment == 0 ? .grid : .focus)
    }
    @objc private func addSession() {
        NotificationCenter.default.post(name: .newSessionRequested, object: nil)
    }
    @objc private func presentNewSession() {
        // Only block if our sheet is already open (robust against ghost entries).
        if presentedViewControllers?.contains(where: { $0 is NewSessionSheetController }) == true { return }
        presentAsSheet(NewSessionSheetController())
    }
    @objc private func presentSessionSettings(_ note: Notification) {
        guard let id = note.object as? UUID,
              let s = SessionManager.shared.sessions.first(where: { $0.id == id }) else { return }
        if presentedViewControllers?.contains(where: { $0 is SessionSettingsSheetController }) == true { return }
        presentAsSheet(SessionSettingsSheetController(session: s))
    }
    @objc private func presentManager() {
        guard AppSettings.shared.showManager else { return }
        // Already running -> select it and move the keyboard into the Control Center
        // terminal. Do NOT switch the main area to focus mode: the manager is hosted
        // in the sidebar, and focusing it there would steal its terminal view.
        if let m = SessionManager.shared.managerSession {
            SessionManager.shared.select(m.id)
            DispatchQueue.main.async { m.terminalView.window?.makeFirstResponder(m.terminalView) }
            return
        }
        if presentedViewControllers?.contains(where: { $0 is ManagerSheetController }) == true { return }
        presentAsSheet(ManagerSheetController())
    }
    @objc private func prevPage()   { SessionManager.shared.prevPage() }
    @objc private func nextPage()   { SessionManager.shared.nextPage() }
}
