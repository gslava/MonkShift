import AppKit
import ApplicationServices

struct WindowMetadata: Sendable {
    let id: CGWindowID
    let pid: pid_t
    let layer: Int
    let bounds: CGRect

    /// Never guess between same-sized windows belonging to the same process.
    static func focused(pid: pid_t, bounds: CGRect, windows: [WindowMetadata]) -> DimmingTarget? {
        guard bounds.width > 1, bounds.height > 1 else { return nil }
        let matches = windows.filter { $0.layer == 0 && $0.matches(pid: pid, bounds: bounds) }
        guard matches.count == 1, let match = matches.first else { return nil }
        return DimmingTarget(windowID: match.id, bounds: match.bounds)
    }

    func matches(pid: pid_t, bounds: CGRect) -> Bool {
        self.pid == pid && abs(self.bounds.minX - bounds.minX) < 2 &&
            abs(self.bounds.minY - bounds.minY) < 2 && abs(self.bounds.width - bounds.width) < 2 &&
            abs(self.bounds.height - bounds.height) < 2
    }
}

struct FocusReading: @unchecked Sendable {
    let target: DimmingTarget?
    let element: AXUIElement?
    var menuActive = false
    var canRetainWindow = true
}

/// Menus can temporarily take AX focus without becoming the frontmost app.
/// Retain only an already identified, still-visible normal window. A different
/// regular application, an ambiguous new window or a Space reset must not reuse it.
struct DimmingFocusRetention {
    let pid: pid_t
    let target: DimmingTarget

    func visibleTarget(frontmostPID: pid_t, transientApplication: Bool, windows: [WindowMetadata]) -> DimmingTarget? {
        guard frontmostPID == pid || transientApplication,
            let window = windows.first(where: { $0.id == target.windowID && $0.pid == pid && $0.layer == 0 }),
            window.bounds.width > 1, window.bounds.height > 1 else { return nil }
        return DimmingTarget(windowID: window.id, bounds: window.bounds)
    }

    static func resolve(focused: DimmingTarget?, retained: DimmingTarget?, canRetainWindow: Bool, menuActive: Bool) -> DimmingTarget? {
        focused ?? ((canRetainWindow || menuActive) ? retained : nil)
    }

    static func isElevatedFocus(pid: pid_t, bounds: CGRect, windows: [WindowMetadata]) -> Bool {
        let matches = windows.filter { $0.matches(pid: pid, bounds: bounds) }
        return !matches.isEmpty && matches.allSatisfy { $0.layer != 0 }
    }
}

struct DimmingMenuState {
    /// Menus that are still opening may not be on screen yet.
    static let externalGrace: Duration = .seconds(1)
    var nativeMenus: Set<ObjectIdentifier> = []
    var accessibilityMenus: Set<CFHashCode> = []
    var accessibilityOpenedAt: ContinuousClock.Instant?
    var inferredMenu = false
    var active: Bool { !nativeMenus.isEmpty || !accessibilityMenus.isEmpty || inferredMenu }
    mutating func openExternal(_ id: CFHashCode, at now: ContinuousClock.Instant) {
        accessibilityMenus.insert(id)
        accessibilityOpenedAt = now
    }
    mutating func closeExternal(_ id: CFHashCode) {
        accessibilityMenus.remove(id)
        if accessibilityMenus.isEmpty { accessibilityOpenedAt = nil }
    }
    /// AX menu-closed notifications can be missing or name a different element.
    /// Once the grace period has passed, an observed app without any on-screen
    /// popup-menu window has no open menu. Returns whether stale state was removed.
    mutating func expireExternal(popupVisible: Bool, now: ContinuousClock.Instant) -> Bool {
        guard !accessibilityMenus.isEmpty, !popupVisible,
            accessibilityOpenedAt.map({ now - $0 >= Self.externalGrace }) ?? true else { return false }
        accessibilityMenus.removeAll()
        accessibilityOpenedAt = nil
        return true
    }
    mutating func clearExternal() { accessibilityMenus.removeAll(); accessibilityOpenedAt = nil; inferredMenu = false }
    mutating func clear() { nativeMenus.removeAll(); clearExternal() }
}

/// Bounded follow-up reads after focus could not be confirmed. AX replies,
/// observer registration and WindowServer publication can lag behind app
/// activation. Three delayed reads per event are not polling.
struct DimmingRetryPolicy {
    static let delays: [Duration] = [.milliseconds(100), .milliseconds(300), .milliseconds(800)]
    private(set) var pid: pid_t?
    private(set) var attempt = 0

