import Cocoa
import SwiftUI

// MARK: - System helpers

@discardableResult
func sh(_ path: String, _ args: [String]) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = Pipe()
    do { try p.run() } catch { return "" }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(data: data, encoding: .utf8) ?? ""
}

struct MemStats: Equatable { var memPct: Int; var swapUsedGB: Double; var swapTotalGB: Double }

func readMem() -> MemStats {
    var size = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
    var info = vm_statistics64_data_t()
    _ = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
            host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &size)
        }
    }
    let used = Double(info.active_count + info.wire_count + info.compressor_page_count) * Double(getpagesize())
    let total = Double(ProcessInfo.processInfo.physicalMemory)

    var xsw = xsw_usage()
    var len = MemoryLayout<xsw_usage>.size
    sysctlbyname("vm.swapusage", &xsw, &len, nil, 0)

    return MemStats(memPct: Int(used / total * 100),
                    swapUsedGB: Double(xsw.xsu_used) / 1_073_741_824,
                    swapTotalGB: Double(xsw.xsu_total) / 1_073_741_824)
}

var lastTicks: [UInt32]? = nil

/// Total CPU use (0-100) since the previous call, from kernel tick counters.
func sampleCPU() -> Int {
    var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
    var info = host_cpu_load_info_data_t()
    let r = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
        }
    }
    guard r == KERN_SUCCESS else { return 0 }
    let t = [info.cpu_ticks.0, info.cpu_ticks.1, info.cpu_ticks.2, info.cpu_ticks.3] // user, system, idle, nice
    defer { lastTicks = t }
    guard let p = lastTicks else { return 0 }
    let d = zip(t, p).map { Double($0 &- $1) }
    let total = d.reduce(0, +)
    return total > 0 ? Int((total - d[2]) / total * 100) : 0
}

// MARK: - Process groups

struct AppGroup: Identifiable {
    var name: String
    var pids: [Int32] = []
    var rssMB: Double = 0
    var cpu: Double = 0          // % of one core, like Activity Monitor
    var id: String { name }
}

// Never offered for killing.
let protectedNames: Set<String> = [
    "WindowServer", "kernel_task", "launchd", "Finder", "loginwindow", "Dock",
    "SystemUIServer", "ControlCenter", "SlowKiller", "coreaudiod", "mds", "mds_stores",
    "bluetoothd", "sysmond", "Rex", "claude", "ps", "zsh", "bash", "login", "sh",
    "cfprefsd", "distnoted", "UserEventAgent", "pboard", "usernoted", "NotificationCenter",
]

func groupKey(for comm: String) -> String {
    if comm.contains("/CoreSimulator/") { return "iOS Simulator" }
    for part in comm.split(separator: "/") where part.hasSuffix(".app") {
        return String(part.dropLast(4))
    }
    return (comm as NSString).lastPathComponent
}

func parseCPUTime(_ s: Substring) -> Double {
    var total = 0.0
    for part in s.split(separator: ":") { total = total * 60 + (Double(part) ?? 0) }
    return total
}

// MARK: - Monitor (model)

struct DevService: Identifiable {
    var pid: Int32; var name: String; var ports: [Int]
    var id: Int32 { pid }
    var label: String { name + " " + ports.sorted().map { ":\($0)" }.joined(separator: " ") }
}

// Command-name prefixes (lsof truncates to 9 chars) of dev servers and databases worth offering to stop.
let devPrefixes = ["node", "bun", "deno", "python", "ruby", "php", "java", "uvicorn", "gunicorn", "puma",
                   "postgres", "mysqld", "mariadbd", "mongod", "redis-ser", "valkey-se", "memcache",
                   "clickhou", "cockroac", "elastics", "beam.smp", "vite", "next-ser", "webpack"]

final class Monitor: ObservableObject {
    @Published var cpu = 0
    @Published var mem = MemStats(memPct: 0, swapUsedGB: 0, swapTotalGB: 0)
    @Published var groups: [AppGroup] = []
    @Published var booted = 0
    @Published var indexing = false
    @Published var devServices: [DevService] = []
    @Published var toast: String?

