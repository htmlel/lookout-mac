import SwiftUI

final class Node: NSObject {
    let id: String
    var name = "", detail = "", path = "", user = "", values: [String: Double] = [:], heading = false, badges: [(String, NSColor)] = [], children: [Node] = []
    init(_ id: String) { self.id = id }
}

struct Column { var id: String, title: String, width: Double, shown = true
    static let all = [Column(id: "name", title: "Name", width: 220), Column(id: "pid", title: "PID", width: 54), Column(id: "cpu", title: "CPU", width: 62), Column(id: "memory", title: "Memory", width: 72),
        Column(id: "disk", title: "Disk", width: 78), Column(id: "network", title: "Network", width: 78), Column(id: "gpu", title: "GPU", width: 56), Column(id: "power", title: "Power", width: 62),
        Column(id: "threads", title: "Threads", width: 66, shown: false), Column(id: "files", title: "Open Files", width: 76, shown: false), Column(id: "nice", title: "Priority", width: 66, shown: false),
        Column(id: "user", title: "User", width: 90, shown: false), Column(id: "since", title: "Running For", width: 90, shown: false)]
    static func text(_ id: String, _ v: Double?) -> String {
        if let m = Metric(rawValue: id) { return m.text(v) }
        guard let v else { return id == "pid" ? "" : "–" }
        switch id {
        case "nice": return v < 0 ? "High" : v == 0 ? "Normal" : v < 15 ? "Low" : "Lowest"
        case "since": return Duration.seconds(max(0, Date().timeIntervalSince1970 - v)).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2))
        default: return String(Int(v))
        }
    }
}
@MainActor private var users: [uid_t: String] = [:]
@MainActor func userName(_ id: uid_t) -> String {
    if let n = users[id] { return n }
    let n = getpwuid(id).map { String(cString: $0.pointee.pw_name) } ?? String(id); users[id] = n; return n
}

/// AppKit's outline, not SwiftUI's Table: hundreds of rows change every two seconds
struct ProcessList: NSViewRepresentable {
    let model: Model
    // Read here so SwiftUI calls updateNSView when they change
    let programs: [Program], layout: Layout, search: String, selection: Set<String>

    func makeCoordinator() -> Keeper { Keeper(model) }

