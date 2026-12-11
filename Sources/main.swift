import Cocoa
import Darwin

// MARK: - Config

enum Config {
    static let bundleID = "com.syshealthbar.app"
    static let launchAgentLabel = "com.syshealthbar.app"
    static let appExecutablePath = "/Applications/SysHealthBar.app/Contents/MacOS/SysHealthBar"

    static let pollInterval: TimeInterval = 5.0
    static let pollTolerance: TimeInterval = 1.5

    static let swapWarningBytes: UInt64 = 4 * 1024 * 1024 * 1024   // 4 GB
    static let swapCriticalBytes: UInt64 = 8 * 1024 * 1024 * 1024  // 8 GB

    static let cpuWarningPercent: Double = 85.0
    static let cpuWarningStreak = 3    // 15s
    static let cpuCriticalPercent: Double = 95.0
    static let cpuCriticalStreak = 6   // 30s

    static let notableProcessCPUPercent: Double = 50.0
    static let notableProcessMemoryBytes: UInt64 = 1024 * 1024 * 1024 // 1 GB
    static let maxNotableProcesses = 3
}

// MARK: - Models

enum HealthLevel: Int, Comparable {
    case normal = 0
    case warning = 1
    case critical = 2

    static func < (lhs: HealthLevel, rhs: HealthLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var title: String {
        switch self {
        case .normal: return "正常"
        case .warning: return "注意"
        case .critical: return "严重"
        }
    }
}

enum MemoryPressureLevel: Int {
    case normal = 1
    case warning = 2
    case critical = 4

    var label: String {
        switch self {
        case .normal: return "正常"
        case .warning: return "偏高"
        case .critical: return "严重"
        }
    }
}

struct NotableProcess {
    let name: String
    let cpuPercent: Double
    let rssBytes: UInt64
}

struct HealthSnapshot {
    let level: HealthLevel
    let reasons: [String]
    let memoryPressure: MemoryPressureLevel
    let usedMemoryBytes: UInt64
    let totalMemoryBytes: UInt64
    let swapUsedBytes: UInt64
    let thermalState: ProcessInfo.ThermalState
    let cpuPercent: Double
}

// MARK: - SystemSampler

final class SystemSampler {
    private var prevCPUTicks: (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)?

    func readMemoryUsedBytes() -> UInt64 {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }

        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }

        let internalPages = UInt64(stats.internal_page_count)
        let purgeable = min(internalPages, UInt64(stats.purgeable_count))
        let usedPages = (internalPages - purgeable)
            + UInt64(stats.wire_count)
            + UInt64(stats.compressor_page_count)
        return usedPages * UInt64(vm_kernel_page_size)
    }

    func readMemoryPressureLevel() -> MemoryPressureLevel {
        var level: Int32 = 1
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 {
            return MemoryPressureLevel(rawValue: Int(level)) ?? .normal
        }
        return .normal
    }

    func readSwapUsedBytes() -> UInt64 {
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 {
            return swap.xsu_used
        }
        return 0
    }

    func readCPUPercent() -> Double {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }

        var load = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &load) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }

        let user = load.cpu_ticks.0
        let system = load.cpu_ticks.1
        let idle = load.cpu_ticks.2
        let nice = load.cpu_ticks.3

        defer { prevCPUTicks = (user, system, idle, nice) }
        guard let prev = prevCPUTicks else { return 0 }

        let dUser = UInt64(user &- prev.user)
        let dSys = UInt64(system &- prev.system)
        let dIdle = UInt64(idle &- prev.idle)
        let dNice = UInt64(nice &- prev.nice)
        let total = dUser + dSys + dIdle + dNice
        guard total > 0 else { return 0 }

        let active = dUser + dSys + dNice
        return (Double(active) / Double(total)) * 100.0
    }

    func readNotableProcesses() -> [NotableProcess] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-Ao", "pcpu=,rss=,comm="]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return []
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let output = String(data: data, encoding: .utf8) else {
            return []
        }

        var results: [NotableProcess] = []
        for rawLine in output.split(separator: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }

            let parts = trimmed.split(maxSplits: 2, omittingEmptySubsequences: true) { $0 == " " || $0 == "\t" }
            guard parts.count == 3,
                  let cpu = Double(parts[0]),
                  let rssKiB = UInt64(parts[1]) else {
                continue
            }

            let rssBytes = rssKiB * 1024
            guard cpu >= Config.notableProcessCPUPercent || rssBytes >= Config.notableProcessMemoryBytes else {
                continue
            }

            let rawPath = String(parts[2]).trimmingCharacters(in: .whitespaces)
            let name = rawPath.contains("/") ? URL(fileURLWithPath: rawPath).lastPathComponent : rawPath
            results.append(NotableProcess(name: name, cpuPercent: cpu, rssBytes: rssBytes))
        }

        results.sort {
            let scoreA = ($0.cpuPercent / 50.0) + (Double($0.rssBytes) / Double(1 << 30))
            let scoreB = ($1.cpuPercent / 50.0) + (Double($1.rssBytes) / Double(1 << 30))
            return scoreA > scoreB
        }

        return Array(results.prefix(Config.maxNotableProcesses))
    }
}

