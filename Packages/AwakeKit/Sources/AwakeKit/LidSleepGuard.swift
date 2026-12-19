import EyrieCore
import Foundation

/// Privileged side of the lid mode. Injected, so tests never reach the real
/// setting.
protocol LidSleepBackend: Sendable {
    /// Whether the two `pmset` commands may run without a password.
    func isAuthorized() async -> Bool
    /// Clears a setting an earlier run left behind. False when it couldn't.
    func reconcile() async -> Bool
    /// Turns lid sleep off and returns the lease once the setting is confirmed.
    func acquire(sleepOnRelease: Bool) async -> Result<any LidSleepLease, LidAwakeIssue>
    /// Shows the macOS administrator dialog. Eyrie never sees the password.
    func installPermission() async -> LidPermissionResult
    func removePermission() async -> LidPermissionResult
}

enum LidPermissionResult: Sendable, Equatable {
    case done
    case cancelled
    case failed
}

/// Lid sleep stays off only while the lease is alive and fed.
protocol LidSleepLease: Sendable {
    var isAlive: Bool { get }
    func beat(sleepOnRelease: Bool)
    /// True once normal sleep is confirmed restored.
    func release(sleepOnRelease: Bool) async -> Bool
    /// Same, for app termination: blocks the caller, never longer than `timeout`.
    func releaseBlocking(sleepOnRelease: Bool, timeout: TimeInterval) -> Bool
}

/// Production backend: a sudoers rule for exactly two commands, plus the guard
/// process that uses it.
struct SudoLidSleepBackend: LidSleepBackend {
    static let sudoersPath = "/etc/sudoers.d/eyrie-lid-sleep"
    static let removalCommand = "sudo rm \(sudoersPath)"

    /// Longest silence from Eyrie before the guard restores normal sleep.
    static let leaseSeconds = 30

    var directory: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appending(path: "Eyrie", directoryHint: .isDirectory)
    var systemCommands = LidSleepGuardScript.systemCommands
    var lease = Self.leaseSeconds
    /// Seconds to wait for another guard (e.g. of a crashed run) to finish.
    var lockWait = 5

    // MARK: Permission

    func isAuthorized() async -> Bool {
        guard FileManager.default.fileExists(atPath: Self.sudoersPath) else { return false }
        for value in ["0", "1"] {
            // -k ignores a cached password, so only a NOPASSWD rule passes.
            let result = try? await ProcessRunner.run(
                "/usr/bin/sudo",
                arguments: ["-k", "-n", "-l", "/usr/bin/pmset", "-a", "disablesleep", value]
            )
            guard result?.terminationStatus == 0 else { return false }
        }
        return true
    }

    /// `#<uid>` instead of a user name: digits can't inject sudoers syntax.
    static func sudoersRule(uid: uid_t) -> String {
        "#\(uid) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1"
    }

    /// Runs as root. The content is fixed and staged inside the root-owned
    /// directory, so no user-writable file is ever trusted; sudo ignores the
    /// staged name because it contains a dot.
    static func installScript(uid: uid_t) -> String {
        """
        set -e
        umask 077
        staged=/etc/sudoers.d/.eyrie-lid-sleep.staged
        trap '/bin/rm -f "$staged"' EXIT
        /bin/rm -f "$staged"
        /usr/bin/printf '%s\\n' '\(sudoersRule(uid: uid))' > "$staged"
        /usr/sbin/chown root:wheel "$staged"
        /bin/chmod 0440 "$staged"
        /usr/sbin/visudo -cf "$staged"
        /bin/mv -f "$staged" \(sudoersPath)
        """
    }

    func installPermission() async -> LidPermissionResult {
        let result = await runAsAdministrator(
            Self.installScript(uid: getuid()),
            prompt: "Eyrie wants to allow turning lid sleep off and on without asking each time."
        )
        guard result == .done else { return result }
        return await isAuthorized() ? .done : .failed
    }

    func removePermission() async -> LidPermissionResult {
        // Without the rule Eyrie can't clear a leftover setting any more.
        guard await reconcile() else { return .failed }
        return await runAsAdministrator(
            "/bin/rm -f \(Self.sudoersPath)",
            prompt: "Eyrie wants to remove its permission to control lid sleep."
        )
    }

    private func runAsAdministrator(_ script: String, prompt: String) async -> LidPermissionResult {
        let result = try? await ProcessRunner.run(
            "/usr/bin/osascript",
            arguments: [
                "-e", "on run argv",
                "-e", "do shell script (item 1 of argv) with prompt (item 2 of argv) with administrator privileges",
                "-e", "end run",
                "--", script, prompt,
            ],
            timeout: .seconds(300) // a person is typing a password
        )
        guard let result else { return .failed }
        if result.terminationStatus == 0 { return .done }
        return result.standardError.contains("-128") ? .cancelled : .failed
    }

    // MARK: Guard process

    var markerURL: URL { directory.appending(path: "lid-sleep.owned") }