    func makeNSView(context: Context) -> NSScrollView {
        let view = Outline(), keeper = context.coordinator
        for column in Column.all {
            let (id, title, width) = (column.id, column.title, column.width)
            let c = NSTableColumn(identifier: .init(id))
            c.title = title; c.width = width; c.minWidth = id == "name" ? 160 : 50
            c.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: id == "name" || id == "pid")
            if id != "name" { c.headerCell.alignment = .right }
            c.isHidden = !column.shown
            view.addTableColumn(c)
            if id == "name" { view.outlineTableColumn = c }
        }
        view.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        view.rowHeight = 26; view.style = .inset; view.allowsMultipleSelection = true; view.usesAlternatingRowBackgroundColors = false
        if !Settings.testing { view.autosaveName = "processes2"; view.autosaveTableColumns = true }
        view.sortDescriptors = [NSSortDescriptor(key: "cpu", ascending: false)]
        view.setAccessibilityLabel("Processes")
        view.dataSource = keeper; view.delegate = keeper
        let menu = NSMenu(); menu.delegate = keeper; view.menu = menu
        let head = NSMenu(); head.delegate = keeper; view.headerView?.menu = head; keeper.head = head
        view.onDelete = { [weak keeper] in guard let k = keeper else { return }; Act.end(k.model.selection.compactMap(k.model.target), .quit) }
        keeper.view = view
        let scroll = NSScrollView(); scroll.documentView = view; scroll.hasVerticalScroller = true; scroll.drawsBackground = false; view.backgroundColor = .clear
        return scroll
    }
    func updateNSView(_ v: NSScrollView, context: Context) { context.coordinator.show(programs, layout, search, selection) }

    final class Outline: NSOutlineView {
        var onDelete: () -> Void = {}
        override func keyDown(with e: NSEvent) { if e.keyCode == 51 && e.modifierFlags.contains(.command) { onDelete() } else { super.keyDown(with: e) } }
    }

    @MainActor final class Keeper: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
        let model: Model
        weak var view: Outline?
        weak var head: NSMenu?
        private var nodes: [String: Node] = [:], roots: [Node] = [], updating = false, opened: Layout?, layout: Layout?, search = ""
        init(_ m: Model) { model = m }

        private func node(_ id: String, _ used: inout [String: Node]) -> Node {
            let n = nodes[id] ?? Node(id); used[id] = n; n.children = []; return n
        }
        private func fill(_ n: Node, _ p: Proc) {
            (n.name, n.path, n.user) = (p.name, p.path, userName(p.uid))
            n.values = Self.numbers([p], p.value); n.badges = badges([p])
        }

        private static func numbers(_ all: [Proc], _ value: (Metric) -> Double?) -> [String: Double] {
            var v: [String: Double] = [:]
            for m in Metric.allCases { if let x = value(m) { v[m.rawValue] = x } }
            if all.count == 1 { v["pid"] = Double(all[0].pid) }
            let threads = all.compactMap(\.threads), files = all.compactMap(\.files)
            if !threads.isEmpty { v["threads"] = Double(threads.reduce(0, +)) }
            if !files.isEmpty { v["files"] = Double(files.reduce(0, +)) }
            if let n = all.first?.nice, all.allSatisfy({ $0.nice == n }) { v["nice"] = Double(n) }
            if let t = all.map(\.start).min() { v["since"] = t }
            return v
        }
        private func badges(_ all: [Proc]) -> [(String, NSColor)] {
            guard model.settings.badges else { return [] }
            var out: [(String, NSColor)] = []
            if all.contains(where: \.frozen) { out.append(("Not responding", .systemRed)) }
            if let w = all.lazy.compactMap(\.warning).first { out.append((w, .systemOrange)) }
            if all.allSatisfy(\.paused) { out.append(("Paused", .systemBlue)) }
            if all.allSatisfy(\.slowed) { out.append(("Slowed", .secondaryLabelColor)) }
            if all.contains(where: \.translated) { out.append(("Intel", .secondaryLabelColor)) }
            return out
        }

        func show(_ programs: [Program], _ layout: Layout, _ search: String, _ selection: Set<String>) {
            guard let view else { return }
            var used: [String: Node] = [:], open: [Node] = []
            func hit(_ p: Proc) -> Bool { search.isEmpty || p.name.localizedCaseInsensitiveContains(search) || p.path.localizedCaseInsensitiveContains(search) || String(p.pid) == search }
            func leaf(_ p: Proc) -> Node { let n = node(p.id, &used); fill(n, p); n.detail = ""; return n }
            let procs = programs.flatMap(\.procs)
            func heading(_ id: String, _ name: String, _ rows: [Node]) -> Node {
                let h = node(id, &used)
                (h.name, h.heading, h.children, h.detail) = (name, true, rows, "\(rows.count)")
                h.values = Dictionary(uniqueKeysWithValues: (Metric.allCases.map(\.rawValue) + ["threads", "files"]).map { m in (m, rows.compactMap { $0.values[m] }.reduce(0, +)) })
                return h
            }
            switch layout {
            case .blocks: return
            case .list: roots = procs.filter(hit).map(leaf)
            case .tree:
                let all = procs, pids = Set(all.map(\.pid)), under = Dictionary(grouping: all.filter { pids.contains($0.ppid) && $0.ppid != $0.pid }, by: \.ppid)
                func grow(_ p: Proc) -> Node? {
                    let kids = (under[p.pid] ?? []).compactMap(grow)
                    guard hit(p) || !kids.isEmpty else { return nil }
                    let n = leaf(p); n.children = kids
                    if !search.isEmpty || p.pid == 1 { open.append(n) }
                    return n
                }
                roots = all.filter { !pids.contains($0.ppid) || $0.ppid == $0.pid }.compactMap(grow)
            case .users:
                roots = Dictionary(grouping: procs.filter(hit), by: \.uid).sorted { ($0.key == getuid() ? 0 : 1, $0.key) < ($1.key == getuid() ? 0 : 1, $1.key) }.map { id, mine in
                    heading("u:\(id)", getpwuid(id).map { String(cString: $0.pointee.pw_gecos) }.flatMap { $0.isEmpty ? nil : $0 } ?? userName(id), mine.map(leaf))
                }
            case .apps:
                roots = Kind.allCases.compactMap { kind in
                    let rows: [Node] = programs.filter { $0.kind == kind }.compactMap { g in
                        let whole = search.isEmpty || g.name.localizedCaseInsensitiveContains(search)
                        let procs = whole ? g.procs : g.procs.filter(hit)
                        guard !procs.isEmpty else { return nil }
                        let n = node(g.id, &used)
                        (n.name, n.path, n.user, n.badges) = (g.name, g.key, Set(g.procs.map(\.uid)).count == 1 ? userName(g.procs[0].uid) : "Several", badges(g.procs))
                        n.detail = g.procs.count > 1 ? "\(g.procs.count)" : ""
                        n.values = Self.numbers(g.procs, g.value)
                        if g.procs.count > 1 { n.children = procs.map(leaf) }
                        if !whole { open.append(n) }
                        return n
                    }
                    return rows.isEmpty ? nil : heading("k:\(kind.rawValue)", kind.title, rows)
                }
            }
            nodes = used
            sort()
            updating = true
            let changed = self.layout != layout || self.search != search
            view.reloadData()
            if opened != layout, !roots.isEmpty { roots.filter(\.heading).forEach { view.expandItem($0) }; opened = layout }
            if changed { open.reversed().forEach { view.expandItem($0) } }   // parents first: a row inside a folded one can't be opened
            (self.layout, self.search) = (layout, search)
            let rows = IndexSet(selection.compactMap { id in nodes[id].map { view.row(forItem: $0) } }.filter { $0 >= 0 })
            if view.selectedRowIndexes != rows {
                view.selectRowIndexes(rows, byExtendingSelection: false)
                if changed, let r = rows.first { view.scrollRowToVisible(r) }
            }
            updating = false
        }

        private func sort() {
            guard let d = view?.sortDescriptors.first, let key = d.key else { return }
            let up = d.ascending
            func before(_ a: Node, _ b: Node) -> Bool {
                if key == "user" { if a.user != b.user { return (a.user < b.user) == up } }
                else if key != "name" { let x = a.values[key] ?? -100, y = b.values[key] ?? -100; if x != y { return (x < y) == up } }
                let o = a.name.localizedStandardCompare(b.name)
                return o == .orderedSame ? a.id < b.id : (o == .orderedAscending) == (key == "name" ? up : true)
            }
            func order(_ list: [Node]) -> [Node] {
                for n in list where !n.children.isEmpty { n.children = order(n.children) }
                return list.first?.heading == true ? list : list.sorted(by: before)
            }
            roots = order(roots)
        }

        func outlineView(_ v: NSOutlineView, numberOfChildrenOfItem i: Any?) -> Int { (i as? Node)?.children.count ?? roots.count }
        func outlineView(_ v: NSOutlineView, child n: Int, ofItem i: Any?) -> Any { (i as? Node)?.children[n] ?? roots[n] }
        func outlineView(_ v: NSOutlineView, isItemExpandable i: Any) -> Bool { !(i as! Node).children.isEmpty }
        func outlineView(_ v: NSOutlineView, shouldSelectItem i: Any) -> Bool { !(i as! Node).heading }
        func outlineView(_ v: NSOutlineView, typeSelectStringFor c: NSTableColumn?, item: Any) -> String? { (item as! Node).name }
        func outlineView(_ v: NSOutlineView, sortDescriptorsDidChange old: [NSSortDescriptor]) { show(model.shown, model.layout, model.search, model.selection) }
        func outlineViewSelectionDidChange(_ n: Notification) {
            guard !updating, let view else { return }
            model.selection = Set(view.selectedRowIndexes.compactMap { (view.item(atRow: $0) as? Node)?.id })
        }

        func outlineView(_ v: NSOutlineView, viewFor c: NSTableColumn?, item: Any) -> NSView? {
            guard let c, let n = item as? Node else { return nil }
            if c.identifier.rawValue == "name" {
                let cell = v.makeView(withIdentifier: .init("nameCell"), owner: nil) as? NameCell ?? NameCell()
                cell.show(n); return cell
            }
            let cell = v.makeView(withIdentifier: .init("numberCell"), owner: nil) as? NumberCell ?? NumberCell()
            if let m = Metric(rawValue: c.identifier.rawValue) {
                let value = n.values[m.rawValue]
                // How much of the machine it takes: the more, the stronger the tint
                let full: Double = switch m { case .cpu, .gpu: 0.5; case .memory: Machine.this.memory * 0.25; case .disk: 100e6; case .network: 20e6; case .power: 5 }
                cell.show(m.text(value), quiet: (value ?? 0) == 0, bold: n.heading, tint: n.heading ? 0 : min(1, (value ?? 0) / full), color: NSColor(m.color))
            } else { let id = c.identifier.rawValue; cell.show(id == "user" ? n.user : n.heading && n.values[id] == nil ? "" : Column.text(id, n.values[id]), quiet: true, bold: false, tint: 0, color: .clear) }
            return cell
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            if menu === head {
                for c in view?.tableColumns ?? [] where c.identifier.rawValue != "name" {
                    let i = NSMenuItem(title: c.title, action: #selector(toggle(_:)), keyEquivalent: ""); i.target = self; i.representedObject = c; i.state = c.isHidden ? .off : .on; menu.addItem(i)
                }
                return
            }
            guard let view, view.clickedRow >= 0, let n = view.item(atRow: view.clickedRow) as? Node, !n.heading else { return }
            if !model.selection.contains(n.id) { model.selection = [n.id] }
            for entry in Act.menu(for: model.selection.compactMap(model.target)) {
                menu.addItem(item(entry))
            }
        }
        private func item(_ c: Command) -> NSMenuItem {
            if c.title.isEmpty { return .separator() }
            let i = NSMenuItem(title: c.title, action: #selector(choose(_:)), keyEquivalent: "")
            i.image = NSImage(systemSymbolName: c.symbol, accessibilityDescription: nil)
            if c.children.isEmpty { i.target = self; i.representedObject = c.run } else { let sub = NSMenu(); c.children.forEach { sub.addItem(item($0)) }; i.action = nil; i.submenu = sub }
            return i
        }
        @objc private func toggle(_ i: NSMenuItem) { if let c = i.representedObject as? NSTableColumn { c.isHidden.toggle() } }
        @objc private func choose(_ i: NSMenuItem) { (i.representedObject as? @MainActor () -> Void)?() }
    }
}

