import SwiftUI

// MARK: - What gets measured

enum Metric: String, CaseIterable, Identifiable {
    case cpu, memory, disk, network, gpu, power
    static let main: [Metric] = [.cpu, .memory, .disk, .network, .gpu]   // the strip above the process list
    var id: String { rawValue }
    var title: String { switch self { case .cpu: "CPU"; case .memory: "Memory"; case .disk: "Disk"; case .network: "Network"; case .gpu: "GPU"; case .power: "Power" } }
    var symbol: String { switch self { case .cpu: "cpu"; case .memory: "memorychip"; case .disk: "internaldrive"; case .network: "network"; case .gpu: "display"; case .power: "bolt" } }
    var color: Color { switch self { case .cpu: .blue; case .memory: .purple; case .disk: .orange; case .network: .green; case .gpu: .pink; case .power: .yellow } }
    /// CPU and GPU are shares of the whole machine (0...1), memory is bytes, disk and network are bytes a second
    func text(_ v: Double?) -> String {
        guard let v else { return "–" }
        switch self { case .cpu, .gpu: return percent(v); case .memory: return bytes(v); case .disk: return bytes(v) + "/s"; case .network: return speed(v); case .power: return watts(v) }
    }
}

struct Proc: Identifiable {
    var pid: pid_t, ppid: pid_t, uid: uid_t, start: Double
    var name: String, path: String
    var memory = 0.0
    // nil = macOS doesn't tell an ordinary app (disk use of system processes), or it's the first look at this process
    var cpu: Double?, read: Double?, written: Double?, network: Double?, gpu: Double?
    var power: Double?, threads: Int?, files: Int?      // only for the user's own processes
    var nice = 0, slowed = false, paused = false, frozen = false, translated = false
    var warning: String?                                 // something that looks like a leak
    var group = ""
    var id: String { "p:\(pid):\(start)" }
    var disk: Double? { read == nil && written == nil ? nil : (read ?? 0) + (written ?? 0) }
    func value(_ m: Metric) -> Double? { switch m { case .cpu: cpu; case .memory: memory; case .disk: disk; case .network: network; case .gpu: gpu; case .power: power } }
}

enum Kind: Int, CaseIterable { case app, background, system
    var title: String { switch self { case .app: "Apps"; case .background: "Background"; case .system: "macOS" } }
}

/// One program with all its helper processes
struct Program: Identifiable {
    var key: String, name: String, kind: Kind, procs: [Proc]
    var id: String { "a:" + key }
    func value(_ m: Metric) -> Double? {
        let all = procs.compactMap { $0.value(m) }
        return all.isEmpty ? nil : all.reduce(0, +)
    }
}

struct Totals {
    var cpu: Double?, cores: [Double] = []
    var memory = 0.0, wired = 0.0, compressed = 0.0, cached = 0.0, swap = 0.0, pressure = 1
    var read: Double?, written: Double?, received: Double?, sent: Double?, gpu: Double?, gpuMemory = 0.0
    var kernel: Double?, disks: [Device] = [], nets: [Device] = []
    var power: Double?, cpuPower: Double?, gpuPower: Double?, npuPower: Double?
    var extras: [String: Double] = [:]      // the lot of them by Reading id, for the graphs and the history
    var sensors: [Sensor] = [], temperature: Double?, battery: Battery?
    func value(_ m: Metric) -> Double? {
        switch m {
        case .cpu: cpu; case .memory: memory; case .gpu: gpu; case .power: power
        case .disk: read.flatMap { r in written.map { r + $0 } }
        case .network: received.flatMap { r in sent.map { r + $0 } }
        }
    }
}

struct Snapshot { var time = Date(), totals = Totals(), programs: [Program] = []
    var procs: [Proc] { programs.flatMap(\.procs) }
}

struct Connection: Identifiable {
    var proto: String, local: String, port: Int, remote: String, state: String, pid: pid_t, name: String, id: String

