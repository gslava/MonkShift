import AppKit
import ApplicationServices
import MonkShiftCore

protocol ReduceMotionControlling: Sendable {
    func set(enabled: Bool) async throws
}

struct MotionControlInfo {
    var role: String
    var identifier: String? = nil
    var labels: [String] = []
    var enabled = true
    var value: Bool? = nil
}

protocol MotionSettingsUIClient: Sendable {
    associatedtype Element: Hashable & Sendable
    var labels: Set<String> { get }
    func isTrusted() -> Bool
    func openPane() async throws
    func roots() async -> [Element]
    func children(of element: Element) -> [Element]
    func info(_ element: Element) -> MotionControlInfo
    func press(_ element: Element) throws
}

/// AX IPC runs on this actor, not the main actor. Retries exist only during a change.
actor ReduceMotionUIController<Client: MotionSettingsUIClient>: ReduceMotionControlling {
    private let client: Client
    private let attempts: Int
    private let wait: @Sendable () async throws -> Void
    private var changing = false
    private static var identifiers: Set<String> { ["AX_REDUCE_MOTION", "display.reduceMotion", "reduceMotion"] }

    init(client: Client, attempts: Int = 60,
        wait: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .milliseconds(100)) }) {
        self.client = client
        self.attempts = attempts
        self.wait = wait
    }

    func set(enabled: Bool) async throws {
        guard !changing else { throw MonkError("A Reduce Motion change is already in progress.") }
        changing = true
        defer { changing = false }
        try requireAccess()
        try Task.checkCancellation()
        try await client.openPane()
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        var pressed = false
        for attempt in 0..<attempts {
            try Task.checkCancellation()
            try requireAccess()
            guard ContinuousClock.now < deadline else { break }
            if let control = try await findControl(deadline: deadline) {
                let info = client.info(control)
                guard info.enabled, let current = info.value else {
                    throw MonkError("The Reduce Motion switch is disabled or its state is unknown. Its saved state has been retained.")
                }
                if current == enabled { return }
                if !pressed {
                    // Recheck consent immediately before the only UI mutation.
                    try requireAccess()
                    try Task.checkCancellation()
                    try client.press(control)
                    pressed = true
                }
            }
            if attempt + 1 < attempts { try await wait() }
        }
        throw MonkError(pressed
            ? "System Settings did not confirm Reduce Motion. Its previous state is saved for restoration."
            : "Could not find the Reduce Motion switch in System Settings. Change it under Accessibility → Display (Motion on newer macOS), then Refresh. Its saved state has been retained.")
    }

    private func requireAccess() throws {
        guard client.isTrusted() else {
            throw MonkError("Reduce Motion uses MonkShift’s existing Accessibility access to operate System Settings. No setting was changed because that access is unavailable.")
        }
    }

    private func findControl(deadline: ContinuousClock.Instant) async throws -> Client.Element? {
        var queue = await client.roots()
        var visited = Set<Client.Element>()
        var identified: [Client.Element] = []
        var labelled: [Client.Element] = []
        let labels = Set(client.labels.map(Self.normalize))
        var index = 0
        while index < queue.count {
            try Task.checkCancellation()
            guard visited.count < 1_000, ContinuousClock.now < deadline else {
                throw MonkError("System Settings did not expose its controls within the inspection limit. Reduce Motion was not confirmed.")
            }
            let element = queue[index]
            index += 1
            guard visited.insert(element).inserted else { continue }
            let info = client.info(element)
            if ["AXCheckBox", "AXSwitch"].contains(info.role) {
                if let identifier = info.identifier, Self.identifiers.contains(identifier) {
                    identified.append(element)
                } else if info.labels.contains(where: { labels.contains(Self.normalize($0)) }) {
                    labelled.append(element)
                }
            }
            let children = client.children(of: element)
            guard queue.count + children.count <= 4_000 else {
                throw MonkError("System Settings exposed too many controls. Reduce Motion was not changed.")
            }
            queue.append(contentsOf: children)
        }
        let matches = identified.isEmpty ? labelled : identified
        guard matches.count <= 1 else {
            throw MonkError("System Settings exposed more than one Reduce Motion switch. No switch was pressed.")
        }
        return matches.first
    }

    private static func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

