import AppKit
import Foundation
import Observation

enum SettingsTab: String, Hashable {
    case overview, fingers, lighting
    case signIn = "sign-in"
    case computers, activity, maintenance, app, menu, about
}

enum Connection: Equatable {
    case noCLI
    case searching
    case disconnected
    case connected(port: String)
    case failed(String)
}

struct TouchPrompt: Equatable {
    enum Kind: Equatable {
        case touch
        case reconnect
    }

    enum Phase: Equatable {
        case waiting
        case finishing
        case approved
    }

    var title: String
    var detail: String
    var step: String?
    var kind = Kind.touch
    var phase = Phase.waiting
    var owner: UUID?

    var symbol: String {
        switch kind {
        case .touch: "touchid"
        case .reconnect: "cable.connector.slash"
        }
    }

    static func after(_ line: String, current: TouchPrompt?, approval: String?, step: String?) -> TouchPrompt? {
        if line.hasPrefix("Touch the device with a registered finger") {
            return TouchPrompt(
                title: approval ?? "Approve on tinyTouch",
                detail: "Touch the sensor with an enrolled finger.",
                step: step
            )
        }
        if var prompt = current, prompt.kind == .reconnect {
            if line.hasPrefix("The device disconnected") { prompt.detail = "Plug tinyTouch back in." }
            return prompt
        }
        if isModeSaved(line) || line.hasPrefix("Waiting for the device to disconnect") {
            return TouchPrompt(
                title: "Reconnect tinyTouch",
                detail: "Unplug tinyTouch, then plug it back in.",
                kind: .reconnect
            )
        }
        if line.hasPrefix("Lift your finger") {
            var prompt = current
            prompt?.detail = "Lift your finger."
            return prompt
        }
        return nil
    }

    static func isModeSaved(_ line: String) -> Bool {
        line.hasSuffix(" mode was selected.")
    }
}

enum SetupPhase: Equatable {
    case idle
    case running(String)
    case reconnect
    case done
    case failed(String)
}

struct EnrollmentProgress: Equatable {
    enum Phase: Equatable {
        case approving
        case touch(view: Int, second: Bool)
        case lift(view: Int)
        case done
        case failed(String)
    }

    let finger: Int
    var phase: Phase = .approving
    var completedScans = 0

    static let viewNames = ["left edge", "right edge", "top", "center"]
    static let totalScans = viewNames.count * 2

    mutating func follow(_ line: String) {
        let view: Int = switch phase {
        case .touch(let view, _), .lift(let view): view
        default: 1
        }
        if line.hasPrefix("Touch the device with a registered finger") {
            phase = .approving
        } else if line.hasPrefix("Finger "), line.contains(": View ") {
            let number = line.components(separatedBy: ": View ").last?
                .split(separator: " ").first.flatMap { Int($0) } ?? view
            phase = .touch(view: number, second: false)
        } else if line.hasPrefix("Touch the sensor again") {
            phase = .touch(view: view, second: true)
        } else if line.hasPrefix("Touch the sensor") {
            phase = .touch(view: view, second: false)
        } else if line.hasPrefix("Lift your finger") {
            if case .touch = phase { completedScans += 1 }
            phase = .lift(view: view)
        }
    }

    mutating func finish() {
        completedScans = Self.totalScans
        phase = .done
    }
}

@MainActor
@Observable
final class DeviceStore {
    private(set) var cli: CLI?
    private(set) var connection: Connection = .searching {
        didSet { announce(from: oldValue) }
    }
    private(set) var status: DeviceStatus? {
        didSet { if let status { config = status.settings } }
    }
    private(set) var config: [String: String] = [:]
    private(set) var catalog: [String: SettingSpec] = [:]
    private(set) var fingers = FingerInventory.empty
    private(set) var hosts: HostList?
    private(set) var hostsReadFailed = false
    private(set) var events: [DeviceEvent] = []
    private(set) var keyboardLayout = "auto"
    private(set) var helperRunning = false
    private(set) var helperInstalled = false
    private(set) var helperExecutable: String?
    private(set) var setupPhase: SetupPhase = .idle
    private(set) var cliVersion = ""
    private(set) var availablePorts: [String] = []

    private(set) var busyCount = 0
    var touchPrompt: TouchPrompt?
    var enrollment: EnrollmentProgress?
    var lastError: String?
    var lastMessage: String?
    var settingsTab: SettingsTab = .overview
    var preferences: AppPreferences?
    var setupRequest: DeviceMode??