    private let work = DispatchQueue(label: "slowkiller.work")
    private var prevCPUTime: [Int32: Double] = [:]
    private var prevStamp = Date()
    private var smoothCPU: [String: Double] = [:]

    func refreshFast() {
        let c = sampleCPU(), m = readMem()
        if c != cpu { cpu = c }
        if m != mem { mem = m }
    }

    func refreshProcs() {
        work.async { [self] in
            let now = Date()
            let dt = max(now.timeIntervalSince(prevStamp), 0.5)
            let out = sh("/bin/ps", ["-U", String(getuid()), "-o", "pid=,rss=,time=,comm="])
            var map: [String: AppGroup] = [:]
            var times: [Int32: Double] = [:]
            for line in out.split(separator: "\n") {
                let f = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
                guard f.count == 4, let pid = Int32(f[0]), let rss = Double(f[1]) else { continue }
                let t = parseCPUTime(f[2])
                times[pid] = t
                let key = groupKey(for: String(f[3]))
                var g = map[key] ?? AppGroup(name: key)
                g.pids.append(pid)
                g.rssMB += rss / 1024
                if let p = prevCPUTime[pid] { g.cpu += max(0, t - p) / dt * 100 }
                map[key] = g
            }
            prevCPUTime = times
            prevStamp = now
            var list = map.values.filter { !protectedNames.contains($0.name) }
            for i in list.indices {
                let old = smoothCPU[list[i].name] ?? list[i].cpu
                let v = old * 0.6 + list[i].cpu * 0.4
                smoothCPU[list[i].name] = v
                list[i].cpu = v
            }
            DispatchQueue.main.async { self.groups = Array(list) }
        }
    }

    func refreshExtras() {
        work.async { [self] in
            let b = sh("/usr/bin/xcrun", ["simctl", "list", "devices", "booted"])
                .split(separator: "\n").filter { $0.contains("(Booted)") }.count
            let idx = !sh("/usr/bin/pgrep", ["-x", "mediaanalysisd"]).isEmpty
                || !sh("/usr/bin/pgrep", ["-x", "photoanalysisd"]).isEmpty
            let dev = listDevServices()
            DispatchQueue.main.async { self.booted = b; self.indexing = idx; self.devServices = dev }
        }
    }

    func stopDevServices() {
        let list = devServices
        for s in list { kill(s.pid, SIGTERM) }
        say("Stopped \(list.count) dev service\(list.count == 1 ? "" : "s")")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.refreshExtras(); self?.refreshProcs()
        }
    }

    func say(_ text: String) {
        toast = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            if self?.toast == text { self?.toast = nil }
        }
    }

    func quit(_ g: AppGroup, force: Bool) {
        for pid in g.pids { kill(pid, force ? SIGKILL : SIGTERM) }
        say("Quit \(g.name)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.refreshProcs() }
    }

    func stopSimulators() {
        work.async { [self] in
            sh("/usr/bin/xcrun", ["simctl", "shutdown", "all"])
            DispatchQueue.main.async { self.say("Simulators shut down"); self.refreshExtras(); self.refreshProcs() }
        }
    }

    func stopIndexers() {
        work.async { [self] in
            sh("/usr/bin/killall", ["mediaanalysisd", "photoanalysisd"])
            DispatchQueue.main.async { self.say("Indexers stopped"); self.refreshExtras() }
        }
    }
}

func listDevServices() -> [DevService] {
    let out = sh("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN", "-a", "-u", String(getuid()), "-F", "pcn"])
    var result: [Int32: DevService] = [:]
    var pid: Int32 = 0, name = ""
    for line in out.split(separator: "\n") {
        guard let tag = line.first else { continue }
        let v = line.dropFirst()
        switch tag {
        case "p": pid = Int32(v) ?? 0
        case "c": name = String(v)
        case "n":
            let l = name.lowercased()
            guard pid > 0, devPrefixes.contains(where: { l.hasPrefix($0) }),
                  let port = v.split(separator: ":").last.flatMap({ Int($0) }) else { continue }
            var s = result[pid] ?? DevService(pid: pid, name: name, ports: [])
            if !s.ports.contains(port) { s.ports.append(port) }
            result[pid] = s
        default: break
        }
    }
    return result.values.sorted { $0.name < $1.name }
}

