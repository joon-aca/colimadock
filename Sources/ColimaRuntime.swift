import Foundation
import os

enum RuntimeStatus: Equatable {
    case running
    case stopped
    case starting
    case stopping
    case missing
    case unknown(String)

    var displayName: String {
        switch self {
        case .running: return "Running"
        case .stopped: return "Stopped"
        case .starting: return "Starting..."
        case .stopping: return "Stopping..."
        case .missing: return "Missing"
        case .unknown(let value): return value.isEmpty ? "Unknown" : value
        }
    }

    var isRunning: Bool {
        self == .running
    }

    var canAttemptStart: Bool {
        switch self {
        case .running, .starting, .stopping:
            return false
        case .stopped, .missing, .unknown:
            return true
        }
    }

    var isTransitioning: Bool {
        self == .starting || self == .stopping
    }
}

struct ColimaVM: Equatable {
    let profile: String
    var status: RuntimeStatus
    let runtime: String?
    let arch: String
    let cpus: Int
    let memory: UInt64
    let disk: UInt64

    var usesDocker: Bool { runtime == nil || runtime == "docker" || runtime == "docker+k3s" }

    var memoryFormatted: String {
        guard memory > 0 else { return "Unknown" }
        return ByteCountFormatter.string(fromByteCount: Int64(memory), countStyle: .memory)
    }

    var diskFormatted: String {
        guard disk > 0 else { return "Unknown" }
        return ByteCountFormatter.string(fromByteCount: Int64(disk), countStyle: .file)
    }
}

enum ContainerState: Equatable {
    case running
    case exited
    case created
    case paused
    case restarting
    case removing
    case dead
    case unknown(String)

    init(rawValue: String) {
        switch rawValue.lowercased() {
        case "running": self = .running
        case "exited": self = .exited
        case "created": self = .created
        case "paused": self = .paused
        case "restarting": self = .restarting
        case "removing": self = .removing
        case "dead": self = .dead
        default: self = .unknown(rawValue)
        }
    }

    var displayName: String {
        switch self {
        case .running: return "Running"
        case .exited: return "Stopped"
        case .created: return "Created"
        case .paused: return "Paused"
        case .restarting: return "Restarting"
        case .removing: return "Removing"
        case .dead: return "Dead"
        case .unknown(let value): return value.isEmpty ? "Unknown" : value
        }
    }

    var isRunning: Bool {
        self == .running
    }

    var canStart: Bool {
        switch self {
        case .exited, .created, .dead:
            return true
        default:
            return false
        }
    }

    var canStop: Bool {
        switch self {
        case .running, .paused, .restarting:
            return true
        default:
            return false
        }
    }
}

struct ContainerStats: Equatable {
    let cpuPercent: String
    let memoryUsage: String
    let memoryPercent: String
    let networkIO: String
    let blockIO: String
    let pids: String
}

/// A Lima disk whose `in_use_by` lock names an instance that is not running.
/// Lima leaves these behind when a VM is killed (crash, sleep, force quit), and
/// the next `colima start` then dies with "failed to run attach disk ..., in use by instance ...".
struct StaleDiskLock: Equatable {
    let disk: String
    let holder: String
    let holderStatus: String?

    var displayName: String {
        "\(disk) (held by \(holder), \(holderStatus ?? "missing"))"
    }

    /// A lock is stale only when its holder is gone or cleanly Stopped. A holder that is
    /// Running, Broken, or anything else may still own the disk, so it is never touched.
    static func find(disks: [(name: String, holder: String)], instanceStatuses: [String: String]) -> [StaleDiskLock] {
        disks.compactMap { disk in
            guard !disk.holder.isEmpty else { return nil }
            let status = instanceStatuses[disk.holder]
            guard status == nil || status == "Stopped" else { return nil }
            return StaleDiskLock(disk: disk.name, holder: disk.holder, holderStatus: status)
        }
    }
}

struct Container: Identifiable, Equatable {
    let id: String
    let shortID: String
    let name: String
    let image: String
    var state: ContainerState
    let status: String
    let ports: String
    var stats: ContainerStats?
    var isTransitioning: Bool
}

@MainActor
final class ColimaRuntime: ObservableObject {
    typealias Runner = @Sendable ([String], TimeInterval, [String: String]) async -> CommandResult