private final class NameCell: NSTableCellView {
    private let picture = NSImageView(), title = NSTextField(labelWithString: ""), extra = NSTextField(labelWithString: "")
    init() {
        super.init(frame: .zero)
        identifier = .init("nameCell")
        title.lineBreakMode = .byTruncatingMiddle; extra.textColor = .secondaryLabelColor
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        extra.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let row = NSStackView(views: [picture, title, extra]); row.spacing = 7
        row.translatesAutoresizingMaskIntoConstraints = false; addSubview(row)
        NSLayoutConstraint.activate([picture.widthAnchor.constraint(equalToConstant: 18), picture.heightAnchor.constraint(equalToConstant: 18), row.leadingAnchor.constraint(equalTo: leadingAnchor),
                                     row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor), row.centerYAnchor.constraint(equalTo: centerYAnchor)])
        textField = title
    }
    required init?(coder: NSCoder) { fatalError() }
    func show(_ n: Node) {
        title.stringValue = n.name
        title.font = .systemFont(ofSize: 13, weight: n.heading ? .semibold : .regular)
        let words = NSMutableAttributedString(string: n.detail)
        for (text, color) in n.badges { words.append(NSAttributedString(string: (words.length == 0 ? "" : "  ") + text, attributes: [.foregroundColor: color])) }
        extra.attributedStringValue = words
        picture.isHidden = n.heading
        if !n.heading { picture.image = icon(n.path) }
        toolTip = n.path
    }
}

private final class NumberCell: NSTableCellView {
    private let label = NSTextField(labelWithString: "")
    private var tint = 0.0, color = NSColor.clear
    init() {
        super.init(frame: .zero)
        identifier = .init("numberCell")
        label.alignment = .right; label.translatesAutoresizingMaskIntoConstraints = false; addSubview(label)
        NSLayoutConstraint.activate([label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4), label.leadingAnchor.constraint(equalTo: leadingAnchor), label.centerYAnchor.constraint(equalTo: centerYAnchor)])
        textField = label
    }
    required init?(coder: NSCoder) { fatalError() }
    func show(_ s: String, quiet: Bool, bold: Bool, tint: Double, color: NSColor) {
        label.stringValue = s
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: bold ? .semibold : .regular)
        label.textColor = quiet ? .tertiaryLabelColor : .labelColor
        (self.tint, self.color) = (tint, color); needsDisplay = true
    }
    override func draw(_ r: NSRect) {
        guard tint > 0.02 else { return }
        color.withAlphaComponent(0.08 + 0.34 * tint).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 2), xRadius: 5, yRadius: 5).fill()
    }
}
