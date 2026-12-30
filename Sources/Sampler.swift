import AppKit
import IOKit
import SystemConfiguration

@_silgen_name("responsibility_get_pid_responsible_for_pid") private func responsiblePid(_ pid: pid_t) -> pid_t   // undocumented, what Activity Monitor-style grouping needs

func sysctlNumber(_ name: String) -> Int {
    var v = 0, size = MemoryLayout<Int>.size
    return sysctlbyname(name, &v, &size, nil, 0) == 0 ? v : 0
}
func sysctlText(_ name: String) -> String {
    var size = 0; sysctlbyname(name, nil, &size, nil, 0)
    var buf = [CChar](repeating: 0, count: size + 1); sysctlbyname(name, &buf, &size, nil, 0)
    return String(cString: buf)
}

private func kernelProcs(_ mib: [Int32]) -> [kinfo_proc] {
    var mib = mib, size = 0
    guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
    size += 64 * MemoryLayout<kinfo_proc>.stride   // room for processes that start in between
    var list = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride)
    guard sysctl(&mib, u_int(mib.count), &list, &size, nil, 0) == 0 else { return [] }
    return Array(list.prefix(size / MemoryLayout<kinfo_proc>.stride))
}
private func started(_ k: kinfo_proc) -> Double { let t = k.kp_proc.p_un.__p_starttime; return Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }

/// Is this still the same process? Its number may have been handed to another one since the list was drawn.
func stillRunning(_ p: Proc) -> Bool {
    kernelProcs([CTL_KERN, KERN_PROC, KERN_PROC_PID, p.pid]).first.map { $0.kp_proc.p_pid == p.pid && started($0) == p.start } ?? false
}

func properties(_ e: io_registry_entry_t) -> [String: Any] {
    var p: Unmanaged<CFMutableDictionary>?
    IORegistryEntryCreateCFProperties(e, &p, kCFAllocatorDefault, 0)
    return p?.takeRetainedValue() as? [String: Any] ?? [:]
}
func eachService(_ name: String, _ body: (io_registry_entry_t) -> Void) {
    var it = io_iterator_t()
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(name), &it) == KERN_SUCCESS else { return }
    defer { IOObjectRelease(it) }
    while case let e = IOIteratorNext(it), e != 0 { body(e); IOObjectRelease(e) }
}

/// Reads the whole machine. Everything here runs on `queue`.
final class Sampler: @unchecked Sendable {
    let queue = DispatchQueue(label: "lookout.sampler", qos: .userInitiated)
    private struct Before { var start, cpu: Double, read: Double? = nil, written: Double? = nil, energy: Double? = nil }
    private var before: [pid_t: Before] = [:], netBefore: [pid_t: Double]?, gpuBefore: [UInt64: Double]?
    private var coresBefore: [[Double]] = [], diskBefore: [String: (Double, Double)]?, wireBefore: [String: (Double, Double)]?
    private var last: Double?, lastDate = 0.0
    private let ticks: Double = { var t = mach_timebase_info(); mach_timebase_info(&t); return Double(t.numer) / Double(t.denom) / 1e9 }()
    private let cpus = Double(ProcessInfo.processInfo.activeProcessorCount), page = Double(vm_kernel_page_size)
    private var names: [String: String] = [:]
    private var openFiles = [proc_fdinfo](repeating: proc_fdinfo(), count: 65536)   // reused; pbi_nfiles only tells the size of the table
    private let sensors = Sensors(), trends = Trends()