    let profile: String
    @Published private(set) var vm: ColimaVM
    @Published private(set) var otherProfiles: [String] = []
    @Published private(set) var containers: [Container] = []
    @Published private(set) var isLoading = true
    @Published private(set) var lastError: String?
    @Published private(set) var operationError: String?
    @Published private var isChangingVM = false
    // Detection runs every refresh, so these log transitions, not every sighting.
    @Published private(set) var staleDiskLocks: [StaleDiskLock] = [] {
        didSet {
            for lock in staleDiskLocks where !oldValue.contains(lock) {
                logger.notice("Stale disk lock found: \(lock.displayName, privacy: .public)")
            }
            for lock in oldValue where !staleDiskLocks.contains(lock) {
                logger.notice("Stale disk lock gone: \(lock.displayName, privacy: .public)")
            }
        }
    }
    @Published private(set) var orphanedProcesses: [OrphanedProcess] = [] {
        didSet {
            for orphan in orphanedProcesses where !oldValue.contains(orphan) {
                logger.notice("Orphaned process found: \(orphan.displayName, privacy: .public), \(orphan.reason, privacy: .public) (\(orphan.pidFile, privacy: .public)): \(orphan.command, privacy: .public)")
            }
            for orphan in oldValue where !orphanedProcesses.contains(orphan) {
                logger.notice("Orphaned process gone: \(orphan.displayName, privacy: .public)")
            }
        }
    }
    @Published private(set) var stoppingOrphans = Set<pid_t>()

    private let colimaPath: String
    private let dockerPath: String
    private let limactlPath: String
    private let paths: OrphanedProcessScanner.Paths
    private let runner: Runner
    private let logger = Logger(subsystem: "dev.joon.ColimaDock", category: "cleanup")
    /// The last limactl query failure logged, so a persistent failure is logged once.
    private var loggedQueryFailure: String?
    private var refreshTimer: Timer?
    private var transitioningContainers = Set<String>()
    private var isPolling = false
    private var isColimaAvailable = false
    private var vmActionVersion = 0
    private var operationGoal: RuntimeStatus?

    var hasRunningContainer: Bool {
        containers.contains { $0.state.isRunning }
    }

    var isTransitioning: Bool {
        vm.status.isTransitioning || containers.contains { $0.isTransitioning }
    }

    var isChangingContainers: Bool { !transitioningContainers.isEmpty }

    var canStartVM: Bool {
        !isLoading && !isChangingVM && (profile == "default" ? vm.status.canAttemptStart : vm.status == .stopped)
    }

    var canStopVM: Bool {
        !isLoading && !isChangingVM && isColimaAvailable && !isChangingContainers
            && vm.status != .stopped && vm.status != .missing && !vm.status.isTransitioning
    }

    init(profile: String = "default", runner: @escaping Runner = { arguments, timeout, overrides in
        await CommandRunner.run(arguments, timeout: timeout, environmentOverrides: overrides)
    }) {
        self.profile = profile
        self.runner = runner
        self.vm = ColimaVM(profile: profile, status: .unknown("Loading"), runtime: nil, arch: "Unknown", cpus: 0, memory: 0, disk: 0)
        self.colimaPath = Self.findExecutable("colima")
        self.dockerPath = Self.findExecutable("docker")
        self.limactlPath = Self.findExecutable("limactl")
        let colimaHome = Self.colimaHome()
        self.paths = OrphanedProcessScanner.Paths(
            colimaHome: colimaHome,
            limaHome: (colimaHome as NSString).appendingPathComponent("_lima")
        )
        if profile == "default" {
            logger.info("Using limactl=\(self.limactlPath, privacy: .public) COLIMA_HOME=\(self.paths.colimaHome, privacy: .public) LIMA_HOME=\(self.paths.limaHome, privacy: .public)")
        }
        startRefreshing()
    }

    deinit {
        refreshTimer?.invalidate()
    }