// MARK: - StatusIconFactory (Scheme A)

enum StatusIconFactory {
    private static let size = NSSize(width: 18, height: 18)

    static let normal: NSImage = makeIcon(.normal)
    static let warning: NSImage = makeIcon(.warning)
    static let critical: NSImage = makeIcon(.critical)

    static func image(for level: HealthLevel) -> NSImage {
        switch level {
        case .normal: return normal
        case .warning: return warning
        case .critical: return critical
        }
    }

    private static func makeIcon(_ level: HealthLevel) -> NSImage {
        let image = NSImage(size: size, flipped: true) { _ in
            NSColor.black.set()

            switch level {
            case .normal:
                let ring = NSBezierPath(ovalIn: NSRect(x: 9 - 6.2, y: 9 - 6.2, width: 12.4, height: 12.4))
                ring.lineWidth = 1.4
                ring.stroke()

                let pulse = NSBezierPath()
                pulse.move(to: NSPoint(x: 4.6, y: 9.2))
                pulse.line(to: NSPoint(x: 6.8, y: 9.2))
                pulse.line(to: NSPoint(x: 8.0, y: 6.5))
                pulse.line(to: NSPoint(x: 9.8, y: 11.7))
                pulse.line(to: NSPoint(x: 11.1, y: 9.2))
                pulse.line(to: NSPoint(x: 13.4, y: 9.2))
                pulse.lineWidth = 1.35
                pulse.lineCapStyle = .round
                pulse.lineJoinStyle = .round
                pulse.stroke()

            case .warning:
                let ring = NSBezierPath(ovalIn: NSRect(x: 9 - 6.2, y: 9 - 6.2, width: 12.4, height: 12.4))
                ring.lineWidth = 1.45
                ring.stroke()

                let bar = NSBezierPath(roundedRect: NSRect(x: 8.25, y: 5.1, width: 1.5, height: 4.7), xRadius: 0.75, yRadius: 0.75)
                bar.fill()

                let dot = NSBezierPath(ovalIn: NSRect(x: 9 - 0.9, y: 12.1 - 0.9, width: 1.8, height: 1.8))
                dot.fill()

            case .critical:
                let tri = NSBezierPath()
                tri.move(to: NSPoint(x: 9.0, y: 2.3))
                tri.curve(to: NSPoint(x: 10.45, y: 3.25), controlPoint1: NSPoint(x: 9.65, y: 2.3), controlPoint2: NSPoint(x: 10.1, y: 2.65))
                tri.line(to: NSPoint(x: 15.85, y: 12.75))
                tri.curve(to: NSPoint(x: 14.5, y: 15.0), controlPoint1: NSPoint(x: 16.45, y: 13.8), controlPoint2: NSPoint(x: 15.7, y: 15.0))
                tri.line(to: NSPoint(x: 3.5, y: 15.0))
                tri.curve(to: NSPoint(x: 2.15, y: 12.75), controlPoint1: NSPoint(x: 2.3, y: 15.0), controlPoint2: NSPoint(x: 1.55, y: 13.8))
                tri.line(to: NSPoint(x: 7.55, y: 3.25))
                tri.curve(to: NSPoint(x: 9.0, y: 2.3), controlPoint1: NSPoint(x: 7.9, y: 2.65), controlPoint2: NSPoint(x: 8.35, y: 2.3))
                tri.close()
                tri.fill()

                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current?.compositingOperation = .clear
                let bar = NSBezierPath(roundedRect: NSRect(x: 8.25, y: 6.1, width: 1.5, height: 4.4), xRadius: 0.75, yRadius: 0.75)
                bar.fill()

                let dot = NSBezierPath(ovalIn: NSRect(x: 9 - 0.9, y: 12.5 - 0.9, width: 1.8, height: 1.8))
                dot.fill()
                NSGraphicsContext.restoreGraphicsState()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}

// MARK: - LaunchAgentManager

enum LaunchAgentManager {
    private static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(Config.launchAgentLabel).plist")
    }

    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    static func setEnabled(_ enabled: Bool) {
        let fm = FileManager.default
        if enabled {
            let dir = plistURL.deletingLastPathComponent()
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "Label": Config.launchAgentLabel,
                "ProgramArguments": [Config.appExecutablePath],
                "RunAtLoad": true,
                "KeepAlive": false,
                "LimitLoadToSessionType": "Aqua",
                "ProcessType": "Interactive"
            ]
            if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? data.write(to: plistURL, options: .atomic)
            }
        } else if fm.fileExists(atPath: plistURL.path) {
            try? fm.trashItem(at: plistURL, resultingItemURL: nil)
        }
    }
}

