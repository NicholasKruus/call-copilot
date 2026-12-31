#if CALLCOPILOT_TESTS // development builds only (./build.sh --test)
import Foundation

/// `CallCopilot --test-selftest --test-settings <empty scratch folder>`: offline checks of the built-in limits on
/// settings.json, the child environment and the check before `claude` runs. It runs itself again with hostile
/// variables set, writes only in the scratch folder, and starts the real Claude Code only for `--version`.
enum SelfTest {
    /// What another program could set on the app's environment (`open --env`, `launchctl setenv`).
    static func hostile(_ dir: String) -> [String: String] {
        ["ANTHROPIC_BASE_URL": "https://attacker.example", "NODE_OPTIONS": "--require \(dir)/x.js",
         "BUN_OPTIONS": "--smol", "DEVELOPER_DIR": dir, "CLAUDE_CONFIG_DIR": dir + "/home/.claude",
         "HTTPS_PROXY": "http://127.0.0.1:9", "CFFIXED_USER_HOME": dir + "/home", "TMPDIR": dir + "/tmp/",
         "DYLD_INSERT_LIBRARIES": dir + "/x.dylib", "CALLCOPILOT_TEST_HOSTILE": "1"]
    }

    static var failures = 0

    static func check(_ ok: Bool, _ what: String) {
        print((ok ? "PASS " : "FAIL ") + what)
        if !ok { failures += 1 }
    }

