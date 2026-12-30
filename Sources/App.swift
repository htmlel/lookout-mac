import SwiftUI
import UniformTypeIdentifiers

@main enum Start {
    static func main() {
        if CommandLine.arguments.contains("--selftest") { selfTest(); return }
        if CommandLine.arguments.contains("--mcp") { Claude.serve(); return }
        LookoutApp.main()
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        Model.shared.start()
        // An open sheet would otherwise keep the app from quitting, and the Mac from restarting
        NotificationCenter.default.addObserver(forName: NSWindow.willBeginSheetNotification, object: nil, queue: .main) { _ in
            DispatchQueue.main.async { NSApp.windows.compactMap(\.attachedSheet).forEach { $0.preventsApplicationTerminationWhenModal = false } }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { n in
            let id = (n.object as? NSWindow)?.identifier?.rawValue ?? ""
            MainActor.assumeIsolated { let s = Model.shared.settings; if id.hasPrefix("main"), s.dockless, s.menuBar { NSApp.setActivationPolicy(.accessory) } }
        }
        if let i = CommandLine.arguments.firstIndex(of: "--script"), i + 1 < CommandLine.arguments.count { Task { await runScript(CommandLine.arguments[i + 1]) } }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { false }   // it goes on recording
    func applicationWillTerminate(_ n: Notification) { let m = Model.shared; m.sampler.queue.sync { m.history.flush(); m.history.note("quit") } }
}

struct LookoutApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) private var delegate
    @State private var model = Model.shared
    var body: some Scene {
        Window("Lookout", id: "main") { Root(model: model).frame(minWidth: 820, minHeight: 520) }
            .defaultSize(width: 1240, height: 780)
            .commands {
                CommandGroup(after: .newItem) {
                    Button("What's Using a File…") { chooseFile(model) }.keyboardShortcut("o")
                    Button("Find by Window") { findWindow(model) }.keyboardShortcut("f", modifiers: [.command, .shift])
                    Button("Run a Command…") { model.command = true }.keyboardShortcut("n")
                }
                CommandGroup(before: .toolbar) {
                    ForEach(Array(Page.allCases.enumerated()), id: \.element) { i, p in Button(p.title) { model.page = p }.keyboardShortcut(KeyEquivalent(Character("\(i + 1)"))) }
                    Divider()
                    Button(model.frozen == nil ? "Freeze the List" : "Unfreeze the List") { model.frozen = model.frozen == nil ? model.now : nil }.keyboardShortcut("p", modifiers: [.command, .shift])
                    Toggle("Floating Window", isOn: $model.settings.floating)
                    Divider()
                }
            }
        MenuBarExtra(isInserted: $model.settings.menuBar) { MenuPanel(model: model) } label: { MenuLabel(model: model) }.menuBarExtraStyle(.window)
        SwiftUI.Settings { SettingsView(model: model) }
    }
}

@MainActor func chooseFile(_ model: Model) {
    let p = NSOpenPanel(); p.canChooseDirectories = true; p.prompt = "Look"; p.message = "Choose a file, folder or disk to see what's using it."
    if p.runModal() == .OK { model.watched = p.url }
}

@MainActor func findWindow(_ model: Model) { WindowPicker.start { model.reveal(pid: $0) } }

struct Root: View {
    @Bindable var model: Model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var dropping = false
    var body: some View {
        Group {
            switch model.page {
            case .processes: ProcessesPage(model: model)
            case .performance: PerformancePage(model: model)
            case .history: HistoryPage(model: model)
            case .ports: PortsPage(model: model)
            case .startup: StartupPage(model: model)
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Page", selection: $model.page) { ForEach(Page.allCases) { Text($0.title).tag($0) } }.pickerStyle(.segmented).labelsHidden()
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if model.page == .processes {
                    Picker("Arrange", selection: $model.layout) { ForEach(Layout.allCases) { Label($0.title, systemImage: $0.symbol).help($0.title).tag($0) } }.pickerStyle(.menu).help("Arrange the list")
                }
                Menu("More", systemImage: "ellipsis") {
                    if model.page == .processes {
                        Toggle("Hide macOS Processes", isOn: $model.settings.hideSystem)
                        Toggle("Only Pinned", isOn: $model.settings.onlyPinned)
                        Toggle("Freeze the List", isOn: Binding(get: { model.frozen != nil }, set: { model.frozen = $0 ? model.now : nil }))
                        Divider()
                    }
                    Button("Find by Window", systemImage: "macwindow.on.rectangle") { findWindow(model) }
                    Button("What's Using a File…", systemImage: "doc.viewfinder") { chooseFile(model) }
                    Button("Run a Command…", systemImage: "terminal") { model.command = true }
                }.menuIndicator(.hidden)
                if model.page == .processes { Button("Details", systemImage: "sidebar.trailing") { model.inspector.toggle() }.help("Show or hide the details") }
            }
        }
        .onChange(of: model.page) { if model.page != .processes { model.search = "" } }
        .onAppear { Windows.open = { openWindow(id: "main") }; Windows.settings = { openSettings() } }
        .onDrop(of: [.fileURL], isTargeted: $dropping) { items in
            _ = items.first?.loadObject(ofClass: URL.self) { url, _ in if let url { Task { @MainActor in model.watched = url } } }
            return !items.isEmpty
        }
        .overlay {
            if dropping {
                Label("Drop to see what's using it", systemImage: "doc.viewfinder").font(.title2).padding(28)
                    .background(.regularMaterial, in: .rect(cornerRadius: 16)).allowsHitTesting(false)
            }
        }
        .sheet(item: Binding(get: { model.watched.map(Watched.init) }, set: { model.watched = $0?.url })) { FileSheet(model: model, url: $0.url) }
        .sheet(item: $model.inspecting) { InsideSheet(target: $0) }
        .sheet(isPresented: $model.command) { CommandSheet() }
    }
    struct Watched: Identifiable { var url: URL; var id: URL { url } }
}

