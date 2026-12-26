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
        var base = (executable as NSString).lastPathComponent
        // Claude Code's npm package names its binary claude.exe on every platform, and its
        // native installer names it by version: ~/.local/share/claude/versions/2.1.358.
        if base.hasSuffix(".exe") { base.removeLast(4) }
        if executable.contains("/claude/versions/") { base = "claude" }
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
    struct Agent {
        let pid: pid_t
        let name: String
        /// CPU seconds since the previous scan, of the agent process itself and of
        /// everything below it.
        let ownCPU: Double, childCPU: Double
        /// Whether the CPU use over the last `window` scans looks like work.
        let cpuBusy: Bool
        /// What the agent itself says, if it does (Claude Code and Codex).
        let reported: Bool?

        var isWorking: Bool { reported ?? cpuBusy }
    }

    private var lastCPU: [pid_t: UInt64] = [:]
    private var history: [pid_t: [(own: Double, kids: Double)]] = [:]
    private let codexTurns = CodexTurns()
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
        var started: [pid_t: Date] = [:]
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
                started[pid] = Date(timeIntervalSince1970: Double(info.pbi_start_tvsec))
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
        var nextHistory: [pid_t: [(own: Double, kids: Double)]] = [:]
        var openTranscripts = Set<String>()
        for root in roots {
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
            let use = (own: Double(own) / 1e9, kids: Double(kids) / 1e9)
            let recent = Array(((history[root] ?? []) + [use]).suffix(AgentWatcher.window))
            nextHistory[root] = recent
            let busy = AgentWatcher.looksBusy(recent)

            // Ask every agent in the tree: a launcher may only wrap the one doing the work.
            var reports: [Bool] = []
            for p in seen {
                switch agentName[p] {
                case "Claude Code":
                    if let r = ClaudeStatus.isWorking(pid: p, processStart: started[p]!) { reports.append(r) }
                case "Codex":
                    let transcripts = openFiles(p).filter(CodexTurns.isTranscript)
                    openTranscripts.formUnion(transcripts)
                    if let r = codexTurns.isWorking(transcripts: transcripts, busy: busy) { reports.append(r) }
                default: break
                }
            }
            result.append(Agent(pid: root, name: agentName[root]!, ownCPU: use.own, childCPU: use.kids,
                                cpuBusy: busy, reported: reports.isEmpty ? nil : reports.contains(true)))
        }
        codexTurns.keepOnly(openTranscripts)
        history = nextHistory
        lastCPU = cpu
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

    /// Paths of the files this process has open.
    private func openFiles(_ pid: pid_t) -> [String] {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return [] }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 16)
        let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        guard filled > 0 else { return [] }
        return fds.prefix(Int(filled) / stride).compactMap { fd in
            guard fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) else { return nil }
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { return nil }
            return withUnsafeBytes(of: &info.pvip.vip_path) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
        }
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

/// While enabled, scans every 10 s. Claude Code and Codex record when they are in a turn,
/// and that decides (see AgentStatus.swift): the hold drops as soon as the turn ends.
/// For other agents, or when that record is missing, it is a guess from CPU use over the
/// last 20 s: `busyOwnCPU` seconds by the agent's own process, or `busyChildCPU` by the
/// processes it started (builds, tests). After a guess, the hold lasts `grace` more in
/// case the agent was only pausing between replies.
/// Disk writes are not a sign of work: an idle Codex writes logs every few seconds.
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
    @Published private(set) var paused: [String] = []    // agents held for by `grace`
    private var lastGuess: Date?                         // when CPU use last looked like work

    private let scanner = AgentScanner()
    private var timer: Timer?
    private let controller: AwakeController

    init(controller: AwakeController) {
        self.controller = controller
        if enabled { start() }
    }

    /// Seconds left of the wait after an agent that doesn't report its state went quiet.
    var graceLeft: TimeInterval? {
        guard let last = lastGuess else { return nil }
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
        running = []; working = []; paused = []; lastGuess = nil
        controller.setAgentHold(false)
    }

    private func tick() {
        let agents = scanner.scan()
        running = Self.unique(agents.map(\.name))
        working = Self.unique(agents.filter(\.isWorking).map(\.name))
        let guessed = agents.filter { $0.reported == nil && $0.cpuBusy }
        if !guessed.isEmpty {
            lastGuess = Date()
            paused = Self.unique(guessed.map(\.name))
        } else if graceLeft == nil {
            lastGuess = nil
            paused = []
        }
        controller.setAgentHold(!working.isEmpty || lastGuess != nil)
    }

    /// The CPU guess, over the last `window` scans of one agent.
    nonisolated static func looksBusy(_ h: [(own: Double, kids: Double)]) -> Bool {
        h.reduce(0) { $0 + $1.own } >= busyOwnCPU || h.reduce(0) { $0 + $1.kids } >= busyChildCPU
    }

    private static func unique(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }.sorted()
    }
}

/// `Awake --scan-agents`: prints what the watcher sees every 10 s, for tuning.
func runAgentScanDiagnostic() -> Never {
    let scanner = AgentScanner()
    _ = scanner.scan()
    print("Scanning every \(Int(AgentWatcher.interval)) s (Ctrl-C to stop)…")
    while true {
        Thread.sleep(forTimeInterval: AgentWatcher.interval)
        let agents = scanner.scan()
        let stamp = Date().formatted(date: .omitted, time: .standard)
        if agents.isEmpty { print("\(stamp)  no agents") }
        for a in agents.sorted(by: { $0.pid < $1.pid }) {
            let verdict = a.isWorking ? "WORKING" : "idle"
            let source = a.reported == nil ? "guessed from CPU" : "reported by agent"
            print("\(stamp)  pid \(a.pid)  \(a.name)  \(verdict) (\(source))  own \(String(format: "%.3f", a.ownCPU)) s  children \(String(format: "%.3f", a.childCPU)) s")
        }
        fflush(stdout)
    }
}
