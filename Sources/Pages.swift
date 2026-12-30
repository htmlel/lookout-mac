import SwiftUI
import Charts
import ServiceManagement

// MARK: - Performance

struct PerformancePage: View {
    @Bindable var model: Model
    @State private var perCore = true
    /// In the person's own order, without what they hid
    private var rows: [Reading] {
        let order = model.settings.order
        let all = model.readings.filter { $0.metric != nil || $0.id == "temperature" || $0.id == "battery" || $0.id.hasPrefix("disk.") || $0.id.hasPrefix("net.") }.filter { !model.settings.hidden.contains($0.id) }
        return all.enumerated().sorted { (order.firstIndex(of: $0.element.id) ?? 100 + $0.offset) < (order.firstIndex(of: $1.element.id) ?? 100 + $1.offset) }.map(\.element)
    }
    private func values(_ r: Reading) -> [Double] { model.live.map { $0.reading(r.id) ?? 0 } }

    var body: some View {
        let r = Reading.named(model.detail), t = model.now.totals, v = values(r), top = r.ceiling(v)
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(selection: Binding(get: { model.detail }, set: { if let id = $0 { model.detail = id; if let m = Metric(rawValue: id) { model.metric = m } } })) {
                    ForEach(rows) { r in
                        let v = values(r)
                        HStack(spacing: 10) {
                            Curve(values: v, top: r.ceiling(v), color: r.color).frame(width: 64, height: 34)
                            VStack(alignment: .leading) { Text(r.title).lineLimit(1); Text(r.text(t.reading(r.id))).font(.callout).foregroundStyle(model.isHigh(r.id, t.reading(r.id)) ? .red : .secondary).monospacedDigit() }
                        }
                        .padding(.vertical, 4).tag(r.id)
                        .contextMenu { Button("Hide \(r.title)") { model.settings.hidden.append(r.id); if model.detail == r.id { model.detail = rows.first?.id ?? "cpu" } }.disabled(rows.count < 2) }
                    }
                    .onMove { from, to in var ids = rows.map(\.id); ids.move(fromOffsets: from, toOffset: to); model.settings.order = ids }
                }.listStyle(.sidebar)
                if !model.settings.hidden.isEmpty { Button("Show \(model.settings.hidden.count) Hidden") { model.settings.hidden = [] }.buttonStyle(.link).padding(8) }
            }.frame(width: 220)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(r.title).font(.largeTitle.weight(.semibold)); Spacer()
                        Text(r.text(t.reading(r.id))).font(.largeTitle).monospacedDigit()
                    }
                    VStack(spacing: 4) {
                        HStack { Text("Last 5 minutes"); Spacer(); Text(r.text(top)) }.font(.caption).foregroundStyle(.secondary)
                        Curve(values: v, top: top, color: r.color).frame(height: 220).background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 8)).clipShape(.rect(cornerRadius: 8))
                    }
                    if r.id == "cpu" { Toggle("Show each core", isOn: $perCore); if perCore { cores } }
                    if r.id == "power" { split(["cpuPower", "gpuPower", "npuPower", "drain"]) }
                    if r.id == "disk" { split(["read", "written"]) }
                    if r.id == "network" { split(["received", "sent"]) }
                    facts(r, t).frame(maxWidth: 460)
                    if let m = r.metric ?? (r.id == "battery" ? .power : r.id == "temperature" ? .cpu : r.id.hasPrefix("net.") ? .network : r.id.hasPrefix("disk.") ? .disk : nil) { busiest(m).frame(maxWidth: 460) }
                }
                .padding(24)
            }
        }
    }

    private func split(_ ids: [String]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 12)], spacing: 12) {
            ForEach(ids.filter { model.now.totals.extras[$0] != nil }.map(Reading.named)) { r in
                let v = values(r)
                VStack(alignment: .leading, spacing: 3) {
                    HStack { Text(r.title).foregroundStyle(.secondary); Spacer(); Text(r.text(v.last)).monospacedDigit() }.font(.caption)
                    Curve(values: v, top: r.ceiling(v), color: r.color).frame(height: 54).background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 5)).clipShape(.rect(cornerRadius: 5))
                }
            }
        }
    }

    private var cores: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 12)], spacing: 12) {
            ForEach(Array(model.now.totals.cores.enumerated()), id: \.offset) { i, v in
                let kind = i < Machine.this.cores.count ? Machine.this.cores[i] : ""
                VStack(alignment: .leading, spacing: 3) {
                    HStack { Text("\(kind == "E" ? "Efficient" : kind == "P" ? "Fast" : "Core") \(kind.isEmpty ? i + 1 : Machine.this.cores[...i].filter { $0 == kind }.count)").foregroundStyle(.secondary); Spacer(); Text(percent(v)).monospacedDigit() }.font(.caption)
                    Curve(values: model.live.map { i < $0.cores.count ? $0.cores[i] : 0 }, top: 1, color: kind == "E" ? .teal : .blue).frame(height: 44)
                        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 5)).clipShape(.rect(cornerRadius: 5))
                }
            }
        }
    }

    @ViewBuilder private func facts(_ r: Reading, _ t: Totals) -> some View {
        VStack(spacing: 6) {
            switch r.id {
            case "cpu":
                Fact("Chip", Machine.this.chip); Fact("Used by macOS itself", percent(t.kernel ?? 0)); Fact("Processes", "\(model.now.procs.count)")
                if let c = t.temperature { Fact("Temperature", degrees(c)) }
                if let w = t.cpuPower { Fact("Power", watts(w)) }
                Fact("On for", Duration.seconds(ProcessInfo.processInfo.systemUptime).formatted(.units(allowed: [.days, .hours, .minutes], width: .wide, maximumUnitCount: 2)))
            case "memory":
                Fact("Installed", bytes(Machine.this.memory)); Fact("Used", bytes(t.memory)); Fact("Free or freeable", bytes(max(0, Machine.this.memory - t.memory))); Fact("Locked by macOS", bytes(t.wired)); Fact("Compressed", bytes(t.compressed))
                Fact("Kept files, freed when needed", bytes(t.cached)); Fact("Moved to disk (swap)", bytes(t.swap))
                Fact("Pressure", t.pressure >= 4 ? "Critical" : t.pressure >= 2 ? "Running low" : "Fine")
            case "disk": DiskHealth()
            case "gpu":
                Fact("Chip", Machine.this.chip); if Machine.this.gpuCores > 0 { Fact("Cores", "\(Machine.this.gpuCores)") }; Fact("Memory in use", bytes(t.gpuMemory))
                if let w = t.gpuPower { Fact("Power", watts(w)) }
            case "temperature": ForEach(t.sensors) { Fact($0.name, degrees($0.celsius)) }
            case "power", "battery":
                if let b = t.battery {
                    Fact("Charge", percent(b.charge)); Fact("State", b.charging ? "Charging" : b.plugged ? "Plugged in, not charging" : "On battery")
                    if let m = b.minutes { Fact(b.charging ? "Full in" : "Time left", Duration.seconds(m * 60).formatted(.units(allowed: [.hours, .minutes], width: .wide))) }
                    Fact("Health", percent(b.health) + " of its first capacity"); Fact("Charge cycles", "\(b.cycles)"); Fact("Battery temperature", degrees(b.celsius))
                }
                if let w = t.power { Fact("The whole Mac uses", watts(w)) }
            default:
                if let d = (t.disks + t.nets).first(where: { r.id.hasSuffix("." + $0.name) }) {
                    let net = r.id.hasPrefix("net.")
                    Fact(net ? "Coming in" : "Reading", net ? speed(d.read ?? 0) : bytes(d.read ?? 0) + "/s"); Fact(net ? "Going out" : "Writing", net ? speed(d.written ?? 0) : bytes(d.written ?? 0) + "/s"); Fact("macOS calls it", d.id)
                }
            }
        }
    }

    private func busiest(_ m: Metric) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Busiest now").font(.headline)
            ForEach(model.now.programs.filter { ($0.value(m) ?? 0) > 0 }.sorted { $0.value(m)! > $1.value(m)! }.prefix(6)) { p in
                Button { model.selection = [p.id]; model.layout = .apps; model.search = ""; model.inspector = true; model.page = .processes } label: {
                    HStack { Image(nsImage: icon(p.key)).resizable().frame(width: 18, height: 18); Text(p.name); Spacer(); Text(m.text(p.value(m))).monospacedDigit() }.contentShape(.rect)
                }.buttonStyle(.plain)
            }
        }
    }
}

