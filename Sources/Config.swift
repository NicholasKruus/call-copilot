import Foundation

enum Config {
    /// Your home folder, from the user database. Not $HOME or CFFIXED_USER_HOME: any program can start the app with
    /// those set (`open --env`), and they would move where it reads its settings, looks for `claude` and points
    /// claude's own home.
    static let home = String(cString: getpwuid(getuid())!.pointee.pw_dir)
    /// Your private temporary folder as the system assigns it, not $TMPDIR, for the same reason.
    static let tempDir: String = {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let n = confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count)
        precondition(n > 0 && n <= buf.count, "no temporary folder for this user")
        return String(cString: buf)
    }()

    /// Where Claude Code's native installer and Homebrew put `claude`. The first that is Claude Code signed by
    /// Anthropic is used (ClaudeBinary), because anything the app starts inherits its microphone and system-audio
    /// permissions.
    static let claudeCandidates = [home + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
    /// Claude Code's own designated requirement: its identifier, signed with Anthropic's Developer ID. Anything else,
    /// including Anthropic's other apps, is refused.
    static let claudeRequirement = #"identifier "com.anthropic.claude-code" and anchor apple generic"#
        + #" and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13]"#
        + #" and certificate leaf[subject.OU] = "Q6L2SF6YDW""#

    /// The user's watchers and options (Settings.swift, limited by BuiltIn.swift). Created from the built-in settings
    /// on first launch.
    static let settingsURL: URL = {
        #if CALLCOPILOT_TESTS
        if let dir = testValue("--test-settings") { return URL(fileURLWithPath: dir).appendingPathComponent("settings.json") }
        #endif
        return URL(fileURLWithPath: home + "/Library/Application Support/Call Copilot/settings.json")
    }()

    /// Seconds between transcript chunks sent to Claude. A typed ask goes at once.
    static let sendInterval: TimeInterval = 12
    /// A Claude turn that hasn't answered by then is treated as stuck, and the session is restarted.
    static let turnTimeout: TimeInterval = 90
    static let askTimeout: TimeInterval = 150
    /// Restarts allowed per call before giving up and showing an error.
    static let maxSessionRestarts = 3
    /// A session stops once no call app has used the mic for this long (generous, because a call app may
    /// briefly release the mic on a device switch or reconnect).
    static let callEndGrace: TimeInterval = 60
    /// A session stops after this long with no speech from either side.
    static let silenceStop: TimeInterval = 10 * 60
    /// "Them" delivering only exact zeros this long while the call app plays audio suggests the tap is dead (or the
    /// other side is silent, which is why the note is worded as a question and clears itself).
    static let deadTapAfter: TimeInterval = 60

    /// Apps whose microphone use means "on a call". Matched as bundle-ID prefixes, so helper processes count.
    /// "Them" is tapped from the processes of whichever of these are using the mic.
    static let callApps: [(prefix: String, name: String)] = [
        ("us.zoom", "Zoom"),
        ("com.google.Chrome", "Chrome"),
        ("app.zen-browser", "Zen"),
        ("org.mozilla.firefox", "Firefox"),
        ("org.mozilla.plugincontainer", "Firefox"),
        ("com.microsoft.teams", "Teams"),
        ("com.tinyspeck.slackmacgap", "Slack"),
        ("com.apple.FaceTime", "FaceTime"),
        ("com.apple.avconferenced", "FaceTime"),
        ("com.granola.app", "Granola"),
        ("com.apple.WebKit.GPU", "Safari"),
        ("com.apple.Safari", "Safari"),
        ("company.thebrowser", "Arc"),
        ("com.hnc.Discord", "Discord"),
        ("net.whatsapp.WhatsApp", "WhatsApp"),
        ("org.whispersystems.signal-desktop", "Signal"),
        ("com.webex", "Webex"),
        ("com.cisco.webex", "Webex"),
        ("Cisco-Systems.Spark", "Webex"),
    ]

    static let logURL = URL(fileURLWithPath: home + "/Library/Logs/CallCopilot.log")

    /// The --test-* switches exist only in development builds (`./build.sh --test`; the installed app is built
    /// without them), and there work only alongside a --test-* argument, so no argument or environment variable can
    /// change what the installed app does.
    #if CALLCOPILOT_TESTS
    static let isTestRun = CommandLine.arguments.contains { $0.hasPrefix("--test-") }
    static let showInCapture = isTestRun && ProcessInfo.processInfo.environment["CALLCOPILOT_TEST_SHOW_IN_CAPTURE"] != nil
    #else
    static let isTestRun = false
    static let showInCapture = false
    #endif

    #if CALLCOPILOT_TESTS
    /// The argument after a test switch.
    static func testValue(_ flag: String) -> String? {
        let a = CommandLine.arguments
        guard isTestRun, let i = a.firstIndex(of: flag), i + 1 < a.count else { return nil }
        return a[i + 1]
    }
    #endif
}

private let logQueue = DispatchQueue(label: "call-copilot.log")

/// Event log. Never pass transcript text or Claude's replies here: the log outlives the call. Test runs log to
/// stderr only, so they stay out of the app's log.
func log(_ message: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
    if Config.isTestRun { FileHandle.standardError.write(line.data(using: .utf8)!); return }
    logQueue.async {
        guard let f = fopen(Config.logURL.path, "a") else { return }
        fputs(line, f)
        fclose(f)
    }
}

/// Keeps the log to its last ~512 KB. Called at launch.
func trimLog() {
    let url = Config.logURL
    guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
          size > 1_000_000, let data = try? Data(contentsOf: url) else { return }
    var tail = data.suffix(512_000)
    if let nl = tail.firstIndex(of: 0x0A) { tail = tail.suffix(from: tail.index(after: nl)) }
    try? Data(tail).write(to: url)
}

/// Environment for child `claude` processes, built from the user database and the system rather than passed on, so
/// nothing set in the app's own environment (another API endpoint, a proxy, NODE_OPTIONS, BUN_*, a moved home or
/// temporary folder) reaches them. PATH holds only system folders, which other programs can't write to, in case
/// claude starts a tool by name. Only the locale passes through.
func childEnvironment() -> [String: String] {
    let user = String(cString: getpwuid(getuid())!.pointee.pw_name)
    var env: [String: String] = [
        "HOME": Config.home,
        "USER": user,
        "LOGNAME": user,
        "TMPDIR": Config.tempDir,
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
    ]
    let src = ProcessInfo.processInfo.environment
    for k in ["LANG", "LC_ALL", "LC_CTYPE", "__CF_USER_TEXT_ENCODING"] {
        if let v = src[k] { env[k] = v }
    }
    return env
}
