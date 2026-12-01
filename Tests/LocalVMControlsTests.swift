import AppKit
import XCTest
@testable import ColimaDock

final class LocalVMControlsTests: XCTestCase {
    private actor ColimaFixture {
        let profile: String
        let containerRuntime: String
        private var status: String
        private var lsExitCode: Int32 = 0
        private var actionExitCode: Int32 = 0
        private var actionOutput = ""
        private var lsDelay: Duration?
        private var actionDelay: Duration?
        private var actionTakesEffect = true
        private var containersOutput = ""
        private var dockerExitCode: Int32 = 0
        private(set) var actions: [[String]] = []
        private(set) var dockerQueries = 0
        private(set) var lsQueries = 0

        init(profile: String, containerRuntime: String, status: String = "Running") {
            self.profile = profile
            self.containerRuntime = containerRuntime
            self.status = status
        }

        func setStatus(_ newStatus: String) { status = newStatus }
        func setLSExitCode(_ code: Int32) { lsExitCode = code }
        func setLSDelay(_ delay: Duration?) { lsDelay = delay }
        func setActionResult(exitCode: Int32, output: String) {
            actionExitCode = exitCode
            actionOutput = output
        }
        func setContainersOutput(_ output: String, exitCode: Int32 = 0) {
            containersOutput = output
            dockerExitCode = exitCode
        }
        func setActionDelay(_ delay: Duration) { actionDelay = delay }
        /// A slow action that exits 0 but leaves the VM where it was, as a wedged Colima can.
        func setActionStalls(for delay: Duration) {
            actionDelay = delay
            actionTakesEffect = false
        }

        func run(_ command: [String]) async -> CommandResult {
            let arguments = Array(command.dropFirst())
            switch arguments.first {
            case "ls":
                lsQueries += 1
                let status = status
                let lsExitCode = lsExitCode
                if let lsDelay { try? await Task.sleep(for: lsDelay) }
                guard lsExitCode == 0 else {
                    return .init(output: "colima unavailable", exitCode: lsExitCode)
                }
                let profileLine = #"{"name":"\#(profile)","status":"\#(status)","runtime":"\#(containerRuntime)"}"#
                let lines = profile == "default" ? [profileLine] : [#"{"name":"default","status":"Stopped"}"#, profileLine]
                return .init(output: lines.joined(separator: "\n"), exitCode: 0)
            case "stop", "start":
                actions.append(arguments)
                if let actionDelay { try? await Task.sleep(for: actionDelay) }
                if actionExitCode == 0 && actionTakesEffect {
                    status = arguments.first == "start" ? "Running" : "Stopped"
                }
                return .init(output: actionOutput, exitCode: actionExitCode)
            case "--host":
                dockerQueries += 1
                if arguments.dropFirst(2).first != "ps", let actionDelay {
                    try? await Task.sleep(for: actionDelay)
                }
                return .init(output: containersOutput, exitCode: dockerExitCode)
            default:
                return .init(output: "Unexpected command", exitCode: 1)
            }
        }
    }

    @MainActor
    func testNamedLocalControlsTargetTheirOwnProfileWithNoContainers() async throws {
        let fixture = ColimaFixture(profile: "komodo-dev", containerRuntime: "docker")
        let runtime = ColimaRuntime(profile: "komodo-dev", runner: { command, _, _ in await fixture.run(command) })
        defer { runtime.stopRefreshing() }
        let delegate = AppDelegate()
        try await waitFor { runtime.canStopVM }

        let runningMenu = delegate.localVMMenuItem(for: runtime)
        XCTAssertEqual(runningMenu.title, "VM Controls (komodo-dev)")
        let stop = try XCTUnwrap(runningMenu.submenu?.item(withTitle: "Stop komodo-dev VM"))
        XCTAssertTrue(stop.isEnabled)
        XCTAssertTrue(stop.representedObject as? ColimaRuntime === runtime)
        XCTAssertTrue(runtime.containers.isEmpty)

        runtime.stopVM()
        try await waitFor { runtime.canStartVM }
        let start = try XCTUnwrap(delegate.localVMMenuItem(for: runtime).submenu?.item(withTitle: "Start komodo-dev VM"))
        XCTAssertTrue(start.isEnabled)
        XCTAssertTrue(start.representedObject as? ColimaRuntime === runtime)

        runtime.startVM()
        try await waitFor { runtime.canStopVM }
        let actions = await fixture.actions
        XCTAssertEqual(actions, [
            ["stop", "--profile", "komodo-dev"],
            ["start", "--profile", "komodo-dev", "--activate=false", "--save-config=false"],
        ])
    }

    @MainActor
    func testNonDockerProfileHasControlsWithoutQueryingDocker() async throws {
        let fixture = ColimaFixture(profile: "kube-test", containerRuntime: "containerd")
        let runtime = ColimaRuntime(profile: "kube-test", runner: { command, _, _ in await fixture.run(command) })
        defer { runtime.stopRefreshing() }
        try await waitFor { runtime.canStopVM }

        let menu = AppDelegate().localVMMenuItem(for: runtime)
        XCTAssertEqual(menu.title, "VM Controls (kube-test)")
        XCTAssertNotNil(menu.submenu?.item(withTitle: "Stop kube-test VM"))
        XCTAssertEqual(runtime.vm.runtime, "containerd")
        let dockerQueries = await fixture.dockerQueries
        XCTAssertEqual(dockerQueries, 0)

        let section = NSMenu()
        AppDelegate().addLocalProfile(runtime, to: section)
        XCTAssertNotNil(section.item(withTitle: "Running · containerd"))
    }

    @MainActor
    func testDockerWithKubernetesShowsContainerInventory() async throws {
        let fixture = ColimaFixture(profile: "kube-docker", containerRuntime: "docker+k3s")
        await fixture.setContainersOutput(#"{"ID":"abc123456789","Names":"web","State":"running","Status":"Up"}"#)
        let runtime = ColimaRuntime(profile: "kube-docker", runner: { command, _, _ in await fixture.run(command) })
        defer { runtime.stopRefreshing() }
        try await waitFor { !runtime.isLoading }

        let section = NSMenu()
        AppDelegate().addLocalProfile(runtime, to: section)
        XCTAssertNotNil(section.item(withTitle: "● web"))
    }

    @MainActor
    func testContainerActionExplainsWhyVMStopIsUnavailable() async throws {
        let fixture = ColimaFixture(profile: "profile", containerRuntime: "docker")
        await fixture.setContainersOutput(#"{"ID":"abc123456789","Names":"web","State":"running","Status":"Up"}"#)
        await fixture.setActionDelay(.milliseconds(50))
        let runtime = ColimaRuntime(profile: "profile", runner: { command, _, _ in await fixture.run(command) })
        defer { runtime.stopRefreshing() }
        try await waitFor { runtime.canStopVM }

        runtime.stopContainer(id: "abc123456789")
        let controls = try XCTUnwrap(AppDelegate().localVMMenuItem(for: runtime).submenu)
        XCTAssertNil(controls.item(withTitle: "Stop profile VM"))
        XCTAssertNotNil(controls.item(withTitle: "Waiting for container action…"))
        try await waitFor { runtime.canStopVM }
    }

    @MainActor
    func testVMTransitionTakesPriorityOverPreviousInventoryError() async throws {
        let fixture = ColimaFixture(profile: "profile", containerRuntime: "docker")
        await fixture.setContainersOutput("Docker unavailable", exitCode: 1)
        let runtime = ColimaRuntime(profile: "profile", runner: { command, _, _ in await fixture.run(command) })
        defer { runtime.stopRefreshing() }
        try await waitFor { runtime.lastError == "Docker unavailable" }

        runtime.stopVM()
        let section = NSMenu()
        AppDelegate().addLocalProfile(runtime, to: section)
        XCTAssertNotNil(section.item(withTitle: "Stopping..."))
        XCTAssertNil(section.item(withTitle: "Docker unavailable"))
        try await waitFor { runtime.canStartVM }
    }

    @MainActor
    func testBrokenNamedProfileAllowsStopRecoveryWhileColimaUnavailableDoesNot() async throws {
        let fixture = ColimaFixture(profile: "komodo-dev", containerRuntime: "docker", status: "Broken")
        let runtime = ColimaRuntime(profile: "komodo-dev", runner: { command, _, _ in await fixture.run(command) })
        defer { runtime.stopRefreshing() }
        try await waitFor { !runtime.isLoading }

        XCTAssertEqual(runtime.vm.status, .unknown("Broken"))
        XCTAssertFalse(runtime.canStartVM)
        XCTAssertTrue(runtime.canStopVM)
        let brokenMenu = AppDelegate().localVMMenuItem(for: runtime)
        XCTAssertNotNil(brokenMenu.submenu?.item(withTitle: "Stop komodo-dev VM"))

        await fixture.setLSExitCode(1)
        runtime.refresh()
        try await waitFor { runtime.lastError != nil }
        XCTAssertFalse(runtime.canStopVM, "unavailable Colima CLI must not offer Stop")
        XCTAssertFalse(runtime.canStartVM)
    }

    @MainActor
    func testBrokenDefaultProfileOffersBothStopAndStart() async throws {
        let fixture = ColimaFixture(profile: "default", containerRuntime: "docker", status: "Broken")
        let runtime = ColimaRuntime(profile: "default", runner: { command, _, _ in await fixture.run(command) })
        defer { runtime.stopRefreshing() }
        try await waitFor { !runtime.isLoading }

        XCTAssertEqual(runtime.vm.status, .unknown("Broken"))
        XCTAssertTrue(runtime.canStopVM)
        XCTAssertTrue(runtime.canStartVM)
        let controls = try XCTUnwrap(AppDelegate().localVMMenuItem(for: runtime).submenu)
        XCTAssertNotNil(controls.item(withTitle: "Stop default VM"), "Stop recovers a Broken VM")
        XCTAssertNotNil(controls.item(withTitle: "Start default VM"), "Start still retries a Broken default VM in place")
        XCTAssertNil(controls.item(withTitle: "Broken"), "the status-only fallback is for VMs with no actions")
    }

    @MainActor
    func testRefreshDuringVMActionKeepsUnconfirmedStopWarning() async throws {
        let fixture = ColimaFixture(profile: "komodo-dev", containerRuntime: "docker", status: "Running")
        let runtime = ColimaRuntime(profile: "komodo-dev", runner: { command, _, _ in await fixture.run(command) })
        defer { runtime.stopRefreshing() }
        try await waitFor { runtime.canStopVM }

        await fixture.setActionStalls(for: .milliseconds(80))
        runtime.stopVM()
        XCTAssertEqual(runtime.vm.status, .stopping)
        runtime.refresh(clearOperationError: true)

        try await waitFor { runtime.operationError != nil }
        XCTAssertEqual(runtime.operationError, "Stop komodo-dev not confirmed: VM is running")
        XCTAssertEqual(runtime.vm.status, .running)
    }

    @MainActor
    func testFailedVMActionKeepsOperationErrorAcrossPollsAndPreservesInventory() async throws {
        let fixture = ColimaFixture(profile: "komodo-dev", containerRuntime: "docker", status: "Running")
        await fixture.setContainersOutput(#"{"ID":"abc123456789","Names":"web","State":"running","Status":"Up"}"#)
        await fixture.setActionResult(exitCode: 1, output: "failed to stop VM")
        let runtime = ColimaRuntime(profile: "komodo-dev", runner: { command, _, _ in await fixture.run(command) })
        defer { runtime.stopRefreshing() }
        try await waitFor { runtime.canStopVM && runtime.containers.count == 1 }

        runtime.stopVM()
        try await waitFor { runtime.operationError == "failed to stop VM" && runtime.canStopVM }
        XCTAssertNil(runtime.lastError)
        XCTAssertEqual(runtime.containers.map(\.name), ["web"])

        let beforePolls = await fixture.lsQueries
        runtime.refresh()
        try await waitFor { await fixture.lsQueries > beforePolls }
        // Give refreshSnapshot time to finish applying.
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(runtime.operationError, "failed to stop VM", "polling must not wipe an unresolved action error")

        let section = NSMenu()
        AppDelegate().addLocalProfile(runtime, to: section)
        XCTAssertNotNil(section.item(withTitle: "● web"), "inventory remains visible alongside the operation error")
        XCTAssertNotNil(section.item(withTitle: "⚠︎ failed to stop VM"))
        let controls = try XCTUnwrap(section.item(withTitle: "VM Controls (komodo-dev)")?.submenu)
        XCTAssertNil(controls.item(withTitle: "⚠︎ failed to stop VM"), "operation error is shown inline, not duplicated in submenu")

        // Manual refresh clears a sticky operation error even if the VM is still running.
        runtime.refresh(clearOperationError: true)
        XCTAssertNil(runtime.operationError)

        // Reaching the target state also clears a sticky stop error automatically.
        runtime.stopVM()
        try await waitFor { runtime.operationError == "failed to stop VM" && runtime.canStopVM }
        await fixture.setStatus("Stopped")
        runtime.refresh()
        try await waitFor { runtime.vm.status == .stopped }
        XCTAssertNil(runtime.operationError)
    }

    @MainActor
    func testInFlightRefreshDoesNotClobberVMActionTransition() async throws {
        let fixture = ColimaFixture(profile: "komodo-dev", containerRuntime: "docker", status: "Running")
        let runtime = ColimaRuntime(profile: "komodo-dev", runner: { command, _, _ in await fixture.run(command) })
        defer { runtime.stopRefreshing() }
        try await waitFor { runtime.canStopVM }

        // Capture a Running snapshot before Stop, then complete the poll while Stop is still in flight.
        await fixture.setLSDelay(.milliseconds(40))
        await fixture.setActionDelay(.milliseconds(160))
        let beforePolls = await fixture.lsQueries
        runtime.refresh()
        try await waitFor { await fixture.lsQueries > beforePolls }
        runtime.stopVM()
        XCTAssertEqual(runtime.vm.status, .stopping)

        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(runtime.vm.status, .stopping)
        try await waitFor { runtime.canStartVM }
        XCTAssertEqual(runtime.vm.status, .stopped)
    }

    @MainActor
    func testLocalMenuShowsRunningVMWithNoContainers() async throws {
        let fixture = ColimaFixture(profile: "komodo-dev", containerRuntime: "docker", status: "Running")
        let runtime = ColimaRuntime(profile: "komodo-dev", runner: { command, _, _ in await fixture.run(command) })
        defer { runtime.stopRefreshing() }
        try await waitFor { runtime.canStopVM }

        let section = NSMenu()
        AppDelegate().addLocalProfile(runtime, to: section)
        XCTAssertNotNil(section.item(withTitle: "komodo-dev VM"))
        XCTAssertNotNil(section.item(withTitle: "Running · No containers found"))
    }

    @MainActor
    private func waitFor(_ predicate: () async -> Bool) async throws {
        for _ in 0..<100 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for local VM controls")
        throw CancellationError()
    }
}
