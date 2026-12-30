import SwiftUI

enum Page: String, CaseIterable, Identifiable { case processes, performance, history, ports, startup
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
}
enum Layout: String, CaseIterable, Identifiable { case apps, tree, list, users, blocks
    var id: String { rawValue }
    var title: String { switch self { case .apps: "By App"; case .tree: "Tree"; case .list: "List"; case .users: "By User"; case .blocks: "Blocks" } }
    var symbol: String { switch self { case .apps: "square.grid.2x2"; case .tree: "list.bullet.indent"; case .list: "list.bullet"; case .users: "person.2"; case .blocks: "rectangle.split.2x2" } }
}

@MainActor @Observable final class Model {
    static let shared = Model()
    static var length: Int { Int(300 / shared.settings.interval) }   // samples kept for the live curves: five minutes

    var page = Page.processes
    var layout = Layout.apps
    var search = ""
    var portSearch = ""
    var metric = Metric.cpu
    var selection: Set<String> = []
    var inspector = true
    var now = Snapshot()
    var live: [Totals] = []
    var trails: [String: [Metric: [Double]]] = [:]
    var frozen: Snapshot?      // the list stands still; everything else goes on
    var detail = "cpu"         // the reading Performance shows
    var watched: URL?          // the file or folder whose users are being shown
    var inspecting: Target?    // the process being looked into
    var command = false        // the "run a command" sheet
    var watchPage = false      // History shows a watched app rather than the Mac
    var watchKey: String?
    var settings = Settings.load() { didSet { if settings != oldValue { settings.save(); apply(oldValue) } } }
    let sampler = Sampler()
    let history: History
    let historyPath: String
    @ObservationIgnored var testing = false   // a test copy sits behind other windows but should act as if it were seen
    @ObservationIgnored var demo = false      // made-up numbers for pictures: nothing real is read or shown
    @ObservationIgnored private var busy = false
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var lastTick = Date.distantPast
    @ObservationIgnored private var ruled: Set<String> = []   // process and rule pairs already dealt with

    private init() {
        historyPath = ProcessInfo.processInfo.environment["LOOKOUT_DB"] ?? Self.folder + "/history.sqlite"
        history = History(path: historyPath)
    }
    /// A test run never touches the real history
    static let folder = Settings.testing ? NSTemporaryDirectory() + "lookout-test" : NSHomeDirectory() + "/Library/Application Support/Lookout"
    var historySize: Int { ["", "-wal"].compactMap { (try? FileManager.default.attributesOfItem(atPath: historyPath + $0))?[.size] as? Int }.reduce(0, +) }