    /// "node", "port:3000", "pid:12 | pid:13", "state:listening tcp": words must all fit, | means or
    func matches(_ search: String) -> Bool {
        let ways = search.split(separator: "|").map { $0.split(separator: " ") }.filter { !$0.isEmpty }
        return ways.isEmpty || ways.contains { $0.allSatisfy { word in
            let p = word.split(separator: ":", maxSplits: 1), field = p.count == 2 ? p[0].lowercased() : "", v = p.count == 2 ? String(p[1]) : ""
            func has(_ s: String, _ w: String) -> Bool { s.localizedCaseInsensitiveContains(w) }
            switch field {
            case "port": return String(port) == v || remote.hasSuffix(":" + v)
            case "pid": return String(pid) == v
            case "name", "app": return has(name, v)
            case "state": return has(state, v)
            case "kind": return has(proto, v)
            case "ip": return has(local, v) || has(remote, v)
            default: let w = String(word); return has(name, w) || String(port) == w || has(local, w) || has(remote, w) || proto.lowercased() == w.lowercased()
            }
        } }
    }
}

/// How a process is using a file or folder
struct FileUse: Identifiable { var pid: pid_t, name: String, how: Set<String>, files: Set<String>; var id: pid_t { pid } }

struct Device: Identifiable { var id: String, name: String, read: Double?, written: Double? }   // for a network port: received and sent
struct Sensor: Identifiable { var name: String, celsius: Double; var id: String { name } }
struct Battery { var charge: Double, charging: Bool, plugged: Bool, cycles: Int, health: Double, celsius: Double, watts: Double, minutes: Int? }   // watts: above zero while it drains

// MARK: - Every reading that can be drawn over time

struct Reading: Identifiable, Hashable {
    enum Unit { case share, bytes, rate, network, watts, celsius, count }
    var id: String, title: String, group: String, unit: Unit
    var metric: Metric? { Metric(rawValue: id) }
    var color: Color {
        if let m = metric { return m.color }
        let named: [String: Color] = ["temperature": .red, "battery": .mint, "swap": .indigo, "compressed": .brown, "kernel": .cyan, "read": .orange, "written": .brown, "received": .green, "sent": .teal, "cpuPower": .blue, "gpuPower": .pink, "npuPower": .indigo, "drain": .yellow]
        return named[id] ?? [.teal, .indigo, .mint, .brown, .cyan][id.utf8.reduce(7) { ($0 &* 31 &+ Int($1)) % 9973 } % 5]
    }

    static let known: [Reading] = Metric.allCases.map { m in
        let unit: Unit = switch m { case .cpu, .gpu: .share; case .memory: .bytes; case .disk: .rate; case .network: .network; case .power: .watts }
        return Reading(id: m.rawValue, title: m.title, group: "Main", unit: unit)
    } + [
        Reading(id: "kernel", title: "CPU used by macOS itself", group: "CPU", unit: .share),
        Reading(id: "swap", title: "Swap", group: "Memory", unit: .bytes), Reading(id: "compressed", title: "Compressed memory", group: "Memory", unit: .bytes),
        Reading(id: "read", title: "Disk reading", group: "Disk", unit: .rate), Reading(id: "written", title: "Disk writing", group: "Disk", unit: .rate),
        Reading(id: "received", title: "Network in", group: "Network", unit: .network), Reading(id: "sent", title: "Network out", group: "Network", unit: .network),
        Reading(id: "cpuPower", title: "CPU power", group: "Power", unit: .watts), Reading(id: "gpuPower", title: "GPU power", group: "Power", unit: .watts),
        Reading(id: "npuPower", title: "Neural Engine power", group: "Power", unit: .watts), Reading(id: "drain", title: "Battery drain", group: "Power", unit: .watts),
        Reading(id: "battery", title: "Battery charge", group: "Power", unit: .share),
        Reading(id: "temperature", title: "Chip temperature", group: "Temperature", unit: .celsius),
        Reading(id: "temperature.Battery", title: "Battery temperature", group: "Temperature", unit: .celsius), Reading(id: "temperature.Storage", title: "Storage temperature", group: "Temperature", unit: .celsius),
    ]
    /// Only kept for a watched app
    static let counts = [Reading(id: "threads", title: "Threads", group: "Main", unit: .count), Reading(id: "files", title: "Open files", group: "Main", unit: .count)]
    static func named(_ id: String) -> Reading {
        if let r = (known + counts).first(where: { $0.id == id }) { return r }
        let name = String(id.drop { $0 != "." }.dropFirst())
        return id.hasPrefix("net.") ? Reading(id: id, title: name, group: "Network", unit: .network) : Reading(id: id, title: name, group: "Disk", unit: .rate)
    }
    func text(_ v: Double?) -> String {
        guard let v else { return "–" }
        switch unit { case .share: return percent(v); case .bytes: return bytes(v); case .rate: return bytes(v) + "/s"; case .network: return speed(v); case .watts: return watts(v); case .celsius: return degrees(v); case .count: return Int(v.rounded()).formatted() }
    }
    /// The top of its graph
    func ceiling(_ values: [Double], close: Bool = false) -> Double {
        let most = values.max() ?? 0
        // One app is small next to the whole Mac, so its graph fits the app
        if close, unit == .share { return min(1, max(0.05, most * 1.25)) }
        if close, unit == .bytes { return max(50 * 1024 * 1024, most * 1.25) }
        switch unit {
        case .share: return 1
        case .bytes: return id == "memory" ? Machine.this.memory : max(1024 * 1024 * 1024, most * 1.2)
        case .celsius: return max(100, most)
        case .count: return max(10, most * 1.2)
        case .watts: return [5, 10, 20, 50, 100, 200, 500].first { $0 >= most } ?? most
        case .rate, .network: return [1, 2, 5, 10, 20, 50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000].map { $0 * 1024 * 1024 }.first { $0 >= most } ?? most
        }
    }
}