// MARK: - Views

func level(_ fraction: Double, warn: Double, bad: Double) -> Color {
    fraction >= bad ? .red : fraction >= warn ? .orange : .green
}

func fmtMem(_ mb: Double) -> String {
    mb >= 1024 ? String(format: "%.1f GB", mb / 1024) : String(format: "%.0f MB", mb)
}

struct Bar: View {
    var fraction: Double
    var color: Color
    var height: CGFloat = 5
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                Capsule().fill(color)
                    .frame(width: max(height, geo.size.width * CGFloat(min(max(fraction, 0), 1))))
            }
        }
        .frame(height: height)
    }
}

struct Tile: View {
    var title: String
    var percent: String
    var detail: String
    var fraction: Double
    var color: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 2)
                Text(percent)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Bar(fraction: fraction, color: color, height: 4)
            Text(detail).font(.system(size: 9)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
        }
        .padding(.horizontal, 7).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
    }
}

struct FixButton: View {
    var title: String
    var icon: String
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 18)
                Text(title)
                Spacer()
            }
            .font(.callout)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(hover ? 0.22 : 0.12)))
            .foregroundStyle(Color.accentColor)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

enum SortMode: String, CaseIterable { case memory = "Memory", cpu = "CPU" }

struct Tabs: View {
    @Binding var selection: SortMode
    var body: some View {
        HStack(spacing: 2) {
            ForEach(SortMode.allCases, id: \.self) { mode in
                Text(mode.rawValue)
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 52, height: 20)
                    .background(RoundedRectangle(cornerRadius: 5)
                        .fill(selection == mode ? Color.primary.opacity(0.15) : Color.clear))
                    .foregroundStyle(selection == mode ? Color.primary : Color.secondary)
                    .contentShape(Rectangle())
                    .onTapGesture { selection = mode }
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
    }
}

struct AppRow: View {
    var group: AppGroup
    var maxValue: Double
    var sort: SortMode
    var onQuit: (Bool) -> Void
    @State private var hover = false

    var body: some View {
        let value = sort == .memory ? group.rssMB : group.cpu
        let frac = maxValue > 0 ? value / maxValue : 0
        HStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(group.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Spacer(minLength: 4)
                Bar(fraction: frac, color: sort == .memory ? .blue : .orange, height: 4).frame(width: 46)
                Text(sort == .memory ? fmtMem(group.rssMB) : "\(Int(group.cpu))%")
                    .font(.system(size: 12, weight: .semibold)).monospacedDigit()
                    .frame(width: 58, alignment: .trailing)
            }

            // Slides in on hover: the content above gives up this width.
            Button { onQuit(NSEvent.modifierFlags.contains(.option)) } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(Color.red.opacity(0.85))
                    .frame(width: 26, alignment: .trailing)
            }
            .buttonStyle(.plain)
            .frame(width: hover ? 26 : 0, alignment: .trailing)
            .clipped()
            .opacity(hover ? 1 : 0)
            .allowsHitTesting(hover)
            .help("Quit \(group.name)  (⌥-click to force quit)")
        }
        .padding(.horizontal, 6)
        .background(
            // Highlight bleeds past the row's frame so it looks roomy without adding layout height.
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(hover ? 0.09 : 0))
                .padding(.vertical, -4)
        )
        .zIndex(hover ? 1 : 0)
        .animation(.easeOut(duration: 0.15), value: hover)
        .onHover { hover = $0 }
    }
}

struct PanelView: View {
    @ObservedObject var monitor: Monitor
    @State private var sort: SortMode = .memory

    static let rowCount = 6
    static let rowHeight: CGFloat = 26
    static let rowGap: CGFloat = 0
    let cores = ProcessInfo.processInfo.activeProcessorCount
    let ramGB = Int((Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824).rounded())

    var swapFrac: Double { monitor.mem.swapTotalGB > 0 ? monitor.mem.swapUsedGB / monitor.mem.swapTotalGB : 0 }

