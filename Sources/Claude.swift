import Foundation
import Security

/// Splits a pipe's output into JSON lines.
private final class LineReader {
    private var buffer = Data()
    func feed(_ data: Data, _ each: ([String: Any]) -> Void) {
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { each(obj) }
        }
    }
}

/// Starts Claude Code, and nothing else. The app's microphone and system-audio permissions pass to every process it
/// starts, so a swapped or unsigned binary must not run. Each start is checked on the process itself: it is started
/// suspended, its running code is checked against Claude Code's requirement (Config.claudeRequirement), and only then
/// is it let go. Checking the process rather than the file means a file swapped between a check and the start can't
/// slip through. The check takes ~20 ms.
enum ClaudeBinary {
    private static let requirement: SecRequirement? = {
        var r: SecRequirement?
        return SecRequirementCreateWithString(Config.claudeRequirement as CFString, [], &r) == errSecSuccess ? r : nil
    }()

    /// A checked `claude` process, still suspended. Call `resume()` once its output is being read.
    static func launch(_ arguments: [String], candidates: [String] = Config.claudeCandidates) throws -> ClaudeProcess {
        let found = candidates.filter { FileManager.default.fileExists(atPath: $0) }
        guard !found.isEmpty else {
            throw CaptureError("Claude Code isn't installed. Install it with Anthropic's native installer and sign in.")
        }
        var lastError: Error?
        for candidate in found {
            do { return try start(URL(fileURLWithPath: candidate).resolvingSymlinksInPath().path, arguments) }
            catch { lastError = error }
        }
        throw lastError!
    }

    private static func start(_ path: String, _ arguments: [String]) throws -> ClaudeProcess {
        guard let requirement else { throw CaptureError("couldn't read Claude Code's signing requirement") }
        let input = Pipe(), output = Pipe()
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, input.fileHandleForReading.fileDescriptor, 0)
        posix_spawn_file_actions_adddup2(&actions, output.fileHandleForWriting.fileDescriptor, 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addchdir(&actions, Config.tempDir)
        var attrs: posix_spawnattr_t?
        posix_spawnattr_init(&attrs)
        defer { posix_spawnattr_destroy(&attrs) }
        // Suspended until checked; none of the app's other descriptors; default signal handling (the app ignores
        // SIGPIPE, and that would otherwise carry over).
        posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_CLOEXEC_DEFAULT
                                               | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        var all = sigset_t(), none = sigset_t()
        sigfillset(&all)
        sigemptyset(&none)
        posix_spawnattr_setsigdefault(&attrs, &all)
        posix_spawnattr_setsigmask(&attrs, &none)
        let argv = ([path] + arguments).map { strdup($0) } + [nil]
        let envp = childEnvironment().map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, path, &actions, &attrs, argv, envp)
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        guard rc == 0 else { throw CaptureError("couldn't start \(path) (\(String(cString: strerror(rc))))") }
        var code: SecCode?
        var status = SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code)
        if status == errSecSuccess, let code { status = SecCodeCheckValidity(code, [], requirement) }
        guard status == errSecSuccess else {
            kill(pid, SIGKILL)
            var ignored: Int32 = 0
            waitpid(pid, &ignored, 0)
            throw CaptureError("\(path) isn't Claude Code signed by Anthropic (\(status)), so it was stopped before it "
                + "ran. Install Claude Code with Anthropic's native installer.")
        }
        return ClaudeProcess(pid: pid, stdin: input.fileHandleForWriting, stdout: output.fileHandleForReading)
    }
}

/// A `claude` process started by ClaudeBinary. It is reaped on the main queue when it exits.
final class ClaudeProcess {
    let pid: pid_t
    let stdin: FileHandle
    let stdout: FileHandle
    /// Exit code, or signal number. Called on the main queue.
    var onExit: ((Int32) -> Void)?
    private(set) var running = true
    private var source: DispatchSourceProcess?

    fileprivate init(pid: pid_t, stdin: FileHandle, stdout: FileHandle) {
        self.pid = pid
        self.stdin = stdin
        self.stdout = stdout
    }

    /// Lets the checked process run. Its exit is watched first, so a quick exit isn't missed.
    func resume() {
        let s = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        s.setEventHandler { [self] in // keeps this object until the process has exited
            var status: Int32 = 0
            waitpid(pid, &status, 0)
            running = false
            source?.cancel()
            source = nil
            onExit?(status & 0x7f == 0 ? (status >> 8) & 0xff : status & 0x7f)
        }
        s.resume()
        source = s
        kill(pid, SIGCONT)
    }

    /// SIGTERM, then SIGKILL if it hasn't quit within 3 s (a hung process may ignore SIGTERM).
    func terminate() {
        guard running else { return }
        kill(pid, SIGTERM)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
            if running { log("claude: didn't quit; killing it"); kill(pid, SIGKILL) }
        }
    }
}

