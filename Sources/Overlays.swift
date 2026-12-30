import SwiftUI

// MARK: - The main window from elsewhere

@MainActor enum Windows {
    static var open: (() -> Void)?, settings: (() -> Void)?
    static var main: NSWindow? { NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true } }
    static func show() {
        NSApp.setActivationPolicy(.regular); open?(); main?.makeKeyAndOrderFront(nil); NSApp.activate()
    }
    static func toggle() { if let m = main, m.isVisible, NSApp.isActive { m.close() } else { show() } }
}

// MARK: - Menu bar

extension Reading {
    var short: String { ["cpu": "CPU", "memory": "MEM", "disk": "DISK", "network": "NET", "gpu": "GPU", "power": "PWR", "temperature": "TEMP", "battery": "BAT", "received": "IN", "sent": "OUT", "read": "READ", "written": "WRITE", "swap": "SWAP", "drain": "DRAIN"][id] ?? String(title.prefix(5)).uppercased() }
}

/// Drawn as one picture: the menu bar takes no more than that. A template, so macOS colours it, unless something is high.
@MainActor func menuPicture(_ model: Model) -> NSImage {
    struct Part { var label: String, value: String, share: Double, high: Bool, curve: [Double], width: Double }
    let style = model.settings.menuStyle, small = NSFont.systemFont(ofSize: 7.5, weight: .semibold), big = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
    let parts: [Part] = model.settings.menuReadings.map { id in
        let r = Reading.named(id), v = model.live.last?.reading(id), curve = style == "numbers" ? [] : model.live.suffix(24).map { $0.reading(id) ?? 0 }
        let value = id == "memory" ? percent((v ?? 0) / Machine.this.memory) : r.text(v).replacingOccurrences(of: ".0 ", with: " ")
        let room = max((r.short as NSString).size(withAttributes: [.font: small]).width, (value as NSString).size(withAttributes: [.font: big]).width, r.unit == .share || id == "memory" ? 26 : r.unit == .celsius ? 26 : 46)
        return Part(label: r.short, value: value, share: min(1, (v ?? 0) / r.ceiling(curve + [v ?? 0])), high: model.isHigh(id, v), curve: curve, width: style == "bars" ? 24 : room + (style == "graphs" ? 28 : 0))
    }
    let high = parts.contains(where: \.high), size = NSSize(width: max(18, parts.map(\.width).reduce(0, +) + Double(max(0, parts.count - 1)) * 8), height: 20)
    let image = NSImage(size: size, flipped: false) { _ in
        var x = 0.0
        for (i, p) in parts.enumerated() {
            let color = p.high ? NSColor.systemRed : high ? .labelColor : .black; color.set()
            var left = x
            if style == "bars" {
                (p.label as NSString).draw(at: NSPoint(x: x, y: 11), withAttributes: [.font: small, .foregroundColor: color])
                color.withAlphaComponent(0.3).setFill(); NSBezierPath(roundedRect: NSRect(x: x, y: 3, width: 22, height: 6), xRadius: 2, yRadius: 2).fill()
                color.setFill(); NSBezierPath(roundedRect: NSRect(x: x, y: 3, width: max(2, 22 * p.share), height: 6), xRadius: 2, yRadius: 2).fill()
            } else {
                if style == "graphs", p.curve.count > 1 {
                    let top = Reading.named(model.settings.menuReadings[i]).ceiling(p.curve), line = NSBezierPath()
                    for (n, v) in p.curve.enumerated() { let q = NSPoint(x: x + Double(n) * 24 / Double(p.curve.count - 1), y: 2 + 15 * min(1, v / top)); n == 0 ? line.move(to: q) : line.line(to: q) }
                    line.lineWidth = 1.2; line.stroke(); left += 28
                }
                (p.label as NSString).draw(at: NSPoint(x: left, y: 10.5), withAttributes: [.font: small, .foregroundColor: color])
                (p.value as NSString).draw(at: NSPoint(x: left, y: -1), withAttributes: [.font: big, .foregroundColor: color])
            }
            x += p.width + 8
        }
        return true
    }
    image.isTemplate = !high
    image.accessibilityDescription = "Lookout: " + parts.map { "\($0.label) \($0.value)" }.joined(separator: ", ")
    return image
}