    mutating func reset() { pid = nil; attempt = 0 }

    /// The delay before the next read, or nil when focus is confirmed or the budget is spent.
    mutating func next(pid: pid_t, satisfied: Bool) -> Duration? {
        guard !satisfied else { reset(); return nil }
        if self.pid != pid { self.pid = pid; attempt = 0 }
        guard attempt < Self.delays.count else { return nil }
        defer { attempt += 1 }
        return Self.delays[attempt]
    }
}

/// Keeps confirmed window history separate from a transient AX reading.
struct DimmingFocusState {
    var anchor: DimmingFocusRetention?
    var menus = DimmingMenuState()

    mutating func completeReading(pid: pid_t, focused: DimmingTarget?, retained: DimmingTarget?,
        canRetainWindow: Bool, inferredMenu: Bool) -> DimmingTarget? {
        if let focused { anchor = DimmingFocusRetention(pid: pid, target: focused) }
        menus.inferredMenu = inferredMenu
        // A missing inferred menu must not override explicit native/AX tracking.
        // An unresolved read can pause rendering, but does not erase confirmed
        // history. The next preflight must validate that window before reusing it.
        return DimmingFocusRetention.resolve(focused: focused, retained: retained,
            canRetainWindow: canRetainWindow, menuActive: menus.active)
    }
}

enum DimmingMenuDetection {
    static let popupLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))

    /// Popup-level windows already on screen while a window was confirmed are
    /// persistent helpers (some Chromium, Electron and Java apps keep them), not menus.
    static func persistentPopups(pid: pid_t, windows: [WindowMetadata]) -> Set<CGWindowID> {
        Set(windows.filter { $0.pid == pid && $0.layer == popupLevel }.map(\.id))
    }

    static func isMenu(role: String?, transientApplication: Bool, layers: [Int]) -> Bool {
        if let role, [kAXMenuRole, kAXMenuBarRole, kAXMenuBarItemRole, kAXMenuItemRole, kAXPopoverRole].contains(role) { return true }
        if layers.contains(Int(CGWindowLevelForKey(.popUpMenuWindow))) { return true }
        // Menu bar icons themselves are persistent status-level windows and must
        // never be mistaken for an open menu. Accessory popovers use panel levels.
        return transientApplication && layers.contains {
            $0 == Int(CGWindowLevelForKey(.floatingWindow)) || $0 == Int(CGWindowLevelForKey(.modalPanelWindow))
        }
    }
}

enum DimmingWindowClassification {
    static func isTransient(role: String?, subrole: String?, accessoryApplication: Bool, hasCloseButton: Bool) -> Bool {
        if DimmingMenuDetection.isMenu(role: role, transientApplication: false, layers: []) { return true }
        if let subrole, [kAXFloatingWindowSubrole, kAXSystemFloatingWindowSubrole].contains(subrole) { return true }
        // Accessory utilities can implement their menu popups as ordinary titled
        // level-zero NSWindows. Require a close control before adopting one as a
        // new persistent window; their settings windows still qualify.
        return accessoryApplication && !hasCloseButton
    }
}

protocol DimmingAccessibilityReading: Sendable {
    func isTrusted() -> Bool
    func application(pid: pid_t) -> AXUIElement
    func prepare(_ element: AXUIElement)
    func value(_ attribute: String, of element: AXUIElement) -> CFTypeRef?
}

private struct SystemDimmingAccessibilityReader: DimmingAccessibilityReading {
    func isTrusted() -> Bool { AXIsProcessTrusted() }
    func application(pid: pid_t) -> AXUIElement { AXUIElementCreateApplication(pid) }
    func prepare(_ element: AXUIElement) { AXUIElementSetMessagingTimeout(element, 0.2) }
    func value(_ attribute: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }
}

