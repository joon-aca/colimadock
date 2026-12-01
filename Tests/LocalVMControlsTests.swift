import AppKit
import XCTest
@testable import ColimaDock

final class LocalVMControlsTests: XCTestCase {
    private actor ColimaFixture {
        let profile: String
        let containerRuntime: String
        private var status = "Running"
        private(set) var actions: [[String]] = []
        private(set) var dockerQueries = 0

        init(profile: String, containerRuntime: String) {
            self.profile = profile
            self.containerRuntime = containerRuntime
        }

        func run(_ command: [String]) -> CommandResult {
            let arguments = Array(command.dropFirst())
            switch arguments.first {
            case "ls":
                return .init(output: """
                {"name":"default","status":"Stopped"}
                {"name":"\(profile)","status":"\(status)","runtime":"\(containerRuntime)"}
                """, exitCode: 0)
            case "stop", "start":
                actions.append(arguments)
                status = arguments.first == "start" ? "Running" : "Stopped"
                return .init(output: "", exitCode: 0)
            case "--host":
                dockerQueries += 1
                return .init(output: "", exitCode: 0)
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
    }

    @MainActor
    private func waitFor(_ predicate: () -> Bool) async throws {
        for _ in 0..<100 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for local VM controls")
        throw CancellationError()
    }
}