    func sample(apps: Set<pid_t>) -> Snapshot {
        let now = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9
        var gap = last.map { now - $0 }
        if let g = gap, g > 60 { gap = nil }   // the Mac slept: a rate across that would be nonsense
        let previous = lastDate
        last = now; lastDate = Date().timeIntervalSince1970
        var s = Snapshot()
        s.totals = totals(gap)
        s.programs = programs(gap, since: previous, apps: apps)
        (s.totals.sensors, s.totals.temperature) = sensors.temperatures()
        (s.totals.cpuPower, s.totals.gpuPower, s.totals.npuPower) = sensors.power()
        (s.totals.battery, s.totals.power) = Sensors.battery()
        if s.totals.power == nil, let c = s.totals.cpuPower { s.totals.power = c + (s.totals.gpuPower ?? 0) + (s.totals.npuPower ?? 0) }   // a desktop Mac: the chip is all there is to read
        s.totals.extras = s.totals.gathered()
        return s
    }

    // MARK: Processes

    private func programs(_ gap: Double?, since: Double, apps: Set<pid_t>) -> [Program] {
        // ps may read CPU and memory of every process; the finer numbers are only given for the user's own
        var fromPs: [pid_t: (Double, Double)] = [:]
        for line in run("/bin/ps", ["-axo", "pid=,rss=,time="]).split(separator: "\n") {
            let f = line.split(separator: " ")
            if f.count == 3, let pid = pid_t(f[0]) { fromPs[pid] = ((Double(f[1]) ?? 0) * 1024, Parse.time(f[2])) }
        }
        let net = Parse.nettop(run("/usr/bin/nettop", ["-P", "-L", "1", "-x", "-t", "external", "-J", "bytes_in,bytes_out"]))
        let gpu = gpuShares(gap)
        var now: [pid_t: Before] = [:], procs: [Proc] = []
        for k in kernelProcs([CTL_KERN, KERN_PROC, KERN_PROC_ALL]) where k.kp_proc.p_pid > 0 && k.kp_proc.p_stat != 5 {   // 5 = zombie
            let pid = k.kp_proc.p_pid
            var buf = [CChar](repeating: 0, count: 4096)
            let path = proc_pidpath(pid, &buf, 4096) > 0 ? String(cString: buf) : ""
            let short = withUnsafeBytes(of: k.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            var p = Proc(pid: pid, ppid: k.kp_eproc.e_ppid, uid: k.kp_eproc.e_ucred.cr_uid, start: started(k), name: programName(path) ?? short, path: path)
            p.nice = Int(k.kp_proc.p_nice); p.paused = k.kp_proc.p_stat == 4; p.translated = k.kp_proc.p_flag & 0x20000 != 0   // 4 = stopped; the flag = an Intel program under Rosetta
            if apps.contains(pid), !p.paused { p.frozen = isFrozen(pid) }
            var b = Before(start: p.start, cpu: 0)
            var r = rusage_info_v6()
            let ok = withUnsafeMutablePointer(to: &r) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) } } == 0
            if ok {
                b.cpu = Double(r.ri_user_time + r.ri_system_time) * ticks
                (b.read, b.written) = (Double(r.ri_diskio_bytesread), Double(r.ri_diskio_byteswritten))
                p.memory = Double(r.ri_phys_footprint)
                b.energy = Double(r.ri_energy_nj)
                var task = proc_taskinfo()
                if proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, Int32(MemoryLayout<proc_taskinfo>.size)) > 0 { p.threads = Int(task.pti_threadnum) }
                var info = proc_bsdinfo()
                if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 {
                    p.files = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &openFiles, Int32(openFiles.count * MemoryLayout<proc_fdinfo>.stride))) / MemoryLayout<proc_fdinfo>.stride
                    p.slowed = info.pbi_flags & UInt32(PROC_FLAG_DARWINBG | PROC_FLAG_EXT_DARWINBG) != 0
                }
            } else if let (rss, time) = fromPs[pid] { b.cpu = time; p.memory = rss } else { continue }   // gone already
            now[pid] = b
            if let gap {
                var old = before[pid]
                if old?.start != p.start { old = p.start >= since - 1 ? Before(start: p.start, cpu: 0, read: 0, written: 0, energy: 0) : nil }
                if let old {
                    p.cpu = max(0, b.cpu - old.cpu) / gap / cpus
                    if let a = b.read, let z = old.read { p.read = max(0, a - z) / gap }
                    if let a = b.written, let z = old.written { p.written = max(0, a - z) / gap }
                    if let a = b.energy, let z = old.energy { p.power = max(0, a - z) / 1e9 / gap }
                }
                if let netBefore { p.network = max(0, (net[pid] ?? 0) - (netBefore[pid] ?? 0)) / gap }
                p.gpu = gpu.map { $0[pid] ?? 0 }
            }
            procs.append(p)
        }
        before = now; netBefore = net
        trends.mark(&procs)

        let paths = Dictionary(procs.map { ($0.pid, $0.path) }, uniquingKeysWith: { a, _ in a })
        var groups: [String: [Proc]] = [:]
        for var p in procs {
            p.group = Self.bundle(p.path) ?? {
                // A system helper (a Safari page, for one) belongs to the app it works for
                guard p.path.hasPrefix("/System/"), p.path.contains(".xpc/") else { return nil }
                let owner = responsiblePid(p.pid)
                return owner > 0 && owner != p.pid ? paths[owner].flatMap(Self.bundle) : nil
            }() ?? (p.path.isEmpty ? p.name : p.path)
            groups[p.group, default: []].append(p)
        }
        return groups.map { key, procs in
            let kind: Kind = procs.contains { apps.contains($0.pid) } ? .app : Self.isSystem(key) ? .system : .background
            return Program(key: key, name: key.hasSuffix(".app") ? bundleName(key) : procs[0].name, kind: kind, procs: procs)
        }
    }

    /// The outermost app a path is inside of
    static func bundle(_ path: String) -> String? { path.range(of: ".app/").map { String(path[..<$0.lowerBound]) + ".app" } }

    static func isSystem(_ path: String) -> Bool {
        !path.hasPrefix("/usr/local/") && (!path.hasPrefix("/") || ["/System/", "/usr/", "/bin/", "/sbin/", "/Library/Apple/"].contains { path.hasPrefix($0) })
    }

    /// Tools kept as ".../claude/versions/2.1.4" are called claude, not 2.1.4
    private func programName(_ path: String) -> String? {
        let parts = path.split(separator: "/")
        guard let last = parts.last else { return nil }
        if last.first!.isNumber, last.allSatisfy({ $0.isNumber || $0 == "." }), let i = parts.lastIndex(of: "versions"), i > 0 { return String(parts[i - 1]) }
        return String(last)
    }

    private func bundleName(_ path: String) -> String {
        if let n = names[path] { return n }
        var n = FileManager.default.displayName(atPath: path)
        if n.hasSuffix(".app") { n.removeLast(4) }
        names[path] = n
        return n
    }

    /// GPU share of each process, from the counters the graphics driver keeps for every program using it
    private func gpuShares(_ gap: Double?) -> [pid_t: Double]? {
        var now: [UInt64: Double] = [:], owner: [UInt64: pid_t] = [:]
        eachService("IOAccelerator") { gpu in
            var it = io_iterator_t()
            guard IORegistryEntryGetChildIterator(gpu, kIOServicePlane, &it) == KERN_SUCCESS else { return }
            defer { IOObjectRelease(it) }
            while case let e = IOIteratorNext(it), e != 0 {
                defer { IOObjectRelease(e) }
                let p = properties(e)
                guard let who = p["IOUserClientCreator"] as? String, let pid = pid_t(who.dropFirst(4).prefix { $0.isNumber }), let use = p["AppUsage"] as? [[String: Any]] else { continue }
                var id: UInt64 = 0; IORegistryEntryGetRegistryEntryID(e, &id)
                now[id] = use.reduce(0) { $0 + (($1["accumulatedGPUTime"] as? NSNumber)?.doubleValue ?? 0) }
                owner[id] = pid
            }
        }
        defer { gpuBefore = now }
        guard let gap, let old = gpuBefore else { return nil }
        var out: [pid_t: Double] = [:]
        for (id, v) in now { out[owner[id]!, default: 0] += max(0, v - (old[id] ?? 0)) / 1e9 / gap }
        return out.mapValues { min(1, $0) }
    }

    // MARK: The whole machine

    private func totals(_ gap: Double?) -> Totals {
        var t = Totals()

        var count: natural_t = 0, info: processor_info_array_t?, size: mach_msg_type_number_t = 0
        if host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &size) == KERN_SUCCESS, let info {
            let cores = (0..<Int(count)).map { c in (0..<4).map { Double(UInt32(bitPattern: info[c * 4 + $0])) } }   // user, system, idle, nice
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(size) * 4)
            if gap != nil, coresBefore.count == cores.count {
                t.cores = zip(cores, coresBefore).map { new, old in
                    let d = zip(new, old).map { max(0, $0 - $1) }, all = d.reduce(0, +)
                    return all > 0 ? 1 - d[2] / all : 0
                }
                t.cpu = t.cores.reduce(0, +) / Double(max(1, t.cores.count))
                t.kernel = zip(cores, coresBefore).map { new, old in
                    let d = zip(new, old).map { max(0, $0 - $1) }, all = d.reduce(0, +)
                    return all > 0 ? d[1] / all : 0
                }.reduce(0, +) / Double(max(1, t.cores.count))
            }
            coresBefore = cores
        }

        var vm = vm_statistics64(), n = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / 4)
        _ = withUnsafeMutablePointer(to: &vm) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &n) } }
        (t.wired, t.compressed) = (Double(vm.wire_count) * page, Double(vm.compressor_page_count) * page)
        t.memory = max(0, Double(vm.internal_page_count) - Double(vm.purgeable_count)) * page + t.wired + t.compressed
        t.cached = (Double(vm.external_page_count) + Double(vm.purgeable_count)) * page
        var swap = xsw_usage(), swapSize = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0 { t.swap = Double(swap.xsu_used) }
        t.pressure = sysctlNumber("kern.memorystatus_vm_pressure_level")

        var disk: [String: (Double, Double)] = [:], diskNames: [String: String] = [:]
        eachService("IOBlockStorageDriver") { e in
            var parent = io_registry_entry_t(), name = "Disk", child = io_registry_entry_t(), bsd = "disk"
            if IORegistryEntryGetChildEntry(e, kIOServicePlane, &child) == KERN_SUCCESS { bsd = properties(child)["BSD Name"] as? String ?? bsd; IOObjectRelease(child) }
            if IORegistryEntryGetParentEntry(e, kIOServicePlane, &parent) == KERN_SUCCESS {
                defer { IOObjectRelease(parent) }
                // A disk image lives on a real disk, which already counted it
                let p = properties(parent)
                name = ((p["Device Characteristics"] as? [String: Any])?["Product Name"] as? String)?.trimmingCharacters(in: .whitespaces) ?? name
                if (p["Protocol Characteristics"] as? [String: Any])?["Physical Interconnect"] as? String == "Virtual Interface" { return }
            }
            let s = properties(e)["Statistics"] as? [String: Any] ?? [:]
            disk[bsd] = ((s["Bytes (Read)"] as? NSNumber)?.doubleValue ?? 0, (s["Bytes (Write)"] as? NSNumber)?.doubleValue ?? 0)
            diskNames[bsd] = name
        }
        t.disks = disk.keys.sorted().map { id in
            let now = disk[id]!, was = gap == nil ? nil : diskBefore?[id]
            return Device(id: id, name: diskNames[id]!, read: was.map { max(0, now.0 - $0.0) / gap! }, written: was.map { max(0, now.1 - $0.1) / gap! })
        }
        if gap != nil, diskBefore != nil { t.read = t.disks.compactMap(\.read).reduce(0, +); t.written = t.disks.compactMap(\.written).reduce(0, +) }
        diskBefore = disk

        let wire = Self.interfaces()
        if let gap, let old = wireBefore {
            (t.received, t.sent) = (0, 0)
            for (name, v) in wire.sorted(by: { $0.key < $1.key }) { if let o = old[name] {
                let d = Device(id: name, name: Self.portNames[name] ?? name, read: max(0, v.0 - o.0) / gap, written: max(0, v.1 - o.1) / gap)
                t.received! += d.read!; t.sent! += d.written!
                if v.0 + v.1 > 0 { t.nets.append(d) }
            } }
        }
        wireBefore = wire

        eachService("IOAccelerator") { e in
            guard let s = properties(e)["PerformanceStatistics"] as? [String: Any], let u = s["Device Utilization %"] as? NSNumber else { return }
            t.gpu = max(t.gpu ?? 0, u.doubleValue / 100)
            t.gpuMemory += (s["In use system memory"] as? NSNumber)?.doubleValue ?? 0
        }
        return t
    }

    /// "en0" → "Wi-Fi"
    static let portNames: [String: String] = Dictionary((SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []).compactMap { i in
        guard let id = SCNetworkInterfaceGetBSDName(i) as String?, let name = SCNetworkInterfaceGetLocalizedDisplayName(i) as String? else { return nil }
        return (id, name)
    }, uniquingKeysWith: { a, _ in a })

    /// Bytes in and out of the real network ports (en…). A VPN's traffic passes through these too, so it isn't counted twice.
    static func interfaces() -> [String: (Double, Double)] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0], size = 0
        guard sysctl(&mib, 6, nil, &size, nil, 0) == 0 else { return [:] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 6, &buf, &size, nil, 0) == 0 else { return [:] }
        var out: [String: (Double, Double)] = [:]
        buf.withUnsafeBytes { raw in
            var at = 0
            while at + MemoryLayout<if_msghdr>.size <= size {
                let head = raw.loadUnaligned(fromByteOffset: at, as: if_msghdr.self)
                guard head.ifm_msglen > 0 else { break }
                if Int32(head.ifm_type) == RTM_IFINFO2, at + MemoryLayout<if_msghdr2>.size <= size {
                    let m = raw.loadUnaligned(fromByteOffset: at, as: if_msghdr2.self)
                    var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                    if if_indextoname(UInt32(m.ifm_index), &name) != nil, case let s = String(cString: name), s.hasPrefix("en") {
                        out[s] = (Double(m.ifm_data.ifi_ibytes), Double(m.ifm_data.ifi_obytes))
                    }
                }
                at += Int(head.ifm_msglen)
            }
        }
        return out
    }
}

/// Facts that don't change while the app runs
struct Machine {
    var name = Host.current().localizedName ?? "This Mac"
    var chip = sysctlText("machdep.cpu.brand_string"), model = sysctlText("hw.model")
    var memory = Double(ProcessInfo.processInfo.physicalMemory)
    var fast = sysctlNumber("hw.perflevel0.logicalcpu"), slow = sysctlNumber("hw.perflevel1.logicalcpu")
    var system = "macOS " + ProcessInfo.processInfo.operatingSystemVersionString.replacingOccurrences(of: "Version ", with: "")
    /// "E" or "P" for each core, in the order the system numbers them
    var cores: [String] = (0..<ProcessInfo.processInfo.processorCount).map { i in
        let e = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus/cpu\(i)")
        defer { if e != 0 { IOObjectRelease(e) } }
        return (properties(e)["cluster-type"] as? Data).map { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } ?? ""
    }
    var gpuCores: Int = { var n = 0; eachService("IOAccelerator") { n = max(n, (properties($0)["gpu-core-count"] as? NSNumber)?.intValue ?? 0) }; return n }()
    static let this = Machine()
}
