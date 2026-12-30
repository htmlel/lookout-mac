import SwiftUI

enum Ending { case quit, force }

struct Command { var title: String, symbol = "", main = false, children: [Command] = [], run: @MainActor () -> Void = {}
    static let line = Command(title: "")
}

@MainActor enum Act {
    /// macOS can't live without these: ending or pausing one logs you out, freezes the screen or restarts the Mac
    static let vital: Set<String> = ["launchd", "WindowServer", "loginwindow", "logd", "opendirectoryd", "securityd", "configd", "watchdogd"]

    static func family(_ procs: [Proc], in all: [Proc]) -> [Proc] {
        let children = Dictionary(grouping: all, by: \.ppid)
        var out: [Proc] = [], seen = Set<pid_t>(), queue = procs
        while let p = queue.popLast() { if seen.insert(p.pid).inserted { out.append(p); queue += children[p.pid] ?? [] } }
        return out
    }

    private static func refuses(_ procs: [Proc]) -> Bool {
        guard let v = procs.first(where: { vital.contains($0.name) }) else { return false }
        tell("“\(v.name)” keeps macOS running", "Stopping it would log you out or restart the Mac, so Lookout won't do it.")
        return true
    }
    private static func named(_ t: [Target]) -> String { t.count == 1 ? "“\(t[0].name)”" : "\(t.count) items" }
    static func ask(_ title: String, _ text: String, _ button: String) -> Bool {
        let a = NSAlert(); a.messageText = title; a.informativeText = text
        a.addButton(withTitle: button).hasDestructiveAction = true; a.addButton(withTitle: "Cancel")
        return a.runModal() == .alertFirstButtonReturn
    }
    static func tell(_ title: String, _ text: String) { let a = NSAlert(); a.messageText = title; a.informativeText = text; a.runModal() }

    static func end(_ targets: [Target], _ how: Ending, tree: Bool = false, asked: Bool = false) {
        guard !targets.isEmpty else { return }
        var procs = targets.flatMap(\.procs)
        if tree { procs = family(procs, in: Model.shared.now.procs) }
        if refuses(procs) { return }
        // An ordinary app that is asked nicely can still offer to save, so that needs no question first
        let gentle = how == .quit && !tree && targets.allSatisfy { $0.program?.kind == .app } && !procs.contains(where: \.paused)
        if !gentle && !asked {
            let system = procs.contains { $0.uid != getuid() } || targets.contains { Sampler.isSystem($0.path) }
            guard ask(how == .force ? "Force \(named(targets)) to quit?" : tree ? "Quit \(named(targets)) and everything it started?" : "Quit \(named(targets))?",
                      [how == .force ? "Unsaved changes will be lost." : "", tree || procs.count > 1 ? "This ends \(procs.count) process\(procs.count == 1 ? "" : "es")." : "",
                       system ? "Part of it belongs to macOS or another user. macOS may restart it by itself." : ""].filter { !$0.isEmpty }.joined(separator: " "),
                      how == .force ? "Force Quit" : "Quit") else { return }
        }
        if gentle {
            for p in procs where stillRunning(p) { if let app = NSRunningApplication(processIdentifier: p.pid), app.activationPolicy == .regular { app.terminate() } }
            return
        }
        signal(procs, how == .force ? SIGKILL : SIGTERM, named(targets))
    }

    private static func signal(_ procs: [Proc], _ sig: Int32, _ named: String) {
        var refused: [Proc] = []
        for p in procs where p.pid > 1 && p.pid != getpid() && stillRunning(p) {
            if kill(p.pid, sig) != 0 { if errno == EPERM { refused.append(p) } } else if p.paused { kill(p.pid, SIGCONT) }   // a paused process only hears it once it goes on
        }
        if procs.contains(where: { $0.pid == getpid() }) { NSApp.terminate(nil) }
        asAdmin(refused, failed: "\(named) is still running") { "/bin/kill -\(sig) \($0)" }
    }

    /// Asks for the password only when it turned out to be needed, then runs one command on the processes that are left
    private static func asAdmin(_ procs: [Proc], failed: String, _ command: @escaping @Sendable (String) -> String) {
        guard !procs.isEmpty else { return }
        DispatchQueue.global().async {
            let left = procs.filter(stillRunning).map { String($0.pid) }
            guard !left.isEmpty, runAsAdmin(command(left.joined(separator: " "))) == nil else { return }
            DispatchQueue.main.async { tell(failed, "macOS didn't allow it, or the password question was cancelled.") }
        }
    }

    /// taskpolicy's background mode: slow cores only, disk and network after everyone else
    static func slow(_ targets: [Target], _ on: Bool) {
        let mine = targets.flatMap(\.procs).filter { $0.uid == getuid() }
        DispatchQueue.global().async { for p in mine where stillRunning(p) { _ = run("/usr/sbin/taskpolicy", [on ? "-b" : "-B", "-p", String(p.pid)]) } }
    }

    static func pause(_ targets: [Target], _ on: Bool, asked: Bool = false) {
        let procs = targets.flatMap(\.procs).filter { $0.uid == getuid() && $0.pid != getpid() && $0.paused != on }
        if on {
            if refuses(procs) { return }
            guard asked || ask("Pause \(named(targets))?", "Its windows will freeze and its network connections may drop until you resume it. Nothing is lost.", "Pause") else { return }
        }
        for p in procs where stillRunning(p) { kill(p.pid, on ? SIGSTOP : SIGCONT) }
    }

