import Cocoa

// MARK: - Helpers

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

struct Stats {
    var memPct: Int
    var swapUsedGB: Double
    var swapTotalGB: Double
    var load: Double
}

func readStats() -> Stats {
    var size = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
    var info = vm_statistics64_data_t()
    _ = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
            host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &size)
        }
    }
    let page = Double(getpagesize())
    let used = Double(info.active_count + info.wire_count + info.compressor_page_count) * page
    let total = Double(ProcessInfo.processInfo.physicalMemory)

    var xsw = xsw_usage()
    var len = MemoryLayout<xsw_usage>.size
    sysctlbyname("vm.swapusage", &xsw, &len, nil, 0)

    var loads = [Double](repeating: 0, count: 3)
    getloadavg(&loads, 3)

    return Stats(memPct: Int(used / total * 100),
                 swapUsedGB: Double(xsw.xsu_used) / 1_073_741_824,
                 swapTotalGB: Double(xsw.xsu_total) / 1_073_741_824,
                 load: loads[0])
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

struct Group {
    var name: String
    var pids: [Int32] = []
    var rssMB: Double = 0
    var cpu: Double = 0
}

// Never offered for killing.
let protected: Set<String> = [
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

func readGroups() -> [Group] {
    let out = sh("/bin/ps", ["-U", String(getuid()), "-o", "pid=,rss=,pcpu=,comm="])
    var map: [String: Group] = [:]
    for line in out.split(separator: "\n") {
        let f = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
        guard f.count == 4, let pid = Int32(f[0]), let rss = Double(f[1]), let cpu = Double(f[2]) else { continue }
        let key = groupKey(for: String(f[3]))
        var g = map[key] ?? Group(name: key)
        g.pids.append(pid)
        g.rssMB += rss / 1024
        g.cpu += cpu
        map[key] = g
    }
    return map.values.filter { !protected.contains($0.name) }
}

func fmtMem(_ mb: Double) -> String {
    mb >= 1024 ? String(format: "%.1f GB", mb / 1024) : String(format: "%.0f MB", mb)
}

final class ActionItem: NSMenuItem {
    var handler: (() -> Void)?
    init(_ title: String, _ h: @escaping () -> Void) {
        handler = h
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc func run() { handler?() }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    var timer: Timer?
    var cpuNow = 0

    func applicationDidFinishLaunching(_ n: Notification) {
        menu.delegate = self
        item.menu = menu
        refreshTitle()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.refreshTitle() }
    }

    func refreshTitle() {
        let s = readStats()
        cpuNow = sampleCPU()
        let hot = s.swapTotalGB > 0 && s.swapUsedGB / s.swapTotalGB > 0.75 || s.memPct > 90 || cpuNow > 80
        let text = String(format: "%d%% · %d%% · %.1fG", cpuNow, s.memPct, s.swapUsedGB)
        item.button?.attributedTitle = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: hot ? NSColor.systemRed : NSColor.labelColor,
        ])
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let s = readStats()

        let header = NSMenuItem(title: String(format: "CPU %d%%  ·  Memory %d%%  ·  Swap %.1f/%.1f GB",
                                              cpuNow, s.memPct, s.swapUsedGB, s.swapTotalGB),
                                action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        menu.addItem(sectionTitle("Quick fixes"))
        let booted = sh("/usr/bin/xcrun", ["simctl", "list", "devices", "booted"])
            .split(separator: "\n").filter { $0.contains("(Booted)") }.count
        var fixes = 0
        if booted > 0 {
            menu.addItem(ActionItem("Shut down iOS Simulators (\(booted) running)") { [weak self] in
                sh("/usr/bin/xcrun", ["simctl", "shutdown", "all"])
                self?.flash("✓ Simulators off")
            })
            fixes += 1
        }

        let indexing = !sh("/usr/bin/pgrep", ["-x", "mediaanalysisd"]).isEmpty
            || !sh("/usr/bin/pgrep", ["-x", "photoanalysisd"]).isEmpty
        if indexing {
            menu.addItem(ActionItem("Stop Photos/media indexers (running)") { [weak self] in
                sh("/usr/bin/killall", ["mediaanalysisd", "photoanalysisd"])
                self?.flash("✓ Indexers stopped")
            })
            fixes += 1
        }
        if fixes == 0 {
            let none = NSMenuItem(title: "Nothing to fix right now", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        menu.addItem(.separator())

        let groups = readGroups()
        menu.addItem(sectionTitle("Top memory — click to quit  (⌥ click = force kill)"))
        for g in groups.sorted(by: { $0.rssMB > $1.rssMB }).prefix(10) {
            menu.addItem(kill(g, label: "\(g.name)  —  \(fmtMem(g.rssMB)) · \(g.pids.count) proc · \(Int(g.cpu))% CPU"))
        }
        menu.addItem(.separator())

        let hogs = groups.filter { $0.cpu >= 25 }.sorted { $0.cpu > $1.cpu }.prefix(5)
        if !hogs.isEmpty {
            menu.addItem(sectionTitle("Top CPU — heating things up"))
            for g in hogs {
                menu.addItem(kill(g, label: "\(g.name)  —  \(Int(g.cpu))% CPU · \(fmtMem(g.rssMB))"))
            }
            menu.addItem(.separator())
        }

        menu.addItem(ActionItem("Open Activity Monitor") {
            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
        })
        menu.addItem(NSMenuItem(title: "Quit SlowKiller", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    func flash(_ text: String) {
        item.button?.attributedTitle = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.systemGreen,
        ])
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.refreshTitle() }
    }

    func sectionTitle(_ t: String) -> NSMenuItem {
        let i = NSMenuItem(title: t, action: nil, keyEquivalent: "")
        i.isEnabled = false
        i.attributedTitle = NSAttributedString(string: t, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        return i
    }

    func kill(_ g: Group, label: String) -> NSMenuItem {
        ActionItem(label) { [weak self] in
            let force = NSEvent.modifierFlags.contains(.option)
            for pid in g.pids { Darwin.kill(pid, force ? SIGKILL : SIGTERM) }
            self?.flash("✓ Quit \(g.name)")
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