// MARK: - Curves

struct Curve: View {
    var values: [Double], top: Double, color: Color, length = Model.length
    var body: some View {
        Canvas { g, size in
            guard values.count > 1, top > 0 else { return }
            let step = size.width / CGFloat(length - 1), x0 = size.width - step * CGFloat(values.count - 1), h = size.height - 2
            var line = Path()
            line.addLines(values.enumerated().map { CGPoint(x: x0 + step * CGFloat($0), y: 1 + h * (1 - min(1, $1 / top))) })
            var fill = line
            fill.addLine(to: CGPoint(x: size.width, y: size.height)); fill.addLine(to: CGPoint(x: x0, y: size.height)); fill.closeSubpath()
            g.fill(fill, with: .color(color.opacity(0.14)))
            g.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
        }
        .accessibilityHidden(true)
    }
}

extension Totals {
    func detail(_ m: Metric) -> String {
        switch m {
        case .cpu: "\(cores.filter { $0 > 0.5 }.count) of \(cores.count) cores busy"
        case .memory: "of \(bytes(Machine.this.memory))" + (pressure > 1 ? " · running low" : "")
        case .disk: "Read \(bytes(read ?? 0))/s · Write \(bytes(written ?? 0))/s"
        case .power: battery.map { $0.plugged ? "Plugged in" : "On battery" } ?? " "
        case .network: "In \(speed(received ?? 0)) · Out \(speed(sent ?? 0))"
        case .gpu: gpuMemory > 0 ? "\(bytes(gpuMemory)) of memory" : " "
        }
    }
}

struct ProcessesPage: View {
    @Bindable var model: Model
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(Metric.main) { m in
                    if m != .cpu { Divider() }
                    Button { model.open(m) } label: { tile(m) }.buttonStyle(.plain).help("Open \(m.title) in Performance")
                }
            }
            .frame(height: 104)
            Divider()
            if model.frozen != nil {
                HStack { Image(systemName: "pause.circle"); Text("The list is frozen."); Button("Unfreeze") { model.frozen = nil } }.font(.callout).padding(6)
                Divider()
            }
            if model.settings.onlyPinned && model.shown.isEmpty { ContentUnavailableView("Nothing pinned is running", systemImage: "pin", description: Text("Right-click an app and choose Pin.")).frame(maxHeight: .infinity) }
            else if model.layout == .blocks { BlocksView(model: model) }
            else { ProcessList(model: model, programs: model.shown, layout: model.layout, search: model.search, selection: model.selection) }
        }
        .searchable(text: $model.search, placement: .toolbar, prompt: "Name, PID or path")
        .inspector(isPresented: $model.inspector) { Inspector(model: model).inspectorColumnWidth(min: 230, ideal: 270, max: 380) }
    }
    private func tile(_ m: Metric) -> some View {
        let values = model.curve(m), t = model.now.totals
        return VStack(alignment: .leading, spacing: 1) {
            Text(m.title).font(.callout).foregroundStyle(.secondary)
            Text(m.text(t.value(m))).font(.title2.weight(.semibold)).monospacedDigit()
            Text(t.cpu == nil ? " " : t.detail(m)).font(.caption).foregroundStyle(.secondary).monospacedDigit().minimumScaleFactor(0.75)
            Curve(values: values, top: Reading.named(m.rawValue).ceiling(values), color: m.color)
        }
        .lineLimit(1).padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 6).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - The side panel

struct Fact: View {
    var name: String, value: String
    init(_ n: String, _ v: String) { (name, value) = (n, v) }
    var body: some View {
        HStack(alignment: .firstTextBaseline) { Text(name).foregroundStyle(.secondary); Spacer(minLength: 12); Text(value).multilineTextAlignment(.trailing).textSelection(.enabled).monospacedDigit() }.font(.callout)
    }
}