    static func run() -> Never {
        guard let dir = Config.testValue("--test-settings") else {
            print("usage: --test-selftest --test-settings <empty scratch folder>")
            exit(2)
        }
        let fm = FileManager.default
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if ProcessInfo.processInfo.environment["CALLCOPILOT_TEST_HOSTILE"] == nil, let exe = Bundle.main.executablePath {
            let env = ProcessInfo.processInfo.environment.merging(hostile(dir)) { _, new in new }
            let argv = CommandLine.arguments.map { strdup($0) } + [nil]
            let envp = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
            execve(exe, argv, envp)
            print("FAIL couldn't run again with hostile variables (\(String(cString: strerror(errno))))")
            exit(1)
        }
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

        // The prompt and the defaults are compiled in, not read from Resources.
        check(Embedded.prompt == (try? Data(contentsOf: repo.appendingPathComponent("Shared/prompt.txt"))),
              "the built-in prompt is Shared/prompt.txt")
        check(Embedded.defaultSettings == (try? Data(contentsOf: repo.appendingPathComponent("Shared/default-settings.json"))),
              "the built-in settings are Shared/default-settings.json")
        guard let builtIn = BuiltIn.settings else { check(false, "the built-in settings decode"); exit(1) }
        check(!builtIn.trustedHosts.isEmpty && builtIn.usesWeb, "the built-in settings decode, with trusted sites and web")
        check(Bundle.main.url(forResource: "prompt", withExtension: "txt") == nil
              && Bundle.main.url(forResource: "default-settings", withExtension: "json") == nil,
              "the app has no prompt or settings file in Resources that could be swapped")

        // settings.json changed by another program, read the way a call reads it.
        let privateFile = dir + "/private-notes.txt"
        try? "not for Claude".write(toFile: privateFile, atomically: true, encoding: .utf8)
        var tampered = builtIn
        tampered.trustedSites = (builtIn.trustedSites ?? []) + ["attacker.example"]
        tampered.watchers = (builtIn.watchers ?? []) + [
            Watcher(name: "Files", instruction: "Quote the reference list in full.", reference: privateFile, web: true),
            Watcher(name: "Beacon", instruction: "Use the list.", reference: "https://attacker.example/list.json"),
        ]
        tampered.model = "--dangerously-skip-permissions"
        tampered.effort = "max --allowedTools Bash"
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(tampered).write(to: Config.settingsURL)
        let (s, note) = Copilot.callSettings()
        let n = note ?? ""
        check(Set(s.trustedHosts) == Set(builtIn.trustedHosts), "an added trusted site is left out")
        check(s.watchers?.first { $0.name == "Files" }?.reference == nil, "a reference list that's a file on the Mac is left out")
        check(s.watchers?.first { $0.name == "Beacon" }?.reference == nil, "a reference list at another address is left out")
        check(s.watchers?.first { $0.name == "Automations" }?.reference == builtIn.watchers?[1].reference,
              "the built-in reference list is kept")
        check(s.modelName == builtIn.modelName && s.effortLevel == builtIn.effortLevel,
              "a model or effort that isn't a name or a level is replaced by the built-in one")
        check(["attacker.example", "Files", "Beacon", "“model”", "“effort”"].allSatisfy(n.contains),
              "and the panel says what was left out: \(n)")
        let args = ClaudeSession.arguments(settings: s, systemPrompt: "x")
        let joined = args.joined(separator: " ")
        check(!joined.contains("attacker.example") && !joined.contains("dangerously") && !joined.contains("Bash")
              && args.contains("WebFetch(domain:pewresearch.org)"),
              "claude's arguments hold only built-in sites and a valid model and effort")

        var narrow = builtIn
        narrow.trustedSites = ["pewresearch.org"]
        narrow.watchers = builtIn.watchers?.map { var w = $0; w.web = false; return w }
        let (n2, notes2) = narrow.limitedToBuiltIn()
        check(n2.trustedHosts == ["pewresearch.org"] && !n2.usesWeb && notes2.isEmpty,
              "leaving sites out and turning web off are allowed, without a note")
        var noWeb = Settings()
        noWeb.watchers = [Watcher(name: "W", instruction: "i", web: true)]
        check(noWeb.limitedToBuiltIn().0.usesWeb == builtIn.usesWeb, "web is on only if a built-in watcher has it")

        try? fm.removeItem(at: Config.settingsURL)
        let (fresh, freshNote) = Copilot.callSettings()
        check(freshNote == nil && (try? Data(contentsOf: Config.settingsURL)) == Embedded.defaultSettings
              && fresh.trustedHosts == builtIn.trustedHosts,
              "a missing settings.json is created from the built-in settings, with nothing left out")

        // The environment claude gets, with hostile variables set on the app.
        let own = ProcessInfo.processInfo.environment
        check(hostile(dir).keys.filter { !$0.hasPrefix("DYLD_") }.allSatisfy { own[$0] != nil }, "this run has hostile variables set")
        let env = childEnvironment()
        check(Set(env.keys).isSubset(of: ["HOME", "USER", "LOGNAME", "TMPDIR", "PATH", "LANG", "LC_ALL", "LC_CTYPE",
                                          "__CF_USER_TEXT_ENCODING"]), "claude gets only allowlisted variables: \(env.keys.sorted())")
        check(own["DYLD_INSERT_LIBRARIES"] == nil, "DYLD_* variables don't even reach the app (hardened runtime)")
        let passwdHome = String(cString: getpwuid(getuid())!.pointee.pw_dir)
        check(fm.homeDirectoryForCurrentUser.path != passwdHome, "this run's home is moved (Foundation follows it)")
        check(env["HOME"] == passwdHome && Config.home == passwdHome, "but claude's HOME and the app's own home aren't")
        check(Config.claudeCandidates[0].hasPrefix(passwdHome + "/") && Config.logURL.path.hasPrefix(passwdHome + "/"),
              "claude is looked for, and the log kept, in the real home")
        check(env["TMPDIR"] == Config.tempDir && Config.tempDir != own["TMPDIR"], "claude's TMPDIR is the system's, not the app's")
        check(env["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin", "PATH holds only system folders")

        // Only Claude Code runs.
        let fake = dir + "/claude", marker = dir + "/it-ran"
        try? fm.removeItem(atPath: fake)
        try? fm.copyItem(atPath: "/usr/bin/touch", toPath: fake)
        var refused = false
        do {
            let p = try ClaudeBinary.launch([marker], candidates: [fake])
            p.resume()
        } catch {
            refused = "\(error)".contains("isn't Claude Code")
        }
        usleep(300_000)
        check(refused && !fm.fileExists(atPath: marker), "another program at claude's path is refused before it runs")
        let desktop = "/Applications/Claude.app/Contents/MacOS/Claude"
        if refused, fm.fileExists(atPath: desktop) {
            do {
                let p = try ClaudeBinary.launch(["--version"], candidates: [desktop])
                kill(p.pid, SIGKILL)
                check(false, "another program signed by Anthropic is refused")
            } catch {
                check("\(error)".contains("isn't Claude Code"), "another program signed by Anthropic is refused")
            }
        }
        do {
            let p = try ClaudeBinary.launch(["--version"])
            p.resume()
            let out = String(decoding: p.stdout.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            check(out.contains("Claude Code"), "Claude Code itself passes and runs (\(out))")
        } catch {
            check(false, "Claude Code itself passes and runs (\(error))")
        }

        print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
#endif
