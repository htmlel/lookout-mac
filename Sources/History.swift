import Foundation
import SQLite3

struct Point: Identifiable { var time: Date, average, peak: Double, run: Int; var id: Date { time } }
struct Culprit: Identifiable { var key: String, name: String, average, peak: Double; var id: String { key } }

/// One row a minute for the machine, its extra readings and the busiest programs. Use it on the sampler's queue only.
final class History: @unchecked Sendable {
    private var db: OpaquePointer?
    private var minute = 0, count = 0.0, total: [Metric: Double] = [:], names: [String: String] = [:]
    private var use: [String: [Metric: Double]] = [:], extra: [String: (Double, Double)] = [:], watchedAt = 0.0
    var days = 30, kept = 10, watching: Set<String> = []

    init(path: String, readOnly: Bool = false) {
        if !readOnly { try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true) }
        guard sqlite3_open_v2(path, &db, readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else { NSLog("Lookout: can't open the history at \(path)"); return }
        sqlite3_busy_timeout(db, 2000)
        if readOnly { return }
        let columns = "cpu REAL NOT NULL, memory REAL NOT NULL, disk REAL NOT NULL, network REAL NOT NULL, gpu REAL NOT NULL, power REAL"
        exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL")
        exec("CREATE TABLE IF NOT EXISTS machine(t INTEGER PRIMARY KEY, \(columns))")
        exec("CREATE TABLE IF NOT EXISTS program(t INTEGER, key TEXT, name TEXT, \(columns), PRIMARY KEY(t, key)) WITHOUT ROWID")
        exec("CREATE TABLE IF NOT EXISTS extra(key TEXT, t INTEGER, value REAL NOT NULL, PRIMARY KEY(key, t)) WITHOUT ROWID")
        exec("CREATE TABLE IF NOT EXISTS watch(key TEXT, t INTEGER, \(columns), threads REAL, files REAL, PRIMARY KEY(key, t)) WITHOUT ROWID")
        exec("CREATE TABLE IF NOT EXISTS event(t INTEGER, kind TEXT)")
        for table in ["machine", "program"] {   // version 1 had no power
            var has = false
            query("SELECT 1 FROM pragma_table_info('\(table)') WHERE name = 'power'", []) { _ in has = true }
            if !has { exec("ALTER TABLE \(table) ADD COLUMN power REAL") }
        }
    }
    deinit { sqlite3_close(db) }

    private func exec(_ sql: String) { if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK { NSLog("Lookout history: \(String(cString: sqlite3_errmsg(db)))") } }