    private var enrollmentRun: Task<ProcessOutput, Error>?
    private var approvalTask: Task<ProcessOutput, Error>?
    private var setupRun: Task<ProcessOutput, Error>?
    private var fullRefresh: Task<Void, Never>?
    private var portWatcher: PortWatcher?
    private var portChangeTask: Task<Void, Never>?
    private var portChangePending = false
    private var hasConnected = false
    private var helperMigrationAttempted = false
    private var approvedPromptTask: Task<Void, Never>?
    #if DEBUG
    private(set) var isDemo = false
    private(set) var demoScene = ""
    #endif

    var isBusy: Bool { busyCount > 0 }
    var isApproving: Bool { approvalTask != nil }

    var isConfigured: Bool {
        guard let status, status.fingerprints > 0 else { return false }
        switch status.mode {
        case .hid: return status.hosts > 0 && helperInstalled
        case .piv: return status.pivReady
        case nil: return false
        }
    }

    var port: String? {
        if case .connected(let port) = connection { return port }
        return nil
    }

    var preferredPort: String? {
        get { defaults.string(forKey: "port") }
        set {
            if newValue != preferredPort { defaults.set(newValue, forKey: "port") }
        }
    }

    private let defaults: UserDefaults

    init(cli: CLI? = CLI.locate(), defaults: UserDefaults = .standard) {
        self.cli = cli
        self.defaults = defaults
        if cli == nil { connection = .noCLI }
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--tab"), index + 1 < arguments.count,
           let tab = SettingsTab(rawValue: arguments[index + 1]) {
            settingsTab = tab
        }
        #if DEBUG
        // Here rather than in `start`: views begin refreshing as soon as they appear.
        if let index = arguments.firstIndex(of: "--demo") {
            loadDemo(arguments.dropFirst(index + 1).first ?? "")
        }
        #endif
    }

    // MARK: - Lifecycle

    func start() {
        #if DEBUG
        if isDemo { return }
        #endif
        guard portWatcher == nil else { return }
        portWatcher = PortWatcher { [weak self] in self?.portsChanged() }
        portWatcher?.start()
        Task { await refreshAll() }
    }

    func relocateCLI() async {
        await fullRefresh?.value
        cli = CLI.locate()
        connection = cli == nil ? .noCLI : .searching
        if cli != nil { await refreshAll() }
    }

