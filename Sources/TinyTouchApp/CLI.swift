import Foundation
import Security

struct CLIError: LocalizedError, Sendable {
    let message: String
    let status: Int32

    var errorDescription: String? { message }
}

/// Runs the `tinytouch` CLI bundled in the app, or an installed one during development.
/// The CLI owns the serial protocol, the HID helper lease, and Keychain access, so the
/// app never opens the port itself.
final class CLI: Sendable {
    static let bundled = Bundle.main.bundleURL
        .appendingPathComponent("Contents/Resources/tinytouch/tinytouch")
    #if DEBUG
    static let searchPaths = [
        "\(NSHomeDirectory())/.local/bin/tinytouch",
        "/opt/homebrew/bin/tinytouch",
        "/usr/local/bin/tinytouch",
    ]
    #endif

    let executable: URL
    private let queue = SerialQueue()

    private let verify: @Sendable (URL) -> Bool

    init(executable: URL, verify: @escaping @Sendable (URL) -> Bool = CLI.trusted) {
        self.verify = verify
        self.executable = executable
    }

    var isBundled: Bool { executable.path == Self.bundled.path }

    static func locate() -> CLI? {
        #if DEBUG
        let fm = FileManager.default
        for path in [bundled.path] + searchPaths where fm.isExecutableFile(atPath: path) {
            return CLI(executable: URL(fileURLWithPath: path), verify: { _ in true })
        }
        return nil
        #else
        return trusted(bundled) ? CLI(executable: bundled) : nil
        #endif
    }

    /// Match the identifier and signing team pinned by build-app.sh.
    static func trusted(_ url: URL) -> Bool {
        var app: SecCode?
        var appCode: SecStaticCode?
        var info: CFDictionary?
        let flags = SecCSFlags()
        guard url == bundled, FileManager.default.isExecutableFile(atPath: url.path),
              SecCodeCopySelf(flags, &app) == errSecSuccess, let app,
              SecCodeCopyStaticCode(app, flags, &appCode) == errSecSuccess, let appCode,
              SecCodeCopySigningInformation(appCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
        else { return false }
        return validSignature(url, team: team)
    }

    static func validSignature(_ url: URL, team: String) -> Bool {
        let flags = SecCSFlags()
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil,
              SecStaticCodeCreateWithPath(url as CFURL, flags, &code) == errSecSuccess, let code
        else { return false }
        let rule = #"identifier "com.tinytouch.cli" and anchor apple generic and certificate leaf[subject.OU] = "\#(team)""#
        guard SecRequirementCreateWithString(rule as CFString, flags, &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess
    }

    static var childEnvironment: [String: String] {
        [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": NSHomeDirectory(), "USER": NSUserName(), "LOGNAME": NSUserName(),
            "TMPDIR": NSTemporaryDirectory(), "LANG": "en_US.UTF-8",
            "NO_COLOR": "1", "TERM": "dumb", "PYTHONUNBUFFERED": "1",
        ]
    }

    /// Runs one CLI command after any command already in flight finishes.
    /// The device serial port is exclusive, so commands never overlap.
    /// `onLine` has seen every output line, in order, by the time this returns.
    func run(
        _ arguments: [String],
        input: String? = nil,
        onLine: @escaping @MainActor (String) -> Void = { _ in }
    ) async throws -> ProcessOutput {
        try await queue.enqueue { [self] in
            try await execute(arguments, input: input, onLine: onLine)
        }
    }

    /// Runs a command that does not touch the device and may skip the queue.
    func runDetached(_ arguments: [String]) async throws -> ProcessOutput {
        try await execute(arguments, input: nil, onLine: { _ in })
    }

    private func execute(
        _ arguments: [String],
        input: String?,
        onLine: @escaping @MainActor (String) -> Void
    ) async throws -> ProcessOutput {
        // Recheck queued commands too, including after an app replacement.
        guard verify(executable) else {
            throw CLIError(message: "Cannot verify the bundled CLI. Reinstall tinyTouch.", status: 1)
        }

        // Cancelling sends SIGINT, which lets the CLI run its own cleanup, e.g.
        // removing a partial enrollment; it then exits with status 130.
        let result = try await Subprocess.run(
            executable, arguments, input: input, environment: Self.childEnvironment, onLine: onLine
        )
        // A command that finished before the interrupt landed changed the device,
        // so it counts as done rather than cancelled.
        if result.status == 0 { return result }
        if Task.isCancelled || result.status == 130 { throw CancellationError() }
        throw CLIError(message: Self.errorMessage(from: result), status: result.status)
    }

    private static func errorMessage(from result: ProcessOutput) -> String {
        let candidates = result.stderr.split(whereSeparator: \.isNewline).map(String.init)
            + result.lines
        if let line = candidates.first(where: { $0.hasPrefix("Error: ") }) {
            return String(line.dropFirst("Error: ".count))
        }
        let text = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "tinytouch exited with status \(result.status)." : text
    }
}

private actor SerialQueue {
    private var tail: Task<Void, Never>?

    func enqueue<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = tail
        let task = Task<T, Error> {
            await previous?.value
            try Task.checkCancellation()
            return try await operation()
        }
        tail = Task { _ = try? await task.value }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}
