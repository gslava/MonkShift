import Foundation
import Darwin
import MonkShiftCore

/// Reads native state; all changes go through the actual System Settings switch.
final class ReduceMotionAPI {
    /// Read compatibility for journals created by the previous two-state backend.
    struct State: Codable, Equatable {
        let system: Bool
        let applications: Bool
    }

    private let handle: UnsafeMutableRawPointer?
    private let readEnabled: () -> Bool
    private let readApplications: () -> Bool
    private let controller: any ReduceMotionControlling
    private let wait: () async throws -> Void

    init() throws {
        guard let handle = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY) else {
            throw MonkError("The system Reduce Motion API is unavailable.")
        }
        guard let getter = dlsym(handle, "_AXInterfaceGetReduceMotionEnabled"),
              let appGetter = dlsym(handle, "_AXSReduceMotionEnabled") else {
            dlclose(handle)
            throw MonkError("This macOS version does not expose the Reduce Motion state.")
        }
        let read = unsafeBitCast(getter, to: (@convention(c) () -> Bool).self)
        let readApps = unsafeBitCast(appGetter, to: (@convention(c) () -> Bool).self)
        self.handle = handle
        readEnabled = {
            // Read-only synchronization: MonkShift never writes this protected domain.
            CFPreferencesAppSynchronize("com.apple.universalaccess" as CFString)
            return read()
        }
        readApplications = { readApps() }
        controller = ReduceMotionUIController(client: SystemMotionSettingsUIClient())
        wait = { try await Task.sleep(for: .milliseconds(100)) }
    }

    init(read: @escaping () -> Bool, readApplications: (() -> Bool)? = nil,
        controller: any ReduceMotionControlling,
        wait: @escaping () async throws -> Void = { try await Task.sleep(for: .milliseconds(100)) }) {
        handle = nil
        readEnabled = read
        self.readApplications = readApplications ?? read
        self.controller = controller
        self.wait = wait
    }

    deinit { if let handle { dlclose(handle) } }

    func read() -> Bool { readEnabled() }

    func set(enabled: Bool) async throws {
        // Always compare the actual UI value, even if a native getter is stale.
        try await controller.set(enabled: enabled)
        for attempt in 0...20 {
            try Task.checkCancellation()
            if read() == enabled { return }
            if attempt < 20 { try await wait() }
        }
        throw MonkError("The system Reduce Motion state did not match its switch in System Settings. The previous state is saved for restoration.")
    }

    func restore(from data: Data) async throws {
        if let saved = try? JSONDecoder().decode(State.self, from: data) {
            // One UI switch cannot recreate independently mismatched legacy values.
            if read() == saved.system && readApplications() == saved.applications { return }
            guard saved.system == saved.applications else {
                throw MonkError("The saved system and application motion states differ and cannot be restored separately through System Settings. The restore record has been retained.")
            }
            try await set(enabled: saved.system)
        } else {
            try await set(enabled: JSONDecoder().decode(Bool.self, from: data))
        }
    }
}
