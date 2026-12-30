import SwiftUI
import Carbon.HIToolbox

struct Rule: Codable, Identifiable, Hashable { var key: String, name: String, on = true, slow = false, nice = 0; var id: String { key } }   // nice: 0 leave alone, 10 low, 20 lowest
struct Watch: Codable, Identifiable, Hashable { var key: String, name: String, on = true; var id: String { key } }

struct Settings: Codable, Equatable {
    var interval = 2.0, days = 30, kept = 10, bits = false, fahrenheit = Locale.current.measurementSystem == .us, appearance = "system"
    var hideSystem = false, onlyPinned = false, pinned: [String] = [], notes: [String: String] = [:], badges = true
    var rules: [Rule] = [], watched: [Watch] = [], tracks: [String] = [], overlay = false, range = 3600, hidden: [String] = [], order: [String] = []
    var menuBar = true, menuReadings = ["cpu", "memory"], menuStyle = "numbers"
    var floating = false, floatReadings = ["cpu", "memory", "network", "temperature"], floatRow = false, floatOpacity = 0.9, floatLocked = false
    var limits: [String: Double] = ["cpu": 0.9, "memory": 0.9, "temperature": 95], shortcut = "⌃⌥⎋", dockless = false, ai = false

    init() {}
    /// Saved settings laid over the defaults, so a setting added later never throws the old ones away
    init(from data: Data?, over base: Settings = Settings()) {
        self = base
        guard let data, let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let mine = try? JSONEncoder().encode(self), var all = try? JSONSerialization.jsonObject(with: mine) as? [String: Any] else { return }
        for (k, v) in saved where all[k] != nil { all[k] = v }
        if let d = try? JSONSerialization.data(withJSONObject: all), let s = try? JSONDecoder().decode(Settings.self, from: d) { self = s }
    }
    var data: Data? { let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; return try? e.encode(self) }

    /// A test run keeps to its own file, or to none
    static let file = ProcessInfo.processInfo.environment["LOOKOUT_SETTINGS"], testing = CommandLine.arguments.contains("--script")
    static func load() -> Settings { Settings(from: file.map { FileManager.default.contents(atPath: $0) } ?? (testing ? Data(#"{"menuBar": false}"#.utf8) : UserDefaults.standard.data(forKey: "settings"))) }
    func save() {
        if let f = Self.file { try? data?.write(to: URL(fileURLWithPath: f)) } else if !Self.testing { UserDefaults.standard.set(data, forKey: "settings") }
    }
}

// MARK: - The shortcut that works everywhere

@MainActor enum Shortcut {
    static let choices: [String: (Int, Int)] = ["⌃⌥⎋": (kVK_Escape, controlKey | optionKey), "⌃⇧⎋": (kVK_Escape, controlKey | shiftKey), "⌃⌥L": (kVK_ANSI_L, controlKey | optionKey)]
    private static var hot: EventHotKeyRef?, listening = false
    static func set(_ name: String) {
        if let h = hot { UnregisterEventHotKey(h); hot = nil }
        guard let (key, mods) = choices[name] else { return }
        if !listening {
            listening = true
            var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in MainActor.assumeIsolated { Windows.toggle() }; return noErr }, 1, &kind, nil, nil)
        }
        RegisterEventHotKey(UInt32(key), UInt32(mods), EventHotKeyID(signature: 0x4C4B4F54, id: 1), GetApplicationEventTarget(), 0, &hot)
    }
}

// MARK: - The settings window

struct SettingsView: View {
    @Bindable var model: Model
    private let retention = [7, 14, 30, 90, 180]
    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") {
                Form {
                    Picker("Appearance", selection: $model.settings.appearance) { Text("Match System").tag("system"); Text("Light").tag("light"); Text("Dark").tag("dark") }
                    Picker("Update every", selection: $model.settings.interval) { Text("Second").tag(1.0); Text("2 seconds").tag(2.0); Text("5 seconds").tag(5.0) }
                    Picker("Temperature", selection: $model.settings.fahrenheit) { Text("Fahrenheit").tag(true); Text("Celsius").tag(false) }
                    Picker("Network speed", selection: $model.settings.bits) { Text("Megabytes (MB/s)").tag(false); Text("Megabits (Mb/s)").tag(true) }
                    Picker("Show or hide Lookout from anywhere", selection: $model.settings.shortcut) { ForEach(Shortcut.choices.keys.sorted(), id: \.self) { Text($0).tag($0) }; Text("Off").tag("") }
                    Toggle("Hide the Dock icon while the window is closed", isOn: $model.settings.dockless).disabled(!model.settings.menuBar)
                    Toggle("Mark apps that are frozen, leaking, paused or slowed", isOn: $model.settings.badges)
                }.formStyle(.grouped)
            }
            Tab("Menu Bar", systemImage: "menubar.rectangle") {
                Form {
                    Section("Menu bar") {
                        Toggle("Show in the menu bar", isOn: $model.settings.menuBar)
                        Picker("Style", selection: $model.settings.menuStyle) { Text("Numbers").tag("numbers"); Text("Numbers and graphs").tag("graphs"); Text("Bars").tag("bars") }
                        ReadingChooser(chosen: $model.settings.menuReadings, model: model)
                    }
                    Section("Floating window") {
                        Toggle("Show a small window on top of everything", isOn: $model.settings.floating)
                        Toggle("Side by side", isOn: $model.settings.floatRow)
                        Toggle("Let clicks pass through", isOn: $model.settings.floatLocked)
                        Slider(value: $model.settings.floatOpacity, in: 0.3...1) { Text("Opacity") }
                        ReadingChooser(chosen: $model.settings.floatReadings, model: model)
                    }
                    Section("Turn red above") {
                        limit("CPU", "cpu"); limit("Memory", "memory")
                        Stepper("Chip temperature: \(degrees(model.settings.limits["temperature"] ?? 95))", value: Binding(get: { model.settings.limits["temperature"] ?? 95 }, set: { model.settings.limits["temperature"] = $0 }), in: 50...110, step: 5)
                    }
                }.formStyle(.grouped)
            }
            Tab("Rules", systemImage: "tortoise") { RulesView(model: model) }
            Tab("History", systemImage: "clock") {
                Form {
                    Picker("Keep history for", selection: $model.settings.days) { ForEach(retention, id: \.self) { Text("\($0) days").tag($0) } }
                    Picker("Apps remembered each minute", selection: $model.settings.kept) { Text("The 10 busiest of each kind").tag(10); Text("The 25 busiest of each kind").tag(25); Text("All of them").tag(10000) }
                    LabeledContent("Space used", value: Int64(model.historySize).formatted(.byteCount(style: .file)))
                    Button("Show the History File") { Act.show(model.historyPath) }
                }.formStyle(.grouped)
            }
            Tab("Claude", systemImage: "sparkles") {
                Form {
                    Section {
                        Toggle("Let Claude read what Lookout knows", isOn: $model.settings.ai)
                    } footer: {
                        Text("Claude can then answer questions like “why was my Mac slow yesterday?”. It can only look: app names and paths, usage, history, ports and startup items. It can't quit or change anything. What it reads is sent to Claude as part of your chat.").foregroundStyle(.secondary)
                    }
                    if model.settings.ai {
                        Section("To connect Claude Code, run this once in Terminal") {
                            let command = "claude mcp add --scope user lookout -- \"\(Bundle.main.executablePath ?? "")\" --mcp"
                            Text(command).font(.callout.monospaced()).textSelection(.enabled)
                            Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(command, forType: .string) }
                        }
                    }
                }.formStyle(.grouped)
            }
            Tab("Backup", systemImage: "square.and.arrow.up") {
                Form {
                    Button("Export Settings…") { let p = NSSavePanel(); p.nameFieldStringValue = "Lookout Settings.json"; if p.runModal() == .OK, let u = p.url { do { try model.settings.data?.write(to: u) } catch { Act.tell("That didn't work", error.localizedDescription) } } }
                    Button("Import Settings…") {
                        let p = NSOpenPanel(); p.allowedContentTypes = [.json]
                        guard p.runModal() == .OK, let u = p.url else { return }
                        guard let d = try? Data(contentsOf: u), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], o["menuReadings"] != nil else { Act.tell("That isn't a Lookout settings file", "Nothing was changed."); return }
                        let ai = model.settings.ai; model.settings = Settings(from: d); model.settings.ai = ai   // a file can't switch on Claude's access
                    }
                    Text("Your settings, rules, notes and pinned apps. The history isn't included.").foregroundStyle(.secondary)
                }.formStyle(.grouped)
            }
        }.frame(width: 560, height: 520)
    }
    private func limit(_ name: String, _ key: String) -> some View {
        Stepper("\(name): \(percent(model.settings.limits[key] ?? 0.9))", value: Binding(get: { model.settings.limits[key] ?? 0.9 }, set: { model.settings.limits[key] = $0 }), in: 0.3...1, step: 0.05)
    }
}

