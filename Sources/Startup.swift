import SwiftUI

/// Something macOS starts by itself, from a file in one of the LaunchAgents or LaunchDaemons folders
struct Starter: Identifiable {
    var label: String, file: String, program: String, everyone: Bool, daemon: Bool, enabled: Bool, pid: pid_t?, atLogin: Bool
    var id: String { file }
    var name: String { Sampler.bundle(program).map { ($0 as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: "") } ?? (program.isEmpty || Sampler.isSystem(program) ? label : (program as NSString).lastPathComponent) }
}
struct Service: Identifiable { var label: String, pid: pid_t?, status: Int; var id: String { label }; var sortPid: Int { Int(pid ?? 0) } }
struct LoginItem: Identifiable { var name: String, developer: String, kind: String, on: Bool, id: String }

enum Launch {
    static let user = "gui/\(getuid())"
    /// Labels and paths end up in a command run as admin, so only plain ones get that far
    static func isPlain(_ s: String) -> Bool { !s.isEmpty && s.wholeMatch(of: #/[A-Za-z0-9._/ -]+/#) != nil && !s.contains("..") }

    static func services(_ text: String) -> [Service] {
        text.split(separator: "\n").dropFirst().compactMap { l in let f = l.split(separator: "\t"); return f.count == 3 ? Service(label: String(f[2]), pid: pid_t(f[0]), status: Int(f[1]) ?? 0) : nil }
    }
    static func disabled(_ text: String) -> [String: Bool] {
        Dictionary(text.matches(of: #/"([^"]+)" => (enabled|disabled|true|false)/#).map { (String($0.1), $0.2 == "disabled" || $0.2 == "true") }, uniquingKeysWith: { $1 })
    }
    static func loginItems(_ text: String, uid: uid_t) -> [LoginItem] {
        guard let mine = text.components(separatedBy: "Records for UID ").first(where: { $0.hasPrefix("\(uid) ") }) else { return [] }
        return mine.components(separatedBy: "\n #").dropFirst().compactMap { block in
            func field(_ k: String) -> String { block.split(separator: "\n").first { $0.trimmingCharacters(in: .whitespaces).hasPrefix(k + ":") }.map { String($0[$0.firstIndex(of: ":")!...].dropFirst()).trimmingCharacters(in: .whitespaces) } ?? "" }
            let type = field("Type"), kind = type.hasPrefix("login item") ? "Login item" : type.hasPrefix("app") ? "Opens at login" : type.hasPrefix("agent") || type.hasPrefix("daemon") ? "Background helper" : ""
            let name = field("Name"), dev = field("Developer Name")
            guard !kind.isEmpty, name != "(null)" else { return nil }
            return LoginItem(name: name, developer: dev == "(null)" ? "" : dev, kind: kind, on: field("Disposition").hasPrefix("[enabled, allowed"), id: field("UUID"))
        }.sorted { ($0.on ? 0 : 1, $0.name.lowercased()) < ($1.on ? 0 : 1, $1.name.lowercased()) }
    }

    static func starters(procs: [Proc]) -> [Starter] {
        let mine = disabled(run("/bin/launchctl", ["print-disabled", user])), system = disabled(run("/bin/launchctl", ["print-disabled", "system"]))
        let running = Dictionary(services(run("/bin/launchctl", ["list"])).map { ($0.label, $0.pid) }, uniquingKeysWith: { a, _ in a })
        var out: [Starter] = []
        for (folder, daemon, everyone) in [(NSHomeDirectory() + "/Library/LaunchAgents", false, false), ("/Library/LaunchAgents", false, true), ("/Library/LaunchDaemons", true, true)] {
            for f in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where f.hasSuffix(".plist") {
                guard let d = FileManager.default.contents(atPath: folder + "/" + f), let p = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any] else { continue }
                let label = p["Label"] as? String ?? String(f.dropLast(6)), program = p["Program"] as? String ?? (p["ProgramArguments"] as? [String])?.first ?? ""
                let keep = p["KeepAlive"].map { ($0 as? Bool) ?? true } ?? false
                out.append(Starter(label: label, file: folder + "/" + f, program: program, everyone: everyone, daemon: daemon, enabled: !((daemon ? system : mine)[label] ?? (p["Disabled"] as? Bool ?? false)),
                                   pid: daemon ? procs.first { $0.path == program && !program.isEmpty }?.pid : running[label] ?? nil, atLogin: p["RunAtLoad"] as? Bool ?? false || keep))
            }
        }
        return out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// launchctl on something of the user's, or, with the password, of the whole Mac's. nil = done, otherwise what went wrong.
    static func control(_ args: [String], admin: Bool) -> String? {
        if admin {
            guard args.allSatisfy(isPlain) else { return "Its name has unusual characters, so Lookout won't run this as an administrator." }
            return runAsAdmin("/bin/launchctl " + args.map { "'\($0)'" }.joined(separator: " ")) == nil ? "macOS didn't allow it, or the password question was cancelled." : nil
        }
        let p = Process(), err = Pipe(); p.executableURL = URL(fileURLWithPath: "/bin/launchctl"); p.arguments = args; p.standardError = err; p.standardOutput = FileHandle.nullDevice
        do { try p.run() } catch { return error.localizedDescription }
        let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self); p.waitUntilExit()
        return p.terminationStatus == 0 ? nil : text.isEmpty ? "macOS refused (\(p.terminationStatus))." : text
    }
}

struct StartupPage: View {
    @Bindable var model: Model
    @State private var tab = "starters"
    @State private var starters: [Starter] = []
    @State private var services: [Service] = []
    @State private var login: [LoginItem]?
    @State private var words = ""
    @State private var chosen: String?
    @State private var runningOnly = true
    @State private var hideApple = true
    @State private var order = [KeyPathComparator(\Service.label)]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Show", selection: $tab) { Text("Background Items").tag("starters"); Text("Login Items").tag("login"); Text("Services").tag("services") }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                if tab == "services" { Toggle("Running only", isOn: $runningOnly); Toggle("Hide Apple's", isOn: $hideApple) }
                if tab == "login" { Button("Open Login Items Settings") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!) } }
            }.padding(12)
            switch tab {
            case "services": serviceTable
            case "login": loginList
            default:
                starterTable
                Text("Switching one off keeps it from starting again. It doesn't stop what is running now.").font(.callout).foregroundStyle(.secondary).padding(10)
            }
        }
        .searchable(text: $words, placement: .toolbar, prompt: "Name")
        .task(id: tab) { await load() }
    }

    private func has(_ s: String...) -> Bool { words.isEmpty || s.contains { $0.localizedCaseInsensitiveContains(words) } }

    private var starterTable: some View {
        Table(starters.filter { has($0.name, $0.label, $0.program) }, selection: $chosen) {
            TableColumn("On") { s in Toggle("On", isOn: Binding(get: { s.enabled }, set: { turn(s, $0) })).labelsHidden().toggleStyle(.switch).controlSize(.mini) }.width(44)
            TableColumn("Name") { s in HStack(spacing: 7) { Image(nsImage: icon(s.program)).resizable().frame(width: 18, height: 18); Text(s.name) } }.width(min: 130, ideal: 190)
            TableColumn("Label") { Text($0.label).foregroundStyle(.secondary).help($0.file) }.width(min: 150, ideal: 260)
            TableColumn("Starts") { Text($0.atLogin ? ($0.daemon ? "With the Mac" : "At login") : "When needed") }.width(100)
            TableColumn("For") { Text($0.daemon ? "The whole Mac" : $0.everyone ? "Everyone" : "You") }.width(100)
            TableColumn("Now") { Text($0.pid == nil ? "" : "Running") }.width(70)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if let s = starters.first(where: { ids.contains($0.id) }) {
                if let pid = s.pid { Button("Show in Processes", systemImage: "list.bullet") { model.reveal(pid: pid) } }
                Button(s.pid == nil ? "Start Now" : "Restart Now", systemImage: "play") { act(["kickstart", "-k", domain(s) + "/" + s.label], admin: s.daemon) }
                if s.pid != nil { Button("Stop Now", systemImage: "stop") { act(["kill", "TERM", domain(s) + "/" + s.label], admin: s.daemon) } }
                Divider()
                Button("Show the File in Finder", systemImage: "folder") { Act.show(s.file) }
                if !s.everyone { Button("Move to Trash…", systemImage: "trash") { trash(s) } }
            }
        }
    }
    private func domain(_ s: Starter) -> String { s.daemon ? "system" : Launch.user }
    private func turn(_ s: Starter, _ on: Bool) { act([on ? "enable" : "disable", domain(s) + "/" + s.label], admin: s.daemon) }
    private func trash(_ s: Starter) {
        guard Act.ask("Move “\(s.name)” to the Trash?", "It won't start by itself any more. The app it belongs to may put it back.", "Move to Trash") else { return }
        do { try FileManager.default.trashItem(at: URL(fileURLWithPath: s.file), resultingItemURL: nil) } catch { Act.tell("That didn't work", error.localizedDescription) }
        Task { await load() }
    }

    @ViewBuilder private var loginList: some View {
        if let login {
            if login.isEmpty { ContentUnavailableView("No login items found", systemImage: "person.badge.key", description: Text("macOS may not have let Lookout read the list.")) }
            else {
                List(login.filter { has($0.name, $0.developer) }) { i in
                    HStack { Image(systemName: i.on ? "checkmark.circle.fill" : "circle").foregroundStyle(i.on ? .green : .secondary).accessibilityLabel(i.on ? "On" : "Off"); Text(i.name); Text(i.developer).foregroundStyle(.secondary); Spacer(); Text(i.kind).foregroundStyle(.secondary) }
                }
                Text("macOS only lets you change these in System Settings.").font(.callout).foregroundStyle(.secondary).padding(10)
            }
        } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
    }

    private var serviceTable: some View {
        Table(services.filter { has($0.label) && (!runningOnly || $0.pid != nil) && (!hideApple || !$0.label.hasPrefix("com.apple.")) }.sorted(using: order), selection: $chosen, sortOrder: $order) {
            TableColumn("Service", value: \.label).width(min: 240, ideal: 480)
            TableColumn("State", value: \.sortPid) { Text($0.pid == nil ? "Not running" : "Running") }.width(100)
            TableColumn("PID", value: \.sortPid) { Text($0.pid.map(String.init) ?? "").monospacedDigit() }.width(70)
            TableColumn("Last result", value: \.status) { Text($0.status == 0 ? "" : $0.status < 0 ? "Stopped (signal \(-$0.status))" : "Error \($0.status)").foregroundStyle(.secondary) }.width(150)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if let s = services.first(where: { ids.contains($0.id) }) {
                if let pid = s.pid { Button("Show in Processes", systemImage: "list.bullet") { model.reveal(pid: pid) } }
                Button(s.pid == nil ? "Start" : "Restart", systemImage: "play") { act(["kickstart", "-k", Launch.user + "/" + s.label], admin: false) }
                if s.pid != nil { Button("Stop", systemImage: "stop") { act(["kill", "TERM", Launch.user + "/" + s.label], admin: false) } }
                Button("Copy Name", systemImage: "doc.on.doc") { Act.copy(s.label) }
            }
        }
    }

    private func act(_ args: [String], admin: Bool) {
        Task {
            if let wrong = await Task.detached(operation: { Launch.control(args, admin: admin) }).value { Act.tell("That didn't work", wrong) }
            try? await Task.sleep(for: .milliseconds(400)); await load()
        }
    }
    private func load() async {
        let procs = model.now.procs, which = tab
        switch which {
        case "services": services = await Task.detached { Launch.services(run("/bin/launchctl", ["list"])) }.value
        case "login": login = await Task.detached { Launch.loginItems(run("/usr/bin/sfltool", ["dumpbtm"]), uid: getuid()) }.value
        default: starters = await Task.detached { Launch.starters(procs: procs) }.value
        }
    }
}
