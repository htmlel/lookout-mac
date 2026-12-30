import Foundation

/// Lookout --mcp: answers Claude's questions over standard input and output (the Model Context Protocol). It can only look.
enum Claude {
    static let tools: [[String: Any]] = {
        func tool(_ name: String, _ about: String, _ props: [String: [String: Any]] = [:]) -> [String: Any] { ["name": name, "description": about, "inputSchema": ["type": "object", "properties": props], "annotations": ["readOnlyHint": true]] }
        let metric: [String: Any] = ["type": "string", "enum": Metric.allCases.map(\.rawValue), "description": "What to rank or show. Default cpu."], text: [String: Any] = ["type": "string"], number: [String: Any] = ["type": "integer"]
        let time: [String: Any] = ["type": "string", "description": "Local time as yyyy-MM-dd HH:mm"]
        return [
            tool("current_load", "CPU, memory, disk, network, GPU, power, temperature and battery of this Mac right now."),
            tool("processes", "Programs running now with their usage, busiest first. CPU and GPU are shares of the whole Mac.", ["sort": metric, "search": text, "limit": number]),
            tool("history", "How a reading went between two moments (default: the last 24 hours), in up to 60 steps with average and peak. Gaps mean Lookout was closed or the Mac slept.", ["metric": metric, "from": time, "to": time]),
            tool("busiest", "Which programs used the most between two moments (default: the last 24 hours), on average and at their peak minute.", ["metric": metric, "from": time, "to": time]),
            tool("ports", "Open network ports and connections with the process behind each.", ["search": ["type": "string", "description": "Such as port:8080, name:node or state:listening"]]),
            tool("startup_items", "What starts by itself on this Mac, and whether it is switched on."),
        ]
    }()

    static func serve() {
        setvbuf(stdout, nil, _IOLBF, 0)
        while let line = readLine() {
            guard let d = line.data(using: .utf8), let q = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let answer = reply(q), let out = try? JSONSerialization.data(withJSONObject: answer, options: [.withoutEscapingSlashes]) else { continue }
            print(String(decoding: out, as: UTF8.self))
        }
    }

    static func reply(_ q: [String: Any]) -> [String: Any]? {
        guard let id = q["id"] else { return nil }   // a notification wants no answer
        let params = q["params"] as? [String: Any] ?? [:]
        func good(_ r: [String: Any]) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "result": r] }
        switch q["method"] as? String {
        case "initialize": return good(["protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18", "capabilities": ["tools": [String: Any]()], "serverInfo": ["name": "lookout", "version": "2.0"]])
        case "ping": return good([:])
        case "tools/list": return good(["tools": tools])
        case "tools/call":
            let (text, failed) = answer(params["name"] as? String ?? "", params["arguments"] as? [String: Any] ?? [:])
            return good(["content": [["type": "text", "text": text]], "isError": failed])
        default: return ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Unknown method"]]
        }
    }

    private static func look() -> Snapshot { let s = Sampler(); _ = s.sample(apps: []); usleep(1_200_000); return s.sample(apps: []) }

    static func answer(_ name: String, _ a: [String: Any]) -> (String, Bool) {
        // Read afresh each time, so switching it off works at once
        let settings = Settings.load()
        (Units.bits, Units.fahrenheit) = (settings.bits, settings.fahrenheit)
        guard settings.ai else { return ("Lookout's owner has not allowed this. It can be switched on in Lookout > Settings > Claude.", true) }
        let metric = Metric(rawValue: a["metric"] as? String ?? a["sort"] as? String ?? "cpu") ?? .cpu, now = Int(Date().timeIntervalSince1970)
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm"
        var span: (Int, Int)? {
            func t(_ k: String, _ other: Int) -> Int? { (a[k] as? String).map { f.date(from: $0).map { Int($0.timeIntervalSince1970) } } ?? other }
            guard let to = t("to", now), let from = t("from", to - 86400), from < to else { return nil }
            return (from, to)
        }
        func table(_ head: String, _ rows: [String], _ none: String) -> (String, Bool) { (rows.isEmpty ? none : ([head] + rows).joined(separator: "\n"), false) }
        let path = ProcessInfo.processInfo.environment["LOOKOUT_DB"] ?? NSHomeDirectory() + "/Library/Application Support/Lookout/history.sqlite"
        switch name {
        case "current_load":
            let t = look().totals
            return (Metric.allCases.map { "\($0.title): \($0.text(t.value($0)))" }.joined(separator: "\n") + "\nMemory installed: \(bytes(Machine.this.memory))\n" + t.extras.sorted { $0.key < $1.key }.map { "\(Reading.named($0.key).title): \(Reading.named($0.key).text($0.value))" }.joined(separator: "\n"), false)
        case "processes":
            let words = a["search"] as? String ?? "", limit = min(200, max(1, a["limit"] as? Int ?? 20))
            let all = look().programs.filter { p in words.isEmpty || p.name.localizedCaseInsensitiveContains(words) || p.key.localizedCaseInsensitiveContains(words) }.sorted { ($0.value(metric) ?? 0) > ($1.value(metric) ?? 0) }.prefix(limit)
            return table("Name | processes | " + Metric.allCases.map(\.title).joined(separator: " | ") + " | path", all.map { p in "\(p.name) | \(p.procs.count) | " + Metric.allCases.map { $0.text(p.value($0)) }.joined(separator: " | ") + " | \(p.key)" }, "Nothing matches.")
        case "history", "busiest":
            guard let (from, to) = span else { return ("Times must look like 2026-01-31 14:30, with from before to.", true) }
            let h = History(path: path, readOnly: true), many = to - from > 86400
            func at(_ d: Date) -> String { let s = f.string(from: d); return many ? s : String(s.suffix(5)) }
            if name == "busiest" { return table("Program | average | peak minute | path", h.culprits(metric, from: from, to: to).map { "\($0.name) | \(metric.text($0.average)) | \(metric.text($0.peak)) | \($0.key)" }, "Nothing was recorded then.") }
            return table("Time | average | peak", h.points(metric.rawValue, from: from, to: to, step: max(60, (to - from) / 60 / 60 * 60)).map { "\(at($0.time)) | \(metric.text($0.average)) | \(metric.text($0.peak))" }, "Nothing was recorded then.")
        case "ports":
            let words = a["search"] as? String ?? ""
            return table("Process | PID | kind | local | remote | state", Parse.netstat(run("/usr/sbin/netstat", ["-anvW"])).filter { $0.matches(words) }.prefix(300).map { "\($0.name) | \($0.pid) | \($0.proto) | \($0.local):\($0.port) | \($0.remote) | \($0.state)" }, "Nothing matches.")
        case "startup_items": return table("Name | label | on | starts | running", Launch.starters(procs: []).map { "\($0.name) | \($0.label) | \($0.enabled ? "on" : "off") | \($0.atLogin ? "at login" : "when needed") | \($0.pid == nil ? "" : "yes")" }, "Nothing found.")
        default: return ("There is no tool called \(name).", true)
        }
    }
}