    var shown: [AppGroup] {
        let sorted = monitor.groups.sorted {
            let (a, b) = sort == .memory ? ($0.rssMB, $1.rssMB) : ($0.cpu, $1.cpu)
            return a != b ? a > b : $0.name < $1.name
        }
        return Array(sorted.prefix(Self.rowCount))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Tile(title: "CPU", percent: "\(monitor.cpu)%", detail: "\(cores) cores",
                     fraction: Double(monitor.cpu) / 100,
                     color: level(Double(monitor.cpu) / 100, warn: 0.5, bad: 0.8))
                Tile(title: "MEMORY", percent: "\(monitor.mem.memPct)%", detail: "\(ramGB) GB RAM",
                     fraction: Double(monitor.mem.memPct) / 100,
                     color: level(Double(monitor.mem.memPct) / 100, warn: 0.75, bad: 0.9))
                Tile(title: "SWAP", percent: "\(Int(swapFrac * 100))%",
                     detail: String(format: "%.1f of %.1f GB", monitor.mem.swapUsedGB, monitor.mem.swapTotalGB),
                     fraction: swapFrac, color: level(swapFrac, warn: 0.4, bad: 0.75))
            }

            // Collapses entirely when there is nothing to fix; only re-checked on open or after an action.
            VStack(spacing: 4) {
                if monitor.booted > 0 {
                    FixButton(title: "Shut down Simulators (\(monitor.booted))", icon: "iphone.slash") {
                        monitor.stopSimulators()
                    }
                }
                if !monitor.devServices.isEmpty {
                    FixButton(title: "Stop dev servers & databases (\(monitor.devServices.count))", icon: "server.rack") {
                        monitor.stopDevServices()
                    }
                    .help(monitor.devServices.map(\.label).joined(separator: "\n"))
                }
                if monitor.indexing {
                    FixButton(title: "Stop media indexers", icon: "photo.on.rectangle.angled") {
                        monitor.stopIndexers()
                    }
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("APPS").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Tabs(selection: $sort)
                }
                .padding(.horizontal, 6)
                let list = shown
                let maxV = list.map { sort == .memory ? $0.rssMB : $0.cpu }.max() ?? 1
                VStack(spacing: Self.rowGap) {
                    ForEach(list) { g in
                        AppRow(group: g, maxValue: maxV, sort: sort) { force in
                            monitor.quit(g, force: force)
                        }
                        .frame(height: Self.rowHeight)
                    }
                    Spacer(minLength: 0)
                }
                .frame(height: Self.rowHeight * CGFloat(Self.rowCount) + Self.rowGap * CGFloat(Self.rowCount - 1), alignment: .top)
            }

            HStack {
                if let t = monitor.toast {
                    Label(t, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Button("Activity Monitor") {
                        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
                    }
                    .buttonStyle(.link)
                }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.link).foregroundStyle(.secondary)
            }
            .font(.callout)
            .padding(.horizontal, 8)
            .frame(height: 18)
        }
        .padding(10)
        .frame(width: 320)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let popover = NSPopover()
    let monitor = Monitor()
    var timer: Timer?
    var tickCount = 0

    func applicationDidFinishLaunching(_ n: Notification) {
        let host = NSHostingController(rootView: PanelView(monitor: monitor))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        popover.behavior = .transient
        popover.animates = true

        item.button?.target = self
        item.button?.action = #selector(toggle)

        monitor.refreshFast()
        monitor.refreshProcs()
        updateTitle()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
        if CommandLine.arguments.contains("--show") {   // dev aid: open the panel at launch
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.toggle() }
        }
    }

    func tick() {
        tickCount += 1
        monitor.refreshFast()
        updateTitle()
        if popover.isShown || tickCount % 2 == 0 { monitor.refreshProcs() }
    }

    func updateTitle() {
        let m = monitor.mem
        let hot = monitor.cpu > 80 || m.memPct > 90
            || (m.swapTotalGB > 0 && m.swapUsedGB / m.swapTotalGB > 0.75)
        let text = String(format: "%d%% · %d%% · %.1fG", monitor.cpu, m.memPct, m.swapUsedGB)
        item.button?.attributedTitle = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: hot ? NSColor.systemRed : NSColor.labelColor,
        ])
    }

    @objc func toggle() {
        guard let button = item.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            monitor.refreshProcs()
            monitor.refreshExtras()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
