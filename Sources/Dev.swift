import SwiftUI
import SQLite3

/// Lookout --selftest: parsers, history arithmetic, and real readings checked against things made busy on purpose
func selfTest() {
    func check(_ ok: Bool, _ what: String) { print(ok ? "ok  " : "FAIL", what); if !ok { exit(1) } }
    check(Parse.time("23:06.20") == 1386.2 && Parse.time("1:02:03.5") == 3723.5, "ps times")
    check(Parse.nettop(",bytes_in,bytes_out,\nGoogle Chrome H.812,1000,24,\ncom.apple.Web.9,1,2,\n") == [812: 1024, 9: 3], "nettop rows")
    let tail = "  408000  146988             my node:54273  00102 00000104 00000000005e9cb2 00000081 01000800      2      0 000000"
    let net = Parse.netstat("tcp4       0      0  127.0.0.1.8080        127.0.0.1.49558        ESTABLISHED          780           78" + tail
        + "\ntcp46      0      0  *.3000                *.*                    LISTEN               0            0" + tail + "\nudp4       0      0  *.5353                *.*                             0            0" + tail)
    check(net.map(\.port) == [8080, 3000, 5353] && net[0].name == "my node" && net[0].pid == 54273 && net[0].remote == "127.0.0.1:49558" && net[1].state == "Listening" && net[2].state == "", "netstat rows")
    let uses = Parse.lsof("p5\ncvi\nfcwd\na \nn/a/b\nf3\nau\nn/a/b/c.txt\np6\nccat\nf4\nar\nn/a/bc\n", path: "/a/b")
    check(uses.count == 1 && uses[0].how == ["Working in this folder", "Open for writing"] && uses[0].files.count == 2, "lsof rows, without the folder that only starts the same")
    check(bytes(1536) == "1.5 KB" && bytes(1023 * 1024 * 1024) == "1.0 GB" && percent(0.004) == "0.4%" && percent(0.41) == "41%", "number wording")
    check(Sampler.bundle("/Applications/A.app/Contents/Helpers/B.app/Contents/MacOS/B") == "/Applications/A.app" && Sampler.isSystem("/usr/libexec/x") && !Sampler.isSystem("/usr/local/bin/x"), "grouping")

    let file = NSTemporaryDirectory() + "lookout-selftest-\(getpid()).sqlite"
    defer { for end in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file + end) } }
    let h = History(path: file), base = Int(Date().timeIntervalSince1970) / 60 * 60 - 600
    func moment(_ t: Int, _ cpu: Double) -> Snapshot {
        var s = Snapshot(); s.time = Date(timeIntervalSince1970: Double(t)); s.totals.cpu = cpu
        var p = Proc(pid: 1, ppid: 0, uid: 0, start: 0, name: "x", path: "/x"); p.cpu = cpu
        s.programs = [Program(key: "/x", name: "It's x", kind: .background, procs: [p])]; return s
    }
    for (t, v) in [(0, 0.2), (30, 0.4), (60, 0.9), (300, 0.1)] { h.add(moment(base + t, v)) }
    h.flush()
    let points = h.points("cpu", from: base - 3000, to: base + 600, step: 60), who = h.culprits(.cpu, from: base, to: base + 120)
    check(points.count == 3 && abs(points[0].average - 0.3) < 1e-9 && points[1].run == 0 && points[2].run == 1, "history minutes and the gap")
    check(who.count == 1 && abs(who[0].average - 0.6) < 1e-9 && who[0].name == "It's x", "history culprits")

    h.note("sleep", at: base + 150)
    check(h.reason(from: base + 120, to: base + 300) == "Asleep" && h.reason(from: base - 9000, to: base - 8000) == "Not recorded", "why there is a gap")
    h.watching = ["/x"]
    for t in [400, 401, 405] { var s = moment(base + t, 0.5); s.programs[0].procs[0].threads = 7; h.add(s) }
    check(h.points("threads", program: "/x", from: base, to: base + 600, step: 5).map(\.average) == [7, 7], "a watched app is kept every five seconds")
    // A history made by version 1, without power, keeps its rows
    let old = file + "-old"; defer { for end in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: old + end) } }
    var raw: OpaquePointer?; sqlite3_open(old, &raw)
    let v1 = "cpu REAL NOT NULL, memory REAL NOT NULL, disk REAL NOT NULL, network REAL NOT NULL, gpu REAL NOT NULL"
    sqlite3_exec(raw, "CREATE TABLE machine(t INTEGER PRIMARY KEY, \(v1)); CREATE TABLE program(t INTEGER, key TEXT, name TEXT, \(v1), PRIMARY KEY(t, key)) WITHOUT ROWID; INSERT INTO machine VALUES(\(base), 0.5, 1, 2, 3, 4); INSERT INTO program VALUES(\(base), '/x', 'x', 0.5, 1, 2, 3, 4)", nil, nil, nil)
    sqlite3_close(raw)
    let h1 = History(path: old); h1.add(moment(base + 60, 0.1)); h1.flush()
    check(h1.points("cpu", from: base, to: base + 120, step: 60).map(\.average) == [0.5, 0.1] && h1.culprits(.cpu, from: base, to: base + 60).count == 1 && h1.points("power", from: base, to: base + 59, step: 60).isEmpty, "a version 1 history opens with its rows")
    check(History(path: old, readOnly: true).points("cpu", from: base, to: base + 120, step: 60).count == 2, "Claude's read-only look at the history")

    check(net[0].matches("port:8080 node") && !net[0].matches("port:80") && net[1].matches("pid:1 | state:listening") && net[2].matches("udp") && net[0].matches(""), "port search")
    check(Launch.disabled("\t\"a.b\" => disabled\n\t\"c\" => enabled") == ["a.b": true, "c": false] && Launch.services("PID\tStatus\tLabel\n-\t-9\tx\n12\t0\ty z\n").map(\.pid) == [nil, 12], "launchctl lists")
    check(Launch.isPlain("system/com.a-b_c.d") && !Launch.isPlain("a'; rm b") && !Launch.isPlain("a/../b") && !Launch.isPlain(""), "only plain names are run as an administrator")
    let items = Launch.loginItems("Records for UID 0 : A\n #1:\n Name: No\n Type: app (0x2)\n Disposition: [enabled, allowed, notified]\n Records for UID 501 : B\n #1:\n  UUID: U\n  Name: Yes\n  Developer Name: (null)\n  Type: app (0x2)\n  Disposition: [disabled, allowed]\n\n #2:\n Name: D\n Type: developer (0x20)", uid: 501)
    check(items.count == 1 && items[0].name == "Yes" && !items[0].on && items[0].developer == "", "login items")
    let area = CGRect(x: 0, y: 0, width: 300, height: 200), parts = blocks([50, 25, 15, 9, 1], in: area)
    check(parts.count == 5 && abs(parts.map { $0.width * $0.height }.reduce(0, +) - 60000) < 0.01 && abs(parts[0].width * parts[0].height - 30000) < 0.01 && parts.allSatisfy { area.insetBy(dx: -0.01, dy: -0.01).contains($0) }
          && !parts.enumerated().contains { i, a in parts[(i + 1)...].contains { let x = a.intersection($0); return !x.isNull && x.width * x.height > 0.01 } }, "blocks fill the space without overlapping")
    func marks(_ f: (Int) -> Double) -> [Trends.Mark] { (0...40).map { Trends.Mark(time: Double($0) * 30, memory: f($0) * 1024 * 1024, files: 0, children: 0) } }
    check(Trends.warning(marks { 200 + Double($0) * 20 }) == "Memory keeps growing" && Trends.warning(marks { $0 < 15 ? 200 : 1500 }) == nil && Trends.warning(marks { 200 + Double($0 % 8) * 100 }) == nil, "leaks, but not one big document or a sawtooth")
    let set = Settings(from: Data(#"{"interval": 5, "unknown": 1, "pinned": ["/x"]}"#.utf8))
    check(set.interval == 5 && set.pinned == ["/x"] && set.menuReadings == Settings().menuReadings && Settings(from: set.data) == set && Settings(from: Data("junk".utf8)) == Settings(), "settings survive additions and junk")
    check(watts(0.05) == "50 mW" && watts(12.34) == "12.3 W" && InsideSheet.command(getpid()).contains("--selftest"), "watts, and a process's own command line")
    check((Claude.reply(["id": 1, "method": "tools/list"])?["result"] as? [String: Any])?["tools"] != nil && Claude.reply(["method": "notifications/initialized"]) == nil, "Claude's list of questions")

    // One core kept busy by a child, one file held open by another
    let busy = Process(); busy.executableURL = URL(fileURLWithPath: "/usr/bin/yes"); busy.standardOutput = FileHandle.nullDevice; try! busy.run()
    let held = NSTemporaryDirectory() + "lookout-held-\(getpid())"; FileManager.default.createFile(atPath: held, contents: nil)
    let tail2 = Process(); tail2.executableURL = URL(fileURLWithPath: "/usr/bin/tail"); tail2.arguments = ["-f", held]; try! tail2.run()
    func spent() -> Double { Parse.time(run("/bin/ps", ["-o", "time=", "-p", String(busy.processIdentifier)]).trimmingCharacters(in: .whitespacesAndNewlines)[...]) }
    let s = Sampler(); _ = s.sample(apps: []); let spent0 = spent(), clock0 = Date(); sleep(2)
    let real = (spent() - spent0) / Date().timeIntervalSince(clock0)   // what ps says it got: less than a core when the Mac is busy
    let t0 = Date(), two = s.sample(apps: []); let took = Date().timeIntervalSince(t0)
    let mine = two.procs.first { $0.pid == busy.processIdentifier }, cores = Double(ProcessInfo.processInfo.activeProcessorCount)
    let path = realpath(held, nil).map { String(cString: $0) }!
    let holders = Parse.lsof(run("/usr/sbin/lsof", ["-nPw", "-F", "pcfan"]), path: path)
    let child = busy.processIdentifier
    setpriority(PRIO_PROCESS, id_t(child), 10); kill(child, SIGSTOP); usleep(200_000)
    let three = s.sample(apps: []).procs.first { $0.pid == child }
    kill(child, SIGCONT); usleep(200_000)
    let four = s.sample(apps: []).procs.first { $0.pid == child }
    busy.terminate(); tail2.terminate(); try? FileManager.default.removeItem(atPath: held)
    check(real > 0.1 && mine?.cpu.map { abs($0 * cores - real) < 0.2 } ?? false, "a busy child reads as what ps says: \((mine?.cpu ?? 0) * cores) and \(real) of a core")
    check(three?.paused == true && three?.nice == 10 && four?.paused == false, "a paused, low-priority child is seen as one, and as running again")
    check((mine?.power ?? 0) > 0.05 && mine?.threads == 1 && mine?.files == 3 && mine?.translated == false, "its power, threads and files: \(watts(mine?.power ?? 0)), \(mine?.files ?? 0) files")
    let t = two.totals
    check((t.temperature.map { $0 > 10 && $0 < 115 } ?? true) && (t.cpuPower.map { $0 > 0.05 && $0 < 200 } ?? true) && (t.battery.map { $0.charge > 0 && $0.charge <= 1 && $0.health > 0.3 && $0.celsius > 0 && $0.celsius < 70 } ?? true), "sensors are in a sensible range")
    print("    temperature \(t.temperature.map(degrees) ?? "none"), whole Mac \(watts(t.power ?? 0)), CPU \(watts(t.cpuPower ?? 0)), GPU \(watts(t.gpuPower ?? 0)), battery \(t.battery.map { "\(percent($0.charge)), health \(percent($0.health)), \($0.cycles) cycles, \(degrees($0.celsius)), drain \(watts($0.watts))" } ?? "none"), disks \(t.disks.map(\.name)), nets \(t.nets.map(\.name)), signer \(signer("/Applications/Safari.app"))")
    check(holders.contains { $0.pid == tail2.processIdentifier && $0.how == ["Open for reading"] }, "finds who holds a file")
    check(two.procs.contains { $0.uid == 0 && $0.cpu != nil }, "system processes are readable too")
    let live = Parse.netstat(run("/usr/sbin/netstat", ["-anvW"]))
    print("    \(two.procs.count) processes, \(two.programs.count) programs, sample took \(Int(took * 1000)) ms, CPU \(percent(two.totals.cpu ?? -1)), sum of processes \(percent(two.procs.compactMap(\.cpu).reduce(0, +))), memory \(bytes(two.totals.memory)), swap \(bytes(two.totals.swap)), GPU \(percent(two.totals.gpu ?? -1)) sum \(percent(two.procs.compactMap(\.gpu).reduce(0, +))), net \(bytes(two.totals.received ?? -1)), disk \(bytes(two.totals.read ?? -1)) \(bytes(two.totals.written ?? -1)), connections \(live.count), cores \(Machine.this.cores)")
}

/// Made-up programs and curves for the pictures in the README
@MainActor private func demo(_ m: Model) {
    m.demo = true
    let gb = 1024.0 * 1024 * 1024, mb = 1024.0 * 1024
    func wave(_ i: Int, _ low: Double, _ high: Double, _ pace: Double) -> Double { low + (high - low) * (0.5 + 0.3 * sin(Double(i) / pace) + 0.2 * sin(Double(i) / pace * 2.7 + 1)) }
    let list: [(String, String, Kind, Double, Double, Double, Double, Double, Double, Int)] = [
        ("Xcode", "/Applications/Xcode.app", .app, 0.142, 2.4 * gb, 18 * mb, 0, 0.01, 2.9, 4), ("Safari", "/Applications/Safari.app", .app, 0.061, 1.6 * gb, 0.4 * mb, 3.1 * mb, 0.08, 1.2, 9),
        ("Photos", "/System/Applications/Photos.app", .app, 0.038, 0.9 * gb, 6.2 * mb, 0, 0.12, 0.9, 2), ("Music", "/System/Applications/Music.app", .app, 0.012, 0.4 * gb, 0, 0.2 * mb, 0.01, 0.2, 2),
        ("Mail", "/System/Applications/Mail.app", .app, 0.004, 0.3 * gb, 0, 0.02 * mb, 0, 0.06, 3), ("Notes", "/System/Applications/Notes.app", .app, 0.001, 0.15 * gb, 0, 0, 0, 0.01, 1), ("Calendar", "/System/Applications/Calendar.app", .app, 0, 0.12 * gb, 0, 0, 0, 0, 1),
        ("node", "/usr/local/bin/node", .background, 0.027, 0.5 * gb, 0.3 * mb, 0.1 * mb, 0, 0.5, 3), ("python3", "/usr/local/bin/python3", .background, 0.009, 0.1 * gb, 0, 0, 0, 0.1, 1),
        ("WindowServer", "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer", .system, 0.031, 0.6 * gb, 0, 0, 0.09, 0, 1), ("mds_stores", "/System/Library/Frameworks/CoreServices.framework/Frameworks/Metadata.framework/Versions/A/Support/mds_stores", .system, 0.018, 0.2 * gb, 0, 0, 0, 0, 1),
        ("coreaudiod", "/usr/sbin/coreaudiod", .system, 0.006, 0.05 * gb, 0, 0, 0, 0, 1), ("launchd", "/sbin/launchd", .system, 0.001, 0.03 * gb, 0, 0, 0, 0, 1)]
    var pid: pid_t = 400
    var s = Snapshot()
    s.programs = list.map { name, path, kind, cpu, memory, disk, network, gpu, power, count in
        let procs = (0..<count).map { i in
            pid += 7
            var p = Proc(pid: pid, ppid: 1, uid: 0, start: Date().timeIntervalSince1970 - 9000, name: i == 0 ? name : "\(name) helper", path: path)
            let part = i == 0 ? (count == 1 ? 1 : 0.6) : 0.4 / Double(count - 1)
            p.cpu = cpu * part; p.memory = memory * part; p.read = disk * part; p.written = 0; p.network = network * part; p.gpu = gpu * part; p.power = power * part; p.group = path
            p.slowed = name == "python3"; if name == "node" { p.warning = "Memory keeps growing" }
            return p
        }
        return Program(key: path, name: name, kind: kind, procs: procs)
    }
    m.live = (0..<Model.length).map { i in
        var t = Totals()
        t.cores = (0..<10).map { wave(i + $0 * 13, 0.05, 0.9, 6 + Double($0)) }; t.cpu = wave(i, 0.18, 0.5, 9); t.memory = wave(i, 9.5, 11.5, 30) * gb
        t.read = wave(i, 0, 40, 5) * mb; t.written = wave(i, 0, 14, 7) * mb; t.received = wave(i, 0, 6, 8) * mb; t.sent = wave(i, 0, 1, 11) * mb; t.gpu = wave(i, 0.05, 0.5, 12); t.gpuMemory = 1.1 * gb; t.power = wave(i, 5, 14, 9)
        return t
    }
    s.totals = m.live.last!; m.now = s
}

@MainActor private var kept: [NSWindow] = []

/// Lookout --script "page=history;layout=tree;search=safari;select=Safari;wait=5;print;quit": the app drives itself for tests
@MainActor func runScript(_ script: String) async {
    setvbuf(stdout, nil, _IONBF, 0)
    let m = Model.shared; m.testing = true
    for step in script.split(separator: ";") {
        let p = step.split(separator: "=", maxSplits: 1).map(String.init), arg = p.count > 1 ? p[1] : ""
        switch p[0] {
        case "page": m.page = Page(rawValue: arg) ?? m.page
        case "layout": m.layout = Layout(rawValue: arg) ?? m.layout
        case "metric": m.metric = Metric(rawValue: arg) ?? m.metric; m.detail = arg
        case "search": m.search = arg
        case "select": m.selection = Set(m.now.programs.filter { $0.name == arg }.map(\.id))
        case "file": m.watched = arg.isEmpty ? nil : URL(fileURLWithPath: arg)
        case "slow": Act.slow(m.selection.compactMap(m.target), arg != "off")
        case "pid": m.selection = Set([m.target(pid: pid_t(arg) ?? 0)?.id].compactMap { $0 })
        case "end": Act.end(m.selection.compactMap(m.target), arg == "force" ? .force : .quit, tree: arg == "tree", asked: true)   // without the question
        case "range": m.settings.range = Int(arg) ?? 3600
        case "set": let kv = arg.split(separator: ":", maxSplits: 1); m.settings = Settings(from: Data("{\"\(kv[0])\": \(kv[1])}".utf8), over: m.settings)
        case "pause": Act.pause(m.selection.compactMap(m.target), arg != "off", asked: true)
        case "nice": Act.priority(m.selection.compactMap(m.target), Int(arg) ?? 0)
        case "inside": m.inspecting = m.selection.first.flatMap(m.target).flatMap { t in t.lead.map { Target(id: $0.id, name: $0.name, path: $0.path, procs: [$0], program: nil) } }
        case "command": m.command = true
        case "control": let a = arg.split(separator: " ").map(String.init); print("control:", Launch.control(a, admin: false) ?? "done", Launch.disabled(run("/bin/launchctl", ["print-disabled", Launch.user]))[String(a.last!.split(separator: "/").last!)] as Any)
        case "watch": m.watchPage = true; m.settings.watched = m.selection.compactMap(m.target).map { Watch(key: $0.key, name: $0.name) }
        case "ports": m.portSearch = arg
        case "demo": demo(m)
        case "panelside": m.inspector = arg != "off"
        case "freeze": m.frozen = m.now
        case "settings": Windows.settings?()
        case "picture": if let d = menuPicture(m).tiffRepresentation { try? NSBitmapImageRep(data: d)?.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: arg)) }
        case "panel":
            let w = NSWindow(contentViewController: NSHostingController(rootView: MenuPanel(model: m))); w.isReleasedWhenClosed = false; w.orderFrontRegardless(); kept.append(w)
        case "shoot":   // every window but the main one, drawn by itself
            for w in NSApp.windows where w.isVisible && w.identifier?.rawValue.hasPrefix("main") != true && w.frame.height > 40 {
                guard let v = w.contentView, let r = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
                v.cacheDisplay(in: v.bounds, to: r); try? r.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: arg + "-\(w.windowNumber).png")); print("shot", w.title, v.bounds.size)
            }
        case "windows": print(NSApp.windows.map { "\($0.identifier?.rawValue ?? "-") \($0.isVisible) \($0.windowNumber)" }.joined(separator: "\n")); print("at centre", WindowPicker.window(at: CGPoint(x: 700, y: 450)) as Any)
        case "close": m.testing = false; NSApp.windows.first { $0.isVisible }?.close()
        case "wait": try? await Task.sleep(for: .seconds(Double(arg) ?? 1))
        case "print":
            print("pid=\(getpid()) windows=\(NSApp.windows.filter(\.isVisible).count) samples=\(m.live.count) programs=\(m.now.programs.count) age=\(Int(-m.now.time.timeIntervalSinceNow))s")
            for t in m.selection.compactMap(m.target) { print("  \(t.name): \(t.procs.count) processes, cpu \(Metric.cpu.text(t.value(.cpu))), memory \(Metric.memory.text(t.value(.memory))), slowed \(t.procs.allSatisfy(\.slowed)), paused \(t.procs.allSatisfy(\.paused)), frozen \(t.procs.contains(where: \.frozen)), nice \(t.procs.map(\.nice))") }
        case "quit": NSApp.terminate(nil)
        default: print("no step", step)
        }
        try? await Task.sleep(for: .milliseconds(500))
    }
}