extension Totals {
    /// Everything besides the six main readings, by Reading id. Only what this Mac really reports.
    func gathered() -> [String: Double] {
        var e: [String: Double] = ["swap": swap, "compressed": compressed]
        for (k, v) in [("kernel", kernel), ("read", read), ("written", written), ("received", received), ("sent", sent), ("cpuPower", cpuPower), ("gpuPower", gpuPower), ("npuPower", npuPower), ("temperature", temperature)] { if let v { e[k] = v } }
        if let b = battery { e["battery"] = b.charge; e["drain"] = max(0, b.watts) }
        for s in sensors where s.name == "Battery" || s.name == "Storage" { e["temperature." + s.name] = s.celsius }
        if disks.count > 1 { for d in disks { if let r = d.read, let w = d.written { e["disk." + d.name] = r + w } } }
        for d in nets { if let r = d.read, let w = d.written { e["net." + d.name] = r + w } }
        return e
    }
    func reading(_ id: String) -> Double? { Metric(rawValue: id).map(value) ?? extras[id] }
}

// MARK: - Words

/// How the person wants numbers shown. Set from the settings, read everywhere.
enum Units { nonisolated(unsafe) static var bits = false, fahrenheit = false }

func speed(_ v: Double) -> String {
    guard Units.bits else { return bytes(v) + "/s" }
    var v = v * 8, unit = 0
    while v >= 1000 && unit < 3 { v /= 1000; unit += 1 }
    return String(format: unit == 0 || v >= 99.95 ? "%.0f %@" : "%.1f %@", v, ["b/s", "Kb/s", "Mb/s", "Gb/s"][unit])
}
func watts(_ v: Double) -> String { v < 0.005 ? "0 W" : v < 0.1 ? String(format: "%.0f mW", v * 1000) : String(format: "%.1f W", v) }
func degrees(_ c: Double) -> String { "\(Int((Units.fahrenheit ? c * 9 / 5 + 32 : c).rounded()))°" + (Units.fahrenheit ? "F" : "C") }

func percent(_ v: Double) -> String { let p = v * 100; return p >= 0.05 && p < 9.95 ? String(format: "%.1f%%", p) : "\(Int(p.rounded()))%" }

func bytes(_ v: Double) -> String {
    var v = v, unit = 0
    while v >= 1000 && unit < 4 { v /= 1024; unit += 1 }
    return String(format: unit == 0 || v >= 99.95 ? "%.0f %@" : "%.1f %@", v, ["B", "KB", "MB", "GB", "TB"][unit])
}

// MARK: - Reading what the system tools print