private struct DiskHealth: View {
    @State private var health = "…"
    var body: some View {
        Fact("Startup disk health", health).task {
            let text = await Task.detached { run("/usr/sbin/diskutil", ["info", "/"]) }.value
            let status = text.split(separator: "\n").first { $0.contains("SMART Status") }?.split(separator: ":").last?.trimmingCharacters(in: .whitespaces)
            health = status == "Verified" ? "Good" : status ?? "Unknown"
        }
    }
}

// MARK: - History

struct Gap: Identifiable { var from: Date, to: Date, why: String; var id: Date { from } }

struct HistoryPage: View {
    @Bindable var model: Model
    @State private var graphs: [(Reading, [Point])] = []
    @State private var gaps: [Gap] = []
    @State private var picked: ClosedRange<Date>?
    @State private var zoom: ClosedRange<Date>?      // nil: the last so many hours, moving along
    @State private var culprits: [Culprit] = []
    @State private var offered: [String] = []
    @State private var loaded = false
    @State private var choosing = false
    @State private var from = Date().addingTimeInterval(-86400)
    @State private var to = Date()
    @State private var login = SMAppService.mainApp.status == .enabled
    private var ranges: [(Int, String)] { [(3600, "Hour"), (86400, "Day"), (3 * 86400, "3 Days"), (7 * 86400, "Week"), (30 * 86400, "30 Days")] + (model.settings.days > 30 ? [(model.settings.days * 86400, "All")] : []) }