struct MenuLabel: View {
    let model: Model
    @Environment(\.openWindow) private var openWindow
    var body: some View { Image(nsImage: menuPicture(model)).onAppear { Windows.open = { openWindow(id: "main") } } }
}

struct MenuPanel: View {
    @Bindable var model: Model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        let t = model.now.totals
        VStack(alignment: .leading, spacing: 12) {
            Grid(horizontalSpacing: 10, verticalSpacing: 10) {
                ForEach([0, 2, 4], id: \.self) { i in GridRow { ForEach(Array(Metric.allCases[i..<(i + 2)])) { m in
                    let r = Reading.named(m.rawValue), v = model.curve(m)
                    Button { model.open(m); show() } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack { Text(m.title).foregroundStyle(.secondary); Spacer(); Text(m.text(t.value(m))).foregroundStyle(model.isHigh(m.rawValue, t.value(m)) ? .red : .primary) }.font(.caption).monospacedDigit().lineLimit(1)
                            Curve(values: v, top: r.ceiling(v), color: m.color).frame(height: 28)
                        }.contentShape(.rect)
                    }.buttonStyle(.plain)
                } } }
            }
            HStack {
                if let c = t.temperature { Label(degrees(c), systemImage: "thermometer.medium").foregroundStyle(model.isHigh("temperature", c) ? .red : .secondary) }
                if let b = t.battery { Label("\(percent(b.charge))" + (b.charging ? ", charging" : ""), systemImage: b.charging ? "battery.100percent.bolt" : "battery.75percent") }
                Spacer()
            }.font(.caption).foregroundStyle(.secondary)
            Divider()
            Picker("Busiest by", selection: $model.metric) { ForEach([Metric.cpu, .memory, .network, .power]) { Text($0.title).tag($0) } }.pickerStyle(.segmented).labelsHidden()
            ForEach(model.now.programs.filter { ($0.value(model.metric) ?? 0) > 0 }.sorted { $0.value(model.metric)! > $1.value(model.metric)! }.prefix(5)) { p in
                Button { model.reveal(key: p.key); show() } label: {
                    HStack { Image(nsImage: icon(p.key)).resizable().frame(width: 18, height: 18); Text(p.name).lineLimit(1); Spacer(); Text(model.metric.text(p.value(model.metric))).monospacedDigit().foregroundStyle(.secondary) }.contentShape(.rect)
                }.buttonStyle(.plain)
            }
            Divider()
            HStack {
                Button("Open Lookout") { show() }
                Spacer()
                Button("Settings", systemImage: "gearshape") { dismiss(); NSApp.activate(); openSettings() }.labelStyle(.iconOnly)
                Button("Quit", systemImage: "power") { NSApp.terminate(nil) }.labelStyle(.iconOnly).help("Quit Lookout. This also stops the recording.")
            }
        }.padding(14).frame(width: 300)
    }
    private func show() { dismiss(); Windows.show() }
}

// MARK: - Floating window

@MainActor enum Floating {
    private static var panel: NSPanel?
    static func update(_ model: Model) {
        guard model.settings.floating else { panel?.orderOut(nil); panel = nil; return }
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 60, y: 60, width: 180, height: 120), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.level = .floating; p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            p.isMovableByWindowBackground = true; p.backgroundColor = .clear; p.isOpaque = false; p.hidesOnDeactivate = false; p.isReleasedWhenClosed = false
            p.contentViewController = { let c = NSHostingController(rootView: FloatView(model: model)); c.sizingOptions = .preferredContentSize; return c }()
            if !Settings.testing { p.setFrameAutosaveName("floating") }
            panel = p
        }
        panel?.alphaValue = model.settings.floatOpacity
        panel?.ignoresMouseEvents = model.settings.floatLocked
        panel?.orderFrontRegardless()
    }
}