    private func portsChanged() {
        portChangeTask?.cancel()
        portChangeTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            // Only the wait is cancellable; a later change must not cut a refresh short.
            portChangeTask = nil
            await rescanPorts()
        }
    }

    func rescanPorts() async {
        // A hot-plug event may be newer than a scan already in progress.
        while let fullRefresh { await fullRefresh.value }
        guard let connected = port else {
            // Claim discovery before scanning so focus cannot race the hot-plug scan.
            if isBusy { portChangePending = true } else { await refreshAll() }
            return
        }
        guard let cli, let result = try? await cli.runDetached(["ports", "--json"]) else { return }
        while let fullRefresh { await fullRefresh.value }
        // Another scan may have disconnected the old port or found its replacement.
        if let port, port != connected { return }
        let ports = Self.decodePorts(result.stdout)
        availablePorts = ports
        if port == connected, !ports.contains(connected) {
            connection = .disconnected
            status = nil
        }
        if port == nil, !ports.isEmpty {
            if isBusy { portChangePending = true } else { await refreshAll(scanned: ports) }
        }
    }

    func selectPort(_ selected: String) async {
        await fullRefresh?.value
        preferredPort = selected
        if port != selected {
            connection = .searching
            status = nil
            hosts = nil
            events = []
        }
        await refreshAll()
    }

    // MARK: - Reading state

    /// Returns a handle only for reads the visible tab owns; shared reads must not be cancelled.
    func refreshOnFocus(_ tab: SettingsTab) -> Task<Void, Never>? {
        guard port != nil else {
            Task { await refreshAll() }
            return nil
        }
        switch tab {
        case .overview, .signIn, .lighting: Task { await refreshStatus(quiet: true) }
        case .maintenance: Task { await refreshHelper() }
        case .fingers: Task { await refreshFingers() }
        case .computers: return Task { await refreshHosts() }
        case .activity: return Task { await refreshLogs() }
        case .app, .menu, .about: break
        }
        return nil
    }

    func refreshAll(scanned: [String]? = nil) async {
        if let fullRefresh {
            await fullRefresh.value
            return
        }
        // Discovery belongs to the store even if a view stops waiting for it.
        let refresh = Task {
            defer { fullRefresh = nil }
            await loadDevice(scanned: scanned)
        }
        fullRefresh = refresh
        await refresh.value
    }

    private func loadDevice(scanned: [String]?) async {
        #if DEBUG
        if isDemo { return }
        #endif
        guard let cli else { connection = .noCLI; return }
        if cliVersion.isEmpty,
           let version = try? await cli.runDetached(["--version"]) {
            cliVersion = version.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "tinyTouch CLI ", with: "")
        }
        if catalog.isEmpty { await loadCatalog() }
        await refreshHelper()
        await migrateHelperIfNeeded()
        guard await resolvePort(scanned: scanned) else { return }
        await refreshFingers()
        await refreshLayout()
    }

    private func resolvePort(scanned: [String]?) async -> Bool {
        guard let cli else { return false }
        if port == nil { connection = .searching }
        let ports: [String]
        if let scanned {
            ports = scanned
        } else {
            do {
                ports = Self.decodePorts(try await cli.runDetached(["ports", "--json"]).stdout)
            } catch {
                connection = .failed(error.localizedDescription)
                return false
            }
        }
        availablePorts = ports
        guard !ports.isEmpty else {
            connection = .disconnected
            status = nil
            return false
        }
        let known = port ?? preferredPort
        var candidates = ports
        if let known, let index = candidates.firstIndex(of: known) {
            candidates.swapAt(0, index)
        }
        var failure: Error?
        for candidate in candidates {
            do {
                status = try await readStatus(candidate)
                connection = .connected(port: candidate)
                preferredPort = candidate
                return true
            } catch {
                if candidate == known { failure = error }
            }
        }
        connection = failure.map { .failed($0.localizedDescription) } ?? .disconnected
        status = nil
        return false
    }

    private func readStatus(_ port: String) async throws -> DeviceStatus {
        guard let cli else { throw CLIError(message: "tinytouch CLI not found.", status: 1) }
        let result = try await cli.run(["--port", port, "status"])
        let raw = try JSONDecoder().decode([String: String].self, from: Data(result.stdout.utf8))
        return DeviceStatus(raw: raw)
    }

    func refreshStatus(quiet: Bool = false) async {
        if quiet, let fullRefresh {
            await fullRefresh.value
            return
        }
        guard let port else {
            await refreshAll()
            return
        }
        do {
            let current = try await readStatus(port)
            if !Task.isCancelled, self.port == port { status = current }
        } catch {
            if !quiet, !Task.isCancelled { report(error) }
        }
    }

    private func loadCatalog() async {
        guard let cli, let result = try? await cli.runDetached(["config", "list", "--json"]),
              let decoded = try? JSONDecoder().decode([String: SettingSpec].self, from: Data(result.stdout.utf8))
        else { return }
        catalog = Dictionary(uniqueKeysWithValues: decoded.map { name, spec in
            var spec = spec
            spec.name = name
            return (name, spec)
        })
    }

    /// Keep tab reads in the caller's task so leaving the tab cancels queued work.
    private func read(_ command: String) async -> ProcessOutput? {
        guard let cli, let port, !Task.isCancelled else { return nil }
        var result: ProcessOutput?
        await perform(quiet: true) {
            result = try await cli.run(["--port", port, command])
        }
        return Task.isCancelled || self.port != port ? nil : result
    }

    func refreshFingers() async {
        guard let result = await read("fingers") else { return }
        let lines = result.lines
        fingers = FingerInventory.parse(lines)
        // Only a complete inventory ends with this line.
        if lines.contains(where: { $0.hasPrefix("Space for ") }) {
            preferences?.keepFingerNames(for: fingers.fingers.filter(\.isOccupied).map(\.number))
        }
    }

    func refreshHosts() async {
        guard let result = await read("computers") else {
            if !Task.isCancelled { hostsReadFailed = hosts == nil }
            return
        }
        hosts = HostList.parse(result.lines)
        hostsReadFailed = false
    }

    func refreshLogs() async {
        guard let result = await read("logs") else { return }
        events = DeviceEvent.parse(result.lines)
    }

    func refreshLayout() async {
        guard let result = await read("keyboard-layout"),
              let line = result.lines.first(where: { $0.hasPrefix("HID keyboard layout:") }) else { return }
        keyboardLayout = line.replacingOccurrences(of: "HID keyboard layout:", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ."))
    }

    func refreshHelper() async {
        #if DEBUG
        if isDemo { return }
        #endif
        let agent = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/LaunchAgents/com.tinytouch.helper.plist")
        let plist = (try? Data(contentsOf: agent)).flatMap {
            try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
        }
        let service = try? await Subprocess.run(
            URL(fileURLWithPath: "/bin/launchctl"), ["print", "gui/\(getuid())/com.tinytouch.helper"]
        )
        guard !Task.isCancelled else { return }
        helperInstalled = plist != nil
        helperExecutable = (plist?["ProgramArguments"] as? [String])?.first
        let wasRunning = helperRunning
        helperRunning = service?.status == 0 && service?.stdout.contains("state = running") == true
        if wasRunning, !helperRunning, helperInstalled {
            preferences?.notify("Password entry stopped", "The tinyTouch background helper isn't running. Open tinyTouch to repair it.")
        }
    }

    // MARK: - Writing settings

    nonisolated static func writes(for changes: [(name: String, value: String)]) -> [[String]] {
        let alone = changes.filter { $0.name == "led" }
        let together = changes.filter { $0.name != "led" }
        var commands = alone.map { ["config", $0.name, $0.value] }
        if !together.isEmpty {
            commands.append(["config"] + together.flatMap { [$0.name, $0.value] })
        }
        return commands
    }

    func apply(_ changes: [(name: String, value: String)]) async -> Bool {
        let commands = Self.writes(for: changes)
        for (index, command) in commands.enumerated() {
            let step = commands.count > 1 ? "Touch \(index + 1) of \(commands.count)" : nil
            let title = changes.count == 1
                ? "Save \(SettingTitles.title(for: changes[0].name).lowercased())"
                : "Save \(changes.count) settings"
            guard await device(command, approval: title, step: step) != nil else {
                await refreshStatus()
                return false
            }
        }
        await refreshStatus()
        lastMessage = changes.count == 1 ? "Setting saved." : "\(changes.count) settings saved."
        return true
    }

    func setMode(_ mode: DeviceMode) async {
        var saved = false
        let result = await device(["mode", mode.rawValue], approval: "Switch to \(mode.title)") { line in
            if TouchPrompt.isModeSaved(line) { saved = true }
        }
        if result != nil {
            lastMessage = "Switched to \(mode.title)."
        } else if saved, lastError == nil {
            lastMessage = mode == .hid
                ? "\(mode.title) is saved. Reconnect tinyTouch, then choose Repair if the background helper isn't running."
                : "\(mode.title) is saved. Reconnect tinyTouch to apply it."
        }
        await refreshStatus()
    }

    func setPIVTouch(_ enabled: Bool) async {
        guard await device(["piv-touch", enabled ? "on" : "off"], approval: "Change touch activation") != nil else { return }
        lastMessage = "Saved. Unplug and reconnect tinyTouch to apply it."
        await refreshStatus()
    }

    func setKeyboardLayout(_ layout: String) async {
        guard await device(["keyboard-layout", layout]) != nil else { return }
        await refreshLayout()
    }

    func preview(color: LEDColor, effect: LEDEffect, durationMs: Int) async {
        _ = await device(
            ["led", "preview", color.rawValue, "--effect", effect.rawValue, "--duration-ms", String(durationMs)],
            approval: "Preview lighting"
        )
    }

    // MARK: - Fingers

    func enroll(finger: Int, replace: Bool) {
        guard let cli, let port, enrollmentRun == nil else { return }
        enrollment = EnrollmentProgress(finger: finger)
        var arguments = ["--port", port, "enroll", String(finger)]
        if replace { arguments.append("--replace") }
        let run = Task {
            try await cli.run(arguments) { line in self.enrollment?.follow(line) }
        }
        enrollmentRun = run
        Task {
            var enrolled = false
            await perform(quiet: true) {
                defer { enrollmentRun = nil }
                do {
                    _ = try await run.value
                    enrollment?.finish()
                    enrolled = true
                } catch is CancellationError {
                    enrollment = nil
                } catch {
                    enrollment?.phase = .failed(error.localizedDescription)
                }
            }
            await refreshFingers()
            if enrolled { await refreshStatus() }
        }
    }

    func cancelEnrollment() {
        if let enrollmentRun {
            enrollmentRun.cancel()
        } else {
            enrollment = nil
        }
    }

    func deleteFinger(_ finger: Int) async {
        let name = preferences?.fingerName(finger) ?? "Finger \(finger)"
        guard await device(["delete", String(finger)], approval: "Delete \(name)") != nil else { return }
        lastMessage = "\(name) deleted."
        await refreshFingers()
    }

    var lastMatchedFinger: Int? {
        events.first { $0.name == "finger_matched" }?.finger
    }

    // MARK: - Computers and maintenance

    func removeHost(_ identifier: String) async {
        guard await device(["computers", "remove", identifier], approval: "Remove computer") != nil else { return }
        lastMessage = "Computer removed."
        await refreshHosts()
        await refreshStatus()
    }

    private func migrateHelperIfNeeded() async {
        guard !helperMigrationAttempted, let cli, cli.isBundled, helperInstalled, let helperExecutable,
              Self.helperNeedsReinstall(
                  helperExecutable: helperExecutable, cli: cli.executable.path,
                  recordedBuild: defaults.string(forKey: Self.helperBuildKey), appBuild: Self.appBuild
              ) else { return }
        helperMigrationAttempted = true
        if (try? await installHelper(["--app", "_upgrade-helper"], keychainPassword: nil)) == false {
            needsKeychainPassword = true
        }
        await refreshHelper()
    }

    var needsKeychainPassword = false

    static let helperBuildKey = "helperBuild"
    static var appBuild: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
    }

    nonisolated static func helperNeedsReinstall(
        helperExecutable: String, cli: String, recordedBuild: String?, appBuild: String
    ) -> Bool {
        recordedBuild != appBuild || !isSameFile(helperExecutable, cli)
    }

    func repairHelper(keychainPassword: String? = nil) async {
        await perform {
            var arguments = ["--app", "repair"]
            if let port { arguments += ["--port", port] }
            needsKeychainPassword = try await !installHelper(arguments, keychainPassword: keychainPassword)
            if !needsKeychainPassword { lastMessage = "Background helper reinstalled." }
        }
        await refreshHelper()
    }

    private func installHelper(_ arguments: [String], keychainPassword: String?) async throws -> Bool {
        guard let cli else { throw CLIError(message: "tinytouch CLI not found.", status: 1) }
        var askedForPassword = false
        do {
            _ = try await cli.run(arguments, input: keychainPassword.map { $0 + "\n" }) { line in
                if line.contains(#""event": "keychain_password""#) { askedForPassword = true }
            }
            defaults.set(Self.appBuild, forKey: Self.helperBuildKey)
            return true
        } catch {
            guard askedForPassword, keychainPassword == nil else { throw error }
            return false
        }
    }

    // MARK: - Setup and password

    func runSetup(mode: DeviceMode, password: String?) async -> Bool {
        guard let cli, let port else {
            setupPhase = .failed("tinyTouch isn't connected. Connect it with a USB data cable, then try again.")
            return false
        }
        setupPhase = .running("Preparing tinyTouch…")
        let arguments = ["--app", "--port", port, "setup", "--mode", mode.rawValue, "--skip-enroll"]
        let run = Task {
            try await cli.run(
                arguments,
                input: password.map { $0 + "\n" }
            ) { line in self.handleSetup(line) }
        }
        setupRun = run
        var outcome = SetupPhase.done
        await perform(quiet: true) {
            do {
                _ = try await run.value
                defaults.set(Self.appBuild, forKey: Self.helperBuildKey)
            } catch is CancellationError {
                outcome = .idle
            } catch {
                outcome = .failed(error.localizedDescription)
            }
        }
        touchPrompt = nil
        if setupRun == run, outcome != .done { setupPhase = outcome }
        await fullRefresh?.value
        await refreshAll()
        guard setupRun == run else { return false }
        setupRun = nil
        if outcome == .done { setupPhase = .done }
        return outcome == .done
    }

    func resetSetup() {
        setupRun?.cancel()
        setupRun = nil
        setupPhase = .idle
    }

    private func handleSetup(_ line: String) {
        guard line.hasPrefix("@tinytouch "),
              let data = line.dropFirst("@tinytouch ".count).data(using: .utf8),
              let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let name = event["event"] as? String else {
            touchPrompt = TouchPrompt.after(line, current: touchPrompt, approval: "Approve setup", step: nil)
            return
        }
        touchPrompt = nil
        switch name {
        case "reconnect_needed": setupPhase = .reconnect
        case "reconnected": setupPhase = .running("Finishing setup…")
        case "piv_creating": setupPhase = .running("Creating the smart card identity. This can take up to 30 seconds.")
        case "admin_authorization": setupPhase = .running("Pairing the smart card. Approve any macOS prompts.")
        case "installing_helper": setupPhase = .running("Installing the background helper…")
        default: break
        }
    }

    func changePassword(_ password: String, finger: Int?) async -> Bool {
        var arguments = ["password"]
        if let finger { arguments += ["--finger", String(finger)] }
        guard let cli, let port else { return false }
        var saved = false
        await perform {
            _ = try await cli.run(["--app", "--port", port] + arguments, input: password + "\n")
            saved = true
        }
        if saved {
            lastMessage = finger.map { "Password saved for finger \($0)." } ?? "Password saved."
        }
        return saved
    }

    func uninstallHelper() async {
        guard let cli else { return }
        await perform { _ = try await cli.run(["uninstall"]) }
        await refreshHelper()
    }

    func factoryReset() async {
        guard await device(["factory-reset"], input: "y\n", approval: "Factory reset") != nil else { return }
        lastMessage = "tinyTouch was reset. Run setup to use it again."
        await fullRefresh?.value
        await refreshAll()
    }

    // MARK: - Plumbing

    @discardableResult
    private func device(
        _ arguments: [String],
        input: String? = nil,
        approval: String? = nil,
        step: String? = nil,
        onLine: @escaping @MainActor (String) -> Void = { _ in }
    ) async -> ProcessOutput? {
        guard let cli, let port else { return nil }
        guard approval == nil || approvalTask == nil else { return nil }
        let command = UUID()
        if approval != nil, touchPrompt?.phase == .approved {
            // Keeps the prompt up between two touches of one Apply.
            approvedPromptTask?.cancel()
            touchPrompt?.owner = command
        }
        var result: ProcessOutput?
        await perform {
            let task = Task {
                try await cli.run(["--port", port] + arguments, input: input) { line in
                    self.followPrompt(line, command: command, approval: approval, step: step)
                    onLine(line)
                }
            }
            if approval != nil { approvalTask = task }
            defer { if approval != nil { approvalTask = nil } }
            result = try await task.value
        }
        if touchPrompt?.owner == command {
            if result != nil, touchPrompt?.kind == .touch {
                showApproved()
            } else {
                touchPrompt = nil
            }
        }
        return result
    }

    private func followPrompt(_ line: String, command: UUID, approval: String?, step: String?) {
        let mine = touchPrompt?.owner == command ? touchPrompt : nil
        if var next = TouchPrompt.after(line, current: mine, approval: approval, step: step) {
            next.owner = command
            touchPrompt = next
        } else if let mine {
            if mine.kind != .touch {
                touchPrompt = nil
            } else if mine.phase == .waiting {
                touchPrompt?.phase = .finishing
            }
        }
    }

    private func showApproved() {
        touchPrompt?.phase = .approved
        approvedPromptTask?.cancel()
        approvedPromptTask = Task {
            try? await Task.sleep(for: .seconds(0.9))
            if !Task.isCancelled, touchPrompt?.phase == .approved { touchPrompt = nil }
        }
    }

    func cancelApproval() {
        guard touchPrompt?.phase != .approved else { return }
        approvalTask?.cancel()
        setupRun?.cancel()
        touchPrompt = nil
    }

    private func perform(quiet: Bool = false, _ operation: () async throws -> Void) async {
        busyCount += 1
        defer {
            busyCount -= 1
            if busyCount == 0, portChangePending {
                portChangePending = false
                portsChanged()
            }
        }
        do {
            try await operation()
        } catch is CancellationError {
        } catch {
            if !quiet { report(error) }
        }
    }

    private func announce(from previous: Connection) {
        switch (previous, connection) {
        case (.connected, .connected):
            break
        case (_, .connected):
            if hasConnected { preferences?.notify("tinyTouch connected", "Touch sign-in is available.") }
            hasConnected = true
        case (.connected, .disconnected):
            preferences?.notify("tinyTouch disconnected", "Touch sign-in is unavailable until you reconnect it.")
        default:
            break
        }
    }

    private func report(_ error: Error) {
        lastError = error.localizedDescription
    }

    private static func decodePorts(_ json: String) -> [String] {
        (try? JSONDecoder().decode([String].self, from: Data(json.utf8))) ?? []
    }

    private nonisolated static func isSameFile(_ first: String, _ second: String) -> Bool {
        URL(fileURLWithPath: first).resolvingSymlinksInPath().path
            == URL(fileURLWithPath: second).resolvingSymlinksInPath().path
    }
}