struct MotionAXElement: Hashable, @unchecked Sendable {
    let value: AXUIElement
    static func == (lhs: Self, rhs: Self) -> Bool { CFEqual(lhs.value, rhs.value) }
    func hash(into hasher: inout Hasher) { hasher.combine(CFHash(value)) }
}

struct SystemMotionSettingsUIClient: MotionSettingsUIClient {
    let labels = Self.localizedLabels()

    func isTrusted() -> Bool { AXIsProcessTrusted() }

    func openPane() async throws {
        try await MainActor.run {
            let pane = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 ? "Motion" : "Display"
            let url = URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?\(pane)")!
            guard NSWorkspace.shared.open(url) else { throw MonkError("Could not open Reduce Motion in System Settings.") }
        }
    }

    func roots() async -> [MotionAXElement] {
        let pids = await MainActor.run {
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences")
                .map(\.processIdentifier)
        }
        return pids.map { MotionAXElement(value: AXUIElementCreateApplication($0)) }
    }

    func children(of element: MotionAXElement) -> [MotionAXElement] {
        let attributes = string(kAXRoleAttribute, of: element.value) == "AXApplication"
            ? [kAXWindowsAttribute] : [kAXChildrenAttribute, kAXContentsAttribute]
        return attributes.flatMap { attribute in
            (value(attribute, of: element.value) as? [AXUIElement] ?? []).map { MotionAXElement(value: $0) }
        }
    }

    func info(_ element: MotionAXElement) -> MotionControlInfo {
        let raw = element.value
        let role = string(kAXRoleAttribute, of: raw) ?? ""
        guard ["AXCheckBox", "AXSwitch"].contains(role) else { return MotionControlInfo(role: role) }
        var labels = [string(kAXTitleAttribute, of: raw), string(kAXDescriptionAttribute, of: raw)].compactMap { $0 }
        if let title = value(kAXTitleUIElementAttribute, of: raw), CFGetTypeID(title) == AXUIElementGetTypeID() {
            let label = title as! AXUIElement
            labels += [string(kAXTitleAttribute, of: label), string(kAXValueAttribute, of: label)].compactMap { $0 }
        }
        let number = value(kAXValueAttribute, of: raw) as? NSNumber
        return MotionControlInfo(role: role,
            identifier: string(kAXIdentifierAttribute, of: raw), labels: labels,
            enabled: (value(kAXEnabledAttribute, of: raw) as? NSNumber)?.boolValue == true,
            value: number.flatMap { $0 == 0 || $0 == 1 ? $0.boolValue : nil })
    }

    func press(_ element: MotionAXElement) throws {
        AXUIElementSetMessagingTimeout(element.value, 0.15)
        let result = AXUIElementPerformAction(element.value, kAXPressAction as CFString)
        guard result == .success else {
            throw MonkError("System Settings could not press Reduce Motion (Accessibility error \(result.rawValue)). Its previous state is saved for restoration.")
        }
    }

    private func value(_ attribute: String, of element: AXUIElement) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(element, 0.15)
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
        return result
    }

    private func string(_ attribute: String, of element: AXUIElement) -> String? {
        value(attribute, of: element) as? String
    }

    /// Use Apple's installed translations rather than assuming an English UI.
    static func localizedLabels() -> Set<String> {
        let resources = URL(fileURLWithPath: "/System/Library/ExtensionKit/Extensions/AccessibilitySettingsExtension.appex/Contents/Resources")
        var labels: Set<String> = ["Reduce motion"]
        if let data = try? Data(contentsOf: resources.appendingPathComponent("Localizable.loctable")),
           let table = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            for case let strings as [String: Any] in table.values {
                if let label = strings["display.reduceMotion"] as? String { labels.insert(label) }
            }
        }
        return labels
    }
}