struct FloatView: View {
    let model: Model
    var body: some View {
        let way = model.settings.floatRow ? AnyLayout(HStackLayout(spacing: 14)) : AnyLayout(VStackLayout(spacing: 7))
        way {
            ForEach(model.settings.floatReadings, id: \.self) { id in
                let r = Reading.named(id), v = model.live.last?.reading(id), curve = model.live.suffix(40).map { $0.reading(id) ?? 0 }
                VStack(alignment: .leading, spacing: 1) {
                    HStack { Text(r.title).foregroundStyle(.secondary); Spacer(minLength: 10); Text(r.text(v)).foregroundStyle(model.isHigh(id, v) ? .red : .primary) }.font(.caption).monospacedDigit().lineLimit(1)
                    Curve(values: curve, top: r.ceiling(curve), color: r.color, length: 40).frame(height: 16)
                }.frame(width: 150)
            }
        }
        .padding(12).background(.regularMaterial, in: .rect(cornerRadius: 14)).fixedSize()
        .contextMenu { Button("Open Lookout") { Windows.show() }; Button("Hide This Window") { model.settings.floating = false } }
    }
}

// MARK: - Point at a window to find its process

@MainActor enum WindowPicker {
    private static var panels: [NSPanel] = []
    static func start(_ done: @escaping (pid_t) -> Void) {
        guard panels.isEmpty else { return }
        Windows.main?.orderBack(nil)
        for s in NSScreen.screens {
            let p = KeyPanel(contentRect: s.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.level = .screenSaver; p.backgroundColor = NSColor.black.withAlphaComponent(0.12); p.isOpaque = false; p.acceptsMouseMovedEvents = true; p.isReleasedWhenClosed = false
            let v = PickView(frame: NSRect(origin: .zero, size: s.frame.size)); v.picked = { pid in stop(); if let pid { done(pid) }; Windows.show() }
            p.contentView = v; p.setFrame(s.frame, display: true); p.orderFrontRegardless(); p.makeKey(); p.makeFirstResponder(v); panels.append(p)
        }
    }
    private static func stop() { panels.forEach { $0.close() }; panels = [] }
    private final class KeyPanel: NSPanel { override var canBecomeKey: Bool { true } }

    /// The front ordinary window under a point, in the window server's coordinates (from the top left of the main screen)
    static func window(at p: CGPoint) -> (pid_t, String, CGRect)? {
        for w in CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? [] {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(), w[kCGWindowLayer as String] as? Int == 0, let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b), r.contains(p) else { continue }
            return (pid, w[kCGWindowOwnerName as String] as? String ?? "", r)
        }
        return nil
    }

    private final class PickView: NSView {
        var picked: (pid_t?) -> Void = { _ in }, found: (pid_t, String, CGRect)?
        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
        override func updateTrackingAreas() { trackingAreas.forEach(removeTrackingArea); addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .mouseEnteredAndExited], owner: self)) }
        override func mouseExited(with e: NSEvent) { found = nil; needsDisplay = true }
        override func mouseMoved(with e: NSEvent) {
            let m = NSEvent.mouseLocation, top = NSScreen.screens.first?.frame.maxY ?? 0
            found = WindowPicker.window(at: CGPoint(x: m.x, y: top - m.y)); needsDisplay = true; NSCursor.crosshair.set()
        }
        override func mouseDown(with e: NSEvent) { mouseMoved(with: e); picked(found?.0) }
        override func rightMouseDown(with e: NSEvent) { picked(nil) }
        override func keyDown(with e: NSEvent) { if e.keyCode == 53 { picked(nil) } }
        override func draw(_ d: NSRect) {
            guard let found, let window else { return }
            let top = NSScreen.screens.first?.frame.maxY ?? 0, r = NSRect(x: found.2.minX - window.frame.minX, y: top - found.2.maxY - window.frame.minY, width: found.2.width, height: found.2.height)
            NSColor.controlAccentColor.withAlphaComponent(0.25).setFill(); r.fill(); NSColor.controlAccentColor.setStroke(); let b = NSBezierPath(rect: r.insetBy(dx: 2, dy: 2)); b.lineWidth = 4; b.stroke()
            (" \(found.1) " as NSString).draw(at: NSPoint(x: r.midX - 60, y: r.midY), withAttributes: [.font: NSFont.systemFont(ofSize: 26, weight: .semibold), .foregroundColor: NSColor.white, .backgroundColor: NSColor.black.withAlphaComponent(0.6)])
        }
    }
}

// MARK: - Blocks