    private func query(_ sql: String, _ args: [Any?], _ row: (OpaquePointer) -> Void = { _ in }) {
        var q: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &q, nil) == SQLITE_OK, let q else { NSLog("Lookout history: \(String(cString: sqlite3_errmsg(db)))"); return }
        defer { sqlite3_finalize(q) }
        for (i, a) in args.enumerated() {
            switch a {
            case nil: sqlite3_bind_null(q, Int32(i + 1))
            case let n as Int: sqlite3_bind_int64(q, Int32(i + 1), Int64(n))
            case let d as Double: sqlite3_bind_double(q, Int32(i + 1), d)
            case let a?: sqlite3_bind_text(q, Int32(i + 1), "\(a)", -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
        }
        var status = sqlite3_step(q)
        while status == SQLITE_ROW { row(q); status = sqlite3_step(q) }
        if status != SQLITE_DONE { NSLog("Lookout history: \(String(cString: sqlite3_errmsg(db)))") }
    }

    func prune(now: Int) { for table in ["machine", "program", "extra", "watch", "event"] { query("DELETE FROM \(table) WHERE t < ?", [now - days * 86400]) } }

    /// "open", "quit", "sleep", "wake": says later why there is a hole in the graph
    func note(_ kind: String, at t: Int = Int(Date().timeIntervalSince1970)) { query("INSERT INTO event VALUES(?, ?)", [t, kind]) }

    func add(_ s: Snapshot) {
        guard s.totals.cpu != nil else { return }   // the first look has no rates yet
        let now = s.time.timeIntervalSince1970, m = Int(now) / 60 * 60
        if m != minute { flush(); minute = m }
        count += 1
        for (k, v) in s.totals.extras { let o = extra[k] ?? (0, 0); extra[k] = (o.0 + v, o.1 + 1) }
        for metric in Metric.allCases {
            total[metric, default: 0] += s.totals.value(metric) ?? 0
            for p in s.programs { if let v = p.value(metric), v > 0 { use[p.key, default: [:]][metric, default: 0] += v; names[p.key] = p.name } }
        }
        if !watching.isEmpty, now - watchedAt >= 4.5 {
            watchedAt = now
            for p in s.programs where watching.contains(p.key) {
                func sum(_ v: (Proc) -> Int?) -> Double { Double(p.procs.compactMap(v).reduce(0, +)) }
                query("INSERT OR REPLACE INTO watch(key, t, cpu, memory, disk, network, gpu, power, threads, files) VALUES(?,?,?,?,?,?,?,?,?,?)",
                      [p.key, Int(now)] + Metric.allCases.map { p.value($0) ?? 0 } + [sum(\.threads), sum(\.files)])
            }
        }
    }

    /// Writes the minute gathered so far
    func flush() {
        defer { (count, total, use, names, extra) = (0, [:], [:], [:], [:]) }
        guard count > 0 else { return }
        var keep = Set<String>()
        for m in Metric.allCases { keep.formUnion(use.filter { $0.value[m] != nil }.sorted { $0.value[m]! > $1.value[m]! }.prefix(kept).map(\.key)) }
        exec("BEGIN")
        query("INSERT OR REPLACE INTO machine(t, cpu, memory, disk, network, gpu, power) VALUES(?,?,?,?,?,?,?)", [minute] + Metric.allCases.map { (total[$0] ?? 0) / count })
        for key in keep { query("INSERT OR REPLACE INTO program(t, key, name, cpu, memory, disk, network, gpu, power) VALUES(?,?,?,?,?,?,?,?,?)", [minute, key, names[key] ?? key] + Metric.allCases.map { (use[key]![$0] ?? 0) / count }) }
        for (k, v) in extra { query("INSERT OR REPLACE INTO extra VALUES(?,?,?)", [k, minute, v.0 / v.1]) }
        exec("COMMIT")
        if minute % 3600 == 0 { prune(now: minute) }
    }

    static func step(for range: Int) -> Int { max(60, range / 240 / 60 * 60) }

    /// Which extra readings exist between two moments
    func readings(from: Int) -> [String] { var out: [String] = []; query("SELECT DISTINCT key FROM extra WHERE t >= ?", [from]) { out.append(String(cString: sqlite3_column_text($0, 0))) }; return out }

    /// `id` is a Reading's id, or a watched program's column when `program` is given
    func points(_ id: String, program: String? = nil, from: Int, to: Int, step: Int) -> [Point] {
        let watch = program != nil, base = Metric(rawValue: id) != nil || (watch && ["threads", "files"].contains(id))
        let sql = watch ? "SELECT t / ?1 * ?1 AS b, avg(\(base ? id : "cpu")), max(\(base ? id : "cpu")) FROM watch WHERE key = ?4 AND t >= ?2 AND t <= ?3 GROUP BY b ORDER BY b"
            : base ? "SELECT t / ?1 * ?1 AS b, avg(\(id)), max(\(id)) FROM machine WHERE t >= ?2 AND t <= ?3 GROUP BY b HAVING avg(\(id)) IS NOT NULL ORDER BY b"
            : "SELECT t / ?1 * ?1 AS b, avg(value), max(value) FROM extra WHERE key = ?4 AND t >= ?2 AND t <= ?3 GROUP BY b ORDER BY b"
        let first = (from + step - 1) / step * step   // whole steps only, so nothing starts left of the chart
        var out: [Point] = [], run = 0
        query(sql, [step, first, to] + (watch || !base ? [program ?? id] : [])) { q in
            let t = Date(timeIntervalSince1970: Double(sqlite3_column_int64(q, 0)))
            if let l = out.last, t.timeIntervalSince(l.time) > max(Double(step) * 1.5, 25) { run += 1 }   // nothing recorded in between: leave a gap
            out.append(Point(time: t, average: sqlite3_column_double(q, 1), peak: sqlite3_column_double(q, 2), run: run))
        }
        return out
    }

    /// Why nothing was recorded between two moments
    func reason(from: Int, to: Int) -> String {
        var kinds: [String] = []
        query("SELECT kind FROM event WHERE t >= ? AND t <= ? ORDER BY t", [from - 90, to + 90]) { kinds.append(String(cString: sqlite3_column_text($0, 0))) }
        return kinds.contains("sleep") ? "Asleep" : kinds.contains("quit") || kinds.contains("open") ? "Lookout was closed" : "Not recorded"
    }

    /// The busiest programs between two moments. A program missing from a minute counts as idle in it.
    func culprits(_ metric: Metric, from: Int, to: Int, limit: Int = 12) -> [Culprit] {
        var out: [Culprit] = []
        let c = metric.rawValue
        query("SELECT key, max(name), sum(\(c)) / (SELECT max(1, count(*)) FROM machine WHERE t >= ?1 AND t < ?2) AS a, max(\(c)) FROM program WHERE t >= ?1 AND t < ?2 GROUP BY key HAVING a > 0 ORDER BY a DESC LIMIT ?3", [from, to, limit]) { q in
            out.append(Culprit(key: String(cString: sqlite3_column_text(q, 0)), name: String(cString: sqlite3_column_text(q, 1)),
                               average: sqlite3_column_double(q, 2), peak: sqlite3_column_double(q, 3)))
        }
        return out
    }

    func forget(watched key: String) { query("DELETE FROM watch WHERE key = ?", [key]) }
}