/// Runs a tool and returns what it printed. Call it off the main thread.
func run(_ tool: String, _ args: [String]) -> String {
    let p = Process(), out = Pipe()
    p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
    p.standardOutput = out; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
    do { try p.run() } catch { return "" }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

/// Runs a shell command after macOS asks for the password. nil = cancelled or refused. Only ever pass fixed text and numbers.
func runAsAdmin(_ command: String) -> String? {
    let p = Process(), out = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", "do shell script \"\(command)\" with administrator privileges without altering line endings"]
    p.standardOutput = out; p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return nil }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return p.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
}

enum Parse {
    /// ps time: "23:06.20" or "1:02:03.40", in seconds
    static func time(_ s: Substring) -> Double { s.split(separator: ":").reduce(0) { $0 * 60 + (Double($1) ?? 0) } }

    /// nettop: "Google Chrome H.812,1024,2048," → bytes in + out for each process
    static func nettop(_ text: String) -> [pid_t: Double] {
        var out: [pid_t: Double] = [:]
        for line in text.split(separator: "\n") {
            let f = line.split(separator: ",", omittingEmptySubsequences: false)
            guard f.count >= 4, let i = Double(f[f.count - 3]), let o = Double(f[f.count - 2]) else { continue }
            let who = f[0..<(f.count - 3)].joined(separator: ",")
            if let pid = who.split(separator: ".").last.flatMap({ pid_t($0) }) { out[pid, default: 0] += i + o }
        }
        return out
    }

    private static func address(_ s: Substring) -> (String, Int) {   // "127.0.0.1.8080", "*.*", "fe80::1%en0.443"
        guard let dot = s.lastIndex(of: ".") else { return (String(s), 0) }
        return (String(s[..<dot]), Int(s[s.index(after: dot)...]) ?? 0)
    }

    /// netstat -anvW: the process is "name:pid", and the name may hold spaces, so it is found by its shape
    static func netstat(_ text: String) -> [Connection] {
        let shape = #/\s+\d+\s+\d+\s+\d+\s+\d+\s+(\S.*?):(\d+)\s+[0-9a-f]{5}\s+[0-9a-f]{8}\s+([0-9a-f]{16})/#
        var out: [Connection] = []
        for line in text.split(separator: "\n") where line.hasPrefix("tcp") || line.hasPrefix("udp") {
            let f = line.split(separator: " ", maxSplits: 6, omittingEmptySubsequences: true)
            guard f.count > 5, let m = line.firstMatch(of: shape), let pid = pid_t(m.2) else { continue }
            let (local, port) = address(f[3]), (far, farPort) = address(f[4])
            let state = line.hasPrefix("tcp") ? f[5].replacingOccurrences(of: "_", with: " ").capitalized : ""
            out.append(Connection(proto: f[0].hasPrefix("tcp") ? "TCP" : "UDP", local: local == "*" ? "Any address" : local, port: port,
                                  remote: farPort == 0 ? "" : "\(far):\(farPort)", state: state == "Listen" ? "Listening" : state,
                                  pid: pid, name: String(m.1), id: "\(f[0])\(m.3)\(f[3])\(f[4])"))
        }
        return out
    }

    /// lsof -F pcfan: who uses `path`, or anything inside it
    static func lsof(_ text: String, path: String) -> [FileUse] {
        func plain(_ s: String) -> String { s.hasPrefix("/System/Volumes/Data/") ? String(s.dropFirst("/System/Volumes/Data".count)) : s }
        let target = plain(path), inside = target.hasSuffix("/") ? target : target + "/"
        var found: [pid_t: FileUse] = [:], pid: pid_t = 0, name = "", fd = "", access = ""
        for line in text.split(separator: "\n") {
            let rest = String(line.dropFirst())
            switch line.first {
            case "p": pid = pid_t(rest) ?? 0
            case "c": name = rest
            case "f": fd = rest; access = ""
            case "a": access = rest
            case "n":
                let file = plain(rest)
                guard file == target || file.hasPrefix(inside) else { continue }
                let how = switch fd { case "cwd": "Working in this folder"; case "txt": "Running or loaded"
                                      default: access == "w" || access == "u" ? "Open for writing" : "Open for reading" }
                found[pid, default: FileUse(pid: pid, name: name, how: [], files: [])].how.insert(how)
                found[pid]!.files.insert(file)
            default: break
            }
        }
        return found.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