    func guardArguments(mode: String, lockWait: Int) -> [String] {
        [
            "-k", "-s", "-t", String(lockWait), directory.appending(path: "lid-sleep.lock").path,
            "/bin/bash", "-c", systemCommands + "\n" + LidSleepGuardScript.body,
            "eyrie-lid-guard", mode, markerURL.path, String(lease),
        ]
    }

    func reconcile() async -> Bool {
        guard FileManager.default.fileExists(atPath: markerURL.path) else { return true }
        let result = try? await ProcessRunner.run(
            "/usr/bin/lockf",
            arguments: guardArguments(mode: "reconcile", lockWait: lockWait),
            timeout: .seconds(30)
        )
        // A busy lock means a live guard owns the marker and will clear it.
        return result?.terminationStatus == 0 || result?.terminationStatus == EX_TEMPFAIL
    }

    func acquire(sleepOnRelease: Bool) async -> Result<any LidSleepLease, LidAwakeIssue> {
        guard await isAuthorizedForAcquire() else { return .failure(.notAuthorized) }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let process = LidSleepGuardProcess(
            arguments: guardArguments(mode: "hold", lockWait: lockWait),
            sleepOnRelease: sleepOnRelease
        ) else { return .failure(.commandFailed) }
        return await process.waitUntilHolding(timeout: TimeInterval(lockWait) + 15)
    }

    /// Tests run the guard against fake commands, where sudo plays no part.
    private func isAuthorizedForAcquire() async -> Bool {
        guard systemCommands == LidSleepGuardScript.systemCommands else { return true }
        return await isAuthorized()
    }
}

/// App-side handle of the guard. `ProcessRunner` is one-shot by design; this
/// child must outlive a crash of Eyrie, so it is owned here.
///
/// `@unchecked Sendable`: mutable state is guarded by `condition`, and `process`
/// is only touched before `init` returns.
final class LidSleepGuardProcess: LidSleepLease, @unchecked Sendable {
    private let condition = NSCondition()
    private var lines: Set<String> = []
    private var reachedEOF = false
    private var exitStatus: Int32?
    private var isInputOpen = true

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()

    init?(arguments: [String], sleepOnRelease: Bool) {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/lockf")
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // Writing to a dead guard must be an error, not a SIGPIPE that kills Eyrie.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        process.terminationHandler = { [self] child in
            update { exitStatus = child.terminationStatus }
        }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            return nil
        }
        beat(sleepOnRelease: sleepOnRelease)
        Thread.detachNewThread { [self] in readOutput() }
    }

    var isAlive: Bool {
        condition.withLock { exitStatus == nil && !reachedEOF && !lines.contains("released") }
    }

    func beat(sleepOnRelease: Bool) {
        send("beat \(sleepOnRelease ? 1 : 0)\n", thenClose: false)
    }

    func release(sleepOnRelease: Bool) async -> Bool {
        await offMain { self.releaseBlocking(sleepOnRelease: sleepOnRelease, timeout: 20) }
    }

    func releaseBlocking(sleepOnRelease: Bool, timeout: TimeInterval) -> Bool {
        send("off \(sleepOnRelease ? 1 : 0)\n", thenClose: true)
        wait(timeout: timeout) { self.lines.contains("released") || self.isFinished }
        return condition.withLock { lines.contains("released") }
    }

    func waitUntilHolding(timeout: TimeInterval) async -> Result<any LidSleepLease, LidAwakeIssue> {
        await offMain {
            self.wait(timeout: timeout) { self.lines.contains("on") || self.isFinished }
            let (lines, status) = self.condition.withLock { (self.lines, self.exitStatus) }
            if lines.contains("on") { return .success(self) }
            // EOF makes a guard that is merely slow undo whatever it did.
            self.send("", thenClose: true)
            if lines.contains("stuck") { return .failure(.restoreFailed) }
            if lines.contains("foreign") { return .failure(.alreadyDisabledElsewhere) }
            if status == EX_TEMPFAIL { return .failure(.busy) }
            return .failure(.commandFailed)
        }
    }

    // MARK: Plumbing

    /// Call with `condition` held.
    private var isFinished: Bool { reachedEOF && exitStatus != nil }

    private func update(_ change: () -> Void) {
        condition.withLock {
            change()
            condition.broadcast()
        }
    }

    private func wait(timeout: TimeInterval, until done: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: timeout)
        condition.withLock {
            while !done(), condition.wait(until: deadline) {}
        }
    }

    private func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }

    private func send(_ text: String, thenClose: Bool) {
        condition.withLock {
            guard isInputOpen else { return }
            let bytes = Array(text.utf8)
            _ = write(input.fileHandleForWriting.fileDescriptor, bytes, bytes.count)
            if thenClose {
                isInputOpen = false
                try? input.fileHandleForWriting.close()
            }
        }
    }

    private func readOutput() {
        var pending = ""
        var buffer = [UInt8](repeating: 0, count: 256)
        while true {
            let count = read(output.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            pending += String(decoding: buffer[..<count], as: UTF8.self)
            let parts = pending.split(separator: "\n", omittingEmptySubsequences: false)
            pending = String(parts.last ?? "")
            let complete = parts.dropLast().map(String.init)
            update { lines.formUnion(complete) }
        }
        update { reachedEOF = true }
    }
}
