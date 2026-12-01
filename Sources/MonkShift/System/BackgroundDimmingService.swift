import AppKit
import MonkShiftCore
import os

/// Diagnostics only: `log stream --level info --predicate 'subsystem == "app.monkshift.MonkShift" AND category == "Dimming"'`.
let dimmingLog = Logger(subsystem: "app.monkshift.MonkShift", category: "Dimming")

struct DimmingTarget: Equatable, Sendable {
    let windowID: CGWindowID
    let bounds: CGRect
}

@MainActor protocol DimmingTracking: AnyObject {
    var onChange: ((DimmingTarget?) -> Void)? { get set }
    var onFocusChangeStarted: ((Bool) -> Void)? { get set }
    var onMenuTrackingChanged: ((Bool) -> Void)? { get set }
    func start()
    func refresh()
    func stop()
}

@MainActor protocol DimmingRendering: AnyObject {
    func show(below target: DimmingTarget, intensity: Double) async throws
    func hide()
    func shutdown()
    func prepareForFocusChange()
}

extension DimmingRendering {
    func shutdown() { hide() }
    func prepareForFocusChange() {}
}

/// Owns only MonkShift's windows. No settings in another application are mutated.
@MainActor final class BackgroundDimmingService {
    struct State: Codable, Equatable {
        var enabled: Bool
        var intensity: Double
    }

    private(set) var state: State
    private(set) var detail: String?
    private let tracker: any DimmingTracking
    private let renderer: any DimmingRendering
    private let trusted: () -> Bool
    private let oneWindowEnabled: () async throws -> Bool
    private let save: (State) -> Void
    private var tracking = false
    private var target: DimmingTarget?
    private var revision = 0
    private var focusTransition: Task<Void, Never>?
    private var transitionID: UUID?
    private let transitionWait: () async throws -> Void
    private var menuTracking = false

    init(state: State = State(enabled: false, intensity: 0.5), tracker: any DimmingTracking,
        renderer: any DimmingRendering, trusted: @escaping () -> Bool,
        oneWindowEnabled: @escaping () async throws -> Bool, save: @escaping (State) -> Void = { _ in },
        transitionWait: @escaping () async throws -> Void = { try await Task.sleep(for: .milliseconds(150)) }) {
        self.state = State(enabled: state.enabled, intensity: Self.clamp(state.intensity))
        self.tracker = tracker
        self.renderer = renderer
        self.trusted = trusted
        self.oneWindowEnabled = oneWindowEnabled
        self.save = save
        self.transitionWait = transitionWait
        tracker.onFocusChangeStarted = { [weak self] clearImmediately in
            guard let self else { return }
            if clearImmediately {
                self.menuTracking = false
                self.cancelFocusTransition()
                self.revision += 1
                self.target = nil
                Task { @MainActor [weak self] in await self?.update() }
            } else { self.beginFocusTransition() }
        }
        tracker.onChange = { [weak self] target in
            guard let self else { return }
            // During activation AX can temporarily report no focused window. Keep
            // the existing layer until a replacement arrives or the deadline ends.
            if target == nil, self.transitionID != nil || self.menuTracking { return }
            self.cancelFocusTransition()
            self.target = target
            Task { @MainActor [weak self] in await self?.update() }
        }
        tracker.onMenuTrackingChanged = { [weak self] active in self?.setMenuTracking(active) }
    }

    static func clamp(_ intensity: Double) -> Double { intensity.isFinite ? min(0.9, max(0, intensity)) : 0.5 }

    func read() async -> FeatureState {
        await update()
        // Settings refreshes follow wake, unlock and Space events. When no window
        // is known, ask the tracker to resolve focus again instead of only
        // redrawing the cached empty result; a known window needs no AX reads.
        if tracking, state.enabled, target == nil, transitionID == nil, !menuTracking { tracker.refresh() }
        let allowed = trusted()
        return FeatureState(enabled: allowed ? state.enabled : false,
            detail: allowed ? detail : "Allow Accessibility to identify the active window. Other controls remain available.",
            available: allowed)
    }

    func set(enabled: Bool, intensity: Double? = nil) async throws {
        if enabled {
            guard trusted() else { throw MonkError("Allow Accessibility in System Settings to dim background windows.") }
            guard try await !oneWindowEnabled() else {
                throw MonkError("Turn off “Show windows one at a time” before enabling background dimming.")
            }
        }
        if let intensity {
            guard intensity.isFinite else { throw MonkError("Dimming intensity must be a finite number.") }
            state.intensity = Self.clamp(intensity)
        }
        state.enabled = enabled
        save(state)
        await update()
    }

    func restore(_ saved: State) async throws { try await set(enabled: saved.enabled, intensity: saved.intensity) }

    /// Exit hides the transient effect without changing the saved user preference.
    func shutdown() {
        menuTracking = false
        cancelFocusTransition()
        revision += 1
        tracker.stop()
        tracking = false
        renderer.shutdown()
        target = nil
    }

