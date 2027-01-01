import Foundation
import Security

struct CLIError: LocalizedError, Sendable {
    let message: String
    let status: Int32

    var errorDescription: String? { message }
}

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

    /// Must match the requirement pinned in build-app.sh.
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

    /// Queued behind any running command, because the serial port is exclusive.
    func run(
        _ arguments: [String],
        input: String? = nil,
        onLine: @escaping @MainActor (String) -> Void = { _ in }
    ) async throws -> ProcessOutput {
        try await queue.enqueue { [self] in
            try await execute(arguments, input: input, onLine: onLine)
        }
    }

    /// Skips the queue: only for commands that never touch the device.
    func runDetached(_ arguments: [String]) async throws -> ProcessOutput {
        try await execute(arguments, input: nil, onLine: { _ in })
    }

    private func execute(
        _ arguments: [String],
        input: String?,
        onLine: @escaping @MainActor (String) -> Void
    ) async throws -> ProcessOutput {
        // Checked per command: the app can be replaced while one is queued.
        guard verify(executable) else {
            throw CLIError(message: "Cannot verify the bundled CLI. Reinstall tinyTouch.", status: 1)
        }

        let result = try await Subprocess.run(
            executable, arguments, input: input, environment: Self.childEnvironment, onLine: onLine
        )
        // Checked first: a command that beat the interrupt did change the device.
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
