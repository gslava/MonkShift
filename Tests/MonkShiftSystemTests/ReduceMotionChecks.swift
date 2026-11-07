import Foundation
import MonkShiftCore

private final class MotionUIFixture: MotionSettingsUIClient, @unchecked Sendable {
    struct State {
        var trusted = true
        var opens = 0
        var presses: [Int] = []
        var children = [0: [1]]
        var nodes = [1: MotionControlInfo(role: "AXCheckBox", identifier: "display.reduceMotion", value: false)]
        var labels: Set<String> = ["Reduce motion"]
        var appliesPress = true
        var updatesNative = true
        var native = false
        var applications = false
    }
    private let lock = NSLock()
    private var state = State()
    func update(_ body: (inout State) -> Void) { lock.withLock { body(&state) } }
    func inspect<T>(_ body: (State) -> T) -> T { lock.withLock { body(state) } }
    var labels: Set<String> { inspect { $0.labels } }
    func isTrusted() -> Bool { inspect { $0.trusted } }
    func openPane() async throws { update { $0.opens += 1 } }
    func roots() async -> [Int] { [0] }
    func children(of element: Int) -> [Int] { inspect { $0.children[element] ?? [] } }
    func info(_ element: Int) -> MotionControlInfo { inspect { $0.nodes[element] ?? MotionControlInfo(role: "AXGroup") } }
    func press(_ element: Int) throws {
        update {
            $0.presses.append(element)
            if $0.appliesPress, let current = $0.nodes[element]?.value {
                $0.nodes[element]?.value = !current
                if $0.updatesNative { $0.native = !current; $0.applications = !current }
            }
        }
    }
    func controller(wait: @escaping @Sendable () async throws -> Void = {}) -> ReduceMotionUIController<MotionUIFixture> {
        ReduceMotionUIController(client: self, attempts: 3, wait: wait)
    }
    func api() -> ReduceMotionAPI {
        ReduceMotionAPI(read: { self.inspect { $0.native } }, readApplications: { self.inspect { $0.applications } },
            controller: controller(), wait: {})
    }
}

@MainActor private final class MotionBackend: SettingsBackend {
    let api: ReduceMotionAPI
    init(_ api: ReduceMotionAPI) { self.api = api }
    func read(_ feature: Feature) async throws -> FeatureState { FeatureState(enabled: api.read()) }
    func snapshot(_ feature: Feature) async throws -> Data { try JSONEncoder().encode(api.read()) }
    func apply(_ feature: Feature, intensity: Double) async throws { try await api.set(enabled: true) }
    func disable(_ feature: Feature) async throws { try await api.set(enabled: false) }
    func restore(_ feature: Feature, from data: Data) async throws { try await api.restore(from: data) }
    func finishChanges() async throws {}
}

enum ReduceMotionChecks {
    static func testSetAndRestore() async throws {
        for original in [false, true] {
            let fixture = MotionUIFixture()
            fixture.update { $0.native = original; $0.applications = original; $0.nodes[1]?.value = original }
            let api = fixture.api()
            let saved = try JSONEncoder().encode(api.read())
            try await api.set(enabled: true)
            try require(api.read(), "Reduce Motion was not enabled through its UI switch")
            try await api.set(enabled: true)
            try await api.set(enabled: false)
            try require(!api.read(), "Reduce Motion was not disabled through its UI switch")
            try await api.restore(from: saved)
            try require(api.read() == original, "Reduce Motion did not restore its baseline")
            try require(fixture.inspect { $0.presses.count } == 2, "An already-correct switch was pressed again")
        }
    }

    static func testRejectedWritesAreReported() async throws {
        let fixture = MotionUIFixture()
        fixture.update { $0.appliesPress = false }
        do {
            try await fixture.api().set(enabled: true)
        } catch {
            try require(error.localizedDescription.contains("did not confirm"), "Rejected UI change lost its explanation")
            try require(fixture.inspect { $0.presses == [1] && !$0.native }, "An unconfirmed press was repeated or reported as applied")
            return
        }
        throw CheckFailure(description: "Rejected Reduce Motion UI change was reported as success")
    }

    static func testDeniedAccessDoesNotOpenSettings() async throws {
        let fixture = MotionUIFixture()
        fixture.update { $0.trusted = false }
        do {
            try await fixture.api().set(enabled: true)
        } catch {
            try require(error.localizedDescription.contains("Accessibility") && !error.localizedDescription.contains("Full Disk"),
                "Missing existing access produced incorrect permission guidance")
            try require(fixture.inspect { $0.opens == 0 && $0.presses.isEmpty && !$0.native }, "Denied access opened Settings or changed a switch")
            return
        }
        throw CheckFailure(description: "Denied Accessibility access was ignored")
    }