/// AX calls may wait for another application's IPC. Bound them and keep them off AppKit.
actor FocusReader {
    private let accessibility: any DimmingAccessibilityReading
    private let windows: @Sendable () -> [WindowMetadata]

    init(accessibility: (any DimmingAccessibilityReading)? = nil,
        windows: (@Sendable () -> [WindowMetadata])? = nil) {
        self.accessibility = accessibility ?? SystemDimmingAccessibilityReader()
        self.windows = windows ?? { Self.systemWindowList() }
    }

    func read(pid: pid_t, transientApplication: Bool, ignoredPopups: Set<CGWindowID> = []) -> FocusReading {
        guard accessibility.isTrusted() else { return FocusReading(target: nil, element: nil) }
        let app = accessibility.application(pid: pid)
        accessibility.prepare(app)
        let missingFocus = { (window: AXUIElement?, windows: [WindowMetadata]?) in
            self.missingFocus(app: app, pid: pid, window: window, transientApplication: transientApplication,
                windows: windows, ignoredPopups: ignoredPopups)
        }
        guard let raw = accessibility.value(kAXFocusedWindowAttribute, of: app), CFGetTypeID(raw) == AXUIElementGetTypeID() else {
            return missingFocus(nil, nil)
        }
        let window = raw as! AXUIElement
        accessibility.prepare(window)
        // Classify before geometry or WindowServer matching: a newly shown
        // utility popup may already hold AX focus while its CG entry is absent
        // or its frame is still changing. It must never clear the document anchor.
        if isTransientWindow(window, accessoryApplication: transientApplication) {
            return FocusReading(target: nil, element: window, menuActive: true)
        }
        guard let position = accessibility.value(kAXPositionAttribute, of: window),
              let size = accessibility.value(kAXSizeAttribute, of: window),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else {
            return missingFocus(window, nil)
        }
        var point = CGPoint.zero, dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions),
              dimensions.width > 1, dimensions.height > 1 else {
            return missingFocus(window, nil)
        }
        let windows = windowList()
        let bounds = CGRect(origin: point, size: dimensions)
        if let target = WindowMetadata.focused(pid: pid, bounds: bounds, windows: windows) {
            return FocusReading(target: target, element: window)
        }
        var missing = missingFocus(window, windows)
        // System menus/popovers can expose AXWindow at status/popup levels,
        // without AXMenu roles or menu notifications. Keep the document anchor;
        // ambiguous normal-level windows still fail closed.
        missing.canRetainWindow = DimmingFocusRetention.isElevatedFocus(pid: pid, bounds: bounds, windows: windows)
        return missing
    }

    private func isTransientWindow(_ window: AXUIElement, accessoryApplication: Bool) -> Bool {
        let role = accessibility.value(kAXRoleAttribute, of: window)
        let subrole = accessibility.value(kAXSubroleAttribute, of: window)
        let closeButton = accessoryApplication ? accessibility.value(kAXCloseButtonAttribute, of: window) : nil
        return DimmingWindowClassification.isTransient(role: role as? String, subrole: subrole as? String,
            accessoryApplication: accessoryApplication,
            hasCloseButton: closeButton.map { CFGetTypeID($0) == AXUIElementGetTypeID() } ?? false)
    }

    func windowList() -> [WindowMetadata] {
        windows()
    }

    private static func systemWindowList() -> [WindowMetadata] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let windows = list.compactMap { info -> WindowMetadata? in
            guard let owner = info[kCGWindowOwnerPID as String] as? NSNumber,
                  let id = info[kCGWindowNumber as String] as? NSNumber,
                  let layer = info[kCGWindowLayer as String] as? NSNumber,
                  let rect = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: rect as CFDictionary) else { return nil }
            return WindowMetadata(id: id.uint32Value, pid: owner.int32Value, layer: layer.intValue, bounds: bounds)
        }
        return windows
    }

    private func missingFocus(app: AXUIElement, pid: pid_t, window: AXUIElement?,
        transientApplication: Bool, windows: [WindowMetadata]?, ignoredPopups: Set<CGWindowID>) -> FocusReading {
        var role: CFTypeRef?
        if let focused = accessibility.value(kAXFocusedUIElementAttribute, of: app), CFGetTypeID(focused) == AXUIElementGetTypeID() {
            let element = focused as! AXUIElement
            accessibility.prepare(element)
            role = accessibility.value(kAXRoleAttribute, of: element)
        }
        let windows = windows ?? windowList()
        return FocusReading(target: nil, element: window, menuActive: DimmingMenuDetection.isMenu(role: role as? String,
            transientApplication: transientApplication,
            layers: windows.filter { $0.pid == pid && !ignoredPopups.contains($0.id) }.map(\.layer)))
    }
}