    private var span: ClosedRange<Date> { zoom ?? Date().addingTimeInterval(-Double(model.settings.range))...Date() }
    private var step: Int {
        let s = Int(span.upperBound.timeIntervalSince(span.lowerBound))
        return model.watchPage ? max(5, s / 240 / 5 * 5) : History.step(for: s)
    }
    private var tracks: [Reading] { [Reading.named(model.metric.rawValue)] + model.settings.tracks.filter { $0 != model.metric.rawValue }.map(Reading.named) }
    private var watch: Watch? { model.settings.watched.first { $0.key == model.watchKey } ?? model.settings.watched.first }

    var body: some View {
        let m = model.metric
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Picker("Of", selection: $model.watchPage) { Text("The Whole Mac").tag(false); Text("Watched Apps").tag(true) }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                if zoom == nil { Picker("Range", selection: $model.settings.range) { ForEach(ranges, id: \.0) { Text($0.1).tag($0.0) } }.pickerStyle(.segmented).labelsHidden().fixedSize() }
                else { Text("\(span.lowerBound.formatted(date: .abbreviated, time: .shortened)) to \(span.upperBound.formatted(date: .abbreviated, time: .shortened))").foregroundStyle(.secondary); Button("Back to Now") { zoom = nil; picked = nil } }
                Button("Choose Dates", systemImage: "calendar") { choosing = true }.labelStyle(.iconOnly).help("Choose dates").popover(isPresented: $choosing) {
                    Form {
                        DatePicker("From", selection: $from, in: ...Date()); DatePicker("To", selection: $to, in: ...Date())
                        Button("Show") { zoom = from...to; picked = nil; choosing = false }.disabled(to.timeIntervalSince(from) < 300)
                    }.padding(16).frame(width: 300)
                }
            }
            if model.watchPage { watchBar } else {
                HStack {
                    Picker("Show", selection: $model.metric) { ForEach(Metric.allCases) { Text($0.title).tag($0) } }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    Spacer()
                    if tracks.count > 1 { Toggle("In one graph", isOn: $model.settings.overlay) }
                    Menu("Add Graphs") {
                        ForEach((Reading.known.map(\.id).filter { Metric(rawValue: $0) != nil || offered.contains($0) } + offered.filter { $0.hasPrefix("disk.") || $0.hasPrefix("net.") }).filter { $0 != m.rawValue }, id: \.self) { id in
                            Toggle(Reading.named(id).title, isOn: Binding(get: { model.settings.tracks.contains(id) }, set: { on in if on { model.settings.tracks.append(id) } else { model.settings.tracks.removeAll { $0 == id } } }))
                        }
                    }.fixedSize()
                }
            }
            if graphs.allSatisfy({ $0.1.isEmpty }) {
                ContentUnavailableView(!loaded ? "Loading" : model.watchPage && watch == nil ? "No watched apps" : "Nothing recorded then", systemImage: "clock",
                                       description: Text(model.watchPage ? "Right-click an app under Processes and choose Watch Closely. It is then recorded every few seconds." : "The first minute shows up shortly after you open Lookout.")).frame(maxHeight: .infinity)
            } else {
                let shown = graphs.filter { !$0.1.isEmpty }
                if model.settings.overlay, !model.watchPage, shown.count > 1 {
                    HStack(spacing: 16) { ForEach(shown, id: \.0) { r, p in Label { Text("\(r.title), top \(r.text(r.ceiling(p.map(\.peak))))") } icon: { Circle().fill(r.color).frame(width: 8, height: 8) } } }.font(.callout)
                    TimeChart(lines: shown, span: span, step: step, gaps: gaps, picked: $picked).frame(minHeight: 180, maxHeight: 300)
                } else if shown.count == 1 { TimeChart(lines: shown, span: span, step: step, gaps: gaps, picked: $picked).frame(minHeight: 180, maxHeight: 300) }
                else {
                    ScrollView { VStack(alignment: .leading, spacing: 14) { ForEach(shown, id: \.0) { r, p in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack { Text(r.title).font(.headline); Spacer(); Text(summary(r, p)).foregroundStyle(.secondary).monospacedDigit() }
                            TimeChart(lines: [(r, p)], span: span, step: step, gaps: gaps, close: model.watchPage, picked: $picked).frame(height: 120)
                        }
                    } } }.frame(minHeight: 260).layoutPriority(1)
                }
                HStack(alignment: .firstTextBaseline) {
                    Text(heading).font(.headline)
                    if shown.count == 1 { Text(summary(shown[0].0, shown[0].1)).foregroundStyle(.secondary).monospacedDigit() }
                    Spacer()
                    if let picked {
                        if picked.upperBound.timeIntervalSince(picked.lowerBound) >= 300 { Button("Zoom In") { zoom = picked; self.picked = nil } }
                        Button("Clear Selection") { self.picked = nil }
                    }
                }
                if !model.watchPage {
                    List(culprits) { c in
                        HStack {
                            Image(nsImage: icon(c.key)).resizable().frame(width: 20, height: 20)
                            Text(c.name); Spacer()
                            Text("peak \(m.text(c.peak))").foregroundStyle(.secondary)
                            Text(m.text(c.average)).frame(width: 90, alignment: .trailing)
                        }.monospacedDigit()
                    }
                    .listStyle(.inset).scrollContentBackground(.hidden).frame(minHeight: 140)
                }
            }
            HStack {
                Text("Lookout records while it's running, even with its window closed, and keeps \(model.settings.days) days on this Mac.").foregroundStyle(.secondary)
                Spacer()
                Toggle("Open at login", isOn: Binding(get: { login }, set: { on in
                    do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch { Act.tell("That didn't work", error.localizedDescription) }
                    login = SMAppService.mainApp.status == .enabled
                }))
            }.font(.callout)
        }
        .padding(20)
        .task(id: "\(tracks.map(\.id)) \(model.watchPage) \(watch?.key ?? "") \(model.settings.range) \(zoom.map { "\($0)" } ?? "") \(picked.map { "\($0)" } ?? "") \(Int(model.now.time.timeIntervalSince1970) / (model.watchPage ? 10 : 60))") { await load() }
        .onChange(of: model.settings.range) { picked = nil }.onChange(of: model.watchPage) { picked = nil }
    }

    @ViewBuilder private var watchBar: some View {
        if let w = watch {
            HStack {
                Picker("App", selection: Binding(get: { w.key }, set: { model.watchKey = $0 })) { ForEach(model.settings.watched) { Text($0.name).tag($0.key) } }.labelsHidden().fixedSize()
                Text(w.on ? "Being recorded" : "Not being recorded").foregroundStyle(.secondary)
                Spacer()
                Button(w.on ? "Stop" : "Record Again") { if let i = model.settings.watched.firstIndex(of: w) { model.settings.watched[i].on.toggle() } }
                Button("Remove…") {
                    guard Act.ask("Remove “\(w.name)” from the watched apps?", "Its close-up recording is deleted. The ordinary history stays.", "Remove") else { return }
                    model.settings.watched.removeAll { $0.key == w.key }; model.watchKey = nil
                    let h = model.history; model.sampler.queue.async { h.forget(watched: w.key) }
                }
            }
        }
    }

    private func summary(_ r: Reading, _ all: [Point]) -> String {
        let p = picked.map { s in all.filter { s.contains($0.time) } } ?? all
        guard !p.isEmpty else { return "" }
        return "average \(r.text(p.map(\.average).reduce(0, +) / Double(p.count))), peak \(r.text(p.map(\.peak).max()))"
    }
    private var heading: String {
        let what = model.watchPage ? "From" : "Busiest from"
        guard let picked else { return model.watchPage ? "This whole range" : "Busiest in this whole range" }
        let end = max(picked.upperBound, picked.lowerBound.addingTimeInterval(Double(step))), day = !Calendar.current.isDateInToday(picked.lowerBound)
        return "\(what) \(picked.lowerBound.formatted(date: day ? .abbreviated : .omitted, time: .shortened)) to \(end.formatted(date: Calendar.current.isDate(end, inSameDayAs: picked.lowerBound) ? .omitted : .abbreviated, time: .shortened))"
    }

    private func load() async {
        let (history, m, step, picked, key) = (model.history, model.metric, step, picked, watch?.key)
        let watching = model.watchPage, wanted = watching ? Metric.allCases.map { Reading.named($0.rawValue) } + Reading.counts : tracks
        let a = Int(span.lowerBound.timeIntervalSince1970), z = Int(span.upperBound.timeIntervalSince1970)
        let result = await withCheckedContinuation { c in
            model.sampler.queue.async {
                let all = watching && key == nil ? [] : wanted.map { ($0, history.points($0.id, program: watching ? key : nil, from: a, to: z, step: step)) }
                let main = all.first?.1 ?? []
                let gaps = zip(main, main.dropFirst()).filter { $0.run != $1.run }.map { x, y in
                    Gap(from: x.time.addingTimeInterval(Double(step)), to: y.time, why: history.reason(from: Int(x.time.timeIntervalSince1970), to: Int(y.time.timeIntervalSince1970) + step))
                }
                let from = picked.map { Int($0.lowerBound.timeIntervalSince1970) } ?? a, to = picked.map { max(Int($0.upperBound.timeIntervalSince1970), from + step) } ?? z + 60
                c.resume(returning: (all, gaps, watching ? [] : history.culprits(m, from: from, to: to), history.readings(from: a)))
            }
        }
        if !Task.isCancelled { (graphs, gaps, culprits, offered, loaded) = (result.0, result.1, result.2, result.3, true) }
    }
}

