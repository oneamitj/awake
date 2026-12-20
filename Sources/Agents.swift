import Foundation
import Darwin

// MARK: - Which processes count as coding agents

enum AgentCatalog {
    /// Executable file names of agent CLIs, mapped to a display name.
    static let executables: [String: String] = [
        "claude": "Claude Code",
        "codex": "Codex",
        "gemini": "Gemini CLI",
        "kiro-cli": "Kiro CLI",
        "qchat": "Amazon Q",
        "cursor-agent": "Cursor Agent",
        "opencode": "opencode",
        "amp": "Amp",
        "aider": "Aider",
        "copilot": "Copilot CLI",
        "goose": "Goose",
        "crush": "Crush",
        "droid": "Droid",
        "qwen": "Qwen Code",
    ]

    /// Package paths that identify an agent run as a script by node, bun, deno or python.
    static let packageMarkers: [(String, String)] = [
        ("@anthropic-ai/claude-code", "Claude Code"),
        ("@openai/codex", "Codex"),
        ("@google/gemini-cli", "Gemini CLI"),
        ("@github/copilot", "Copilot CLI"),
        ("opencode-ai", "opencode"),
        ("@sourcegraph/amp", "Amp"),
        ("@qwen-code/qwen-code", "Qwen Code"),
        ("@charmland/crush", "Crush"),
        ("aider-chat", "Aider"),
    ]

    static func isInterpreter(_ name: String) -> Bool {
        ["node", "bun", "deno", "python", "Python"].contains(name) || name.hasPrefix("python3")
    }

    /// Display name if this process is an agent, from its executable path and arguments.
    static func identify(executable: String, args: () -> [String]) -> String? {
        let base = (executable as NSString).lastPathComponent
        if let name = executables[base] { return name }
        guard isInterpreter(base) else { return nil }
        let argv = args()
        // The script is the first argument after the interpreter that isn't a flag.
        if let script = argv.dropFirst().first(where: { !$0.hasPrefix("-") }) {
            if let name = executables[(script as NSString).lastPathComponent] { return name }
        }
        for arg in argv.prefix(4) {
            if let hit = packageMarkers.first(where: { arg.contains($0.0) }) { return hit.1 }
        }
        return nil
    }
}

// MARK: - Process table scan

/// Finds agent processes owned by this user and measures the CPU used by each agent
/// together with everything it started (builds, tests, shells, MCP servers).
final class AgentScanner {
    /// Since the previous scan: CPU seconds of the agent process itself and of everything
    /// below it, and bytes the agent wrote (transcripts, edited files).
    struct Agent { let pid: pid_t; let name: String; let ownCPU: Double; let childCPU: Double; let wrote: UInt64 }

    private var lastCPU: [pid_t: UInt64] = [:]
    private var lastWrites: [pid_t: UInt64] = [:]
    private var firstScan = true
    private let ticksToNanos: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom)
    }()

    func scan() -> [Agent] {
        let uid = getuid(), me = getpid()
        var parent: [pid_t: pid_t] = [:]
        var cpu: [pid_t: UInt64] = [:]
        var agentName: [pid_t: String] = [:]

        for pid in allPIDs() where pid > 0 && pid != me {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == uid else { continue }
            parent[pid] = pid_t(info.pbi_ppid)
            cpu[pid] = cpuNanos(pid)
            if let exe = executablePath(pid),
               let name = AgentCatalog.identify(executable: exe, args: { Self.arguments(pid) }) {
                agentName[pid] = name
            }
        }

        // An agent started by another agent (e.g. a subagent) belongs to the outer one.
        func agentAncestor(_ pid: pid_t) -> pid_t? {
            var p = parent[pid] ?? 0, hops = 0
            while p > 1, hops < 64 {
                if agentName[p] != nil { return p }
                p = parent[p] ?? 0; hops += 1
            }
            return nil
        }
        let roots = agentName.keys.filter { agentAncestor($0) == nil }

        // Sum CPU over each root agent's whole process tree.
        var children: [pid_t: [pid_t]] = [:]
        for (pid, pp) in parent { children[pp, default: []].append(pid) }
        var result: [Agent] = []
        var writes: [pid_t: UInt64] = [:]
        for root in roots {
            let w = writtenBytes(root)
            writes[root] = w
            let wrote = w > (lastWrites[root] ?? w) ? w - (lastWrites[root] ?? w) : 0
            var own: UInt64 = 0, kids: UInt64 = 0, stack = [root], seen = Set<pid_t>()
            while let p = stack.popLast() {
                guard seen.insert(p).inserted else { continue }
                let now = cpu[p] ?? 0
                // A process started since the last scan counts in full.
                let before = lastCPU[p] ?? (firstScan ? now : 0)
                let used = now > before ? now - before : 0
                if p == root { own = used } else { kids += used }
                stack += children[p] ?? []
            }
            result.append(Agent(pid: root, name: agentName[root]!, ownCPU: Double(own) / 1e9, childCPU: Double(kids) / 1e9, wrote: wrote))
        }
        lastCPU = cpu
        lastWrites = writes
        firstScan = false
        return result
    }

    // MARK: libproc helpers

    private func allPIDs() -> [pid_t] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return Array(pids.prefix(Int(max(0, n))))
    }

    private func cpuNanos(_ pid: pid_t) -> UInt64 {
        var t = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &t, size) == size else { return 0 }
        return UInt64(Double(t.pti_total_user + t.pti_total_system) * ticksToNanos)
    }

    /// Bytes this process has written through write calls, since it started.
    private func writtenBytes(_ pid: pid_t) -> UInt64 {
        var ri = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &ri) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return ok == 0 ? ri.ri_logical_writes : 0
    }

    private func executablePath(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(cString: buf)
    }

    /// argv of a process (same user only), read with sysctl KERN_PROCARGS2.
    static func arguments(_ pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return [] }
        let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
        var i = 4
        while i < size, buf[i] != 0 { i += 1 }   // skip the executable path
        while i < size, buf[i] == 0 { i += 1 }   // and its padding
        var args: [String] = []
        while args.count < argc, i < size {
            let start = i
            while i < size, buf[i] != 0 { i += 1 }
            args.append(String(decoding: buf[start..<i], as: UTF8.self))
            i += 1
        }
        return args
    }
}