    /// Lower is free; back up again, macOS wants the password
    static func priority(_ targets: [Target], _ nice: Int) {
        let procs = targets.flatMap(\.procs).filter { $0.nice != nice && stillRunning($0) }
        let refused = procs.filter { setpriority(PRIO_PROCESS, id_t($0.pid), Int32(nice)) != 0 && (errno == EPERM || errno == EACCES) }
        asAdmin(refused, failed: "The priority wasn't changed") { "/usr/bin/renice \(nice) -p \($0)" }
    }

    /// Apple's own profiler looks at the process for three seconds and writes down what it is doing
    static func sample(_ p: Proc) {
        let file = NSTemporaryDirectory() + "\(p.name.replacingOccurrences(of: "/", with: "-")) sample.txt"
        DispatchQueue.global().async {
            _ = run("/usr/bin/sample", [String(p.pid), "3", "-file", file])
            DispatchQueue.main.async { if FileManager.default.fileExists(atPath: file) { NSWorkspace.shared.open(URL(fileURLWithPath: file)) } else { tell("No sample of “\(p.name)”", "macOS only allows this for your own apps, and not for ones Apple protects.") } }
        }
    }

    static func show(_ path: String) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
    static func copy(_ s: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string) }

    /// The same commands everywhere: the list's right-click menu and the side panel. `main` ones are buttons in the panel, the rest sit under More.
    static func menu(for targets: [Target]) -> [Command] {
        guard let first = targets.first else { return [] }
        let model = Model.shared, mine = targets.flatMap(\.procs).filter { $0.uid == getuid() }, keys = Set(targets.map(\.key))
        let slowed = !mine.isEmpty && mine.allSatisfy(\.slowed), pinned = keys.isSubset(of: Set(model.settings.pinned))
        var out = [
            Command(title: "Quit", symbol: "xmark.circle", main: true) { end(targets, .quit) },
            Command(title: "Force Quit…", symbol: "xmark.octagon", main: true) { end(targets, .force) },
            Command(title: "Quit with Everything It Started…", symbol: "list.bullet.indent") { end(targets, .quit, tree: true) },
            .line,
        ]
        if !mine.isEmpty {
            out.append(slowed ? Command(title: "Back to Full Speed", symbol: "hare", main: true) { slow(targets, false) } : Command(title: "Slow Down", symbol: "tortoise", main: true) { slow(targets, true) })
            if mine.contains(where: \.paused) { out.append(Command(title: "Resume", symbol: "play", main: true) { pause(targets, false) }) }
            if mine.contains(where: { !$0.paused }) { out.append(Command(title: "Pause…", symbol: "pause", main: true) { pause(targets, true) }) }
        }
        let nice = Set(targets.flatMap(\.procs).map(\.nice))
        out.append(Command(title: "Priority", symbol: "gauge.with.dots.needle.50percent", children: [("High (needs password)", -10), ("Normal", 0), ("Low", 10), ("Lowest", 20)].map { name, n in
            Command(title: name, symbol: nice == [n] ? "checkmark" : "") { priority(targets, n) }
        }))
        if targets.allSatisfy({ !Sampler.isSystem($0.key) }) {
            let ruled = keys.isSubset(of: Set(model.settings.rules.map(\.key)))
            out.append(Command(title: ruled ? "Stop Always Slowing Down" : "Always Slow Down", symbol: "tortoise.fill") {
                model.settings.rules.removeAll { keys.contains($0.key) }
                if !ruled { for k in keys { model.settings.rules.append(Rule(key: k, name: model.now.programs.first { $0.key == k }?.name ?? first.name, slow: true)) } }
            })
        }
        out += [.line, Command(title: pinned ? "Unpin" : "Pin", symbol: pinned ? "pin.slash" : "pin") {
            model.settings.pinned.removeAll { keys.contains($0) }; if !pinned { model.settings.pinned += keys.sorted() }
        }]
        if targets.count == 1, let lead = first.lead {
            let watching = model.settings.watched.contains { $0.key == first.key && $0.on }
            out.append(Command(title: watching ? "Stop Watching" : "Watch Closely", symbol: "record.circle") {
                if let i = model.settings.watched.firstIndex(where: { $0.key == first.key }) { model.settings.watched[i].on = !watching }
                else { model.settings.watched.append(Watch(key: first.key, name: model.now.programs.first { $0.key == first.key }?.name ?? first.name)) }
                if !watching { (model.watchKey, model.watchPage, model.page) = (first.key, true, .history) }
            })
            out.append(Command(title: "Show Its Ports", symbol: "network") { model.portSearch = first.procs.map { "pid:\($0.pid)" }.joined(separator: " | "); model.page = .ports })
            out += [Command(title: "Look Inside…", symbol: "magnifyingglass") { model.inspecting = Target(id: lead.id, name: lead.name, path: lead.path, procs: [lead], program: nil) },
                    Command(title: "Sample for 3 Seconds", symbol: "waveform") { sample(lead) }, .line]
            if first.path.hasPrefix("/") { out.append(Command(title: "Show in Finder", symbol: "folder", main: true) { show(first.path) }) }
        }
        out.append(Command(title: "Copy Details", symbol: "doc.on.doc") {
            copy((["Name\tPID\tCPU\tMemory\tDisk\tNetwork\tGPU\tPower\tPath"] + targets.map { t in ([t.name, t.procs.map { String($0.pid) }.joined(separator: " ")] + Metric.allCases.map { $0.text(t.value($0)) } + [t.path]).joined(separator: "\t") }).joined(separator: "\n"))
        })
        return out
    }
}