/// Observes one focus owner at a time, retaining its window during temporary
/// accessory/menu focus. There is no timer, display link, or event tap.
@MainActor final class FocusedWindowTracker: DimmingTracking {
    var onChange: ((DimmingTarget?) -> Void)?
    var onFocusChangeStarted: ((Bool) -> Void)?
    var onMenuTrackingChanged: ((Bool) -> Void)?
    private let reader = FocusReader()
    private var workspaceObservers: [NSObjectProtocol] = []
    private var screenObserver: NSObjectProtocol?
    private var unlockObserver: NSObjectProtocol?
    private var nativeMenuObservers: [NSObjectProtocol] = []
    private var retryPolicy = DimmingRetryPolicy()
    private var retry: Task<Void, Never>?
    private var persistentPopups: (pid: pid_t, ids: Set<CGWindowID>)?
    private var focus = DimmingFocusState()
    private var reportedMenuTracking = false
    private var axObserver: AXObserver?
    private var axApplication: AXUIElement?
    private var axWindow: AXUIElement?
    private var anchorWindow: AXUIElement?
    private var observedPID: pid_t?
    private var observesFocus = false
    private var running = false
    private var generation = 0
    private var pending: Task<Void, Never>?
    private var pendingID: UUID?
    private var needsRefresh = false
    // Underlays follow the real window's shape and movement in WindowServer.
    // Observing move/resize would needlessly trigger AX and window-list IPC.
    private let windowNotifications = [kAXUIElementDestroyedNotification,
        kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification]

