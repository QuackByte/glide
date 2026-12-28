import AppKit
import ApplicationServices
import GlideCore
import OSLog
import QuartzCore

private let log = Logger(subsystem: "dev.quackbyte.glide", category: "windows")

/// Connects the pure layout engine to real windows: tracks windows through the AX API and
/// NSWorkspace, feeds membership and focus changes into the workspaces, and applies their frames.
///
/// Each display has its own strip and its own nine workspaces. Shortcuts act on the focused
/// display (the focused window's, else the pointer's); new windows join the display they open
/// on. Nothing is left showing on a neighbouring display: columns that would park or peek across
/// a shared edge wait hidden instead.
final class WindowManager {
    private struct TrackedWindow {
        let id: WindowID
        let pid: pid_t
        let element: AXUIElement
    }

    /// One display: where it is, and its workspaces.
    private struct Display {
        let id: String
        /// The whole display, in AX coordinates.
        var frame: CGRect
        var spaces: WorkspaceSet
    }

    private(set) var isEnabled = false
    /// Never empty: while tiling is off it holds a placeholder.
    private var displays = [Display(id: "", frame: .zero, spaces: WorkspaceSet(viewport: .zero))]
    /// The display shortcuts act on.
    private var focusedDisplay = 0
    /// A display the user moved to with a shortcut, and the window that had focus then. It stays
    /// focused, even with nothing on it, until focus moves.
    private var chosenDisplay: (index: Int, focus: WindowID?)?
    /// The focused display's workspaces; most actions work on them.
    private var spaces: WorkspaceSet {
        get { displays[focusedDisplay].spaces }
        set { displays[focusedDisplay].spaces = newValue }
    }
    /// The focused display's active workspace. Everything on that display belongs to it; the
    /// windows of the other workspaces wait hidden in a corner.
    private var workspace: Workspace {
        get { spaces.active }
        set { spaces.active = newValue }
    }
    /// Every managed window, tiled or floating. The strip says which ones are tiled.
    private var windows: [WindowID: TrackedWindow] = [:]
    /// Windows the user floated, and floating-by-default windows the user tiled.
    private var userFloating: Set<WindowID> = []
    private var userTiled: Set<WindowID> = []
    private var observers: [pid_t: AXObserver] = [:]
    /// The frame Glide last asked for, and the frame the window actually took.
    private var lastApplied: [WindowID: CGRect] = [:]
    private var lastObserved: [WindowID: CGRect] = [:]
    /// Targets a window has already been put right for after it missed them, so an app that
    /// can't be placed there (or keeps refusing) is retried once, not forever.
    private var corrected: [WindowID: CGRect] = [:]
    private var pendingReconcile: Set<pid_t> = []
    private var reconcileScheduled = false
    private var reassertWork: DispatchWorkItem?
    /// Ignores focus notifications for other windows briefly after Glide focuses one, so
    /// late notifications from the previously focused app don't pull focus back.
    private var focusLock: (window: WindowID, until: Date)?
    private var workspaceObservers: [NSObjectProtocol] = []
    /// The layout to rebuild when tiling starts, saved when it stops or after changes.
    private var snapshot: StripSnapshot?
    /// The layout from before the Mac restarted, waiting for its windows to open again.
    private var restartPlan: RestartPlan?
    private var restartPlanExpiry: Date?
    private var saveWork: DispatchWorkItem?
    static let snapshotKey = "stripSnapshot"
    private let decorations = FocusDecorations()
    private let tabBars = TabBarOverlay()
    /// Hidden tabs and the windows of inactive workspaces. They jump into place rather than
    /// sliding in from the corner they wait in.
    private var hiddenWindows: Set<WindowID> = []
    /// Ignores focus that lands on another workspace's window just after switching, since apps
    /// report the old focus late.
    private var workspaceSwitchLock: Date?
    /// Where windows were when their app was hidden or they were minimized, so they return there:
    /// the display's ID, and the place on it.
    private var departures: [WindowID: (display: String, departure: WorkspaceSet.Departure)] = [:]
    /// Tiled windows the user resized with the mouse since the last snap-back.
    private var userResized: Set<WindowID> = []
    /// The window the user is dragging with the mouse, until they let go.
    private var draggedWindow: WindowID?
    /// Shows where the dragged window would land, while the mouse is down.
    private let dropHighlight = DropHighlight()
    private var dropHighlightTimer: Timer?
    /// Tiled windows showing full screen (green button, a video player): left where they are, with
    /// no ring, dimming or tab bar, until they come back. They keep their slot in the strip.
    private var fullScreenWindows: Set<WindowID> = []
    /// The display the window in front is full screen on. Cached, since the wheel asks on every tick.
    private var foregroundFullScreenDisplay: Int?
    /// The displays showing a full-screen window, as of `at`.
    private var fullScreenDisplays: (at: CFTimeInterval, displays: Set<Int>) = (0, [])

    /// Managed windows in the order they last had focus, the most recent last.
    private var focusHistory: [WindowID] = []
    private var mouseMonitor: Any?
    /// The window that shows and hides with one shortcut, floating over everything, and whether it shows.
    private var scratchpad: WindowID?
    private var scratchpadShown = false
    private var hoverWork: DispatchWorkItem?

    /// Per-app float/tile, width and workspace rules, applied as windows appear.
    var rules = AppRules()

    /// Called after the layout or window membership changes.
    var onChange: (() -> Void)?
    /// Called after switching workspaces or sending a column to one, with a description.
    var onWorkspaceEvent: ((String) -> Void)?

    var tiledWindowCount: Int { displays.reduce(0) { $0 + $1.spaces.active.strip.windows.count } }
    /// The width of the display a swipe moves, or will move: the one under the pointer.
    var viewportWidth: CGFloat { displays[isSwiping ? swipeDisplay : pointerDisplay].spaces.viewport.width }
    var viewportSize: CGSize { workspace.viewport.size }
    var columnCount: Int { displays.reduce(0) { $0 + $1.spaces.active.strip.columns.count } }
    var floatingWindowCount: Int { windows.count - displays.reduce(0) { $0 + $1.spaces.allWindows.count } }
    /// The screen of the focused display, for the overview and the workspace HUD.
    var focusedScreen: NSScreen? { ScreenGeometry.screen(withID: displays[focusedDisplay].id) }

    // MARK: Displays

    private var displayFrames: [CGRect] { displays.map(\.frame) }

    /// The display holding a tiled window, on any of its workspaces.
    private func displayIndex(of id: WindowID) -> Int? {
        displays.indices.first { displays[$0].spaces.index(of: id) != nil }
    }

    /// The display a window is on now, judged by its frame.
    private func displayIndex(onScreen element: AXUIElement) -> Int {
        element.frame.flatMap { DisplayGeometry.display(containing: $0, in: displayFrames) } ?? focusedDisplay
    }

    private var pointerDisplay: Int {
        DisplayGeometry.display(at: ScreenGeometry.axPoint(fromCocoa: NSEvent.mouseLocation), in: displayFrames) ?? focusedDisplay
    }

    /// Matches displays to screens by ID: new displays get empty workspaces, and the windows of a
    /// display that's gone move to the main one, workspace by workspace.
    private func updateDisplays() {
        let screens = ScreenGeometry.screens()
        guard !screens.isEmpty else { return }
        let previous = isEnabled ? displays.filter { !$0.id.isEmpty } : []
        let focusedID = displays[focusedDisplay].id
        let frames = screens.map(\.frame)
        var next = screens.enumerated().map { index, screen in
            var display = previous.first { $0.id == screen.id }
                ?? Display(id: screen.id, frame: screen.frame, spaces: WorkspaceSet(viewport: screen.viewport, settings: Appearance.layoutSettings))
            display.frame = screen.frame
            display.spaces.viewport = screen.viewport
            display.spaces.hiddenCorner = DisplayGeometry.hiddenCorner(of: index, in: frames)
            return display
        }
        for gone in previous where !next.contains(where: { $0.id == gone.id }) {
            for (index, workspace) in gone.spaces.workspaces.enumerated() {
                for column in workspace.strip.columns {
                    next[0].spaces.insertColumn(column, workspace: index, at: next[0].spaces.workspaces[index].strip.columns.count, focus: false)
                }
            }
            for (id, left) in departures where left.display == gone.id { departures[id] = (next[0].id, left.departure) }
            log.debug("display \(gone.id, privacy: .public) went away; its windows moved to the main display")
        }
        for index in next.indices { next[index].spaces.settleScroll() }
        displays = next
        focusedDisplay = displays.firstIndex { $0.id == focusedID } ?? 0
        chosenDisplay = nil
    }

    // MARK: Lifecycle