struct ReadingChooser: View {
    @Binding var chosen: [String]
    let model: Model
    var body: some View {
        DisclosureGroup("Shows \(chosen.map { Reading.named($0).title }.joined(separator: ", "))") {
            ForEach(model.readings) { r in
                Toggle(r.title, isOn: Binding(get: { chosen.contains(r.id) }, set: { on in if on { chosen.append(r.id) } else if chosen.count > 1 { chosen.removeAll { $0 == r.id } } }))
            }
        }
    }
}

struct RulesView: View {
    @Bindable var model: Model
    var body: some View {
        Form {
            Section {
                if model.settings.rules.isEmpty { Text("No rules yet").foregroundStyle(.secondary) }
                ForEach($model.settings.rules) { $r in
                    HStack {
                        Toggle("On", isOn: $r.on).labelsHidden()
                        Image(nsImage: icon(r.key)).resizable().frame(width: 20, height: 20)
                        Text(r.name).help(r.key); Spacer()
                        Toggle("Slow down", isOn: $r.slow).toggleStyle(.checkbox)
                        Picker("Priority", selection: $r.nice) { Text("Normal").tag(0); Text("Low").tag(10); Text("Lowest").tag(20) }.labelsHidden().fixedSize()
                        Button("Delete", systemImage: "trash") { model.settings.rules.removeAll { $0.id == r.id } }.labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                }
            } footer: { Text("A rule is applied to an app now and every time it starts, while Lookout is running. Turning one off changes nothing for apps already running, until they restart.").foregroundStyle(.secondary) }
            Menu("Add a Rule For") {
                ForEach(model.now.programs.filter { p in p.kind != .system && !model.settings.rules.contains { $0.key == p.key } }.sorted { ($0.kind.rawValue, $0.name.lowercased()) < ($1.kind.rawValue, $1.name.lowercased()) }) { p in
                    Button(p.name) { model.settings.rules.append(Rule(key: p.key, name: p.name, slow: true)) }
                }
            }
        }.formStyle(.grouped)
    }
}