/// One headless Claude conversation for a call, fed through stdin as stream-json. Every callback runs on the main
/// queue.
///
/// It reads other people's speech, so it gets no connectors, files, shell or settings. With web on it gets exactly
/// two tools: web search, and opening pages, which the permission rules limit to the trusted sites (plus a few
/// documentation sites Claude Code always allows). Every turn must start with an init event listing only those tools;
/// if one lists anything else, or none comes (say, after a Claude Code update), the session stops itself.
final class ClaudeSession {
    var onReady: (() -> Void)?
    /// Final text of each turn, or an error string.
    var onResult: ((String?, String?) -> Void)?
    var onToolUse: ((_ id: String, _ name: String, _ input: [String: Any]) -> Void)?
    var onToolResult: ((_ toolUseID: String, _ content: Any?, _ isError: Bool) -> Void)?
    /// The process exited, or the session stopped itself for a reason a restart wouldn't fix.
    var onExit: ((_ reason: String, _ restartable: Bool) -> Void)?
    private(set) var ready = false

    private let settings: Settings
    private var process: ClaudeProcess?
    private var stdin: FileHandle?
    private let reader = LineReader()
    private var sawInit = false

    init(settings: Settings) { self.settings = settings }

    private var expectedTools: Set<String> { settings.usesWeb ? ["WebSearch", "WebFetch"] : [] }

    /// The arguments for a call session: no settings, hooks, plugins, connectors or saved sessions of the user's, and
    /// either no tools or exactly web search and opening pages on the trusted sites.
    static func arguments(settings: Settings, systemPrompt: String) -> [String] {
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--model", settings.modelName, "--effort", settings.effortLevel,
                    "--permission-mode", "dontAsk", // anything not explicitly allowed is refused
                    "--no-session-persistence", // nothing from the call is saved by claude
                    "--setting-sources", "", // none of the user's settings, hooks, plugins or instructions
                    "--strict-mcp-config", "--mcp-config", #"{"mcpServers":{}}"#, // no connectors
                    "--system-prompt", systemPrompt]
        if settings.usesWeb {
            args += ["--tools", "WebSearch,WebFetch", "--allowedTools", "WebSearch"] + settings.fetchRules
        } else {
            args += ["--tools", ""]
        }
        return args
    }

    func start(systemPrompt: String) throws {
        let p = try ClaudeBinary.launch(Self.arguments(settings: settings, systemPrompt: systemPrompt))
        p.stdout.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty else { return }
            DispatchQueue.main.async { self?.reader.feed(data) { self?.handle($0) } }
        }
        p.onExit = { [weak self, weak p] status in
            p?.stdout.readabilityHandler = nil
            self?.onExit?("exited (\(status))", true)
        }
        p.resume()
        process = p
        stdin = p.stdin
        DispatchQueue.main.async { [weak self] in
            guard let self, self.process != nil else { return }
            self.ready = true
            self.onReady?()
        }
    }

    private func handle(_ ev: [String: Any]) {
        switch ev["type"] as? String {
        case "system" where ev["subtype"] as? String == "init":
            // A missing or renamed tool list fails closed too.
            guard let tools = ev["tools"] as? [String], Set(tools).isSubset(of: expectedTools) else {
                log("claude: the call session was given unexpected tools; stopping it")
                let exit = onExit
                stop()
                exit?("it was given tools it shouldn't have", false)
                return
            }
            sawInit = true
        case "assistant":
            guard let msg = ev["message"] as? [String: Any], let content = msg["content"] as? [[String: Any]] else { return }
            for c in content where c["type"] as? String == "tool_use" {
                onToolUse?(c["id"] as? String ?? "", c["name"] as? String ?? "", c["input"] as? [String: Any] ?? [:])
            }
        case "user":
            guard let msg = ev["message"] as? [String: Any], let content = msg["content"] as? [[String: Any]] else { return }
            for c in content where c["type"] as? String == "tool_result" {
                onToolResult?(c["tool_use_id"] as? String ?? "", c["content"], c["is_error"] as? Bool == true)
            }
        case "result":
            guard sawInit else { // a turn whose tools weren't checked
                log("claude: a turn came without its init event; stopping the session")
                let exit = onExit
                stop()
                exit?("its tools couldn't be checked", false)
                return
            }
            sawInit = false
            let isError = ev["is_error"] as? Bool == true
            let text = ev["result"] as? String
            let cost = (ev["total_cost_usd"] as? Double).map { String(format: ", $%.3f so far at API prices", $0) } ?? ""
            log("claude: turn done in \(ev["duration_ms"] as? Int ?? -1) ms\(isError ? " (error)" : "")\(cost)")
            onResult?(isError ? nil : text, isError ? (text ?? "error") : nil)
        default:
            break
        }
    }

    func send(_ text: String) {
        guard ready else { log("claude: send before ready, dropped"); return }
        let msg: [String: Any] = ["type": "user",
                                  "message": ["role": "user", "content": [["type": "text", "text": text]]]]
        guard let data = try? JSONSerialization.data(withJSONObject: msg) else { return }
        do { try stdin?.write(contentsOf: data + Data([0x0A])) } catch { log("claude: write failed: \(error)") }
    }

    func stop() {
        onExit = nil; onResult = nil; onReady = nil; onToolUse = nil; onToolResult = nil
        try? stdin?.close()
        stdin = nil
        process?.terminate()
        process = nil
        ready = false
    }
}