    func start() {
        guard !running else { return }
        running = true
        for name in [NSMenu.didBeginTrackingNotification, NSMenu.didEndTrackingNotification] {
            nativeMenuObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                guard let menu = notification.object as? NSMenu else { return }
                let id = ObjectIdentifier(menu)
                let opening = notification.name == NSMenu.didBeginTrackingNotification
                MainActor.assumeIsolated {
                    guard let self, self.running else { return }
                    if opening { self.focus.menus.nativeMenus.insert(id) }
                    else { self.focus.menus.nativeMenus.remove(id) }
                    self.publishMenuTracking()
                    if !opening { self.refresh() }
                }
            })
        }
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main) { [weak self] notification in
                let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                Task { @MainActor in
                    guard let self else { return }
                    // Activating another app closes the observed app's menus,
                    // even when its AX menu-closed notification never arrives.
                    if let pid, pid != self.observedPID, !self.focus.menus.accessibilityMenus.isEmpty {
                        self.focus.menus.clearExternal()
                        self.publishMenuTracking()
                    }
                    self.invalidateFocus()
                }
            })
        // Wake, unlock and returning to this session do not change focus, but
        // can leave the layer missing or out of order; validate the anchor again.
        for name in [NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification, NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification] {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.invalidateFocus() }
            })
        }
        // A newly launched app is often activated before it accepts AX
        // observers. Read it again once launching finishes.
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil, queue: .main) { [weak self] notification in
                let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                Task { @MainActor in
                    guard let self, let pid, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                    self.refresh()
                }
            })
        // Not a documented API: if macOS stops posting it, the other triggers remain.
        unlockObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.invalidateFocus() }
            }
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didWakeNotification] {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.invalidateFocus(clearImmediately: true) }
            })
        }
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.invalidateFocus(clearImmediately: true) }
            }
        refresh()
    }

    private func invalidateFocus(clearImmediately: Bool = false) {
        generation += 1
        if clearImmediately { clearAnchor(); focus.menus.clear(); publishMenuTracking() }
        onFocusChangeStarted?(clearImmediately)
        refresh()
    }

    /// A new event restores the full retry budget.
    func refresh() {
        retryPolicy.reset()
        cancelRetry()
        requestRead()
    }

    private func cancelRetry() {
        retry?.cancel()
        retry = nil
    }

    private func scheduleRetry(pid: pid_t, satisfied: Bool) {
        cancelRetry()
        guard let delay = retryPolicy.next(pid: pid, satisfied: satisfied) else {
            if !satisfied { dimmingLog.notice("Focus for pid \(pid) still unresolved after \(DimmingRetryPolicy.delays.count) retries") }
            return
        }
        retry = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.running, !Task.isCancelled else { return }
            self.retry = nil
            // Only the app whose read failed is retried; activation is its own event.
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
            dimmingLog.info("Retrying focus for pid \(pid) (attempt \(self.retryPolicy.attempt))")
            self.requestRead()
        }
    }

    private func requestRead() {
        guard running else { return }
        needsRefresh = true
        guard pending == nil else { return }
        let id = UUID()
        pendingID = id
        pending = Task { @MainActor [weak self] in
            guard let self else { return }
            while running && needsRefresh && !Task.isCancelled {
                needsRefresh = false
                let revision = generation
                guard let app = NSWorkspace.shared.frontmostApplication else {
                    clearAnchor()
                    onFocusChangeStarted?(true)
                    onChange?(nil)
                    break
                }
                let pid = app.processIdentifier
                let transient = app.activationPolicy != .regular
                let windows = await reader.windowList()
                guard running, !Task.isCancelled else { break }
                guard revision == generation, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                    needsRefresh = true
                    continue
                }
                if let observed = observedPID, focus.menus.expireExternal(popupVisible: windows.contains {
                    $0.pid == observed && $0.layer == DimmingMenuDetection.popupLevel
                }, now: .now) {
                    dimmingLog.info("Cleared stale AX menu state for pid \(observed)")
                    publishMenuTracking()
                }
                if let anchor = focus.anchor,
                    anchor.visibleTarget(frontmostPID: anchor.pid, transientApplication: false, windows: windows) == nil {
                    clearAnchor()
                }
                let retained = focus.anchor?.visibleTarget(frontmostPID: pid, transientApplication: transient, windows: windows)
                // Resolve the visible anchor before any AX IPC. Menu tracking can
                // block the host's AX replies longer than the focus handoff deadline.
                if let retained { onChange?(retained) }
                if retained == nil || focus.anchor?.pid == pid {
                    let observing = attach(to: pid)
                    if observing, retained != nil { observe(window: anchorWindow) }
                }
                let ignored = persistentPopups?.pid == pid ? persistentPopups?.ids ?? [] : []
                let result = await reader.read(pid: pid, transientApplication: transient, ignoredPopups: ignored)
                guard running, !Task.isCancelled else { break }
                guard revision == generation, NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {
                    needsRefresh = true
                    continue
                }
                if result.target != nil, attach(to: pid) {
                    anchorWindow = result.element
                    observe(window: result.element)
                }
                // Keep the existing window observer when an accessory app/menu
                // takes focus, so closing/minimizing that anchor still clears it.
                let focused = observedPID == pid && observesFocus ? result.target : nil
                if focused != nil {
                    persistentPopups = (pid, DimmingMenuDetection.persistentPopups(pid: pid, windows: windows))
                }
                let resolved = focus.completeReading(pid: pid, focused: focused, retained: retained,
                    canRetainWindow: result.canRetainWindow, inferredMenu: result.menuActive)
                publishMenuTracking()
                dimmingLog.info("Focus pid=\(pid) \(app.bundleIdentifier ?? "?", privacy: .public): read=\(result.target.map { String($0.windowID) } ?? "none", privacy: .public) focused=\(focused.map { String($0.windowID) } ?? "none", privacy: .public) retained=\(retained.map { String($0.windowID) } ?? "none", privacy: .public) resolved=\(resolved.map { String($0.windowID) } ?? "none", privacy: .public) observing=\(self.observesFocus && self.observedPID == pid) menu=\(self.focus.menus.active)")
                onChange?(resolved)
                // An open menu ends with its own refresh; an accessory popup
                // intentionally keeps the previous window. Anything else
                // without a confirmed window is read again shortly.
                scheduleRetry(pid: pid, satisfied: focused != nil || focus.menus.active || (transient && resolved != nil))
            }
            if pendingID == id { pending = nil; pendingID = nil }
        }
    }

    func stop() {
        running = false
        generation += 1
        needsRefresh = false
        clearAnchor()
        pending?.cancel()
        pending = nil
        pendingID = nil
        cancelRetry()
        retryPolicy.reset()
        persistentPopups = nil
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        if let unlockObserver { DistributedNotificationCenter.default().removeObserver(unlockObserver) }
        unlockObserver = nil
        for observer in nativeMenuObservers { NotificationCenter.default.removeObserver(observer) }
        nativeMenuObservers.removeAll()
        focus.menus.clear()
        publishMenuTracking()
        detach()
    }

    private func publishMenuTracking() {
        guard focus.menus.active != reportedMenuTracking else { return }
        reportedMenuTracking = focus.menus.active
        onMenuTrackingChanged?(reportedMenuTracking)
    }

    private func clearAnchor() {
        focus.anchor = nil
        anchorWindow = nil
    }

    private func handle(notification: String, element: AXUIElement) {
        if [kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification].contains(notification),
            let window = axWindow, CFEqual(window, element) {
            invalidateFocus(clearImmediately: true)
            return
        }
        if notification == kAXMenuOpenedNotification {
            focus.menus.openExternal(CFHash(element), at: .now)
            publishMenuTracking()
            refresh()
        } else if notification == kAXMenuClosedNotification {
            focus.menus.closeExternal(CFHash(element))
            focus.menus.inferredMenu = false
            publishMenuTracking()
            refresh()
        } else { invalidateFocus() }
    }

    private func detach() {
        if let observer = axObserver { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        axObserver = nil
        axApplication = nil
        axWindow = nil
        observedPID = nil
        observesFocus = false
        focus.menus.clearExternal()
        publishMenuTracking()
    }

    /// Registers focus notifications; returns whether at least one is active.
    private func addFocusNotifications(_ observer: AXObserver, app: AXUIElement, pid: pid_t) -> Bool {
        let context = Unmanaged.passUnretained(self).toOpaque()
        let results = [kAXFocusedWindowChangedNotification, kAXFocusedUIElementChangedNotification].map {
            AXObserverAddNotification(observer, app, $0 as CFString, context)
        }
        let registered = results.contains { $0 == .success || $0 == .notificationAlreadyRegistered }
        if !registered {
            dimmingLog.notice("AX focus notifications unavailable for pid \(pid): \(results.map(\.rawValue), privacy: .public)")
        }
        return registered
    }

    private func attach(to pid: pid_t) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        if observedPID == pid {
            // A menu-only observer kept for this app is retried instead of
            // permanently refusing its windows (apps reject AX while launching).
            if !observesFocus, let observer = axObserver, let app = axApplication {
                observesFocus = addFocusNotifications(observer, app: app, pid: pid)
            }
            return observesFocus
        }
        detach()
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var observer: AXObserver?
        let callback: AXObserverCallback = { observer, element, notification, context in
            guard let context else { return }
            // This observer's source is installed only on the main run loop.
            MainActor.assumeIsolated {
                let tracker = Unmanaged<FocusedWindowTracker>.fromOpaque(context).takeUnretainedValue()
                guard tracker.running, let current = tracker.axObserver, CFEqual(observer, current) else { return }
                tracker.handle(notification: notification as String, element: element)
            }
        }
        let created = AXObserverCreate(pid, callback, &observer)
        guard created == .success, let observer else {
            dimmingLog.notice("AXObserverCreate failed for pid \(pid): \(created.rawValue)")
            return false
        }
        axObserver = observer
        axApplication = app
        observedPID = pid
        let context = Unmanaged.passUnretained(self).toOpaque()
        let focusRegistered = addFocusNotifications(observer, app: app, pid: pid)
        let menuOpened = AXObserverAddNotification(observer, app, kAXMenuOpenedNotification as CFString, context) == .success
        let menuClosed = AXObserverAddNotification(observer, app, kAXMenuClosedNotification as CFString, context) == .success
        let observesMenus = menuOpened && menuClosed
        if menuOpened && !menuClosed {
            AXObserverRemoveNotification(observer, app, kAXMenuOpenedNotification as CFString)
        }
        observesFocus = focusRegistered
        guard observesFocus || observesMenus else {
            detach()
            return false
        }
        // Creating/reordering our decorative panels can produce main-window or
        // window-created notifications. Focus notifications already cover our UI;
        // observing our own panel lifecycle feeds overlay changes back into itself.
        if pid != getpid() {
            for name in [kAXMainWindowChangedNotification, kAXWindowCreatedNotification] {
                AXObserverAddNotification(observer, app, name as CFString, context)
            }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        // Menu-only observers can preserve an existing anchor, but cannot supply
        // a new one without reliable focus notifications.
        return observesFocus
    }

    private func observe(window: AXUIElement?) {
        guard let observer = axObserver else { return }
        if let previous = axWindow, let window, CFEqual(previous, window) { return }
        if let previous = axWindow {
            for name in windowNotifications { AXObserverRemoveNotification(observer, previous, name as CFString) }
        }
        axWindow = window
        guard let window else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        for name in windowNotifications { AXObserverAddNotification(observer, window, name as CFString, context) }
    }
}