    func start() {
        guard timer == nil else { return }
        // Without this macOS slows the timer of a hidden app, and the history gets holes
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Recording history")
        for (name, kind) in [(NSWorkspace.willSleepNotification, "sleep"), (NSWorkspace.didWakeNotification, "wake")] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [sampler, history] _ in sampler.queue.async { history.note(kind) } }
        }
        apply(nil)
        sampler.queue.async { [history] in history.note("open"); history.prune(now: Int(Date().timeIntervalSince1970)) }
        tick()
    }

    /// Puts changed settings to work
    private func apply(_ old: Settings?) {
        let s = settings
        (Units.bits, Units.fahrenheit) = (s.bits, s.fahrenheit)
        if old?.interval != s.interval {
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: s.interval, repeats: true) { _ in MainActor.assumeIsolated { Model.shared.tick() } }
            timer?.tolerance = s.interval / 10
            live = []
        }
        if old?.appearance != s.appearance { NSApp.appearance = s.appearance == "system" ? nil : NSAppearance(named: s.appearance == "dark" ? .darkAqua : .aqua) }
        if old?.shortcut != s.shortcut, !Settings.testing { Shortcut.set(s.shortcut) }
        if old?.rules != s.rules { ruled = []; if old != nil { applyRules() } }
        if old == nil || old?.days != s.days || old?.kept != s.kept || old?.watched != s.watched {
            let watching = Set(s.watched.filter(\.on).map(\.key)), days = s.days, kept = s.kept
            sampler.queue.async { [history] in history.watching = watching; history.days = days; history.kept = kept }
        }
        Floating.update(self)
    }

    private func tick() {
        let seen = testing || NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) && $0.identifier?.rawValue.hasPrefix("main") == true }
        // Out of sight, slower is enough: five seconds for the menu bar, ten for the history alone
        let wait = seen ? 0 : settings.menuBar || settings.floating ? 4.5 : 9.5
        guard !demo, !busy, Date().timeIntervalSince(lastTick) > wait else { return }
        let gap = Date().timeIntervalSince(lastTick)
        busy = true; lastTick = Date()
        let apps = Set(NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.map(\.processIdentifier))
        sampler.queue.async { [sampler, history] in
            let s = sampler.sample(apps: apps)
            history.add(s)
            DispatchQueue.main.async { MainActor.assumeIsolated { self.take(s, gap) } }
        }
    }

    private func take(_ s: Snapshot, _ gap: Double) {
        busy = false
        if demo { return }
        now = s
        applyRules()
        guard s.totals.cpu != nil else { live = []; return }   // just opened, or the Mac slept
        live += Array(repeating: s.totals, count: min(Self.length, max(1, Int((gap / settings.interval).rounded()))))   // a slower look fills the time it stands for
        if live.count > Self.length { live.removeFirst(live.count - Self.length) }
        var next: [String: [Metric: [Double]]] = [:]
        func remember(_ id: String, _ value: (Metric) -> Double?) {
            var t = trails[id] ?? [:]
            for m in [Metric.cpu, .memory] { t[m, default: []].append(value(m) ?? 0); if t[m]!.count > 60 { t[m]!.removeFirst() } }
            next[id] = t
        }
        for p in s.programs { remember(p.id, p.value); for q in p.procs { remember(q.id, q.value) } }
        trails = next
    }

    private func applyRules() {
        for r in settings.rules where r.on && (r.slow || r.nice > 0) {
            guard let p = now.programs.first(where: { $0.key == r.key }) else { continue }
            let new = p.procs.filter { $0.uid == getuid() && ruled.insert($0.id + r.key).inserted }
            guard !new.isEmpty else { continue }
            let t = [Target(id: p.id, name: p.name, path: p.key, procs: new, program: nil)]
            if r.slow { Act.slow(t, true) }
            for q in new where q.nice < r.nice { setpriority(PRIO_PROCESS, id_t(q.pid), Int32(r.nice)) }
        }
    }

    func open(_ m: Metric) { (metric, detail, page) = (m, m.rawValue, .performance) }
    func curve(_ m: Metric) -> [Double] { live.map { $0.value(m) ?? 0 } }

    /// The readings this Mac really gives
    var readings: [Reading] {
        guard let t = live.last else { return Reading.known.filter { $0.metric != nil } }
        let extras = t.extras
        return Reading.known.filter { $0.metric.map { t.value($0) != nil } ?? (extras[$0.id] != nil) } + extras.keys.filter { $0.hasPrefix("disk.") || $0.hasPrefix("net.") }.sorted().map(Reading.named)
    }
    /// Has it passed the level the person set?
    func isHigh(_ id: String, _ v: Double?) -> Bool {
        guard let v, let limit = settings.limits[id] else { return false }
        return (id == "memory" ? v / Machine.this.memory : v) >= limit
    }

    /// The programs the list shows, after "hide macOS" and "only pinned"
    var shown: [Program] {
        (frozen ?? now).programs.filter { p in (!settings.hideSystem || p.kind != .system) && (!settings.onlyPinned || settings.pinned.contains(p.key)) }
    }

    /// What an id in the list stands for
    func target(_ id: String) -> Target? {
        if let p = now.programs.first(where: { $0.id == id }) { return Target(id: id, name: p.name, path: p.key, procs: p.procs, program: p) }
        for g in now.programs { if let p = g.procs.first(where: { $0.id == id }) { return Target(id: id, name: p.name, path: p.path, procs: [p], program: nil) } }
        return nil
    }
    func target(pid: pid_t) -> Target? { now.programs.lazy.flatMap(\.procs).first { $0.pid == pid }.flatMap { target($0.id) } }

    func reveal(pid: pid_t) {
        guard let t = target(pid: pid) else { return }
        (settings.hideSystem, settings.onlyPinned) = (false, false)
        frozen = nil
        (page, layout, search, selection, inspector) = (.processes, .list, "", [t.id], true)
    }
    func reveal(key: String) {
        guard let p = now.programs.first(where: { $0.key == key }) else { return }
        if p.kind == .system { settings.hideSystem = false }
        settings.onlyPinned = false; frozen = nil
        (page, layout, search, selection, inspector) = (.processes, .apps, "", [p.id], true)
    }
}

struct Target: Identifiable {
    var id: String, name: String, path: String, procs: [Proc], program: Program?
    var key: String { program?.key ?? procs.first?.group ?? path }
    /// The app itself rather than one of its helpers
    var lead: Proc? {
        let own = (Sampler.bundle(key) ?? key) + "/Contents/MacOS/"
        return procs.filter { $0.path.hasPrefix(own) }.min { $0.start < $1.start } ?? procs.min { $0.start < $1.start }
    }
    func value(_ m: Metric) -> Double? { program?.value(m) ?? procs.first?.value(m) }
}

@MainActor private var icons: [String: NSImage] = [:]
@MainActor func icon(_ path: String) -> NSImage {
    let file = Sampler.bundle(path) ?? path
    if let i = icons[file] { return i }
    let i = file.hasPrefix("/") ? NSWorkspace.shared.icon(forFile: file) : NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)!
    icons[file] = i
    return i
}
