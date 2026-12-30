import SwiftUI
import Security

/// Threads, open files, loaded code and the command line of one process. Read once when opened, again with Refresh.
struct InsideSheet: View {
    let target: Target
    @Environment(\.dismiss) private var dismiss
    @State private var tab = "files"
    @State private var rows: [Row]?
    @State private var words = ""
    struct Row: Identifiable, Sendable { var id: Int, a: String, b: String, c: String }

    var body: some View {
        let p = target.procs[0], shown = (rows ?? []).filter { words.isEmpty || ($0.a + $0.b + $0.c).localizedCaseInsensitiveContains(words) }
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(nsImage: icon(p.path)).resizable().frame(width: 36, height: 36)
                VStack(alignment: .leading) { Text(p.name).font(.title3.weight(.semibold)); Text("Process \(String(p.pid))").foregroundStyle(.secondary) }
                Spacer()
                TextField("Filter", text: $words).frame(width: 180)
            }
            Picker("Show", selection: $tab) { Text("Open Files").tag("files"); Text("Threads").tag("threads"); Text("Loaded Code").tag("code"); Text("Command").tag("command") }.pickerStyle(.segmented).labelsHidden()
            if rows == nil { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if shown.isEmpty { ContentUnavailableView("Nothing to show", systemImage: "tray", description: Text(p.uid == getuid() ? "" : "macOS doesn't show this for another user's process.")) }
            else {
                let titles = ["files": ("File", "Kind", "How"), "threads": ("Thread", "CPU", "State"), "code": ("File", "", ""), "command": ("Text", "", "")][tab]!
                Table(shown) {
                    TableColumn(titles.0) { Text($0.a).textSelection(.enabled).help($0.a).truncationMode(.middle) }
                    TableColumn(titles.1) { Text($0.b).monospacedDigit() }.width(90)
                    TableColumn(titles.2) { Text($0.c) }.width(110)
                }
            }
            HStack {
                Text(rows.map { "\($0.count) in all" } ?? "").foregroundStyle(.secondary); Spacer()
                Button("Copy") { Act.copy(shown.map { [$0.a, $0.b, $0.c].filter { !$0.isEmpty }.joined(separator: "\t") }.joined(separator: "\n")) }
                Button("Refresh") { Task { await load() } }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 680, height: 480).task(id: tab) { await load() }
    }
    private func load() async {
        rows = nil
        let pid = target.procs[0].pid, which = tab
        rows = await Task.detached { Self.read(which, pid) }.value.enumerated().map { Row(id: $0, a: $1.0, b: $1.1, c: $1.2) }
    }
    nonisolated static func read(_ what: String, _ pid: pid_t) -> [(String, String, String)] {
        switch what {
        case "threads": return threads(pid)
        case "command": return command(pid).map { ($0, "", "") }
        default:
            var out: [(String, String, String)] = [], fd = "", kind = "", access = ""
            for l in run("/usr/sbin/lsof", ["-nPw", "-p", String(pid), "-F", "fatn"]).split(separator: "\n") {
                let rest = String(l.dropFirst())
                switch l.first {
                case "f": (fd, access) = (rest, "")
                case "a": access = rest
                case "t": kind = rest
                case "n": if (fd == "txt") == (what == "code") { out.append(what == "code" ? (rest, "", "") : (rest, ["REG": "File", "DIR": "Folder", "CHR": "Device", "unix": "Local link", "PIPE": "Pipe", "IPv4": "Network", "IPv6": "Network"][kind] ?? kind, fd == "cwd" ? "Working folder" : access == "r" ? "Reading" : access == "w" ? "Writing" : access == "u" ? "Both" : "")) }
                default: break
                }
            }
            return out
        }
    }
    nonisolated static func threads(_ pid: pid_t) -> [(String, String, String)] {
        var ids = [UInt64](repeating: 0, count: 4096)
        let n = Int(proc_pidinfo(pid, PROC_PIDLISTTHREADS, 0, &ids, Int32(ids.count * 8))) / 8
        return ids.prefix(max(0, n)).enumerated().compactMap { i, id in
            var t = proc_threadinfo()
            guard proc_pidinfo(pid, PROC_PIDTHREADINFO, id, &t, Int32(MemoryLayout<proc_threadinfo>.size)) > 0 else { return nil }
            let name = withUnsafeBytes(of: t.pth_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            return (name.isEmpty ? "Thread \(i + 1)" : name, percent(Double(t.pth_cpu_usage) / 1000), [1: "Running", 2: "Stopped", 3: "Waiting", 4: "Can't be interrupted", 5: "Halted"][Int(t.pth_run_state)] ?? "")
        }
    }
    /// The program and what it was started with. The environment is left out: it can hold passwords.
    nonisolated static func command(_ pid: pid_t) -> [String] {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return [] }
        let count = Int(buf.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }), rest = buf[4..<size]
        guard let end = rest.firstIndex(of: 0), let first = rest[end...].firstIndex(where: { $0 != 0 }) else { return [] }
        return rest[first...].split(separator: 0, maxSplits: max(1, count), omittingEmptySubsequences: false).prefix(count).map { String(decoding: $0, as: UTF8.self) }
    }
}

/// Who signed a program: "Apple", "Developer ID…: Name", "Signed on this Mac", "Not signed" or "Signature is broken"
func signer(_ path: String) -> String {
    var code: SecStaticCode?
    guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: Sampler.bundle(path) ?? path) as CFURL, [], &code) == errSecSuccess, let code else { return "Unknown" }
    let valid = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSDoNotValidateResources), nil)
    if valid == errSecCSUnsigned { return "Not signed" }
    if valid != errSecSuccess { return "Signature is broken" }
    var info: CFDictionary?; SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
    guard let first = ((info as? [String: Any])?[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first, let name = SecCertificateCopySubjectSummary(first) as String? else { return "Signed on this Mac" }
    return name.hasSuffix("Software Signing") ? "Apple" : name.replacingOccurrences(of: "Developer ID Application: ", with: "")
}

struct CommandSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var admin = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Run a Command").font(.title3.weight(.semibold))
            TextField("open -a Safari", text: $text).font(.body.monospaced()).onSubmit(go)
            Toggle("As administrator", isOn: $admin)
            HStack { Spacer(); Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction); Button("Run", action: go).keyboardShortcut(.defaultAction).disabled(text.trimmingCharacters(in: .whitespaces).isEmpty) }
        }.padding(20).frame(width: 420)
    }
    private func go() {
        let c = text, asAdmin = admin; dismiss()
        DispatchQueue.global().async {
            if asAdmin { _ = runAsAdmin("(\(c)) >/dev/null 2>&1 &") } else {
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/zsh"); p.arguments = ["-lc", c]; p.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
                p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
                try? p.run(); p.waitUntilExit()
                let s = p.terminationStatus; if s == 127 { DispatchQueue.main.async { Act.tell("No such command", c) } }
            }
        }
    }
}