    private func beginFocusTransition() {
        guard state.enabled, target != nil, transitionID == nil, !menuTracking else { return }
        revision += 1
        renderer.prepareForFocusChange()
        let id = UUID()
        transitionID = id
        let wait = transitionWait
        focusTransition = Task { @MainActor [weak self] in
            do { try await wait() }
            catch { return }
            guard !Task.isCancelled, let self, transitionID == id else { return }
            transitionID = nil
            focusTransition = nil
            target = nil
            await update()
        }
    }

    private func setMenuTracking(_ active: Bool) {
        guard menuTracking != active else { return }
        menuTracking = active
        if active {
            cancelFocusTransition()
            revision += 1
            renderer.prepareForFocusChange()
        } else {
            beginFocusTransition()
            tracker.refresh()
        }
        Task { @MainActor [weak self] in await self?.update() }
    }

    private func cancelFocusTransition() {
        transitionID = nil
        focusTransition?.cancel()
        focusTransition = nil
    }

    private func update() async {
        revision += 1
        let currentRevision = revision
        var attempted: DimmingTarget?
        guard state.enabled, trusted() else {
            shutdown()
            setDetail(nil)
            return
        }
        do {
            let conflict = try await oneWindowEnabled()
            guard currentRevision == revision else { return }
            guard state.enabled, trusted() else { shutdown(); return }
            if !tracking { tracking = true; tracker.start() }
            if conflict {
                cancelFocusTransition()
                renderer.hide()
                setDetail("Paused while “Show windows one at a time” is enabled.")
            } else if state.intensity == 0 {
                cancelFocusTransition()
                renderer.hide()
                setDetail("Intensity is 0%; increase it to dim the background.")
            } else if transitionID != nil {
                setDetail("Switching to the active window.")
            } else if let target {
                attempted = target
                try await renderer.show(below: target, intensity: state.intensity)
                guard currentRevision == revision else { return }
                setDetail(menuTracking ? "Keeps the background dimmed while the menu is open." :
                    "Dims behind the active window. Stops when MonkShift quits.")
            } else {
                renderer.hide()
                setDetail("Paused until an active window can be identified.")
            }
        } catch is DimmingTargetUnavailable {
            guard currentRevision == revision else { return }
            renderer.hide()
            // The window left the screen or its app lost focus (for example while
            // switching desktops). Forget it; the activation or Space change that
            // caused this delivers the next window. Never retry ordering here.
            // A newer window delivered meanwhile is kept.
            if let attempted, attempted == target { target = nil }
            setDetail("Paused until an active window can be identified.")
        } catch {
            guard currentRevision == revision else { return }
            renderer.hide()
            setDetail("Dimming paused: \(error.localizedDescription)")
        }
    }

    private func setDetail(_ value: String?) {
        guard detail != value else { return }
        detail = value
        dimmingLog.info("State: \(value ?? "off", privacy: .public) target=\(self.target.map { String($0.windowID) } ?? "none", privacy: .public)")
    }
}

/// Per-display outcome of an accepted ordering check.
struct DimmingOrderResult: Equatable, Sendable {
    /// Panels macOS did not put on screen, such as a display showing a Space
    /// the panel cannot join. They cannot cover the active window.
    var missing: [CGWindowID] = []
    /// Panels on screen but in front of the active window. They must be removed.
    var misordered: [CGWindowID] = []
}

/// AppKit commits window ordering at a run-loop boundary. An immediate
/// on-screen list can omit a newly ordered window even when ordering succeeds.
enum DimmingOrderValidation {
    @discardableResult
    @MainActor static func validate(targetID: CGWindowID, overlayIDs: [CGWindowID],
        read: () -> [CGWindowID], wait: () async throws -> Void = {
            try await Task.sleep(for: .milliseconds(40))
        }) async throws -> DimmingOrderResult {
        var sawTarget = false
        var last: DimmingOrderResult?
        for _ in 0..<3 {
            try await wait()
            try Task.checkCancellation()
            let ids = read()
            guard let targetIndex = ids.firstIndex(of: targetID) else { last = nil; continue }
            sawTarget = true
            var result = DimmingOrderResult()
            for id in overlayIDs {
                guard let index = ids.firstIndex(of: id) else { result.missing.append(id); continue }
                if index < targetIndex { result.misordered.append(id) }
            }
            if !overlayIDs.isEmpty && result == DimmingOrderResult() { return result }
            last = result
        }
        // One display that cannot show its panel must not disable dimming on
        // the others. Accept when at least one panel is correctly behind.
        if let last, last.missing.count + last.misordered.count < overlayIDs.count { return last }
        throw MonkError(sawTarget ? "macOS did not place the dimming layer behind the active window." :
            "The active window is no longer visible.")
    }
}

/// Ordering a window relative to one on another Space makes macOS switch back
/// to that Space and activate its app. Switching to an app on another desktop
/// leaves the previous window as the target until focus is read again, so a
/// target is used only while it is on screen and belongs to the frontmost app.
/// Accessory apps (menu bar extras) keep the window behind them.
struct DimmingOrderPreflight: Equatable, Sendable {
    var targetOwner: pid_t?
    var targetOnScreen: Bool
    var frontmostPID: pid_t?
    var frontmostIsRegular: Bool