/// One graph over time. Several lines share it by each being drawn against its own top.
struct TimeChart: View {
    let lines: [(Reading, [Point])], span: ClosedRange<Date>, step: Int, gaps: [Gap]
    var close = false
    @Binding var picked: ClosedRange<Date>?
    private struct Dot: Identifiable { var id: String, r: Reading, time: Date, value: Double, run: String, alone: Bool }

    var body: some View {
        let one = lines.count == 1, r = lines[0].0, tops = lines.map { $0.0.ceiling($0.1.map(\.peak), close: close) }, top = one ? tops[0] : 1
        let dots = lines.enumerated().flatMap { i, l in
            let sizes = Dictionary(grouping: l.1, by: \.run).mapValues(\.count)
            return l.1.map { Dot(id: "\(i) \($0.time.timeIntervalSince1970)", r: l.0, time: $0.time, value: one ? $0.average : $0.average / tops[i], run: "\(i) \($0.run)", alone: sizes[$0.run] == 1) }
        }
        let length = span.upperBound.timeIntervalSince(span.lowerBound)
        Chart {
            ForEach(gaps.filter { $0.to > span.lowerBound }) { g in
                RectangleMark(xStart: .value("From", max(g.from, span.lowerBound)), xEnd: .value("To", g.to), yStart: .value("Bottom", 0), yEnd: .value("Top", top)).foregroundStyle(.gray.opacity(0.09))
                    .annotation(position: .overlay) { if g.to.timeIntervalSince(g.from) > length * 0.12 { Text(g.why).font(.caption).foregroundStyle(.secondary) } }
            }
            ForEach(dots) { d in
                if one { AreaMark(x: .value("Time", d.time), y: .value(r.title, d.value), series: .value("Run", d.run)).foregroundStyle(d.r.color.opacity(0.18)) }
                LineMark(x: .value("Time", d.time), y: .value(r.title, d.value), series: .value("Run", d.run)).foregroundStyle(d.r.color).lineStyle(StrokeStyle(lineWidth: 1.5))
                if d.alone { PointMark(x: .value("Time", d.time), y: .value(r.title, d.value)).foregroundStyle(d.r.color) }   // a single minute has no line to draw
            }
            if let picked {
                if picked.lowerBound == picked.upperBound { RuleMark(x: .value("Time", picked.lowerBound)).foregroundStyle(.secondary) }
                else { RectangleMark(xStart: .value("From", picked.lowerBound), xEnd: .value("To", picked.upperBound), yStart: .value("Bottom", 0), yEnd: .value("Top", top)).foregroundStyle(.tint.opacity(0.15)) }
            }
        }
        .chartXScale(domain: span).chartYScale(domain: 0...top)
        .chartXAxis { AxisMarks(preset: .aligned) }
        .chartYAxis { AxisMarks(values: [0, top / 2, top]) { v in AxisGridLine(); AxisValueLabel { Text(one ? r.text(v.as(Double.self)) : percent(v.as(Double.self) ?? 0)) } } }
        .chartOverlay { proxy in
            GeometryReader { geo in
                Rectangle().fill(.clear).contentShape(.rect).gesture(DragGesture(minimumDistance: 0).onChanged { d in
                    guard let frame = proxy.plotFrame else { return }
                    func near(_ x: Double) -> Date? {
                        guard let t: Date = proxy.value(atX: x - geo[frame].minX) else { return nil }
                        return lines[0].1.min { abs($0.time.timeIntervalSince(t)) < abs($1.time.timeIntervalSince(t)) }?.time
                    }
                    if let a = near(d.startLocation.x), let b = near(d.location.x) { picked = min(a, b)...max(a, b) }
                })
            }
        }
        .accessibilityLabel("\(lines.map(\.0.title).joined(separator: ", ")) over time")
    }
}