    static func testIdentifierAndLocalizedMatching() async throws {
        for identifier in ["AX_REDUCE_MOTION", "display.reduceMotion", "reduceMotion", nil] as [String?] {
            let fixture = MotionUIFixture()
            fixture.update {
                $0.labels = ["Зменшення руху"]
                $0.children[0] = [0, 1, 1, 2, 3]
                $0.nodes[1] = MotionControlInfo(role: "AXCheckBox", identifier: identifier, labels: [" Зменшення руху "], value: false)
                $0.nodes[2] = MotionControlInfo(role: "AXCheckBox", labels: ["Зменшення руху для іншої функції"], value: false)
                $0.nodes[3] = MotionControlInfo(role: "AXStaticText", labels: ["Зменшення руху"])
            }
            try await fixture.api().set(enabled: true)
            try require(fixture.inspect { $0.presses == [1] }, "Matching used a partial label, text node or duplicate/cyclic tree entry")
        }
    }

    static func testAmbiguousAndUnknownControlsAreRejected() async throws {
        for variant in 0...3 {
            let fixture = MotionUIFixture()
            fixture.update {
                switch variant {
                case 0:
                    $0.children[0] = [1, 2]
                    $0.nodes[2] = $0.nodes[1]
                case 1: $0.nodes[1]?.value = nil
                case 2: $0.nodes[1]?.enabled = false
                default: $0.nodes = [:]
                }
            }
            do {
                try await fixture.api().set(enabled: true)
            } catch {
                try require(fixture.inspect { $0.presses.isEmpty && !$0.native }, "An ambiguous, disabled, missing or unknown switch was pressed")
                continue
            }
            throw CheckFailure(description: "An unsafe Reduce Motion control was accepted")
        }
    }

    static func testDelayedUIAndRevokedAccess() async throws {
        let delayed = MotionUIFixture()
        delayed.update { $0.nodes = [:] }
        let controller = delayed.controller {
            delayed.update {
                if $0.presses.isEmpty {
                    $0.nodes[1] = MotionControlInfo(role: "AXCheckBox", identifier: "display.reduceMotion", value: false)
                    $0.appliesPress = false
                } else { $0.nodes[1]?.value = true }
            }
        }
        try await controller.set(enabled: true)
        try require(delayed.inspect { $0.presses == [1] }, "Delayed UI loading/confirmation caused more than one press")

        let revoked = MotionUIFixture()
        revoked.update { $0.nodes = [:] }
        do {
            try await revoked.controller { revoked.update { $0.trusted = false } }.set(enabled: true)
        } catch {
            try require(revoked.inspect { $0.opens == 1 && $0.presses.isEmpty }, "Revoked access did not prevent the mutation")
            return
        }
        throw CheckFailure(description: "Access revocation while opening Settings was ignored")
    }

    static func testNativeReadBackMustAgree() async throws {
        let fixture = MotionUIFixture()
        fixture.update { $0.updatesNative = false }
        do {
            try await fixture.api().set(enabled: true)
        } catch {
            try require(error.localizedDescription.contains("did not match"), "Native/UI mismatch was not explained")
            try require(fixture.inspect { $0.presses == [1] && !$0.native }, "Native read-back mismatch was hidden")
            return
        }
        throw CheckFailure(description: "A UI change with a stale native state was reported as success")
    }

    static func testLegacySnapshotsAndInvalidData() async throws {
        let fixture = MotionUIFixture()
        let api = fixture.api()
        for original in [false, true] {
            try await api.restore(from: JSONEncoder().encode(original))
            try require(api.read() == original, "Boolean snapshot did not restore through System Settings")
            try await api.restore(from: JSONEncoder().encode(ReduceMotionAPI.State(system: !original, applications: !original)))
            try require(api.read() == !original, "Matching two-state snapshot did not restore through System Settings")
        }
        for data in [Data("invalid".utf8), try JSONEncoder().encode(ReduceMotionAPI.State(system: true, applications: false))] {
            let opens = fixture.inspect { $0.opens }
            do {
                try await api.restore(from: data)
            } catch {
                try require(fixture.inspect { $0.opens } == opens, "Invalid or unrepresentable snapshot opened Settings")
                continue
            }
            throw CheckFailure(description: "Invalid or independently mismatched legacy states were silently accepted")
        }
    }

    static func testCancellationStopsBeforePress() async throws {
        let fixture = MotionUIFixture()
        fixture.update { $0.nodes = [:] }
        do {
            try await fixture.controller { throw CancellationError() }.set(enabled: true)
        } catch is CancellationError {
            try require(fixture.inspect { $0.presses.isEmpty }, "Cancelled search pressed a switch")
            return
        }
        throw CheckFailure(description: "Cancellation was not preserved")
    }

    @MainActor static func testFailedUIRestoreSurvivesRestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MonkShiftMotion-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileRestoreStore(url: directory.appendingPathComponent("restore.json"))
        let fixture = MotionUIFixture()
        let backend = MotionBackend(fixture.api())
        let engine = try SettingsEngine(backend: backend, store: store)
        try await engine.set(.reduceMotion, enabled: true, intensity: 0.5)
        fixture.update { $0.appliesPress = false }
        let issues = try await engine.restoreIndividual()
        try require(issues.count == 1 && engine.hasIndividualChanges, "Failed UI restore lost its journal")
        fixture.update { $0.appliesPress = true }
        let restarted = try SettingsEngine(backend: MotionBackend(fixture.api()), store: store)
        let retry = try await restarted.restoreIndividual()
        try require(retry.isEmpty && !restarted.hasIndividualChanges && !backend.api.read(), "Retry after restart did not restore the saved motion state")
    }
}