    var allowsOrdering: Bool {
        guard targetOnScreen, let targetOwner, let frontmostPID else { return false }
        return targetOwner == frontmostPID || !frontmostIsRegular
    }

    @MainActor static func current(for windowID: CGWindowID) -> DimmingOrderPreflight {
        let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]])?.first {
            ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == windowID
        }
        let frontmost = NSWorkspace.shared.frontmostApplication
        return DimmingOrderPreflight(
            targetOwner: (info?[kCGWindowOwnerPID as String] as? NSNumber).map { pid_t($0.int32Value) },
            targetOnScreen: (info?[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false,
            frontmostPID: frontmost?.processIdentifier,
            frontmostIsRegular: frontmost?.activationPolicy == .regular)
    }
}

/// The target failed `DimmingOrderPreflight`; nothing was ordered.
struct DimmingTargetUnavailable: LocalizedError {
    var errorDescription: String? { "The active window is not on the current desktop." }
}

/// One reusable, click-through window per display, with no animation or blur.
@MainActor final class DimmingOverlayRenderer: DimmingRendering {
    private var windows: [UInt32: DimmingPanel] = [:]
    private var lastTarget: DimmingTarget?
    private var lastIntensity: Double?
    private var revision = 0
    private var validation: Task<DimmingOrderResult, Error>?

    func show(below target: DimmingTarget, intensity: Double) async throws {
        let screens = NSScreen.screens
        let screenIDs = Set(screens.compactMap { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value })
        for id in Array(windows.keys) where !screenIDs.contains(id) { windows.removeValue(forKey: id)?.close() }
        var changed = lastTarget != target || lastIntensity != intensity
        var panels: [DimmingPanel] = []
        for screen in screens {
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else { continue }
            let panel: DimmingPanel
            if let existing = windows[id] { panel = existing }
            else {
                panel = DimmingPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                    backing: .buffered, defer: false)
                panel.backgroundColor = .black
                panel.isOpaque = false
                panel.hasShadow = false
                panel.ignoresMouseEvents = true
                panel.setAccessibilityElement(false)
                panel.hidesOnDeactivate = false
                panel.isReleasedWhenClosed = false
                panel.animationBehavior = .none
                // Not .fullScreenAuxiliary: joining full-screen Spaces lets
                // ordering interfere with switching to another desktop.
                panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .canJoinAllApplications]
                panel.level = .normal
                windows[id] = panel
                changed = true
            }
            if panel.frame != screen.frame { panel.setFrame(screen.frame, display: false); changed = true }
            if panel.alphaValue != intensity { panel.alphaValue = intensity }
            // A panel removed after a failed per-display check stays hidden
            // until the target changes; refreshes alone never reorder panels.
            panels.append(panel)
        }
        if !changed {
            if let validation { _ = try await validation.value }
            return
        }
        let preflight = DimmingOrderPreflight.current(for: target.windowID)
        guard preflight.allowsOrdering else {
            dimmingLog.notice("Skipped ordering below \(target.windowID): owner=\(preflight.targetOwner.map { String($0) } ?? "none", privacy: .public) onScreen=\(preflight.targetOnScreen) frontmost=\(preflight.frontmostPID.map { String($0) } ?? "none", privacy: .public)")
            hide()
            throw DimmingTargetUnavailable()
        }
        for panel in panels { panel.order(.below, relativeTo: Int(target.windowID)) }
        revision += 1
        let currentRevision = revision
        validation?.cancel()
        lastTarget = target
        lastIntensity = intensity
        let overlayIDs = windows.values.map { CGWindowID($0.windowNumber) }
        let task = Task { @MainActor in
            try await DimmingOrderValidation.validate(targetID: target.windowID, overlayIDs: overlayIDs, read: {
                let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
                return list.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }
            })
        }
        validation = task
        do {
            let result = try await task.value
            guard currentRevision == revision else { return }
            validation = nil
            if result != DimmingOrderResult() {
                dimmingLog.notice("Partial ordering below \(target.windowID): missing=\(result.missing, privacy: .public) misordered=\(result.misordered, privacy: .public)")
            }
            // Only the panels in front of the active window are removed.
            for panel in panels where result.misordered.contains(CGWindowID(panel.windowNumber)) { panel.orderOut(nil) }
        } catch {
            // A result for an old target must never hide a newer target's layer.
            if currentRevision == revision {
                if !(error is CancellationError) {
                    dimmingLog.error("Ordering below \(target.windowID) failed: \(error.localizedDescription, privacy: .public)")
                }
                hide()
            }
            throw error
        }
    }

    func hide() {
        revision += 1
        validation?.cancel()
        validation = nil
        for panel in windows.values { panel.orderOut(nil) }
        lastTarget = nil
        lastIntensity = nil
    }

    func prepareForFocusChange() {
        // Cancel validation of the old anchor without ordering the layer out.
        revision += 1
        validation?.cancel()
        validation = nil
        lastTarget = nil
        lastIntensity = nil
    }

    func shutdown() {
        hide()
        for panel in windows.values { panel.close() }
        windows.removeAll()
        lastTarget = nil
        lastIntensity = nil
    }
}

@MainActor private final class DimmingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