// MARK: - Watcher

/// While enabled, scans every 10 s. Over the last 20 s, an agent counts as working when
/// its own process used `busyOwnCPU` seconds of CPU or wrote to disk (streaming a reply,
/// saving its transcript, editing files), or the processes it started used `busyChildCPU`
/// (builds, tests). Measured on Claude Code: working uses 0.05–0.15 s of CPU per 10 s,
/// idle 0.01–0.03 and writes nothing. After an agent goes idle the hold lasts `grace`
/// more in case it resumes (a pause between replies), then drops.
@MainActor
final class AgentWatcher: ObservableObject {
    nonisolated static let interval: TimeInterval = 10
    nonisolated static let window = 2                     // scans per busy window (20 s)
    nonisolated static let busyOwnCPU: Double = 0.08      // idle agents stay under about 0.06
    nonisolated static let busyChildCPU: Double = 0.5     // about 2.5% of one core
    nonisolated static let grace: TimeInterval = 90

    @Published var enabled: Bool = UserDefaults.standard.bool(forKey: "watchAgents") {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "watchAgents")
            enabled ? start() : stop()
        }
    }
    @Published private(set) var running: [String] = []   // agents open now
    @Published private(set) var working: [String] = []   // agents busy now
    @Published private(set) var lastWork: Date?

    private let scanner = AgentScanner()
    private var history: [pid_t: [(own: Double, kids: Double, wrote: UInt64)]] = [:]
    private var timer: Timer?
    private let controller: AwakeController

    init(controller: AwakeController) {
        self.controller = controller
        if enabled { start() }
    }

    /// Seconds left of the post-work wait, while holding after the agent went idle.
    var graceLeft: TimeInterval? {
        guard let last = lastWork else { return nil }
        let left = Self.grace - Date().timeIntervalSince(last)
        return left > 0 ? left : nil
    }

    private func start() {
        guard timer == nil else { return }
        _ = scanner.scan()   // baseline
        let t = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        history = [:]
        running = []; working = []; lastWork = nil
        controller.setAgentHold(false)
    }

    private func tick() {
        let agents = scanner.scan()
        var busy: [String] = []
        var next: [pid_t: [(own: Double, kids: Double, wrote: UInt64)]] = [:]
        for a in agents {
            let h = Array(((history[a.pid] ?? []) + [(a.ownCPU, a.childCPU, a.wrote)]).suffix(Self.window))
            next[a.pid] = h
            if Self.isWorking(h) { busy.append(a.name) }
        }
        history = next
        running = Self.unique(agents.map(\.name))
        working = Self.unique(busy)
        if !working.isEmpty { lastWork = Date() }
        else if graceLeft == nil { lastWork = nil }
        controller.setAgentHold(lastWork != nil)
    }

    /// The busy rule, over the last `window` scans of one agent.
    nonisolated static func isWorking(_ h: [(own: Double, kids: Double, wrote: UInt64)]) -> Bool {
        h.reduce(0) { $0 + $1.own } >= busyOwnCPU
            || h.reduce(0) { $0 + $1.kids } >= busyChildCPU
            || h.contains { $0.wrote > 0 }
    }

    private static func unique(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }.sorted()
    }
}

/// `Awake --scan-agents`: prints what the watcher sees every 10 s, for tuning.
func runAgentScanDiagnostic() -> Never {
    let scanner = AgentScanner()
    var history: [pid_t: [(own: Double, kids: Double, wrote: UInt64)]] = [:]
    _ = scanner.scan()
    print("Scanning every \(Int(AgentWatcher.interval)) s (Ctrl-C to stop)…")
    while true {
        Thread.sleep(forTimeInterval: AgentWatcher.interval)
        let agents = scanner.scan()
        let stamp = Date().formatted(date: .omitted, time: .standard)
        if agents.isEmpty { print("\(stamp)  no agents") }
        for a in agents.sorted(by: { $0.pid < $1.pid }) {
            let h = Array(((history[a.pid] ?? []) + [(a.ownCPU, a.childCPU, a.wrote)]).suffix(AgentWatcher.window))
            history[a.pid] = h
            let verdict = AgentWatcher.isWorking(h) ? "WORKING" : "idle"
            print("\(stamp)  pid \(a.pid)  \(a.name)  \(verdict)  own \(String(format: "%.3f", a.ownCPU)) s  children \(String(format: "%.3f", a.childCPU)) s  wrote \(a.wrote) B")
        }
        fflush(stdout)
    }
}