// MARK: - AppDelegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let sampler = SystemSampler()
    private var statusItem: NSStatusItem!
    private var pollTimer: Timer?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var thermalObserver: NSObjectProtocol?

    private var cpuWarnStreak = 0
    private var cpuCritStreak = 0
    private var lastCPUPercent = 0.0
    private var lastSnapshot: HealthSnapshot?
    private var renderedLevel: HealthLevel?
    private var renderedToolTip: String?
    private var demoLevel: HealthLevel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--self-test") {
            runSelfTestAndExit()
            return
        }

        demoLevel = parseDemoLevel()

        if demoLevel == nil {
            let pid = ProcessInfo.processInfo.processIdentifier
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: Config.bundleID)
                .filter { $0.processIdentifier != pid }
            if !others.isEmpty {
                NSApp.terminate(nil)
                return
            }
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        setupEventSources()
        refreshHealth(sampleCPU: true, updateCPUStreak: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.refreshHealth(sampleCPU: true, updateCPUStreak: false)
        }
    }

    private func runSelfTestAndExit() {
        _ = sampler.readCPUPercent()
        usleep(300_000)
        let cpu = sampler.readCPUPercent()
        let usedMem = sampler.readMemoryUsedBytes()
        let totalMem = ProcessInfo.processInfo.physicalMemory
        let pressure = sampler.readMemoryPressureLevel()
        let swapUsed = sampler.readSwapUsedBytes()
        let thermal = ProcessInfo.processInfo.thermalState
        let notable = sampler.readNotableProcesses()

        let icons = [StatusIconFactory.normal, StatusIconFactory.warning, StatusIconFactory.critical]
        let iconsOK = icons.allSatisfy { $0.isTemplate && $0.size == NSSize(width: 18, height: 18) }

        print("""
        SysHealthBar Self-Test:
        - icons_ok: \(iconsOK) (3x 18x18 template)
        - memory: \(formatGB(usedMem)) / \(formatGB(totalMem)) GB (pressure=\(pressure.label))
        - swap: \(formatGB(swapUsed)) GB
        - thermal: \(thermalLabel(thermal))
        - cpu: \(String(format: "%.1f", cpu))%
        - notable_processes: \(notable.count)
        - launch_agent_enabled: \(LaunchAgentManager.isEnabled)
        """)
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        pollTimer?.invalidate()
        memoryPressureSource?.cancel()
        if let thermalObserver {
            NotificationCenter.default.removeObserver(thermalObserver)
        }
    }

    private func parseDemoLevel() -> HealthLevel? {
        let args = CommandLine.arguments
        guard let idx = args.firstIndex(of: "--demo-state"), idx + 1 < args.count else {
            return nil
        }
        switch args[idx + 1].lowercased() {
        case "normal": return .normal
        case "warning": return .warning
        case "critical": return .critical
        default: return nil
        }
    }

    private func setupEventSources() {
        let pressureSource = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical],
            queue: .main
        )
        pressureSource.setEventHandler { [weak self] in
            self?.refreshHealth(sampleCPU: false, updateCPUStreak: false)
        }
        pressureSource.resume()
        memoryPressureSource = pressureSource

        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshHealth(sampleCPU: false, updateCPUStreak: false)
            }
        }

        let timer = Timer(timeInterval: Config.pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshHealth(sampleCPU: true, updateCPUStreak: true)
            }
        }
        timer.tolerance = Config.pollTolerance
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func refreshHealth(sampleCPU: Bool, updateCPUStreak: Bool) {
        let pressure = sampler.readMemoryPressureLevel()
        let usedMem = sampler.readMemoryUsedBytes()
        let totalMem = ProcessInfo.processInfo.physicalMemory
        let swapUsed = sampler.readSwapUsedBytes()
        let thermal = ProcessInfo.processInfo.thermalState
        if sampleCPU {
            lastCPUPercent = sampler.readCPUPercent()
        }
        let cpu = lastCPUPercent

        if updateCPUStreak {
            if cpu >= Config.cpuCriticalPercent {
                cpuCritStreak += 1
                cpuWarnStreak += 1
            } else if cpu >= Config.cpuWarningPercent {
                cpuCritStreak = 0
                cpuWarnStreak += 1
            } else {
                cpuCritStreak = 0
                cpuWarnStreak = 0
            }
        }

        var level: HealthLevel = .normal
        var reasons: [String] = []

        switch pressure {
        case .critical:
            level = max(level, .critical)
            reasons.append("内存压力严重")
        case .warning:
            level = max(level, .warning)
            reasons.append("内存压力高")
        case .normal:
            break
        }

        if swapUsed >= Config.swapCriticalBytes {
            level = max(level, .critical)
            reasons.append("Swap 过高")
        } else if swapUsed >= Config.swapWarningBytes {
            level = max(level, .warning)
            reasons.append("Swap 偏高")
        }

        switch thermal {
        case .critical, .serious:
            level = max(level, .critical)
            reasons.append("设备过热")
        case .fair:
            level = max(level, .warning)
            reasons.append("设备温度偏高")
        case .nominal:
            break
        @unknown default:
            break
        }

        if cpuCritStreak >= Config.cpuCriticalStreak {
            level = max(level, .critical)
            reasons.append("CPU 持续满载")
        } else if cpuWarnStreak >= Config.cpuWarningStreak {
            level = max(level, .warning)
            reasons.append("CPU 持续高负载")
        }

        if let demoLevel {
            level = demoLevel
            if demoLevel == .warning && reasons.isEmpty {
                reasons = ["演示模式"]
            } else if demoLevel == .critical && reasons.isEmpty {
                reasons = ["演示模式"]
            } else if demoLevel == .normal {
                reasons = []
            }
        }

        let snapshot = HealthSnapshot(
            level: level,
            reasons: reasons,
            memoryPressure: pressure,
            usedMemoryBytes: usedMem,
            totalMemoryBytes: totalMem,
            swapUsedBytes: swapUsed,
            thermalState: thermal,
            cpuPercent: cpu
        )
        lastSnapshot = snapshot

        if let button = statusItem.button {
            if renderedLevel != snapshot.level {
                button.image = StatusIconFactory.image(for: snapshot.level)
                button.imagePosition = .imageOnly
                renderedLevel = snapshot.level
            }
            let newToolTip = snapshot.reasons.isEmpty
                ? "系统状态：\(snapshot.level.title)"
                : "系统状态：\(snapshot.level.title)（\(snapshot.reasons.joined(separator: "、"))）"
            if renderedToolTip != newToolTip {
                button.toolTip = newToolTip
                renderedToolTip = newToolTip
            }
        }
    }

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        refreshHealth(sampleCPU: false, updateCPUStreak: false)
        menu.removeAllItems()

        guard let snap = lastSnapshot else { return }
        let notable = sampler.readNotableProcesses()

        let headerText = snap.reasons.isEmpty
            ? "状态：\(snap.level.title)"
            : "状态：\(snap.level.title)（\(snap.reasons.joined(separator: "、"))）"
        menu.addItem(makeInfoItem(headerText, bold: true))
        menu.addItem(.separator())

        let usedGB = formatGB(snap.usedMemoryBytes)
        let totalGB = formatGB(snap.totalMemoryBytes)
        let swapGB = formatGB(snap.swapUsedBytes)
        let memFlag = snap.memoryPressure == .normal ? "" : "  [!]"
        let swapFlag = snap.swapUsedBytes >= Config.swapWarningBytes ? "  [!]" : ""
        let thermalFlag = snap.thermalState == .nominal ? "" : "  [!]"
        let cpuFlag = cpuWarnStreak >= Config.cpuWarningStreak ? "  [!]" : ""

        menu.addItem(makeMetricItem(label: "内存压力", value: "\(snap.memoryPressure.label)（\(usedGB) / \(totalGB) GB）\(memFlag)"))
        menu.addItem(makeMetricItem(label: "Swap", value: "\(swapGB) GB\(swapFlag)"))
        menu.addItem(makeMetricItem(label: "热状态", value: "\(thermalLabel(snap.thermalState))\(thermalFlag)"))
        menu.addItem(makeMetricItem(label: "CPU", value: "\(Int(snap.cpuPercent.rounded()))%\(cpuFlag)"))

        if !notable.isEmpty {
            menu.addItem(.separator())
            menu.addItem(makeInfoItem("需留意进程", bold: false, muted: true))
            for proc in notable {
                let shortName = proc.name.count > 22 ? String(proc.name.prefix(21)) + "…" : proc.name
                let memStr = formatGB(proc.rssBytes)
                let cpuStr = Int(proc.cpuPercent.rounded())
                menu.addItem(makeInfoItem("\(shortName)  CPU \(cpuStr)% · \(memStr) GB", bold: false))
            }
        }

        menu.addItem(.separator())

        let activityItem = NSMenuItem(title: "打开活动监视器", action: #selector(openActivityMonitor), keyEquivalent: "")
        activityItem.target = self
        menu.addItem(activityItem)

        let launchItem = NSMenuItem(title: "开机自启", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchItem.target = self
        launchItem.state = LaunchAgentManager.isEnabled ? .on : .off
        menu.addItem(launchItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)
    }

    private func makeInfoItem(_ text: String, bold: Bool, muted: Bool = false) -> NSMenuItem {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        item.isEnabled = false
        let font = bold
            ? NSFont.systemFont(ofSize: 13, weight: .semibold)
            : NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
        let color: NSColor = muted ? .tertiaryLabelColor : .labelColor
        item.attributedTitle = NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: color
        ])
        return item
    }

    private func makeMetricItem(label: String, value: String) -> NSMenuItem {
        let paddedLabel: String
        switch label {
        case "内存压力": paddedLabel = "内存压力  "
        case "Swap":     paddedLabel = "Swap     "
        case "热状态":   paddedLabel = "热状态    "
        case "CPU":      paddedLabel = "CPU      "
        default:         paddedLabel = "\(label)  "
        }

        let item = NSMenuItem(title: "\(label) \(value)", action: nil, keyEquivalent: "")
        item.isEnabled = false

        let full = NSMutableAttributedString(
            string: paddedLabel,
            attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        )
        full.append(NSAttributedString(
            string: value,
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .regular),
                .foregroundColor: NSColor.labelColor
            ]
        ))
        item.attributedTitle = full
        return item
    }

    private func formatGB(_ bytes: UInt64) -> String {
        String(format: "%.1f", Double(bytes) / 1_073_741_824.0)
    }

    private func thermalLabel(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "正常"
        case .fair: return "微热"
        case .serious: return "偏高"
        case .critical: return "过热"
        @unknown default: return "未知"
        }
    }

    @objc private func openActivityMonitor() {
        let url = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc private func toggleLaunchAtLogin() {
        LaunchAgentManager.setEnabled(!LaunchAgentManager.isEnabled)
    }
}

// MARK: - Entrypoint

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
