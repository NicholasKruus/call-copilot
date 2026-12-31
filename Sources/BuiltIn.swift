import Foundation

/// What the app takes from the copy of Shared/prompt.txt and Shared/default-settings.json that build.sh compiles into
/// it (Embedded, generated at build time), rather than from files another program could change.
///
/// Any program running as you can edit settings.json, and the app hears your calls, so the file may narrow what a
/// call can reach but not widen it:
/// - trusted sites: entries may be left out, not added;
/// - reference lists: a watcher may use only a list built into the app, not another address or a file on the Mac;
/// - web access: only if a built-in watcher has it;
/// - model and effort: they're passed to claude as arguments, so they must look like a model name and an effort level.
/// Watcher names, instructions, `web` and `enabled`, and `aboutMe` stay editable in the file: they change what Claude
/// is asked to surface, not which program runs, which sites it may open or which files are read.
///
/// The prompt and the defaults are compiled in rather than read from the app's Resources because a changed resource
/// file doesn't change the app's identity (its cdhash), so macOS would still give the changed app your microphone.
enum BuiltIn {
    static let prompt = String(decoding: Embedded.prompt, as: UTF8.self)
    static let settings = try? JSONDecoder().decode(Settings.self, from: Embedded.defaultSettings)
    static let efforts = ["low", "medium", "high", "xhigh", "max"]

    static func isModelName(_ s: String) -> Bool {
        s.range(of: #"^[a-z][a-z0-9.-]{0,63}(\[1m\])?$"#, options: .regularExpression) != nil
    }
}

extension Settings {
    /// These settings within the built-in limits, and a note for each thing left out.
    func limitedToBuiltIn() -> (Settings, [String]) {
        guard let builtIn = BuiltIn.settings else {
            return (Settings(), ["The app's built-in settings are damaged, so no watchers are running. Rebuild it with build.sh."])
        }
        var s = self
        var notes: [String] = []
        if trustedSites != nil {
            let allowed = Set(builtIn.trustedHosts)
            let added = trustedHosts.filter { !allowed.contains($0) }
            s.trustedSites = trustedHosts.filter(allowed.contains)
            if !added.isEmpty {
                notes.append("Trusted sites can only be added to the list built into the app (Shared/default-settings.json, "
                    + "then rebuild), so these were left out: \(added.joined(separator: ", ")).")
            }
        }
        let lists = Set((builtIn.watchers ?? []).compactMap { $0.reference?.trimmingCharacters(in: .whitespaces) })
        s.watchers = watchers?.map { w in
            guard let r = w.reference?.trimmingCharacters(in: .whitespaces), !r.isEmpty, !lists.contains(r) else { return w }
            notes.append("\(w.name)'s reference list isn't one built into the app, so it runs without it (lists are "
                + "added in Shared/default-settings.json, then rebuild).")
            var w = w
            w.reference = nil
            return w
        }
        if s.usesWeb && !builtIn.usesWeb {
            notes.append("Web access is off: none of the app's built-in watchers has it.")
            s.watchers = s.watchers?.map { var w = $0; w.web = false; return w }
        }
        if let m = model, !BuiltIn.isModelName(m) {
            notes.append("“model” isn't a model name, so \(builtIn.modelName) is used.")
            s.model = builtIn.model
        }
        if let e = effort, !BuiltIn.efforts.contains(e) {
            notes.append("“effort” isn't one of \(BuiltIn.efforts.joined(separator: ", ")), so \(builtIn.effortLevel) is used.")
            s.effort = builtIn.effort
        }
        return (s, notes)
    }
}