#if DEBUG
extension DeviceStore {
    private func loadDemo(_ scene: String) {
        isDemo = true
        demoScene = scene
        cli = nil
        cliVersion = "0.1.36"
        availablePorts = ["/dev/cu.usbmodem1101"]
        helperInstalled = true
        helperRunning = true
        keyboardLayout = "auto"
        catalog = [
            "typing_delay_ms": 1...100, "touch_cooldown_ms": 100...5000,
            "piv_delay_ms": 0...5000, "led_feedback_ms": 50...2000,
        ].reduce(into: [:]) { catalog, entry in
            let json = #"{"default": 1, "values": {"minimum": \#(entry.value.lowerBound), "maximum": \#(entry.value.upperBound)}, "description": ""}"#
            if var spec = try? JSONDecoder().decode(SettingSpec.self, from: Data(json.utf8)) {
                spec.name = entry.key
                catalog[entry.key] = spec
            }
        }
        guard scene != "disconnected" else {
            connection = .disconnected
            return
        }
        status = DeviceStatus(raw: [
            "firmware": "0.1.36", "build": "demo", "mode": scene == "piv" ? "piv" : "hid",
            "piv": "ready", "sensor": "ready", "hosts": "2", "fingerprints": "14", "custom_config": "1",
            "led": "on", "led_idle_color": "5", "led_idle_end_color": "3", "led_success_color": "2",
            "led_failure_color": "4", "led_idle_effect": "1", "led_idle_cycles": "0", "led_feedback_ms": "350",
            "typing_delay_ms": "4", "submit_enter": "1", "touch_cooldown_ms": "800", "piv_delay_ms": "50",
            "piv_auto_type": "1", "piv_touch": "off",
        ])
        connection = .connected(port: "/dev/cu.usbmodem1101")
        fingers = FingerInventory.parse([
            "Finger 1: Enrolled: 4 fingerprint views.", "Finger 2: Enrolled: 4 fingerprint views.",
            "Finger 3: Enrolled: 4 fingerprint views.", "Finger 5: Partially enrolled: 2 of 4 fingerprint views.",
            "Space for 6 additional fingers.",
        ])
        hosts = HostList(identifiers: ["a1b2c3d4e5f60718", "0123456789abcdef"], capacity: 8, local: "a1b2c3d4e5f60718")
        events = DeviceEvent.parse([
            "LOG ms=155 event=task_started value=0", "LOG ms=420 event=usb_attached value=0",
            "LOG ms=910 event=sensor_probe_ok value=14",
            "LOG ms=61200 event=touch_detected value=0", "LOG ms=61650 event=finger_matched value=5",
            "LOG ms=61660 event=hid_requested value=5", "LOG ms=61790 event=hid_response value=0",
            "LOG ms=61800 event=hid_typing value=5", "LOG ms=62210 event=hid_typed value=5",
            "LOG ms=1830100 event=touch_detected value=0", "LOG ms=1830700 event=finger_no_match value=0",
            "LOG ms=1834000 event=touch_detected value=0", "LOG ms=1834500 event=finger_matched value=1",
            "LOG ms=1834510 event=hid_requested value=1", "LOG ms=1834650 event=hid_response value=0",
            "LOG ms=1834660 event=hid_typing value=1", "LOG ms=1835100 event=hid_typed value=1",
        ])
        switch scene {
        case "prompt":
            touchPrompt = TouchPrompt(title: "Save 3 settings", detail: "Touch the sensor with an enrolled finger.")
        case "approved":
            touchPrompt = TouchPrompt(title: "Save 3 settings", detail: "", phase: .approved)
        case "enroll":
            var progress = EnrollmentProgress(finger: 4)
            progress.completedScans = 5
            progress.phase = .touch(view: 3, second: true)
            enrollment = progress
        case "setup":
            setupRequest = .some(nil)
        default:
            break
        }
    }
}
#endif