struct Inspector: View {
    let model: Model
    var body: some View {
        let chosen = model.selection.compactMap(model.target)
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if chosen.count == 1 { one(chosen[0]) } else if chosen.count > 1 { several(chosen) } else { mac }
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func one(_ t: Target) -> some View {
        HStack(spacing: 12) {
            Image(nsImage: icon(t.path)).resizable().frame(width: 44, height: 44)
            VStack(alignment: .leading) {
                Text(t.name).font(.title3.weight(.semibold)).lineLimit(2)
                Text(t.procs.count == 1 ? "Process \(String(t.procs[0].pid))" : "\(t.procs.count) processes").foregroundStyle(.secondary)
            }
        }
        ForEach(notices(t), id: \.self) { Label($0, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange) }
        ForEach([Metric.cpu, .memory]) { m in
            let values = model.trails[t.id]?[m] ?? []
            VStack(alignment: .leading, spacing: 4) {
                Fact(m.title, m.text(t.value(m)))
                Curve(values: values, top: max((values.max() ?? 0) * 1.25, m == .cpu ? 0.05 : 1), color: m.color, length: 60).frame(height: 38)
            }
        }
        VStack(spacing: 6) {
            Fact("Disk", Metric.disk.text(t.value(.disk))); Fact("Network", Metric.network.text(t.value(.network))); Fact("GPU", Metric.gpu.text(t.value(.gpu)))
            Fact("Power", Metric.power.text(t.value(.power)))
        }
        Divider()
        VStack(spacing: 6) {
            if let p = t.lead {
                if t.procs.count == 1 { Fact("Started by", model.target(pid: p.ppid)?.name ?? "–") }
                Fact("User", userName(p.uid))
                Fact("Running since", Date(timeIntervalSince1970: p.start).formatted(date: .abbreviated, time: .shortened))
                let threads = t.procs.compactMap(\.threads), files = t.procs.compactMap(\.files)
                if !threads.isEmpty { Fact("Threads", "\(threads.reduce(0, +))") }
                if !files.isEmpty { Fact("Open files", "\(files.reduce(0, +))") }
                if t.procs.allSatisfy({ $0.nice == p.nice }) { Fact("Priority", Column.text("nice", Double(p.nice))) }
                if p.translated { Fact("Made for", "Intel Macs") }
                Signer(path: t.path)
            }
        }
        TextField("Add a note", text: Binding(get: { model.settings.notes[t.key] ?? "" }, set: { model.settings.notes[t.key] = $0.isEmpty ? nil : $0 }), axis: .vertical).textFieldStyle(.roundedBorder)
        if t.path.hasPrefix("/") { Text(t.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
        buttons([t])
    }

    private func notices(_ t: Target) -> [String] {
        (t.procs.contains(where: \.frozen) ? ["Not responding"] : []) + Set(t.procs.compactMap(\.warning)).sorted().map { $0 + ". It may have a leak; reopening it helps." }
    }

    @ViewBuilder private func several(_ all: [Target]) -> some View {
        Text("\(all.count) selected").font(.title3.weight(.semibold))
        VStack(spacing: 6) { ForEach(Metric.allCases) { m in Fact(m.title, m.text(all.compactMap { $0.value(m) }.reduce(0, +))) } }
        buttons(all)
    }

    private func buttons(_ all: [Target]) -> some View {
        let menu = Act.menu(for: all)
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(menu.filter(\.main).enumerated()), id: \.offset) { _, e in
                Button { e.run() } label: { Label(e.title, systemImage: e.symbol).frame(maxWidth: .infinity, alignment: .leading) }.buttonStyle(.borderless)
            }
            Menu { CommandButtons(all: menu.filter { !$0.main && !$0.title.isEmpty }) } label: { Label("More", systemImage: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
        }
    }

    @ViewBuilder private var mac: some View {
        let m = Machine.this, disk = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        Text(m.name).font(.title3.weight(.semibold))
        VStack(spacing: 6) {
            Fact("Chip", m.chip)
            Fact("Cores", m.slow > 0 ? "\(m.fast) fast, \(m.slow) efficient" : "\(m.cores.count)")
            if m.gpuCores > 0 { Fact("GPU", "\(m.gpuCores) cores") }
            Fact("Memory", bytes(m.memory))
            if let free = disk?.volumeAvailableCapacityForImportantUsage, let all = disk?.volumeTotalCapacity {
                Fact("Disk", "\(free.formatted(.byteCount(style: .file))) free of \(all.formatted(.byteCount(style: .file)))")
            }
            Fact("System", m.system)
            Fact("Processes", "\(model.now.procs.count)")
            Fact("On for", Duration.seconds(ProcessInfo.processInfo.systemUptime).formatted(.units(allowed: [.days, .hours, .minutes], width: .wide, maximumUnitCount: 2)))
        }
        Text("Select an app or process to see more about it.").font(.callout).foregroundStyle(.secondary)
    }
}

private struct Signer: View {
    let path: String
    @State private var name = "…"
    var body: some View { Fact("Signed by", name).task(id: path) { name = "…"; let p = path; name = await Task.detached { signer(p) }.value } }
}
