import AppKit
import IOKit

/// Temperatures and power. Apple publishes no interface for these; every lookup may fail, and then the reading is simply missing.
final class Sensors: @unchecked Sendable {
    private typealias Make = @convention(c) (CFAllocator?) -> Unmanaged<AnyObject>?
    private typealias Match = @convention(c) (AnyObject, CFDictionary) -> Int32
    private typealias List = @convention(c) (AnyObject) -> Unmanaged<CFArray>?
    private typealias Prop = @convention(c) (AnyObject, CFString) -> Unmanaged<AnyObject>?
    private typealias Event = @convention(c) (AnyObject, Int64, Int32, Int64) -> Unmanaged<AnyObject>?
    private typealias Value = @convention(c) (AnyObject, Int32) -> Double
    private typealias Channels = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFMutableDictionary>?
    private typealias Subscribe = @convention(c) (UnsafeRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?) -> Unmanaged<AnyObject>?
    private typealias Samples = @convention(c) (AnyObject, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias Delta = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias Text = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    private typealias Number = @convention(c) (CFDictionary, Int32) -> Int64

    private static let kit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW), report = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW)
    private static func find<T>(_ lib: UnsafeMutableRawPointer?, _ name: String, _ type: T.Type) -> T? { lib.flatMap { dlsym($0, name) }.map { unsafeBitCast($0, to: type) } }

    // Temperatures
    private var client: AnyObject?, probes: [(String, AnyObject)] = [], cached: ([Sensor], Double?) = ([], nil), read = 0.0
    private let event = find(kit, "IOHIDServiceClientCopyEvent", Event.self), value = find(kit, "IOHIDEventGetFloatValue", Value.self)
    // Power
    private var subscription: AnyObject?, channels: CFMutableDictionary?, before: (CFDictionary, Double)?
    private let take = find(report, "IOReportCreateSamples", Samples.self), subtract = find(report, "IOReportCreateSamplesDelta", Delta.self)
    private let name = find(report, "IOReportChannelGetChannelName", Text.self), unit = find(report, "IOReportChannelGetUnitLabel", Text.self), number = find(report, "IOReportSimpleGetIntegerValue", Number.self)

    init() {
        if let make = Self.find(Self.kit, "IOHIDEventSystemClientCreate", Make.self), let match = Self.find(Self.kit, "IOHIDEventSystemClientSetMatching", Match.self),
           let list = Self.find(Self.kit, "IOHIDEventSystemClientCopyServices", List.self), let prop = Self.find(Self.kit, "IOHIDServiceClientCopyProperty", Prop.self),
           let c = make(kCFAllocatorDefault)?.takeRetainedValue() {
            _ = match(c, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
            client = c
            probes = ((list(c)?.takeRetainedValue() as? [AnyObject]) ?? []).map { (prop($0, "Product" as CFString)?.takeRetainedValue() as? String ?? "", $0) }.filter { !$0.0.contains("tcal") }
        }
        if let copy = Self.find(Self.report, "IOReportCopyChannelsInGroup", Channels.self), let sub = Self.find(Self.report, "IOReportCreateSubscription", Subscribe.self),
           let all = copy("Energy Model" as CFString, nil, 0, 0, 0)?.takeRetainedValue() {
            var chosen: Unmanaged<CFMutableDictionary>?
            subscription = sub(nil, all, &chosen, 0, nil)?.takeRetainedValue()
            channels = chosen?.takeRetainedValue()
        }
    }

    /// The hottest spot on the chip, and each part's own temperature. Asking takes tens of milliseconds, so every five seconds will do.
    func temperatures() -> ([Sensor], Double?) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - read > 4.5, let event, let value else { return cached }
        read = now
        var parts: [String: Double] = [:]
        for (id, s) in probes {
            guard let e = event(s, 15, 0, 0)?.takeRetainedValue() else { continue }   // 15 = temperature
            let c = value(e, 15 << 16)
            guard c > 0, c < 130 else { continue }   // an unused probe answers with nonsense such as -22
            let part = Self.part(id)
            parts[part] = max(parts[part] ?? 0, c)
        }
        cached = (parts.map { Sensor(name: $0.key, celsius: $0.value) }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }, parts.filter { $0.key.hasPrefix("Chip") }.values.max())
        return cached
    }
    static func part(_ id: String) -> String {
        if id.contains("battery") { return "Battery" }
        if id.contains("NAND") { return "Storage" }
        let digits = id.reversed().prefix { $0.isNumber }.reversed().map(String.init).joined()
        if id.contains("tdie") || id.contains("SOC") || id.contains("ACC") || id.contains("GPU") { return "Chip" + (digits.isEmpty ? "" : " spot \(digits)") }
        return id.contains("tdev") ? "Board spot \(digits)" : id
    }

    /// Watts of the CPU, GPU and Neural Engine since the last call
    func power() -> (Double?, Double?, Double?) {
        guard let subscription, let channels, let take, let subtract, let name, let unit, let number, let sample = take(subscription, channels, nil)?.takeRetainedValue() else { return (nil, nil, nil) }
        let now = ProcessInfo.processInfo.systemUptime
        defer { before = (sample, now) }
        guard let before, now - before.1 > 0.2, now - before.1 < 60, let d = subtract(before.0, sample, nil)?.takeRetainedValue() as? [String: Any], let list = d["IOReportChannels"] as? [CFDictionary] else { return (nil, nil, nil) }
        var joules: [String: Double] = [:]
        for c in list {
            guard let n = name(c)?.takeUnretainedValue() as String?, ["CPU Energy", "GPU Energy", "ANE"].contains(n) else { continue }
            let scale = switch (unit(c)?.takeUnretainedValue() as String? ?? "").trimmingCharacters(in: .whitespaces) { case "mJ": 1e-3; case "uJ": 1e-6; case "nJ": 1e-9; default: 0.0 }
            joules[n, default: 0] += Double(number(c, 0)) * scale
        }
        let dt = now - before.1
        return (joules["CPU Energy"].map { $0 / dt }, joules["GPU Energy"].map { $0 / dt }, joules["ANE"].map { $0 / dt })
    }

    /// The battery, and what the whole Mac draws right now
    static func battery() -> (Battery?, Double?) {
        var found: (Battery?, Double?) = (nil, nil)
        eachService("AppleSmartBattery") { e in
            let p = properties(e)
            func n(_ k: String) -> Double { (p[k] as? NSNumber)?.doubleValue ?? 0 }
            let amps = Double((p["InstantAmperage"] as? NSNumber)?.int64Value ?? 0) / 1000, volts = n("Voltage") / 1000   // below zero while it drains
            let charging = p["IsCharging"] as? Bool ?? false, plugged = p["ExternalConnected"] as? Bool ?? false, minutes = Int(n(charging ? "AvgTimeToFull" : "TimeRemaining"))
            let b = Battery(charge: n("MaxCapacity") > 0 ? n("CurrentCapacity") / n("MaxCapacity") : 0, charging: charging, plugged: plugged, cycles: Int(n("CycleCount")),
                            health: n("DesignCapacity") > 0 ? min(1, (n("NominalChargeCapacity") > 0 ? n("NominalChargeCapacity") : n("AppleRawMaxCapacity")) / n("DesignCapacity")) : 0,
                            celsius: n("Temperature") > 2000 ? n("Temperature") / 10 - 273.15 : n("Temperature") / 100, watts: -amps * volts, minutes: minutes > 0 && minutes < 65535 && (charging || !plugged) ? minutes : nil)
            let load = ((p["PowerTelemetryData"] as? [String: Any])?["SystemLoad"] as? NSNumber)?.doubleValue ?? 0
            found = (b, load > 0 && load < 1e6 ? load / 1000 : !plugged && b.watts > 0 ? b.watts : nil)
        }
        return found
    }
}