    func startRefreshing() {
        refresh()
        let interval: TimeInterval = profile == "default" ? 5 : 15
        refreshTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isTransitioning else { return }
                self.refresh()
            }
        }
    }

    func stopRefreshing() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    func refresh(clearOperationError: Bool = false) {
        // An in-flight action still needs its goal to report a start or stop that didn't take.
        if clearOperationError && !isChangingVM {
            operationError = nil
            operationGoal = nil
        }
        guard !isPolling, !isChangingVM else { return }
        isPolling = true
        Task {
            defer { isPolling = false }
            await refreshSnapshot()
        }
    }

    func startVM() {
        guard canStartVM else { return }
        isChangingVM = true
        vmActionVersion += 1
        operationError = nil
        operationGoal = .running
        vm.status = .starting

        Task {
            if profile == "default" {
                // A lingering host agent can still hold the disk lock.
                if let orphanError = await stopOrphanedProcesses(orphanedProcesses) {
                    await finishVMAction(error: orphanError)
                    return
                }
                if let lockError = await unlockStaleDiskLocks() {
                    await finishVMAction(error: lockError)
                    return
                }
            }

            var arguments = [colimaPath, "start"]
            if profile != "default" {
                arguments += ["--profile", profile, "--activate=false", "--save-config=false"]
            }
            let result = await runCommand(arguments, timeout: 180)
            await finishVMAction(error: vmActionError(result))
        }
    }

    func stopVM() {
        guard canStopVM else { return }
        isChangingVM = true
        vmActionVersion += 1
        operationError = nil
        operationGoal = .stopped
        vm.status = .stopping
        containers = containers.map { container in
            var updated = container
            updated.isTransitioning = true
            return updated
        }

        Task {
            let result = await runCommand([colimaPath, "stop", "--profile", profile], timeout: 90)
            await finishVMAction(error: vmActionError(result))
        }
    }

    private func vmActionError(_ result: CommandResult) -> String? {
        guard result.exitCode != 0 else { return nil }
        return cleanError(result.output) ?? "Colima exited \(result.exitCode)"
    }

    private func finishVMAction(error: String?) async {
        await refreshSnapshot(afterVMAction: true)
        isChangingVM = false
        if let error {
            operationError = error
        } else if let goal = operationGoal, vm.status != goal {
            operationError = "\(goal == .running ? "Start" : "Stop") \(profile) not confirmed: VM is \(vm.status.displayName.lowercased())"
        } else {
            operationError = nil
            operationGoal = nil
        }
    }

    func clearStaleDiskLocks() {
        guard !isChangingVM, !vm.status.isTransitioning, !staleDiskLocks.isEmpty else { return }
        isChangingVM = true
        vmActionVersion += 1
        operationError = nil
        operationGoal = nil

        Task {
            let error = await unlockStaleDiskLocks()
            await finishVMAction(error: error)
        }
    }

    func stopOrphanedProcess(pid: pid_t) {
        guard !isChangingVM, let orphan = orphanedProcesses.first(where: { $0.pid == pid }) else { return }
        isChangingVM = true
        vmActionVersion += 1
        operationError = nil
        operationGoal = nil

        Task {
            let error = await stopOrphanedProcesses([orphan])
            await finishVMAction(error: error)
        }
    }

    func stopAllOrphanedProcesses() {
        guard !isChangingVM, !orphanedProcesses.isEmpty else { return }
        isChangingVM = true
        vmActionVersion += 1
        operationError = nil
        operationGoal = nil

        Task {
            let error = await stopOrphanedProcesses(orphanedProcesses)
            await finishVMAction(error: error)
        }
    }

    func startContainer(id: String) {
        guard !isChangingVM, vm.status.isRunning,
              let container = containers.first(where: { $0.id == id || $0.shortID == id }),
              !container.isTransitioning, container.state.canStart else { return }

        operationError = nil
        transitioningContainers.insert(container.id)
        updateContainerTransition(id: container.id, isTransitioning: true)

        Task {
            let result = await runDocker(["start", container.id])
            if result.exitCode != 0 {
                operationError = cleanError(result.output) ?? "Docker exited \(result.exitCode)"
            }
            transitioningContainers.remove(container.id)
            await refreshSnapshot()
        }
    }

    func stopContainer(id: String) {
        guard !isChangingVM, vm.status.isRunning,
              let container = containers.first(where: { $0.id == id || $0.shortID == id }),
              !container.isTransitioning, container.state.canStop else { return }

        operationError = nil
        transitioningContainers.insert(container.id)
        updateContainerTransition(id: container.id, isTransitioning: true)

        Task {
            let result = await runDocker(["stop", container.id])
            if result.exitCode != 0 {
                operationError = cleanError(result.output) ?? "Docker exited \(result.exitCode)"
            }
            transitioningContainers.remove(container.id)
            await refreshSnapshot()
        }
    }

    private func refreshSnapshot(afterVMAction: Bool = false) async {
        guard afterVMAction || !isChangingVM else { return }
        let version = vmActionVersion
        if profile == "default" {
            // Scan once for the Mac, regardless of VM state.
            let orphans = await scanOrphanedProcesses()
            guard version == vmActionVersion else { return }
            orphanedProcesses = orphans
        }

        let vmResult = await runCommand([colimaPath, "ls", "--json"])
        guard version == vmActionVersion else { return }
        guard vmResult.exitCode == 0 else {
            isColimaAvailable = false
            vm = ColimaVM(profile: profile, status: .unknown("Colima unavailable"), runtime: nil, arch: "Unknown", cpus: 0, memory: 0, disk: 0)
            containers = []
            lastError = cleanError(vmResult.output)
            isLoading = false
            return
        }
        isColimaAvailable = true

        if profile == "default" {
            let profiles = Self.parseOtherProfiles(vmResult.output)
            if profiles != otherProfiles { otherProfiles = profiles }
        }
        let parsedVM = Self.parseVM(vmResult.output, profile: profile)
        vm = parsedVM
        if let goal = operationGoal, parsedVM.status == goal {
            operationError = nil
            operationGoal = nil
        }

        guard parsedVM.status.isRunning else {
            containers = []
            // Only a cleanly stopped VM can have a provably stale lock; a running VM owns its disk.
            if profile == "default" {
                let locks = parsedVM.status == .stopped ? await detectStaleDiskLocks() : []
                guard version == vmActionVersion else { return }
                staleDiskLocks = locks
            }
            lastError = nil
            isLoading = false
            return
        }
        staleDiskLocks = []

        guard parsedVM.usesDocker else {
            containers = []
            lastError = nil
            isLoading = false
            return
        }

        let containersResult = await runDocker([
            "ps",
            "-a",
            "--no-trunc",
            "--format",
            "{{json .}}"
        ])
        guard version == vmActionVersion else { return }

        guard containersResult.exitCode == 0 else {
            containers = []
            lastError = cleanError(containersResult.output)
            isLoading = false
            return
        }

        var parsedContainers = Self.parseContainers(containersResult.output)
        let runningIDs = parsedContainers.filter { $0.state.isRunning }.map(\.id)
        let stats = profile == "default" ? await fetchStats(containerIDs: runningIDs) : [:]
        guard version == vmActionVersion else { return }

        parsedContainers = parsedContainers.map { container in
            var updated = container
            updated.stats = stats[container.id] ?? stats[container.shortID] ?? stats[container.name]
            updated.isTransitioning = transitioningContainers.contains(container.id)
            return updated
        }

        containers = parsedContainers.sorted {
            if $0.state.isRunning != $1.state.isRunning {
                return $0.state.isRunning
            }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        lastError = nil
        isLoading = false
    }

    /// Asks Lima which disks are locked and whether each lock holder is actually alive.
    /// Lima's own instance status already does the pid-file liveness checks, so we trust it
    /// rather than second-guessing pid files. Any query failure yields no stale locks (fail safe).
    private func detectStaleDiskLocks() async -> [StaleDiskLock] {
        let disksResult = await runLimactl(["disk", "ls", "--json"])
        guard disksResult.exitCode == 0 else {
            noteQueryFailure("limactl disk ls failed (\(disksResult.exitCode)): \(disksResult.output)")
            return []
        }

        let disks = jsonLines(disksResult.output).compactMap { json -> (name: String, holder: String)? in
            guard let name = json["name"] as? String else { return nil }
            return (name, json["instance"] as? String ?? "")
        }
        guard disks.contains(where: { !$0.holder.isEmpty }) else {
            noteQueryFailure(nil)
            return []
        }

        let instancesResult = await runLimactl(["list", "--json"])
        guard instancesResult.exitCode == 0 else {
            noteQueryFailure("limactl list failed (\(instancesResult.exitCode)): \(instancesResult.output)")
            return []
        }
        noteQueryFailure(nil)

        var instanceStatuses: [String: String] = [:]
        for json in jsonLines(instancesResult.output) {
            if let name = json["name"] as? String, let status = json["status"] as? String {
                instanceStatuses[name] = status
            }
        }

        return StaleDiskLock.find(disks: disks, instanceStatuses: instanceStatuses)
    }

    private func noteQueryFailure(_ failure: String?) {
        guard failure != loggedQueryFailure else { return }
        if let failure {
            logger.error("\(failure, privacy: .public)")
        } else {
            logger.notice("limactl queries are succeeding again")
        }
        loggedQueryFailure = failure
    }

    /// Re-detects immediately before unlocking so a VM started elsewhere in the meantime
    /// never has its live lock pulled. Returns an error message on failure, nil on success.
    private func unlockStaleDiskLocks() async -> String? {
        let stale = await detectStaleDiskLocks()
        guard !stale.isEmpty else { return nil }

        let disks = stale.map(\.disk)
        logger.notice("Unlocking stale disks: \(disks.joined(separator: ", "), privacy: .public)")
        let result = await runLimactl(["disk", "unlock"] + disks)
        guard result.exitCode == 0 else {
            logger.error("limactl disk unlock failed (\(result.exitCode)): \(result.output, privacy: .public)")
            return "Could not clear stale disk lock: " + (cleanError(result.output) ?? "limactl exited \(result.exitCode)")
        }

        staleDiskLocks = []
        return nil
    }

    private func scanOrphanedProcesses() async -> [OrphanedProcess] {
        let paths = paths
        return await Task.detached(priority: .utility) {
            OrphanedProcessScanner.scan(paths: paths)
        }.value
    }

    /// Returns the first error message, or nil when every orphan is gone.
    private func stopOrphanedProcesses(_ orphans: [OrphanedProcess]) async -> String? {
        var firstError: String?
        for orphan in orphans where !stoppingOrphans.contains(orphan.pid) {
            stoppingOrphans.insert(orphan.pid)
            logger.notice("Stopping orphaned process \(orphan.displayName, privacy: .public)")
            let error = await OrphanedProcessScanner.terminate(orphan, paths: paths)
            stoppingOrphans.remove(orphan.pid)

            if let error {
                logger.error("\(error, privacy: .public)")
                firstError = firstError ?? error
            }
        }
        return firstError
    }

    private func runLimactl(_ arguments: [String]) async -> CommandResult {
        await runCommand([limactlPath] + arguments, environmentOverrides: ["LIMA_HOME": paths.limaHome])
    }

    private func fetchStats(containerIDs: [String]) async -> [String: ContainerStats] {
        guard !containerIDs.isEmpty else { return [:] }

        let result = await runDocker([
            "stats",
            "--no-stream",
            "--format",
            "{{json .}}"
        ] + containerIDs)

        guard result.exitCode == 0 else { return [:] }

        return Self.parseStats(result.output)
    }

    static func parseVM(_ output: String, profile: String) -> ColimaVM {
        for line in output.components(separatedBy: .newlines) where !line.isEmpty {
            guard let json = decodeJSONObject(line),
                  let name = json["name"] as? String,
                  name == profile else {
                continue
            }

            let runtime = (json["runtime"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return ColimaVM(
                profile: name,
                status: parseRuntimeStatus(json["status"] as? String ?? ""),
                runtime: runtime,
                arch: json["arch"] as? String ?? "Unknown",
                cpus: json["cpus"] as? Int ?? 0,
                memory: parseUInt64(json["memory"]),
                disk: parseUInt64(json["disk"])
            )
        }

        return ColimaVM(profile: profile, status: .missing, runtime: nil, arch: "Unknown", cpus: 0, memory: 0, disk: 0)
    }

    static func parseOtherProfiles(_ output: String) -> [String] {
        let names = output.components(separatedBy: .newlines).compactMap { line -> String? in
            guard let json = decodeJSONObject(line), let name = json["name"] as? String,
                  !name.isEmpty, !["default", ".", ".."].contains(name), !name.contains("/") else { return nil }
            return name
        }
        return Set(names).sorted()
    }

    static func parseContainers(_ output: String) -> [Container] {
        output.components(separatedBy: .newlines).compactMap { line in
            guard !line.isEmpty,
                  let json = decodeJSONObject(line),
                  let id = json["ID"] as? String,
                  let name = json["Names"] as? String else {
                return nil
            }

            return Container(
                id: id,
                shortID: String(id.prefix(12)),
                name: name,
                image: json["Image"] as? String ?? "Unknown",
                state: ContainerState(rawValue: json["State"] as? String ?? ""),
                status: json["Status"] as? String ?? "Unknown",
                ports: json["Ports"] as? String ?? "",
                stats: nil,
                isTransitioning: false
            )
        }
    }

    static func parseStats(_ output: String) -> [String: ContainerStats] {
        var results: [String: ContainerStats] = [:]

        for line in output.components(separatedBy: .newlines) where !line.isEmpty {
            guard let json = decodeJSONObject(line) else { continue }

            let stats = ContainerStats(
                cpuPercent: json["CPUPerc"] as? String ?? "Unknown",
                memoryUsage: json["MemUsage"] as? String ?? "Unknown",
                memoryPercent: json["MemPerc"] as? String ?? "Unknown",
                networkIO: json["NetIO"] as? String ?? "Unknown",
                blockIO: json["BlockIO"] as? String ?? "Unknown",
                pids: json["PIDs"] as? String ?? "Unknown"
            )

            for key in ["Container", "ID", "Name"] {
                if let value = json[key] as? String, !value.isEmpty {
                    results[value] = stats
                }
            }
        }

        return results
    }

    private func updateContainerTransition(id: String, isTransitioning: Bool) {
        containers = containers.map { container in
            guard container.id == id else { return container }
            var updated = container
            updated.isTransitioning = isTransitioning
            return updated
        }
    }

    private static func parseRuntimeStatus(_ value: String) -> RuntimeStatus {
        switch value.lowercased() {
        case "running": return .running
        case "stopped": return .stopped
        default: return .unknown(value)
        }
    }

    private func jsonLines(_ output: String) -> [[String: Any]] {
        output.components(separatedBy: .newlines).compactMap { line in
            line.isEmpty ? nil : Self.decodeJSONObject(line)
        }
    }

    static func decodeJSONObject(_ line: String) -> [String: Any]? {
        guard let data = line.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func parseUInt64(_ value: Any?) -> UInt64 {
        if let value = value as? UInt64 {
            return value
        }
        if let value = value as? Int {
            return UInt64(max(value, 0))
        }
        if let value = value as? Double {
            return UInt64(max(value, 0))
        }
        if let value = value as? String {
            return UInt64(value) ?? 0
        }
        return 0
    }

    private func cleanError(_ output: String) -> String? {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Mirrors Colima's own config dir resolution: $COLIMA_HOME, then ~/.colima,
    /// then $XDG_CONFIG_HOME/colima (default ~/.config/colima).
    private static func colimaHome() -> String {
        let environment = ProcessInfo.processInfo.environment
        let fileManager = FileManager.default
        let home = fileManager.homeDirectoryForCurrentUser.path

        if let dir = environment["COLIMA_HOME"], !dir.isEmpty, fileManager.fileExists(atPath: dir) {
            return dir
        }

        let dotColima = (home as NSString).appendingPathComponent(".colima")
        if fileManager.fileExists(atPath: dotColima) {
            return dotColima
        }

        let xdgConfig = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (home as NSString).appendingPathComponent(".config")
        return (xdgConfig as NSString).appendingPathComponent("colima")
    }

    private static func findExecutable(_ name: String) -> String {
        let possiblePaths = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)"
        ]

        for path in possiblePaths where FileManager.default.fileExists(atPath: path) {
            return path
        }

        return name
    }

    private func runDocker(_ arguments: [String]) async -> CommandResult {
        let socket = paths.colimaHome + "/\(profile)/docker.sock"
        return await runCommand([dockerPath, "--host", "unix://\(socket)"] + arguments)
    }

    private func runCommand(
        _ arguments: [String], environmentOverrides: [String: String] = [:], timeout: TimeInterval = 30
    ) async -> CommandResult {
        await runner(arguments, timeout, environmentOverrides)
    }
}