// MARK: - Ports

struct PortsPage: View {
    @Bindable var model: Model
    @State private var all: [Connection] = []
    @State private var waiting = true
    @State private var grouped = false
    @State private var kind = ""
    @State private var noting: Connection?
    @State private var note = ""
    @State private var selection: Connection.ID?
    @State private var order = [KeyPathComparator(\Connection.port)]
    var body: some View {
        let words = model.portSearch
        // A search for a process or a state means every connection, not only the open ports
        let rows = all.filter { c in
            (!waiting || c.state == "Listening" || words.contains("pid:") || words.contains("state:")) && (kind.isEmpty || c.proto == kind) && c.matches(words)
                && (!model.settings.onlyPinned || model.target(pid: c.pid).map { model.settings.pinned.contains($0.key) } ?? false)
        }.sorted(using: order)
        VStack(spacing: 0) {
            HStack {
                Picker("Show", selection: $waiting) { Text("Waiting for Connections").tag(true); Text("Everything").tag(false) }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Picker("Kind", selection: $kind) { Text("TCP and UDP").tag(""); Text("TCP").tag("TCP"); Text("UDP").tag("UDP") }.labelsHidden().fixedSize()
                Toggle("By app", isOn: $grouped); Toggle("Only pinned", isOn: $model.settings.onlyPinned)
                Spacer()
                Text("\(rows.count) shown").foregroundStyle(.secondary).monospacedDigit()
            }.padding(12)
            Table(of: Connection.self, selection: $selection, sortOrder: $order) {
                TableColumn("App", value: \.name) { c in
                    let t = model.target(pid: c.pid)
                    HStack(spacing: 7) { Image(nsImage: icon(t?.path ?? "")).resizable().frame(width: 18, height: 18); Text(t?.name ?? c.name) }
                }.width(min: 140, ideal: 220)
                TableColumn("Port", value: \.port) { Text($0.port == 0 ? "Any" : String($0.port)).monospacedDigit().fontWeight(.medium) }.width(70)
                TableColumn("Kind", value: \.proto).width(50)
                TableColumn("Address", value: \.local).width(min: 100, ideal: 170)
                TableColumn("Connected to", value: \.remote).width(min: 100, ideal: 210)
                TableColumn("State", value: \.state).width(min: 80, ideal: 100)
                TableColumn("Note") { Text(model.settings.notes["port:\($0.port)"] ?? "").foregroundStyle(.secondary) }.width(min: 50, ideal: 100)
                TableColumn("PID", value: \.pid) { Text(String($0.pid)).monospacedDigit().foregroundStyle(.secondary) }.width(60)
            } rows: {
                if grouped {
                    ForEach(Dictionary(grouping: rows) { c in model.target(pid: c.pid).flatMap { t in model.now.programs.first { $0.key == t.key }?.name } ?? c.name }.sorted { $0.key.localizedCaseInsensitiveCompare($1.key) == .orderedAscending }, id: \.key) { name, some in
                        Section("\(name) (\(some.count))") { ForEach(some) { TableRow($0) } }
                    }
                } else { ForEach(rows) { TableRow($0) } }
            }
            .contextMenu(forSelectionType: Connection.ID.self) { ids in
                if let c = all.first(where: { ids.contains($0.id) }) {
                    Button("Show in Processes", systemImage: "list.bullet") { model.reveal(pid: c.pid) }
                    if c.port > 0 { Button("Note for Port \(String(c.port))…", systemImage: "note.text") { note = model.settings.notes["port:\(c.port)"] ?? ""; noting = c } }
                    Button("Copy", systemImage: "doc.on.doc") { Act.copy([c.name, String(c.pid), c.proto, "\(c.local):\(c.port)", c.remote, c.state].joined(separator: "\t")) }
                    if let t = model.target(pid: c.pid) {
                        Button("Quit \(t.name)…", systemImage: "xmark.circle") { Act.end([t], .quit) }
                        Button("Force Quit \(t.name)…", systemImage: "xmark.octagon") { Act.end([t], .force) }
                    }
                }
            } primaryAction: { ids in if let c = all.first(where: { ids.contains($0.id) }) { model.reveal(pid: c.pid) } }
        }
        .searchable(text: $model.portSearch, placement: .toolbar, prompt: "App, port:3000, state:listening")
        .alert("Note for port \(String(noting?.port ?? 0))", isPresented: Binding(get: { noting != nil }, set: { if !$0 { noting = nil } })) {
            TextField("What it's for", text: $note)
            Button("Save") { if let c = noting { model.settings.notes["port:\(c.port)"] = note.isEmpty ? nil : note } }
            Button("Cancel", role: .cancel) {}
        }
        .task {
            while !Task.isCancelled {
                let list = await Task.detached { Parse.netstat(run("/usr/sbin/netstat", ["-anvW"])) }.value
                var seen = Set<String>()
                // One port open for both IPv4 and IPv6 comes as two rows that read the same
                all = list.filter { seen.insert("\($0.pid) \($0.proto) \($0.local) \($0.port) \($0.remote)").inserted }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}

// MARK: - What's using this file

struct FileSheet: View {
    let model: Model, url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var uses: [FileUse]?
    @State private var all = false
    @State private var asking = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 40, height: 40)
                VStack(alignment: .leading) { Text(url.lastPathComponent).font(.title3.weight(.semibold)); Text(url.deletingLastPathComponent().path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
            }
            if let uses, uses.isEmpty {
                ContentUnavailableView("Nothing is using it", systemImage: "checkmark.circle", description: Text(all ? "No process on this Mac has it open." : "None of your apps have it open. A macOS process still could."))
            } else if let uses {
                List(uses) { u in
                    let t = model.target(pid: u.pid)
                    HStack(spacing: 10) {
                        Image(nsImage: icon(t?.path ?? "")).resizable().frame(width: 24, height: 24)
                        VStack(alignment: .leading) {
                            Text(t?.name ?? u.name)
                            Text(u.how.sorted().joined(separator: ", ") + (u.files.count > 1 ? " · \(u.files.count) files" : "")).font(.caption).foregroundStyle(.secondary).help(u.files.sorted().prefix(20).joined(separator: "\n"))
                        }
                        Spacer()
                        Button("Show") { model.reveal(pid: u.pid); dismiss() }
                        if let t { Button("Quit…") { Act.end([t], .quit); again(after: 1) } }
                    }
                }.listStyle(.inset)
            } else { ProgressView("Looking…").frame(maxWidth: .infinity, maxHeight: .infinity) }
            HStack {
                if !all { Button("Include macOS Processes…") { system() }.disabled(asking || uses == nil).help("Needs your password") }
                Spacer()
                if !all { Button("Look Again") { again() }.disabled(uses == nil || asking) }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 520, height: 400)
        .task { again() }
    }
    private var real: String { realpath(url.path, nil).map { p in defer { free(p) }; return String(cString: p) } ?? url.path }
    // The whole list, then filtered here: asking lsof about one folder makes it walk every file inside
    private func again(after wait: Double = 0) {
        let path = real
        Task { try? await Task.sleep(for: .seconds(wait)); uses = await Task.detached { Parse.lsof(run("/usr/sbin/lsof", ["-nPw", "-F", "pcfan"]), path: path) }.value; all = false }
    }
    private func system() {
        let path = real; asking = true
        Task {
            // lsof answers 1 when anything at all went unread, which isn't a failure here
            if let text = await Task.detached(operation: { runAsAdmin("/usr/sbin/lsof -nPw -F pcfan || true") }).value { uses = Parse.lsof(text, path: path); all = true }
            asking = false
        }
    }
}