// MARK: - Not responding

private let isUnresponsive = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW).flatMap { dlsym($0, "SLSEventIsAppUnresponsive") }
    .map { unsafeBitCast($0, to: (@convention(c) (Int32, UnsafePointer<UInt64>) -> Bool).self) }
private let connection = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW).flatMap { dlsym($0, "SLSMainConnectionID") }
    .map { unsafeBitCast($0, to: (@convention(c) () -> Int32).self)() }
private let serialNumber = dlsym(dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_NOW), "GetProcessForPID").map { unsafeBitCast($0, to: (@convention(c) (pid_t, UnsafeMutablePointer<UInt64>) -> Int32).self) }

/// What the Force Quit window means by "Not Responding"
func isFrozen(_ pid: pid_t) -> Bool {
    guard let isUnresponsive, let connection, let serialNumber else { return false }
    var psn: UInt64 = 0
    return serialNumber(pid, &psn) == 0 && isUnresponsive(connection, &psn)
}

// MARK: - Leaks

/// Watches each process over the last hour for things that only ever grow
final class Trends: @unchecked Sendable {
    struct Mark { var time, memory: Double, files, children: Int }
    private var marks: [String: [Mark]] = [:], warnings: [String: String] = [:], last = 0.0

    func mark(_ procs: inout [Proc]) {
        let now = Date().timeIntervalSince1970
        if now - last >= 30 {
            last = now
            let kids = Dictionary(grouping: procs, by: \.ppid).mapValues(\.count)
            var next: [String: [Mark]] = [:]; warnings = [:]
            for p in procs where p.uid == getuid() {
                let list = (marks[p.id] ?? []).suffix(119) + [Mark(time: now, memory: p.memory, files: p.files ?? 0, children: kids[p.pid] ?? 0)]
                next[p.id] = Array(list)
                warnings[p.id] = Self.warning(Array(list))
            }
            marks = next
        }
        for i in procs.indices { procs[i].warning = warnings[procs[i].id] }
    }

    /// Cuts the time in four and compares the lowest point of each: a real leak raises every one, a big document opened once doesn't.
    static func warning(_ m: [Mark]) -> String? {
        guard let a = m.first, let z = m.last, z.time - a.time >= 600, m.count >= 8 else { return nil }
        func grown(_ value: (Mark) -> Double, by least: Double) -> Bool {
            let q = m.count / 4, lows = (0..<4).map { i in m[(i * q)..<(i == 3 ? m.count : (i + 1) * q)].map(value).min()! }, growth = lows[3] - lows[0]
            return growth >= least && growth >= lows[0] / 2 && zip(lows, lows.dropFirst()).allSatisfy { $1 - $0 >= growth * 0.1 }
        }
        if grown({ $0.memory }, by: 300 * 1024 * 1024) { return "Memory keeps growing" }
        if grown({ Double($0.files) }, by: 1000) { return "Opens more and more files" }
        if z.children >= 15, grown({ Double($0.children) }, by: 10) { return "Starts more and more processes" }
        return nil
    }
}