/// Splits a rectangle into areas as large as the values, keeping each one as square as it can (values sorted from large to small)
func blocks(_ values: [Double], in rect: CGRect) -> [CGRect] {
    let sum = values.reduce(0, +)
    guard sum > 0, rect.width > 0, rect.height > 0 else { return values.map { _ in .zero } }
    let areas = values.map { $0 / sum * rect.width * rect.height }
    var out: [CGRect] = [], left = rect, i = 0
    while i < areas.count {
        let side = min(left.width, left.height)
        func worst(_ n: Int) -> Double { let row = areas[i..<(i + n)], s = row.reduce(0, +), t = s / side; return row.map { let l = $0 / t; return max(l / t, t / l) }.max() ?? .infinity }
        var n = 1
        while i + n < areas.count, worst(n + 1) <= worst(n) { n += 1 }
        let row = areas[i..<(i + n)], thick = row.reduce(0, +) / side; var at = 0.0
        for a in row {
            let l = a / thick
            out.append(left.width >= left.height ? CGRect(x: left.minX, y: left.minY + at, width: thick, height: l) : CGRect(x: left.minX + at, y: left.minY, width: l, height: thick)); at += l
        }
        if left.width >= left.height { left.origin.x += thick; left.size.width -= thick } else { left.origin.y += thick; left.size.height -= thick }
        i += n
    }
    return out
}

struct BlocksView: View {
    @Bindable var model: Model
    var body: some View {
        let m = model.metric, words = model.search
        let all = model.shown.filter { ($0.value(m) ?? 0) > 0 && (words.isEmpty || $0.name.localizedCaseInsensitiveContains(words)) }.sorted { $0.value(m)! > $1.value(m)! }.prefix(60)
        VStack(spacing: 10) {
            Picker("Size by", selection: $model.metric) { ForEach(Metric.allCases) { Text($0.title).tag($0) } }.pickerStyle(.segmented).labelsHidden().fixedSize()
            if all.isEmpty { ContentUnavailableView("Nothing to show", systemImage: "rectangle.split.2x2").frame(maxHeight: .infinity) }
            GeometryReader { g in
                let r = blocks(all.map { $0.value(m)! }, in: CGRect(origin: .zero, size: g.size)), most = all.first?.value(m) ?? 1
                ForEach(Array(all.enumerated()), id: \.element.id) { i, p in
                    let b = r[i].insetBy(dx: 1.5, dy: 1.5), on = model.selection.contains(p.id)
                    if b.width > 4, b.height > 4 {
                        Button { model.selection = [p.id] } label: {
                            ZStack(alignment: .topLeading) {
                                RoundedRectangle(cornerRadius: 7).fill(m.color.opacity(0.14 + 0.4 * p.value(m)! / most))
                                if on { RoundedRectangle(cornerRadius: 7).strokeBorder(.tint, lineWidth: 3) }
                                if b.width > 58, b.height > 36 {
                                    VStack(alignment: .leading, spacing: 1) {
                                        if b.height > 74 { Image(nsImage: icon(p.key)).resizable().frame(width: 24, height: 24) }
                                        Text(p.name).font(.callout.weight(.medium)).lineLimit(1); Text(m.text(p.value(m))).font(.caption).monospacedDigit().lineLimit(1).foregroundStyle(.secondary)
                                    }.padding(7)
                                }
                            }.frame(width: b.width, height: b.height).contentShape(.rect)
                        }
                        .buttonStyle(.plain).help("\(p.name): \(m.text(p.value(m)))").accessibilityLabel("\(p.name), \(m.text(p.value(m)))")
                        .contextMenu { CommandButtons(all: Act.menu(for: [Target(id: p.id, name: p.name, path: p.key, procs: p.procs, program: p)])) }
                        .position(x: b.midX, y: b.midY)
                    }
                }
            }
        }.padding(12)
    }
}

/// Commands as SwiftUI menu items
struct CommandButtons: View {
    var all: [Command]
    var body: some View {
        ForEach(Array(all.enumerated()), id: \.offset) { _, c in
            if c.title.isEmpty { Divider() }
            else if !c.children.isEmpty { Menu { ForEach(Array(c.children.enumerated()), id: \.offset) { _, k in Button(k.title, systemImage: k.symbol) { k.run() } } } label: { Label(c.title, systemImage: c.symbol) } }
            else { Button(c.title, systemImage: c.symbol) { c.run() } }
        }
    }
}