    func start() {
        guard !isEnabled, AXIsProcessTrusted() else { return }
        isEnabled = true
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1)
        updateDisplays()
        focusedDisplay = pointerDisplay
        loadSnapshot()
        tabBars.onSelect = { [weak self] window in self?.selectTab(window) }
        observeWorkspace()
        let apps = NSWorkspace.shared.runningApplications.filter(isManageable)
        for app in apps { observe(app) }
        reconcile(Set(apps.map(\.processIdentifier)), adopting: true)
        updateMouseMonitor()
    }

    /// Stops tiling and moves every window somewhere fully on screen.
    func stop() {
        guard isEnabled else { return }
        finishAnimations()
        // Every workspace's windows: the hidden ones come back on screen too.
        let ordered = displays.flatMap(\.spaces.allWindows).filter { !fullScreenWindows.contains($0) }.compactMap { id in
            windows[id].flatMap { window in window.element.frame.map { (window, $0) } }
        }
        let restored = RestorePlanner.restoredFrames(for: ordered.map { ($0.0.id, $0.1) },
                                                     displays: displays.map { ($0.frame, $0.spaces.viewport) })
        for (window, _) in ordered {
            if let frame = restored[window.id] { window.element.setFrame(frame) }
        }

        if let id = scratchpad, !scratchpadShown, let window = windows[id] {
            window.element.setFrame(floatingFrame(for: window.element, on: focusedDisplay))
        }
        scratchpad = nil
        saveSnapshot()
        dropHighlightTimer?.invalidate()
        dropHighlightTimer = nil
        dropHighlight.hide()
        decorations.hide()
        tabBars.hide()
        hiddenWindows = []
        fullScreenWindows = []
        foregroundFullScreenDisplay = nil
        departures = [:]
        restartPlan = nil
        focusHistory = []
        isEnabled = false
        updateMouseMonitor()
        reassertWork?.cancel()
        for observer in observers.values {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observers = [:]
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            NotificationCenter.default.removeObserver(observer)
        }
        workspaceObservers = []
        windows = [:]
        userFloating = []
        userTiled = []
        lastApplied = [:]
        lastObserved = [:]
        pendingReconcile = []
        displays = [Display(id: "", frame: .zero, spaces: WorkspaceSet(viewport: .zero))]
        focusedDisplay = 0
        chosenDisplay = nil
        onChange?()
    }

    // MARK: Persistence

    private func didChange() {
        rememberPlaces()
        onChange?()
        // Saved shortly after changes too, so a crash doesn't lose the layout.
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveSnapshot() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func saveSnapshot() {
        saveWork?.cancel()
        guard isEnabled, let bootTime = Self.bootTime else { return }
        var snapshot = StripSnapshot(displays: displays.map { ($0.id, $0.spaces) }, userFloating: userFloating, userTiled: userTiled, bootTime: bootTime)
        snapshot.identities = snapshot.allWindows.compactMap { id in
            guard let bundleID = bundleID(of: id) else { return nil }
            return WindowIdentity(window: id, bundleID: bundleID, title: windows[id]?.element.value(kAXTitleAttribute) ?? "")
        }
        self.snapshot = snapshot
        if let data = try? JSONEncoder().encode(snapshot) {
            UserDefaults.standard.set(data, forKey: Self.snapshotKey)
        }
    }

    /// Restores the user's float/tile choices now; columns are rebuilt when windows are adopted.
    private func loadSnapshot() {
        if snapshot == nil, let data = UserDefaults.standard.data(forKey: Self.snapshotKey) {
            snapshot = try? JSONDecoder().decode(StripSnapshot.self, from: data)
        }
        guard let saved = snapshot, let bootTime = Self.bootTime, abs(saved.bootTime.timeIntervalSince(bootTime)) < 1 else {
            // Saved before the Mac restarted: its windows have new IDs, so find them by app and title as they open.
            if let saved = snapshot, let plan = RestartPlan(snapshot: saved, mainDisplay: displays[0].id) {
                restartPlan = plan
                restartPlanExpiry = Date().addingTimeInterval(Self.restartPlanLifetime)
                for index in displays.indices {
                    if let layouts = plan.layouts[displays[index].id] {
                        displays[index].spaces.restore(strips: [], activeIndex: 0, layouts: layouts.layouts, tiledColumns: layouts.tiledColumns)
                    }
                }
                log.debug("restoring the layout from before the restart as windows open")
            }
            snapshot = nil
            return
        }
        userFloating = Set(saved.userFloating)
        userTiled = Set(saved.userTiled)
    }

    /// How long after Glide starts windows from before a restart are still put back where they were.
    private static let restartPlanLifetime: TimeInterval = 600

    /// Where a window that just opened was before the Mac restarted, if the restart plan knows it.
    private func restartPlace(for id: WindowID) -> (display: Int, departure: WorkspaceSet.Departure)? {
        guard restartPlan != nil else { return nil }
        if let expiry = restartPlanExpiry, Date() > expiry {
            restartPlan = nil
            return nil
        }
        guard let bundleID = bundleID(of: id),
              let place = restartPlan?.claim(id, bundleID: bundleID, title: windows[id]?.element.value(kAXTitleAttribute) ?? "") else { return nil }
        if restartPlan?.isEmpty == true { restartPlan = nil }
        return (displays.firstIndex { $0.id == place.display } ?? 0, place.departure)
    }

    private static let bootTime: Date? = {
        var time = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &time, &size, nil, 0) == 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_usec) / 1_000_000)
    }()

    /// Applies changed gap, default layout and tiled columns, focus ring and dimming settings.
    func appearanceChanged() {
        guard isEnabled else { return }
        let settings = Appearance.layoutSettings
        let gapChanged = spaces.settings.gap != settings.gap
        if spaces.settings != settings {
            for index in displays.indices {
                displays[index].spaces.settings = settings
                if gapChanged { displays[index].spaces.active.minimumWidths = [:] }
                displays[index].spaces.settleScroll()
            }
            applyLayout()
        }
        tabBars.invalidate()
        refreshOverlays()
    }

    // MARK: Actions

    func perform(_ action: Action) {
        guard isEnabled else { return }
        syncFocusedDisplay()
        if let command = action.displayCommand {
            performDisplay(direction: command.direction, movesColumn: command.movesColumn)
            return
        }
        if let command = action.workspaceCommand {
            performWorkspace(command.target, movesWindow: command.movesWindow)
            return
        }
        if action == .toggleFloating {
            toggleFloating()
            return
        }
        if action == .focusPreviousWindow {
            focusPreviousWindow()
            return
        }
        if action == .toggleScratchpad {
            toggleScratchpad()
            return
        }
        if action == .moveToScratchpad {
            moveToScratchpad()
            return
        }
        if action == .toggleLayout {
            workspace.toggleLayout()
            log.debug("workspace \(self.spaces.activeIndex + 1) is now \(self.workspace.layout.rawValue, privacy: .public): \(self.stripDescription, privacy: .public)")
            applyLayout()
            if let target = workspace.strip.focusedWindow, target != focusedWindowID() {
                focus(target)
            }
            didChange()
            onWorkspaceEvent?(workspace.layout == .tiled ? String(localized: "Tiled") : String(localized: "Scrolling"))
            return
        }
        if action == .cycleTiledColumns {
            workspace.cycleTiledColumns()
            log.debug("workspace \(self.spaces.activeIndex + 1) tiles in \(self.workspace.tiledColumns) columns (\(self.workspace.layout.rawValue, privacy: .public))")
            applyLayout()
            if let target = workspace.strip.focusedWindow, target != focusedWindowID() {
                focus(target)
            }
            didChange()
            let columns = workspace.tiledColumns
            onWorkspaceEvent?(workspace.layout == .tiled ? String(localized: "\(columns) columns") : String(localized: "\(columns) columns when tiled"))
            return
        }
        let changed = workspace.perform(action)
        if let window = workspace.stoppedByMinimum, let minimum = workspace.minimumWidths[window] { showMinimumNotice(window, minimum: minimum) }
        guard changed else {
            log.debug("\(action.rawValue, privacy: .public): no change. \(self.stripDescription, privacy: .public)")
            return
        }
        log.debug("\(action.rawValue, privacy: .public): \(self.stripDescription, privacy: .public)")
        applyLayout()
        if let target = workspace.strip.focusedWindow, target != focusedWindowID() {
            focus(target)
        }
        didChange()
    }

    private func toggleFloating() {
        guard let id = focusedWindowID() else { return NSSound.beep() }
        if windows[id] == nil, let element = focusedWindowElement(), let pid = element.pid,
           WindowClassifier.classify(element) != .ignored {
            track(id, pid: pid, element: element)
        }
        guard let window = windows[id] else { return NSSound.beep() }
        if id == scratchpad {
            scratchpad = nil
            scratchpadShown = false
        }

        if let display = displayIndex(of: id) {
            displays[display].spaces.remove(id)
            userTiled.remove(id)
            userFloating.insert(id)
            lastApplied[id] = nil
            applyLayout()
            window.element.setFrame(floatingFrame(for: window.element, on: display))
            focus(id)
        } else {
            guard window.element.isSettable(kAXSizeAttribute) else { return NSSound.beep() }
            userFloating.remove(id)
            userTiled.insert(id)
            // It tiles on the display it floats over.
            focusedDisplay = displayIndex(onScreen: window.element)
            workspace.strip.insert(id, widthIndex: workspace.settings.defaultWidthIndex)
            workspace.ensureFocusedVisible()
            applyLayout()
        }
        didChange()
    }

    // MARK: Scratchpad

    /// Makes the focused window the scratchpad and hides it. Pressed on the scratchpad itself, it
    /// tiles the window again. A previous scratchpad stays where it is, as a floating window.
    private func moveToScratchpad() {
        guard let id = focusedWindowID() else { return NSSound.beep() }
        if windows[id] == nil, let element = focusedWindowElement(), let pid = element.pid,
           WindowClassifier.classify(element) != .ignored {
            track(id, pid: pid, element: element)
        }
        guard windows[id] != nil else { return NSSound.beep() }
        if id == scratchpad {
            // Tiling it again clears the scratchpad.
            toggleFloating()
            onWorkspaceEvent?(String(localized: "No scratchpad"))
            return
        }
        if let display = displayIndex(of: id) {
            displays[display].spaces.remove(id)
            userTiled.remove(id)
            lastApplied[id] = nil
            applyLayout()
        }
        userFloating.insert(id)
        if let previous = scratchpad, previous != id, !scratchpadShown, let window = windows[previous] {
            window.element.setFrame(floatingFrame(for: window.element, on: focusedDisplay))
        }
        scratchpad = id
        hideScratchpad()
        didChange()
        onWorkspaceEvent?(String(localized: "Scratchpad set"))
    }

    /// Shows the scratchpad over the focused display, or hides it if it has focus.
    private func toggleScratchpad() {
        guard let id = scratchpad, windows[id] != nil else { return NSSound.beep() }
        if scratchpadShown && focusedWindowID() == id {
            hideScratchpad()
        } else {
            showScratchpad()
        }
    }

    private func showScratchpad() {
        guard let id = scratchpad, let window = windows[id] else { return }
        if !scratchpadShown {
            window.element.setFrame(floatingFrame(for: window.element, on: focusedDisplay))
            scratchpadShown = true
        }
        focus(id)
    }

    /// Moves the scratchpad to its display's hidden corner and focuses what was there before it.
    private func hideScratchpad() {
        guard let id = scratchpad, let window = windows[id] else { return }
        let size = window.element.size ?? .zero
        window.element.setPosition(displays[focusedDisplay].spaces.active.hiddenFrame(size: size).origin)
        scratchpadShown = false
        if let next = workspace.strip.focusedWindow { focus(next) } else { refreshOverlays() }
    }

    /// A floated window keeps its size (up to 70% of the screen) and moves to the center of its display.
    private func floatingFrame(for element: AXUIElement, on display: Int) -> CGRect {
        let viewport = displays[display].spaces.viewport
        let current = element.size ?? CGSize(width: viewport.width / 2, height: viewport.height / 2)
        let size = CGSize(width: min(current.width, viewport.width * 0.7), height: min(current.height, viewport.height * 0.7))
        return CGRect(x: (viewport.midX - size.width / 2).rounded(), y: (viewport.midY - size.height / 2).rounded(), width: size.width, height: size.height)
    }

    // MARK: Observing apps

    private func isManageable(_ app: NSRunningApplication) -> Bool {
        app.activationPolicy == .regular && app.processIdentifier != ProcessInfo.processInfo.processIdentifier && !app.isTerminated
    }

    private func observeWorkspace() {
        let center = NSWorkspace.shared.notificationCenter
        func on(_ name: Notification.Name, _ handler: @escaping (NSRunningApplication) -> Void) {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                MainActor.assumeIsolated { handler(app) }
            })
        }
        on(NSWorkspace.didLaunchApplicationNotification) { [weak self] app in
            guard let self, isManageable(app) else { return }
            observe(app)
            scheduleReconcile(app.processIdentifier, retries: [0.2, 0.6, 1.5])
        }
        on(NSWorkspace.didTerminateApplicationNotification) { [weak self] app in
            self?.forgetApp(app.processIdentifier)
        }
        on(NSWorkspace.didActivateApplicationNotification) { [weak self] app in
            guard let self, isManageable(app) else { return }
            if observers[app.processIdentifier] == nil { observe(app) }
            scheduleReconcile(app.processIdentifier)
            syncFocus()
        }
        on(NSWorkspace.didDeactivateApplicationNotification) { [weak self] app in
            // Catches windows that disappear when their app loses focus.
            self?.scheduleReconcile(app.processIdentifier, retries: [0.3])
            self?.refreshOverlays()
        }
        on(NSWorkspace.didHideApplicationNotification) { [weak self] app in
            self?.scheduleReconcile(app.processIdentifier)
        }
        on(NSWorkspace.didUnhideApplicationNotification) { [weak self] app in
            self?.scheduleReconcile(app.processIdentifier, retries: [0.3])
        }
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshFullScreen() }
        })
        workspaceObservers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.screenParametersChanged() }
        })
    }

    /// A display was added, removed, rearranged or resized, or the Dock moved.
    private func screenParametersChanged() {
        guard isEnabled else { return }
        let screens = ScreenGeometry.screens()
        guard !screens.isEmpty, screens.map(\.id) != displays.map(\.id)
                || zip(screens, displays).contains(where: { $0.frame != $1.frame || $0.viewport != $1.spaces.viewport }) else { return }
        finishAnimations()
        updateDisplays()
        lastApplied = [:]
        applyLayout()
        // The corners hidden windows wait in have moved.
        hide(inactiveWindows)
        refreshOverlays()
        didChange()
    }

    private static let appNotifications = [
        kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
        kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification,
        kAXApplicationHiddenNotification, kAXApplicationShownNotification,
    ]
    private static let windowNotifications = [
        kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification, kAXWindowMovedNotification, kAXWindowResizedNotification,
        kAXTitleChangedNotification,
    ]

    private func observe(_ app: NSRunningApplication, attempt: Int = 0) {
        let pid = app.processIdentifier
        guard isEnabled, observers[pid] == nil, isManageable(app) else { return }
        var created: AXObserver?
        guard AXObserverCreate(pid, axObserverCallback, &created) == .success, let observer = created else { return }
        let element = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let results = Self.appNotifications.map { AXObserverAddNotification(observer, element, $0 as CFString, refcon) }
        // Apps that just launched may not answer yet; try again shortly.
        if !results.contains(.success) {
            if attempt < 5 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.observe(app, attempt: attempt + 1) }
            }
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        observers[pid] = observer
    }

    private func forgetApp(_ pid: pid_t) {
        if let observer = observers.removeValue(forKey: pid) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        let gone = windows.values.filter { $0.pid == pid }.map(\.id)
        guard !gone.isEmpty else { return }
        gone.forEach(forget)
        applyLayout()
        syncFocus()
        refreshOverlays()
        didChange()
    }

    fileprivate func handle(_ notification: String, element: AXUIElement) {
        guard isEnabled, let pid = element.pid else { return }
        switch notification {
        case kAXWindowCreatedNotification:
            scheduleReconcile(pid, retries: [0.3, 1.0])
        case kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification:
            syncFocus()
        case kAXWindowMovedNotification, kAXWindowResizedNotification:
            // The ring can't follow a drag smoothly; hide it until the window snaps back.
            if notification == kAXWindowResizedNotification, NSEvent.pressedMouseButtons != 0, let id = element.windowID {
                userResized.insert(id)
            }
            // A move while the mouse is down that Glide didn't make is the user dragging the window.
            if notification == kAXWindowMovedNotification, NSEvent.pressedMouseButtons != 0, let id = element.windowID,
               motions[id] == nil, element.position != lastApplied[id]?.origin {
                draggedWindow = id
                startDropHighlight()
            }
            if let id = element.windowID, windows[id] != nil { checkFullScreen(id) }
            if NSEvent.pressedMouseButtons != 0, element.windowID == decorations.target {
                decorations.hide()
                tabBars.hide()
            }
            scheduleReassert()
        case kAXTitleChangedNotification:
            if motions.isEmpty, !isSwiping, displays.contains(where: { $0.spaces.active.strip.columns.contains(where: \.isTabbed) }) { refreshTabBars() }
        default:
            scheduleReconcile(pid)
        }
    }

    // MARK: Membership

    private func scheduleReconcile(_ pid: pid_t, retries: [TimeInterval] = []) {
        pendingReconcile.insert(pid)
        if !reconcileScheduled {
            reconcileScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self else { return }
                reconcileScheduled = false
                let pids = pendingReconcile
                pendingReconcile = []
                reconcile(pids, adopting: false)
            }
        }
        for delay in retries {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.scheduleReconcile(pid) }
        }
    }

    /// Brings tracking in line with the apps' current windows: closed, minimized and hidden
    /// windows leave; new ones join. When adopting existing windows at startup they are added
    /// left to right in their current on-screen order.
    private func reconcile(_ pids: Set<pid_t>, adopting: Bool) {
        guard isEnabled, !pids.isEmpty else { return }
        let onScreen = onScreenWindowIDs()
        let focusedID = focusedWindowID()
        var changed = false
        var newTiles: [(id: WindowID, x: CGFloat, display: Int)] = []
        // Some apps order windows out without minimizing or hiding (e.g. windows that close on
        // deactivate); AX still lists them. Treat those as gone, unless their display's whole
        // strip is off screen, which means the user switched that display to another Space.
        let showing = Set(displays.indices.filter { displays[$0].spaces.active.strip.windows.contains(where: onScreen.contains) })
        func spaceShowing(_ id: WindowID) -> Bool { displayIndex(of: id).map(showing.contains) ?? !showing.isEmpty }

        for pid in pids {
            let app = NSRunningApplication(processIdentifier: pid)
            let visible = app.map { !$0.isHidden && !$0.isTerminated } ?? false
            let elements: [AXUIElement] = visible ? (AXUIElementCreateApplication(pid).value(kAXWindowsAttribute) ?? []) : []

            var present: [WindowID: (element: AXUIElement, kind: WindowKind)] = [:]
            for element in elements {
                guard let id = element.windowID else { continue }
                let kind = WindowClassifier.classify(element)
                if kind != .ignored { present[id] = (element, kind) }
            }

            // A full-screen window lives on a Space of its own, so it's out of sight but not gone.
            let away = fullScreenWindows.isEmpty ? [] : allWindowIDs()
            for window in windows.values where window.pid == pid && !(fullScreenWindows.contains(window.id) && away.contains(window.id))
                && (present[window.id] == nil || (!onScreen.contains(window.id) && spaceShowing(window.id))) {
                // Hidden and minimized windows come back with the same ID; closed ones never do.
                if let display = displayIndex(of: window.id), let departure = displays[display].spaces.departure(of: window.id) {
                    departures[window.id] = (displays[display].id, departure)
                }
                forget(window.id)
                changed = true
            }

            for (id, entry) in present where windows[id] == nil {
                // Windows on other Spaces, or not drawn yet, are picked up once they appear.
                guard onScreen.contains(id) else { continue }
                track(id, pid: pid, element: entry.element)
                changed = true
                if shouldTile(id, pid: pid, element: entry.element, kind: entry.kind) {
                    newTiles.append((id, entry.element.position?.x ?? 0, displayIndex(onScreen: entry.element)))
                }
            }
        }

        let width = workspace.settings.defaultWidthIndex
        if adopting {
            let ordered = newTiles.sorted { $0.x < $1.x }
            if let snapshot {
                let restored = snapshot.restoreDisplays(windows: ordered.map { ($0.id, displays[$0.display].id) }, displays: displays.map(\.id),
                                                        widthIndex: width, presetCount: workspace.settings.widthPresets.count)
                for index in displays.indices {
                    if let layout = restored[displays[index].id] {
                        displays[index].spaces.restore(strips: layout.strips, activeIndex: layout.active, layouts: layout.layouts,
                                                       tiledColumns: layout.tiledColumns, tiledRatios: layout.tiledRatios)
                    }
                }
                hide(inactiveWindows)
            } else {
                for tile in ordered {
                    let landed: (display: Int, workspace: Int)
                    if let place = restartPlace(for: tile.id) {
                        landed = (place.display, displays[place.display].spaces.rejoin(tile.id, from: place.departure, focus: false))
                    } else {
                        landed = addTile(tile.id, on: tile.display, focus: false, atEnd: true)
                    }
                    if !isActive(landed) { hide([tile.id]) }
                }
            }
        } else {
            for tile in newTiles.sorted(by: { $0.x < $1.x }) {
                if let left = departures.removeValue(forKey: tile.id) {
                    let display = displays.firstIndex { $0.id == left.display } ?? tile.display
                    let workspace = displays[display].spaces.rejoin(tile.id, from: left.departure, focus: tile.id == focusedID)
                    if !isActive((display, workspace)) { hide([tile.id]) }
                } else if let place = restartPlace(for: tile.id) {
                    let workspace = displays[place.display].spaces.rejoin(tile.id, from: place.departure, focus: tile.id == focusedID)
                    if !isActive((place.display, workspace)) { hide([tile.id]) }
                } else {
                    let landed = addTile(tile.id, on: tile.display, focus: tile.id == focusedID, atEnd: false)
                    if !isActive(landed) { hide([tile.id]) }
                }
            }
            if departures.count > 500 { departures = [:] }
        }

        if let focusedID, let display = displayIndex(of: focusedID) {
            if displays[display].spaces.active.strip.contains(focusedID) {
                focusedDisplay = display
                changed = workspace.strip.focus(focusedID) || changed
            } else if !adopting, let index = displays[display].spaces.index(of: focusedID) {
                // A new window a rule sent to another workspace has focus: follow it there.
                focusedDisplay = display
                switchWorkspace(to: index, focusing: focusedID)
                return
            }
        }
        guard changed || adopting else { return }
        log.debug("reconciled \(pids.count) apps: \(self.stripDescription, privacy: .public)")
        workspace.settleScroll()
        applyLayout()
        refreshOverlays()
        didChange()
    }

    // MARK: App rules

    private func rule(for id: WindowID) -> AppRule? {
        rules.rule(for: bundleID(of: id))
    }

    private func bundleID(of id: WindowID) -> String? {
        windows[id].flatMap { NSRunningApplication(processIdentifier: $0.pid)?.bundleIdentifier }
    }

    // MARK: Apps reopen where they were

    /// Whether new windows open where their app was last. Read each time so the setting applies at once.
    static var remembersApps: Bool {
        get { UserDefaults.standard.object(forKey: "rememberApps") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "rememberApps") }
    }

    private static let memoryKey = "appMemory"
    private var memory: AppMemory = {
        guard let data = UserDefaults.standard.data(forKey: WindowManager.memoryKey), let saved = try? JSONDecoder().decode(AppMemory.self, from: data) else { return AppMemory() }
        return saved
    }()

    /// Adds a new tiled window to the display it opened on. Its rule comes first; a remembered
    /// place (display included) fills in what the rule leaves open. Otherwise it goes right of the
    /// focused column, or at the end when adopting. Returns the display and workspace it joined.
    private func addTile(_ id: WindowID, on opened: Int, focus: Bool, atEnd: Bool) -> (display: Int, workspace: Int) {
        let rule = rule(for: id)
        let remembered = Self.remembersApps ? bundleID(of: id).flatMap { memory.place(for: $0) } : nil
        let display = remembered?.display.flatMap { id in displays.firstIndex { $0.id == id } } ?? opened
        let spaces = displays[display].spaces
        let presets = spaces.settings.widthPresets.indices
        let ruleWidth = rule?.widthIndex.flatMap { presets.contains($0) ? $0 : nil }
        let target = rule?.workspace ?? remembered?.workspace ?? spaces.activeIndex
        let shape = ruleWidth == nil ? remembered : nil
        let column = Column(
            windows: [id], widthIndex: ruleWidth ?? shape?.widthIndex ?? spaces.settings.defaultWidthIndex,
            isFullWidth: shape?.isFullWidth ?? false, customWidth: shape?.customWidth
        )

        var index: Int?
        if let remembered, remembered.workspace == target, spaces.workspaces.indices.contains(target) {
            index = spaces.workspaces[target].strip.columnIndex(rightOf: remembered.leftNeighbour, bundleID: bundleID(of:))
        }
        if index == nil, atEnd, spaces.workspaces.indices.contains(target) {
            index = spaces.workspaces[target].strip.columns.count
        }
        return (display, displays[display].spaces.insertColumn(column, workspace: target, at: index, focus: focus))
    }

    /// Whether a display's workspace is the one showing there.
    private func isActive(_ place: (display: Int, workspace: Int)) -> Bool {
        displays[place.display].spaces.activeIndex == place.workspace
    }

    /// Remembers where each app's tiled windows are, once the layout has changed.
    private func rememberPlaces() {
        guard Self.remembersApps else { return }
        var places: [String: RememberedPlace] = [:]
        for display in displays {
            places.merge(display.spaces.rememberedPlaces(display: display.id, bundleID: bundleID(of:))) { $1 }
        }
        guard memory.update(places), let data = try? JSONEncoder().encode(memory) else { return }
        UserDefaults.standard.set(data, forKey: Self.memoryKey)
    }

    /// Forgets where every app was, so new windows open by their rules alone.
    func forgetRememberedApps() {
        memory.forgetAll()
        UserDefaults.standard.removeObject(forKey: Self.memoryKey)
    }

    private func widthIndex(for rule: AppRule?) -> Int {
        let presets = workspace.settings.widthPresets.indices
        return rule?.widthIndex.flatMap { presets.contains($0) ? $0 : nil } ?? workspace.settings.defaultWidthIndex
    }

    private func shouldTile(_ id: WindowID, pid: pid_t, element: AXUIElement, kind: WindowKind) -> Bool {
        AppRules.shouldTile(
            rule: rules.rule(for: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier),
            classifiedTileable: kind == .tileable,
            canTile: kind == .tileable || WindowClassifier.canTile(element),
            userFloating: userFloating.contains(id),
            userTiled: userTiled.contains(id)
        )
    }

    /// Applies edited rules to windows already open: windows of apps whose rule changed float
    /// or tile now. Widths and workspaces only apply to new windows, so nothing gets reshuffled.
    func rulesChanged(_ rules: AppRules) {
        let affected = Set(self.rules.rules.map(\.bundleID)).symmetricDifference(rules.rules.map(\.bundleID))
            .union(rules.rules.filter { self.rules.rule(for: $0.bundleID) != $0 }.map(\.bundleID))
        self.rules = rules
        guard isEnabled, !affected.isEmpty else { return }
        var changed = false
        for window in windows.values {
            guard let bundleID = NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier, affected.contains(bundleID) else { continue }
            let kind = WindowClassifier.classify(window.element)
            guard kind != .ignored else { continue }
            let tile = shouldTile(window.id, pid: window.pid, element: window.element, kind: kind)
            let display = displayIndex(of: window.id)
            if let display, !tile {
                displays[display].spaces.remove(window.id)
                lastApplied[window.id] = nil
                hiddenWindows.remove(window.id)
                window.element.setFrame(floatingFrame(for: window.element, on: display))
                changed = true
            } else if display == nil, tile {
                let rule = rules.rule(for: bundleID)
                let display = displayIndex(onScreen: window.element)
                let landed = displays[display].spaces.insert(window.id, widthIndex: widthIndex(for: rule), workspace: rule?.workspace, focus: false)
                if !isActive((display, landed)) { hide([window.id]) }
                changed = true
            }
        }
        guard changed else { return }
        applyLayout()
        refreshOverlays()
        didChange()
    }

    private func track(_ id: WindowID, pid: pid_t, element: AXUIElement) {
        windows[id] = TrackedWindow(id: id, pid: pid, element: element)
        guard let observer = observers[pid] else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for notification in Self.windowNotifications {
            AXObserverAddNotification(observer, element, notification as CFString, refcon)
        }
    }

    private func forget(_ id: WindowID) {
        if let display = displayIndex(of: id) { displays[display].spaces.remove(id) }
        windows[id] = nil
        fullScreenWindows.remove(id)
        userFloating.remove(id)
        userTiled.remove(id)
        lastApplied[id] = nil
        lastObserved[id] = nil
        motions[id] = nil
        hiddenWindows.remove(id)
        focusHistory.removeAll { $0 == id }
        if scratchpad == id { scratchpad = nil }
    }

    private func onScreenWindowIDs() -> Set<WindowID> {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return Set(info.compactMap { $0[kCGWindowNumber as String] as? WindowID })
    }

    private func allWindowIDs() -> Set<WindowID> {
        guard let info = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return Set(info.compactMap { $0[kCGWindowNumber as String] as? WindowID })
    }

    // MARK: Full screen

    /// Whether a window is full screen: macOS's own, or one that covers its display exactly
    /// (some video players and games). Where Glide put a tile doesn't count.
    private func isFullScreen(_ element: AXUIElement, placed: CGRect?) -> Bool {
        if element.isFullScreen { return true }
        guard let frame = element.frame else { return false }
        return DisplayGeometry.coversDisplay(frame, in: displayFrames, placed: placed)
    }

    /// A tiled window going full screen is left alone; when it comes back, it goes back to its column.
    private func checkFullScreen(_ id: WindowID) {
        guard isEnabled, let window = windows[id], displayIndex(of: id) != nil else { return }
        let now = fullScreenWindows.contains(id)
        // Windows on the move, being dragged or waiting out of sight aren't covering anything.
        if !now, motions[id] != nil || draggedWindow == id || hiddenWindows.contains(id) || NSEvent.pressedMouseButtons != 0 { return }
        guard isFullScreen(window.element, placed: lastApplied[id]) != now else { return }
        if now {
            fullScreenWindows.remove(id)
            lastApplied[id] = nil
            lastObserved[id] = nil
            log.debug("\(id) left full screen")
            applyLayout()
            // Leaving full screen animates; put the window back once it has settled.
            scheduleReassert()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.reassert() }
        } else {
            fullScreenWindows.insert(id)
            motions[id] = nil
            log.debug("\(id) went full screen")
            refreshOverlays()
        }
        updateForegroundFullScreen()
        didChange()
    }

    /// Checks the frontmost app's tiled windows, and any that are full screen, e.g. after a Space change.
    private func refreshFullScreen() {
        guard isEnabled else { return }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        for window in windows.values where window.pid == front || fullScreenWindows.contains(window.id) { checkFullScreen(window.id) }
        updateForegroundFullScreen()
        refreshOverlays()
    }

    private func updateForegroundFullScreen() {
        guard let element = focusedWindowElement(), let id = element.windowID,
              windows[id] != nil ? fullScreenWindows.contains(id) : isFullScreen(element, placed: nil) else { return foregroundFullScreenDisplay = nil }
        foregroundFullScreenDisplay = displayIndex(onScreen: element)
    }

    /// Whether wheel and swipe gestures belong to the app in front on the display they would move
    /// (the swipe's, else the pointer's): it is full screen there, or that display is showing a
    /// full-screen Space. A full-screen window on another display doesn't take them.
    var gesturesPassThrough: Bool {
        guard isEnabled else { return false }
        let display = isSwiping ? swipeDisplay : pointerDisplay
        if foregroundFullScreenDisplay == display { return true }
        // Asking the window server on every tick is wasteful; a fraction of a second old is fine.
        let now = CACurrentMediaTime()
        if now - fullScreenDisplays.at > 0.3 {
            fullScreenDisplays = (now, displaysShowingFullScreenWindow())
        }
        return fullScreenDisplays.displays.contains(display)
    }

    /// The displays that have a window on screen covering all of them, other than a tile Glide put there.
    private func displaysShowingFullScreenWindow() -> Set<Int> {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        let own = ProcessInfo.processInfo.processIdentifier
        // Window server bounds and `displayFrames` share one space: points, top-left origin at the primary display's top-left.
        let frames = displayFrames
        var covered: Set<Int> = []
        for entry in info {
            guard entry[kCGWindowLayer as String] as? Int == 0, entry[kCGWindowOwnerPID as String] as? pid_t != own,
                  let bounds = (entry[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) })
            else { continue }
            let id = entry[kCGWindowNumber as String] as? WindowID
            for (index, frame) in frames.enumerated() where DisplayGeometry.coversDisplay(bounds, in: [frame], placed: id.flatMap { lastApplied[$0] }) {
                covered.insert(index)
            }
        }
        return covered
    }

    // MARK: Focus

    private func focusedWindowElement() -> AXUIElement? {
        // The system-wide focused application can stay nil for apps that just launched (seen
        // with Chrome and Electron apps), so ask the frontmost app first.
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           let window: AXUIElement = AXUIElementCreateApplication(pid).value(kAXFocusedWindowAttribute) {
            return window
        }
        let system = AXUIElementCreateSystemWide()
        guard let app: AXUIElement = system.value(kAXFocusedApplicationAttribute) else { return nil }
        return app.value(kAXFocusedWindowAttribute)
    }

    private func focusedWindowID() -> WindowID? { focusedWindowElement()?.windowID }

    /// Follows focus changes made outside Glide (clicks, ⌘-Tab, new windows) and scrolls to them.
    private func syncFocus() {
        guard isEnabled else { return }
        defer { refreshOverlays() }
        guard let id = focusedWindowID() else { return }
        if windows[id] != nil { checkFullScreen(id) }
        updateForegroundFullScreen()
        if let lock = focusLock, Date() < lock.until, lock.window != id { return }
        // ⌘-Tab or a click in the Dock reached the hidden scratchpad: bring it out. (Hidden while
        // focused, it still has focus until something else takes it.)
        let focusMoved = focusHistory.last != id
        if windows[id] != nil { noteFocus(id) }
        if id == scratchpad, !scratchpadShown, focusMoved {
            showScratchpad()
            return
        }
        guard let display = displayIndex(of: id), let index = displays[display].spaces.index(of: id) else {
            if windows[id] == nil, let pid = focusedWindowElement()?.pid { scheduleReconcile(pid) }
            return
        }
        // ⌘-Tab, the Dock or a click on a notification focused a window on another workspace.
        if index != displays[display].spaces.activeIndex {
            if let lock = workspaceSwitchLock, Date() < lock { return }
            focusedDisplay = display
            switchWorkspace(to: index, focusing: id)
            return
        }
        if chosenDisplay?.focus != id { chosenDisplay = nil }
        if chosenDisplay == nil { focusedDisplay = display }
        guard focusedDisplay == display else { return }
        workspace.strip.focus(id)
        workspace.ensureFocusedVisible()
        applyLayout()
        didChange()
    }

    private func focus(_ id: WindowID) {
        guard let window = windows[id] else { return }
        focusLock = (id, Date().addingTimeInterval(0.4))
        AXUIElementCreateApplication(window.pid).set(kAXFrontmostAttribute, kCFBooleanTrue)
        window.element.set(kAXMainAttribute, kCFBooleanTrue)
        AXUIElementPerformAction(window.element, kAXRaiseAction as CFString)
        refreshOverlays()
        // Apps raise windows asynchronously; restack once the raise has landed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.refreshOverlays() }
    }

    private func noteFocus(_ id: WindowID) {
        guard focusHistory.last != id else { return }
        focusHistory.removeAll { $0 == id }
        focusHistory.append(id)
        if focusHistory.count > 20 { focusHistory.removeFirst() }
    }

    /// Goes back to the window that had focus before this one, on whichever workspace or display
    /// it is. Pressed again, it comes back.
    private func focusPreviousWindow() {
        let current = focusedWindowID()
        let target = focusHistory.reversed().first { id in
            id != current && windows[id].map { !$0.element.isMinimized } == true
        }
        guard let target else { return NSSound.beep() }
        if displayIndex(of: target) != nil {
            focusFromOverview(target)
        } else {
            focus(target)
        }
    }

    // MARK: Workspaces

    var activeWorkspaceNumber: Int { spaces.activeIndex + 1 }

    /// Workspaces holding windows, plus the active one, with how many windows each has.
    var workspaceSummary: [(number: Int, windowCount: Int, isActive: Bool)] {
        spaces.workspaces.indices.compactMap { index in
            let count = spaces.workspaces[index].strip.windows.count
            guard count > 0 || index == spaces.activeIndex else { return nil }
            return (index + 1, count, index == spaces.activeIndex)
        }
    }

    private var inactiveWindows: [WindowID] {
        displays.flatMap { display in
            display.spaces.workspaces.indices.filter { $0 != display.spaces.activeIndex }.flatMap { display.spaces.workspaces[$0].strip.windows }
        }
    }

    /// Acts where the user is: on the focused tiled window's display, else on a floating focused
    /// window's, else on the pointer's. A display chosen with a shortcut stays until focus moves.
    private func syncFocusedDisplay() {
        let focused = focusedWindowID()
        if let chosen = chosenDisplay, chosen.focus == focused, displays.indices.contains(chosen.index) {
            focusedDisplay = chosen.index
            return
        }
        chosenDisplay = nil
        if let focused, let display = displayIndex(of: focused), displays[display].spaces.active.strip.contains(focused) {
            focusedDisplay = display
            // Start from the window the user is actually in, in case a notification was missed.
            workspace.strip.focus(focused)
        } else if let focused, let window = windows[focused] {
            focusedDisplay = displayIndex(onScreen: window.element)
        } else {
            focusedDisplay = pointerDisplay
        }
    }

    /// Moves to the next display that way, or sends the focused column there, where it lands
    /// right of the focused column and keeps focus.
    private func performDisplay(direction: Int, movesColumn: Bool) {
        guard let target = DisplayGeometry.neighbour(of: focusedDisplay, direction: direction, in: displayFrames) else { return }
        if movesColumn {
            guard let column = workspace.strip.removeFocusedColumn() else { return }
            workspace.settleScroll()
            focusedDisplay = target
            workspace.strip.insert(column)
            workspace.ensureFocusedVisible()
            // They jump across rather than slide.
            for id in column.windows { lastApplied[id] = nil }
            chosenDisplay = nil
            log.debug("moved column to display \(target + 1): \(self.stripDescription, privacy: .public)")
            applyLayout()
            if let focused = workspace.strip.focusedWindow { focus(focused) }
            didChange()
        } else {
            focusedDisplay = target
            if let focused = workspace.strip.focusedWindow {
                chosenDisplay = nil
                focus(focused)
            } else {
                // Nothing to focus there: remember the choice so the next shortcut acts on it.
                chosenDisplay = (target, focusedWindowID())
            }
            refreshOverlays()
            onChange?()
            onWorkspaceEvent?(workspace.strip.isEmpty ? String(localized: "Workspace \(spaces.activeIndex + 1) is empty") : String(localized: "Workspace \(spaces.activeIndex + 1)"))
        }
    }

    /// Switches workspace, or sends just the focused window to another one and stays where it is.
    private func performWorkspace(_ target: WorkspaceTarget, movesWindow: Bool) {
        guard let index = spaces.resolve(target) else { return }
        if movesWindow {
            guard let moved = workspace.strip.focusedWindow, spaces.moveFocusedWindow(to: index) else { return }
            log.debug("moved window to workspace \(index + 1): \(self.stripDescription, privacy: .public)")
            hide([moved])
            applyLayout()
            if let next = workspace.strip.focusedWindow { focus(next) }
            didChange()
            onWorkspaceEvent?(String(localized: "Window sent to workspace \(index + 1)"))
        } else {
            switchWorkspace(to: index, focusing: nil)
        }
    }

    /// Shows another workspace: hides the current one's windows and lays out the new one.
    private func switchWorkspace(to index: Int, focusing target: WindowID?) {
        let leaving = workspace.strip.windows
        guard spaces.activate(index) else { return }
        workspaceSwitchLock = Date().addingTimeInterval(0.6)
        finishAnimations()
        if let target {
            workspace.strip.focus(target)
            workspace.ensureFocusedVisible()
        }
        // Bring the new workspace in before hiding the old one, so the screen is never empty.
        applyLayout()
        hide(leaving)
        if let focused = workspace.strip.focusedWindow, focused != focusedWindowID() { focus(focused) }
        log.debug("workspace \(index + 1): \(self.stripDescription, privacy: .public)")
        refreshOverlays()
        didChange()
        onWorkspaceEvent?(workspace.strip.isEmpty ? String(localized: "Workspace \(index + 1) is empty") : String(localized: "Workspace \(index + 1)"))
    }

    // MARK: Overview

    /// The focused display's workspaces.
    func makeOverview() -> Overview? {
        guard isEnabled else { return nil }
        syncFocusedDisplay()
        return Overview(spaces: spaces)
    }

    func windowSummary(_ id: WindowID) -> (title: String, pid: pid_t?) {
        let tab = tab(for: id)
        return (tab.title, tab.pid)
    }

    /// Goes to a window chosen in the overview, switching workspace if needed.
    func focusFromOverview(_ id: WindowID) {
        guard isEnabled, let display = displayIndex(of: id), let index = displays[display].spaces.index(of: id) else { return }
        focusedDisplay = display
        chosenDisplay = nil
        if index != spaces.activeIndex {
            switchWorkspace(to: index, focusing: id)
            return
        }
        workspace.strip.focus(id)
        workspace.ensureFocusedVisible()
        applyLayout()
        focus(id)
        didChange()
    }

    /// Moves windows to the corner hidden windows wait in on their display, each app's on its own thread.
    private func hide(_ ids: [WindowID]) {
        var moves: [pid_t: [(AXUIElement, CGPoint)]] = [:]
        for id in ids {
            guard let window = windows[id], !fullScreenWindows.contains(id) else { continue }
            motions[id] = nil
            hiddenWindows.insert(id)
            let size = lastApplied[id]?.size ?? window.element.size ?? .zero
            let frame = displays[displayIndex(of: id) ?? focusedDisplay].spaces.active.hiddenFrame(size: size)
            guard lastApplied[id] != frame else { continue }
            lastApplied[id] = frame
            moves[window.pid, default: []].append((window.element, frame.origin))
        }
        dispatchMoves(Array(moves.values))
    }

    // MARK: Focus ring, dimming and tab bars

    /// Puts the focus ring, dimming and tab bars where windows have come to rest. While windows
    /// move, the ring and tab bars are hidden: an overlay can't keep pace with another app's
    /// window mid-flight, so it would drift away from it.
    private func refreshOverlays() {
        guard isEnabled else {
            decorations.hide()
            tabBars.hide()
            return
        }
        if isSwiping || !motions.isEmpty {
            decorations.hideRing()
            tabBars.hide()
            return
        }
        let systemFocus = focusedWindowID()
        refreshDecorations(systemFocus: systemFocus)
        refreshTabBars(systemFocus: systemFocus)
    }

    /// Decorates the focused tiled window, restacking the overlays around it. Hides them when
    /// something else has focus: a floating window, another Space, or Glide's own windows.
    private func refreshDecorations(systemFocus: WindowID?) {
        guard Appearance.showsFocusRing || Appearance.dimsUnfocusedWindows,
              let id = workspace.strip.focusedWindow, var frame = lastObserved[id] ?? lastApplied[id] else { return decorations.hide() }
        guard isFocusedNow(id, systemFocus: systemFocus), !fullScreenWindows.contains(id) else { return decorations.hide() }
        // A tabbed column's ring takes in its tab bar.
        if let bar = workspace.tabBars().first(where: { $0.activeWindow == id }) { frame = frame.union(bar.frame) }
        decorations.show(around: id, frame: frame, screen: displays[focusedDisplay].frame)
    }

    private func refreshTabBars(systemFocus: WindowID? = nil) {
        let systemFocus = systemFocus ?? focusedWindowID()
        let bars = displays.flatMap { $0.spaces.active.tabBars() }.filter { !fullScreenWindows.contains($0.activeWindow) }.map { bar in
            TabBarOverlay.Bar(
                frame: bar.frame,
                tabs: bar.windows.map(tab(for:)),
                activeIndex: bar.activeIndex,
                isFocused: isFocusedNow(bar.activeWindow, systemFocus: systemFocus)
            )
        }
        tabBars.show(bars)
    }

    private func tab(for id: WindowID) -> TabBarOverlay.Tab {
        let window = windows[id]
        let title: String? = window?.element.value(kAXTitleAttribute)
        let appName = window.flatMap { NSRunningApplication(processIdentifier: $0.pid)?.localizedName }
        return TabBarOverlay.Tab(window: id, title: title.flatMap { $0.isEmpty ? nil : $0 } ?? appName ?? String(localized: "Window"), pid: window?.pid)
    }

    /// Whether `id` has keyboard focus, counting a focus change Glide just asked for.
    private func isFocusedNow(_ id: WindowID, systemFocus: WindowID?) -> Bool {
        let locked = focusLock.map { $0.window == id && Date() < $0.until } ?? false
        return locked || systemFocus == id
    }

    /// Switches a tabbed column to the tab clicked in its tab bar.
    private func selectTab(_ id: WindowID) {
        guard isEnabled, let display = displayIndex(of: id), displays[display].spaces.active.strip.contains(id) else { return }
        focusedDisplay = display
        chosenDisplay = nil
        workspace.strip.focus(id)
        workspace.ensureFocusedVisible()
        applyLayout()
        focus(id)
        didChange()
    }

    /// e.g. "[Ghostty#2208] [*Safari#31 Safari#40] scroll 600" with * marking focus.
    var stripDescription: String {
        let strip = workspace.strip
        let columns = strip.columns.enumerated().map { index, column in
            let names = column.windows.map { id in
                let app = windows[id].flatMap { NSRunningApplication(processIdentifier: $0.pid)?.localizedName } ?? "?"
                return (index == strip.focusedColumnIndex && id == column.focusedWindow ? "*" : "") + "\(app)#\(id)"
            }
            return "[" + names.joined(separator: " ") + "]"
        }
        let prefix = displays.count > 1 ? "display \(focusedDisplay + 1): " : ""
        return prefix + columns.joined(separator: " ") + " scroll \(Int(workspace.scrollOffset))"
    }

    // MARK: Applying frames

    /// Whether layout changes slide into place. Read each time so the setting applies at once.
    // MARK: Focus follows mouse

    static var focusFollowsMouse: Bool {
        get { UserDefaults.standard.bool(forKey: "focusFollowsMouse") }
        set { UserDefaults.standard.set(newValue, forKey: "focusFollowsMouse") }
    }

    /// Watches the pointer while focus follows the mouse and tiling is on.
    func updateMouseMonitor() {
        let wanted = isEnabled && Self.focusFollowsMouse
        if wanted, mouseMonitor == nil {
            mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
                MainActor.assumeIsolated { self?.pointerMoved() }
            }
        } else if !wanted, let monitor = mouseMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMonitor = nil
            hoverWork?.cancel()
        }
    }

    /// Focuses the tiled window under the pointer once it rests there briefly.
    private func pointerMoved() {
        hoverWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.focusWindowUnderPointer() }
        hoverWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    /// Only a tiled window fully on screen, and the frontmost window there, takes focus: the
    /// strip never scrolls under the pointer, and floating windows, menus and other apps' panels
    /// in front keep the pointer to themselves.
    private func focusWindowUnderPointer() {
        // Glide's own windows (overview, Settings) keep it active while they're up.
        guard isEnabled, !NSApp.isActive, NSEvent.pressedMouseButtons == 0, !isSwiping, motions.isEmpty, draggedWindow == nil else { return }
        let point = ScreenGeometry.axPoint(fromCocoa: NSEvent.mouseLocation)
        guard let display = DisplayGeometry.display(at: point, in: displayFrames),
              let target = frontmostWindow(at: point), target != focusedWindowID(),
              displays[display].spaces.active.placements().contains(where: { $0.window == target && $0.visibility == .visible }) else { return }
        focusFromOverview(target)
    }

    /// The window in front at a point, leaving out Glide's own overlays.
    private func frontmostWindow(at point: CGPoint) -> WindowID? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        for entry in info {
            guard let pid = entry[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                  let bounds = (entry[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) }),
                  bounds.contains(point) else { continue }
            let layer = entry[kCGWindowLayer as String] as? Int ?? 0
            // Menus, the Dock and other system panels sit above the normal layer.
            return layer == 0 ? entry[kCGWindowNumber as String] as? WindowID : nil
        }
        return nil
    }

    static var animatesWindows: Bool {
        get { UserDefaults.standard.object(forKey: "animateWindows") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "animateWindows") }
    }

    /// Where each window of every display's active workspace goes now. Columns that would park or
    /// peek across a shared edge onto another display wait hidden instead.
    ///
    /// A hidden target carries the frame it would have had on screen (`animatedTo`) together with
    /// the frame it waits in (`frame`). Sliding out is visible, so windows animate to the edge of
    /// the screen and only then jump into the corner, where nobody looks.
    private func targets() -> [(display: Int, window: WindowID, frame: CGRect, animatedTo: CGRect?, hidden: Bool)] {
        let frames = displayFrames
        return displays.indices.flatMap { index in
            let workspace = displays[index].spaces.active
            return workspace.placements().map { placement in
                if placement.visibility == .hiddenTab {
                    return (index, placement.window, placement.frame, nil, true)
                }
                if frames.count > 1, placement.visibility != .visible, DisplayGeometry.showsOnAnother(placement.frame, own: index, in: frames) {
                    let frame = workspace.hiddenFrame(size: placement.frame.size)
                    return (index, placement.window, frame, placement.frame, true)
                }
                return (index, placement.window, placement.frame, nil, false)
            }
        }
    }

    private func applyLayout(pass: Int = 0, duration: Double = FrameAnimation.defaultDuration) {
        guard isEnabled else { return }
        let animate = Self.animatesWindows
        let now = CACurrentMediaTime()
        var learnedMinimum: Set<Int> = []
        for target in targets() {
            let id = target.window
            let wasHidden = target.hidden ? !hiddenWindows.insert(id).inserted : hiddenWindows.remove(id) != nil
            guard let window = windows[id], !fullScreenWindows.contains(id), lastApplied[id] != target.frame else { continue }
            let from = motions[id].map { $0.frame(at: now) }
                ?? lastApplied[id]
            lastApplied[id] = target.frame
            if corrected[id] != target.frame { corrected[id] = nil }
            // Tabs switch in place; a window leaving the strip slides to the edge first and only
            // then jumps into its corner. Both animate to their visible frame.
            let destination = target.animatedTo ?? target.frame
            if animate, !wasHidden, let from,
               FrameAnimation.shouldAnimate(from: from, to: destination, in: displays[target.display].spaces.viewport) {
                if motions[id] == nil || motions[id]?.to.size != destination.size {
                    // Resize once up front, then only move: see FrameAnimation.frame.
                    window.element.setSize(destination.size)
                }
                motions[id] = Motion(from: from, to: destination, start: now, duration: duration,
                                     parkAt: target.hidden ? target.frame : nil)
            } else {
                motions[id] = nil
                setFrame(target.frame, of: window)
                if settle(window, at: target.frame) { learnedMinimum.insert(target.display) }
            }
        }
        // Before the first animation step, so the ring is gone before anything moves.
        refreshOverlays()
        if !motions.isEmpty { startAnimationTimer() }
        if !learnedMinimum.isEmpty, pass < 2 {
            for display in learnedMinimum { displays[display].spaces.active.ensureFocusedVisible() }
            applyLayout(pass: pass + 1)
        }
    }

    /// Records where a window actually landed. Returns true if it revealed a minimum width
    /// (some apps refuse to shrink further), so the layout needs another pass.
    private func settle(_ window: TrackedWindow, at frame: CGRect) -> Bool {
        let actual = window.element.frame
        lastObserved[window.id] = actual
        // The app ignored the move: look again shortly, once the app has had time to catch up.
        if let actual, !hiddenWindows.contains(window.id), FrameCheck.missedOrigin(target: frame, actual: actual) { scheduleReassert() }
        guard let actual, let display = displayIndex(of: window.id), actual.width > frame.width + 2,
              actual.width > displays[display].spaces.active.minimumWidths[window.id] ?? 0 else { return false }
        displays[display].spaces.active.minimumWidths[window.id] = actual.width
        return true
    }

    // MARK: Trackpad swipes

    private(set) var isSwiping = false
    private var swipeApplyScheduled = false
    /// The display a swipe moves: the one under the pointer when it began.
    private var swipeDisplay = 0
    private var swipeWorkspace: Workspace {
        get { displays[swipeDisplay].spaces.active }
        set { displays[swipeDisplay].spaces.active = newValue }
    }

    /// How far momentum carries the strip after release: seconds of travel at release speed.
    private static let momentum: Double = 0.35
    private static let settleDuration: Double = 0.25

    func beginSwipe() {
        guard isEnabled else { return }
        swipeDisplay = pointerDisplay
        guard !swipeWorkspace.strip.isEmpty else { return }
        finishAnimations()
        isSwiping = true
        refreshOverlays()
        log.debug("swipe began")
    }

    /// Moves the strip by `delta` points while the fingers move. Updates are coalesced so a
    /// slow app can't queue up a backlog of frames.
    func swipe(by delta: CGFloat) {
        guard isSwiping, displays.indices.contains(swipeDisplay) else { return }
        swipeWorkspace.scroll(by: delta)
        guard !swipeApplyScheduled else { return }
        swipeApplyScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            swipeApplyScheduled = false
            if isSwiping { applyLayoutImmediately() }
        }
    }

    /// `velocity` in points per second. Snaps to a column and focuses one that is on screen.
    func endSwipe(velocity: CGFloat) {
        guard isSwiping else { return }
        isSwiping = false
        guard displays.indices.contains(swipeDisplay) else { return }
        let projected = swipeWorkspace.scrollOffset + velocity * Self.momentum
        let focusMoved = swipeWorkspace.settleSwipe(projectedOffset: projected)
        if focusMoved {
            focusedDisplay = swipeDisplay
            chosenDisplay = nil
        }
        log.debug("swipe ended at velocity \(Int(velocity)) pt/s: \(self.stripDescription, privacy: .public)")
        applyLayout(duration: Self.settleDuration)
        if focusMoved, let target = workspace.strip.focusedWindow { focus(target) }
        didChange()
    }

    /// Applies the layout without animation, moving each app's windows on its own thread.
    private func applyLayoutImmediately() {
        var resized: [(TrackedWindow, CGRect)] = []
        var moves: [pid_t: [(AXUIElement, CGPoint)]] = [:]
        for target in targets() where target.display == swipeDisplay {
            if target.hidden { hiddenWindows.insert(target.window) } else { hiddenWindows.remove(target.window) }
            guard let window = windows[target.window], !fullScreenWindows.contains(target.window), let previous = lastApplied[target.window],
                  previous != target.frame else { continue }
            lastApplied[target.window] = target.frame
            lastObserved[target.window] = target.frame
            if previous.size == target.frame.size {
                moves[window.pid, default: []].append((window.element, target.frame.origin))
            } else {
                resized.append((window, target.frame))
            }
        }
        for (window, frame) in resized { setFrame(frame, of: window) }
        dispatchMoves(Array(moves.values))
    }

    // MARK: Mouse wheel

    private var wheelSnapWork: DispatchWorkItem?

    /// Moves the strip by mouse-wheel notches (positive: content moves right). Ticks that follow
    /// each other form one gesture; the strip snaps to a column once they stop.
    func scrollWheel(notches: Double) {
        guard isEnabled else { return }
        if !isSwiping { beginSwipe() }
        guard isSwiping else { return }
        swipeWorkspace.scroll(by: -CGFloat(notches) * swipeWorkspace.viewport.width * Self.wheelNotchFraction)
        // Glide each notch instead of jumping a fifth of the viewport in one frame.
        applyLayout(duration: Self.wheelStepDuration)
        wheelSnapWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.endSwipe(velocity: 0) }
        wheelSnapWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.wheelSnapDelay, execute: work)
    }

    /// How much of the viewport one wheel notch moves the strip.
    private static let wheelNotchFraction: CGFloat = 0.2
    /// A wheel notch glides over this long; consecutive notches retarget the glide mid-flight.
    private static let wheelStepDuration: Double = 0.1
    /// How long the wheel must be still before the strip snaps to a column.
    private static let wheelSnapDelay: Double = 0.15

    // MARK: Animation

    private struct Motion {
        let from: CGRect
        let to: CGRect
        let start: CFTimeInterval
        let duration: Double
        /// Where the window parks once the slide ends: a window leaving the strip slides to the
        /// edge of the screen first, then jumps into its corner.
        let parkAt: CGRect?

        func frame(at time: CFTimeInterval) -> CGRect {
            FrameAnimation.frame(from: from, to: to, progress: (time - start) / duration)
        }
    }

    private var motions: [WindowID: Motion] = [:]
    /// Whether a batch of AX moves is still in flight to the apps; animation ticks coalesce
    /// into it instead of queueing up stale frames.
    private var axMovesInFlight = false
    /// AX calls block until the target app answers: moves run on background threads, one per app,
    /// so a slow app can't stall the main thread's animation timer, focus ring or tab bars.
    private let axMovesQueue = DispatchQueue(label: "dev.quackbyte.glide.ax-moves", qos: .userInitiated)

    private func dispatchMoves(_ groups: [[(AXUIElement, CGPoint)]], completion: (() -> Void)? = nil) {
        guard !groups.isEmpty else { completion?(); return }
        axMovesQueue.async {
            DispatchQueue.concurrentPerform(iterations: groups.count) { index in
                for (element, origin) in groups[index] { element.setPosition(origin) }
            }
            if let completion {
                DispatchQueue.main.async { completion() }
            }
        }
    }
    private var animationTimer: Timer?

    private func startAnimationTimer() {
        guard animationTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.animationTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        // The first step waits for the timer (≤ 8 ms) so the run loop can first take the ring
        // and tab bars off screen; AX calls would otherwise block until windows had moved.
        animationTimer = timer
    }

    /// Time-based, so a slow AX call skips frames instead of stretching the animation.
    private func animationTick() {
        let now = CACurrentMediaTime()
        var finished: [(TrackedWindow, CGRect)] = []
        var steps: [pid_t: [(AXUIElement, CGPoint)]] = [:]
        for (id, motion) in motions {
            guard let window = windows[id] else {
                motions[id] = nil
                continue
            }
            if now - motion.start >= motion.duration {
                motions[id] = nil
                finished.append((window, motion.parkAt ?? motion.to))
            } else {
                let origin = motion.frame(at: now).origin
                steps[window.pid, default: []].append((window.element, origin))
            }
        }
        // AX calls block until the target app answers: move each app's windows on background
        // threads instead of blocking the main thread. Overlapping ticks coalesce into the batch
        // already in flight.
        if !axMovesInFlight {
            axMovesInFlight = true
            dispatchMoves(Array(steps.values)) { [weak self] in self?.axMovesInFlight = false }
        }

        var learnedMinimum: Set<Int> = []
        for (window, frame) in finished {
            setFrame(frame, of: window)
            if settle(window, at: frame), let display = displayIndex(of: window.id) { learnedMinimum.insert(display) }
        }
        if motions.isEmpty {
            animationTimer?.invalidate()
            animationTimer = nil
            refreshOverlays()
        }
        if !learnedMinimum.isEmpty {
            for display in learnedMinimum { displays[display].spaces.active.ensureFocusedVisible() }
            applyLayout(pass: 1)
        }
    }

    /// Jumps every moving window to its destination.
    private func finishAnimations() {
        animationTimer?.invalidate()
        animationTimer = nil
        for (id, motion) in motions {
            if let window = windows[id], !fullScreenWindows.contains(id) {
                setFrame(motion.parkAt ?? motion.to, of: window)
            }
        }
        motions = [:]
    }

    private func setFrame(_ frame: CGRect, of window: TrackedWindow) {
        // AXEnhancedUserInterface (set by assistive apps) makes some apps animate each change.
        let app = AXUIElementCreateApplication(window.pid)
        let enhanced: Bool = app.value("AXEnhancedUserInterface") ?? false
        if enhanced { app.set("AXEnhancedUserInterface", kCFBooleanFalse) }
        window.element.setFrame(frame)
        if enhanced { app.set("AXEnhancedUserInterface", kCFBooleanTrue) }
    }

    /// Puts tiled windows back after the user drags or resizes them, once the mouse is released.
    private func scheduleReassert() {
        reassertWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, isEnabled else { return }
            if NSEvent.pressedMouseButtons != 0 || !motions.isEmpty || isSwiping {
                scheduleReassert()
                return
            }
            if let dragged = draggedWindow {
                draggedWindow = nil
                if drop(dragged) { return }
            }
            reassert()
        }
        reassertWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    /// What letting go of a dragged window at `point` does.
    private enum DropPlan {
        /// Joins `target`'s column: as a tab on a tabbed column, else at the bottom of the stack.
        case join(display: Int, target: WindowID)
        /// A tiled window joins another display's strip, as its own column near `x`.
        case moveToDisplay(from: Int, to: Int, x: CGFloat)
    }

    /// On a tab bar or another window, the window joins that column; on another display, it joins
    /// that display's strip. nil when it would snap back, including over its own column.
    private func dropPlan(for id: WindowID, at point: CGPoint) -> DropPlan? {
        guard isEnabled, windows[id] != nil, !userResized.contains(id), !hiddenWindows.contains(id) else { return nil }
        let home = displayIndex(of: id)
        if let (display, target) = displays.indices.lazy.compactMap({ index in
            self.displays[index].spaces.active.dropTarget(at: point, dragging: id).map { (index, $0) }
        }).first {
            let strip = displays[display].spaces.active.strip
            guard let targetColumn = strip.location(of: target)?.column, strip.location(of: id)?.column != targetColumn else { return nil }
            return .join(display: display, target: target)
        }
        if let home, let to = DisplayGeometry.display(at: point, in: displayFrames), to != home, displays[to].spaces.viewport.contains(point) {
            return .moveToDisplay(from: home, to: to, x: point.x)
        }
        return nil
    }

    /// Follows the pointer while a window is dragged, highlighting where it would land.
    private func startDropHighlight() {
        guard dropHighlightTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateDropHighlight() }
        }
        RunLoop.main.add(timer, forMode: .common)
        dropHighlightTimer = timer
        updateDropHighlight()
    }

    private func updateDropHighlight() {
        guard isEnabled, let id = draggedWindow, NSEvent.pressedMouseButtons != 0 else {
            dropHighlightTimer?.invalidate()
            dropHighlightTimer = nil
            dropHighlight.hide()
            return
        }
        let point = ScreenGeometry.axPoint(fromCocoa: NSEvent.mouseLocation)
        switch dropPlan(for: id, at: point) {
        case .join(let display, let target):
            guard let frame = displays[display].spaces.active.columnFrame(containing: target) else { return dropHighlight.hide() }
            dropHighlight.show(frame)
        case .moveToDisplay(_, let to, let x):
            let workspace = displays[to].spaces.active
            let gap = workspace.settings.gap
            dropHighlight.show(workspace.strip.isEmpty ? workspace.viewport.insetBy(dx: gap, dy: gap)
                                                       : workspace.insertionFrame(at: workspace.dropIndex(atX: x)))
        case nil:
            dropHighlight.hide()
        }
    }

    /// Puts a window the user dragged and released where it was dropped (see `dropPlan`). Returns
    /// false when it was dropped anywhere else, so it snaps back.
    private func drop(_ id: WindowID) -> Bool {
        let point = ScreenGeometry.axPoint(fromCocoa: NSEvent.mouseLocation)
        switch dropPlan(for: id, at: point) {
        case nil:
            return false
        case .moveToDisplay(let from, let to, let x):
            moveToDisplay(id, from: from, to: to, x: x)
            return true
        case .join(let display, let target):
            focusedDisplay = display
            chosenDisplay = nil
            return join(id, columnOf: target)
        }
    }

    private func join(_ id: WindowID, columnOf target: WindowID) -> Bool {
        // A floating window dropped on a tile joins the tiles.
        if let home = displayIndex(of: id) { displays[home].spaces.remove(id) }
        userFloating.remove(id)
        userTiled.insert(id)
        guard workspace.strip.join(id, columnOf: target) else {
            spaces.insert(id, widthIndex: workspace.settings.defaultWidthIndex, focus: false)
            return false
        }
        lastApplied[id] = nil
        log.debug("dropped \(id) onto \(target): \(self.stripDescription, privacy: .public)")
        workspace.settleScroll()
        applyLayout()
        focus(id)
        didChange()
        return true
    }

    /// Moves a tiled window dragged to another display into that display's strip, as its own
    /// column near where it was dropped.
    private func moveToDisplay(_ id: WindowID, from: Int, to: Int, x: CGFloat) {
        let departure = displays[from].spaces.departure(of: id)
        displays[from].spaces.remove(id)
        focusedDisplay = to
        chosenDisplay = nil
        let column = Column(windows: [id], widthIndex: departure?.widthIndex ?? workspace.settings.defaultWidthIndex,
                            isFullWidth: departure?.isFullWidth ?? false)
        workspace.strip.insert(column, at: workspace.dropIndex(atX: x), focus: true)
        workspace.ensureFocusedVisible()
        lastApplied[id] = nil
        log.debug("moved \(id) to display \(to + 1): \(self.stripDescription, privacy: .public)")
        applyLayout()
        focus(id)
        didChange()
    }

    /// A window the user dragged snaps back to its slot. One the user resized keeps its new
    /// width: its column takes that width and the strip reflows around it.
    private func reassert() {
        var moved = false
        var resized = false
        var minimumNotice: (window: WindowID, minimum: CGFloat)?
        defer { userResized = [] }
        for display in displays.indices {
            for id in displays[display].spaces.active.strip.windows {
                guard let window = windows[id], !fullScreenWindows.contains(id), let actual = window.element.frame else { continue }
                if userResized.contains(id), !hiddenWindows.contains(id), let applied = lastApplied[id], abs(actual.width - applied.width) > 2,
                   let (column, _) = displays[display].spaces.active.strip.location(of: id) {
                    // The app held its width at its minimum, so the drag stopped there.
                    if let limit = displays[display].spaces.active.minimumLimit(of: id), abs(actual.width - limit.width) <= 2, applied.width > actual.width + 2 {
                        minimumNotice = (limit.window, limit.width)
                    }
                    displays[display].spaces.active.setColumnWidthFromResize(id, to: actual.width)
                    for sibling in displays[display].spaces.active.strip.columns[column].windows { lastApplied[sibling] = nil }
                    displays[display].spaces.active.ensureFocusedVisible()
                    resized = true
                    moved = true
                    continue
                }
                if let observed = lastObserved[id], Self.roughlyEqual(observed, actual) {
                    // Where the window sits is where Glide last saw it, but an app may have ignored the move.
                    guard !hiddenWindows.contains(id), let applied = lastApplied[id], corrected[id] != applied,
                          FrameCheck.missedOrigin(target: applied, actual: actual) else { continue }
                    corrected[id] = applied
                    log.debug("\(id) missed its position, putting it right")
                }
                lastApplied[id] = nil
                moved = true
            }
        }
        if resized {
            log.debug("adopted a resized width: \(self.stripDescription, privacy: .public)")
        }
        if let notice = minimumNotice { showMinimumNotice(notice.window, minimum: notice.minimum) }
        if moved { applyLayout() }
        refreshOverlays()
        if resized { didChange() }
    }

    /// Says on screen why a width change stopped at an app's minimum width.
    private func showMinimumNotice(_ window: WindowID, minimum: CGFloat) {
        guard let pid = windows[window]?.pid, let name = NSRunningApplication(processIdentifier: pid)?.localizedName else { return }
        onWorkspaceEvent?(String(localized: "\(name) has a minimum width of \(Int(minimum.rounded())) px, so Glide can't make it narrower."))
    }

    private static func roughlyEqual(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 2 && abs(a.minY - b.minY) <= 2 && abs(a.width - b.width) <= 2 && abs(a.height - b.height) <= 2
    }
}

private func axObserverCallback(_ observer: AXObserver, _ element: AXUIElement, _ notification: CFString, _ refcon: UnsafeMutableRawPointer?) {
    guard let refcon else { return }
    let manager = Unmanaged<WindowManager>.fromOpaque(refcon).takeUnretainedValue()
    let name = notification as String
    MainActor.assumeIsolated { manager.handle(name, element: element) }
}
