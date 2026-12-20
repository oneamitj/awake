import SwiftUI
import IOKit.pwr_mgt
import ServiceManagement

// MARK: - Launch at login

@MainActor
final class LoginItem: ObservableObject {
    @Published private(set) var isEnabled = false
    @Published private(set) var needsApproval = false
    @Published private(set) var lastError: String?

    init() { refresh() }

    func refresh() {
        let status = SMAppService.mainApp.status
        isEnabled = (status == .enabled)
        needsApproval = (status == .requiresApproval)
    }

    func set(_ on: Bool) {
        lastError = nil
        do {
            if on { try SMAppService.mainApp.register() }
            else  { try SMAppService.mainApp.unregister() }
        } catch {
            lastError = error.localizedDescription
        }
        refresh()
        if needsApproval { SMAppService.openSystemSettingsLoginItems() }
    }
}

// MARK: - Update check

/// Compares this build's version with the latest GitHub release.
@MainActor
final class UpdateChecker: ObservableObject {
    enum State: Equatable { case idle, checking, upToDate, available(version: String, url: URL), failed }

    @Published private(set) var state: State = .idle
    private let latestURL = URL(string: "https://api.github.com/repos/oneamitj/awake/releases/latest")!
    private var current: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

    /// Opens the release page when an update is known, otherwise checks.
    func tap() {
        if case .available(_, let url) = state { NSWorkspace.shared.open(url); return }
        guard state != .checking else { return }
        state = .checking
        Task { await check() }
    }

    var help: String {
        switch state {
        case .idle: return "Check for updates"
        case .checking: return "Checking for updates…"
        case .upToDate: return "Awake \(current) is the latest version"
        case .available(let v, _): return "Awake \(v) is available. Click to open the download page."
        case .failed: return "Couldn't check for updates"
        }
    }

    /// Short text shown beside the button while there's something to say.
    var status: String? {
        switch state {
        case .idle: return nil
        case .checking: return "Checking…"
        case .upToDate: return "Up to date"
        case .available(let v, _): return "\(v) available"
        case .failed: return "Couldn't check"
        }
    }

    private struct Release: Decodable { let tag_name: String; let html_url: URL }

    private func check() async {
        do {
            var request = URLRequest(url: latestURL)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (data, _) = try await URLSession.shared.data(for: request)
            let release = try JSONDecoder().decode(Release.self, from: data)
            let latest = release.tag_name.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            state = Self.isNewer(latest, than: current) ? .available(version: latest, url: release.html_url) : .upToDate
        } catch {
            state = .failed
        }
        if state == .upToDate || state == .failed {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if state == .upToDate || state == .failed { state = .idle }
        }
    }

    /// Numeric compare of dotted versions: "1.10" > "1.9", "1.0.1" > "1.0".
    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }
}

// MARK: - Power assertion engine

@MainActor
final class AwakeController: ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var endDate: Date?          // nil = indefinite
    @Published private(set) var remaining: TimeInterval = 0
    @Published private(set) var totalDuration: TimeInterval = 0
    /// Set by AgentWatcher while a coding agent is working, and briefly after in case it resumes.
    @Published private(set) var agentHold = false
    @Published var keepDisplayOn: Bool = UserDefaults.standard.object(forKey: "keepDisplayOn") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(keepDisplayOn, forKey: "keepDisplayOn")
            updateAssertion()
        }
    }

    private var assertionID: IOPMAssertionID = 0
    private var hasAssertion = false
    private var assertedKey = ""          // type + reason of the live assertion
    private var ticker: Timer?

    /// Awake for any reason: a timer/manual session or an agent hold.
    var isAwake: Bool { isActive || agentHold }

    func setAgentHold(_ on: Bool) {
        guard on != agentHold else { return }
        agentHold = on
        updateAssertion()
    }

    func startIndefinite() { start(minutes: nil) }

    func start(minutes: Int?) {
        if let m = minutes, m > 0 {
            totalDuration = TimeInterval(m * 60)
            endDate = Date().addingTimeInterval(totalDuration)
        } else {
            totalDuration = 0
            endDate = nil
        }
        isActive = true
        updateAssertion()
        isActive = hasAssertion
        tick()
        startTicker()
    }

    func addMinutes(_ m: Int) {
        guard isActive, let end = endDate else { return }
        endDate = end.addingTimeInterval(TimeInterval(m * 60))
        totalDuration += TimeInterval(m * 60)
        tick()
    }

    func stop() {
        ticker?.invalidate()
        ticker = nil
        isActive = false
        endDate = nil
        remaining = 0
        totalDuration = 0
        updateAssertion()   // an agent hold may keep it
    }

    var progress: Double {
        guard totalDuration > 0 else { return 1 }
        return max(0, min(1, remaining / totalDuration))
    }

    // MARK: private

    /// One assertion covers both sources. Recreated only when its type or reason changes.
    private func updateAssertion() {
        guard isAwake else { releaseAssertion(); return }
        let type = keepDisplayOn ? kIOPMAssertionTypePreventUserIdleDisplaySleep
                                 : kIOPMAssertionTypePreventUserIdleSystemSleep
        let reason = isActive ? "Awake: keeping Mac awake" : "Awake: a coding agent is working"
        let key = type + reason
        if hasAssertion && key == assertedKey { return }
        releaseAssertion()
        let result = IOPMAssertionCreateWithName(type as CFString,
                                                 IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                 reason as CFString,
                                                 &assertionID)
        hasAssertion = (result == kIOReturnSuccess)
        assertedKey = hasAssertion ? key : ""
    }

    private func releaseAssertion() {
        if hasAssertion {
            IOPMAssertionRelease(assertionID)
            hasAssertion = false
        }
    }

    private func startTicker() {
        ticker?.invalidate()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        ticker = t
    }

    private func tick() {
        guard let end = endDate else { remaining = 0; return }
        remaining = end.timeIntervalSinceNow
        if remaining <= 0 { stop() }
    }
}

// MARK: - Formatting

func formatClock(_ t: TimeInterval) -> String {
    let s = max(0, Int(t.rounded(.up)))
    let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec)
                 : String(format: "%02d:%02d", m, sec)
}

// MARK: - Menu bar label (live)

// Americano brown (#6F4E37). Fixed for the menu bar pill (white text on it).
let coffee = Color(red: 0.435, green: 0.306, blue: 0.216)
// Panel accent: same brown in light mode, lighter roast in dark mode so it stays readable.
let coffeeAccent = Color(nsColor: NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ? NSColor(red: 0.72, green: 0.53, blue: 0.40, alpha: 1)
        : NSColor(red: 0.435, green: 0.306, blue: 0.216, alpha: 1)
})
// Panel tint laid over the system's translucent material: dark roast in dark mode,
// latte in light mode. Partly transparent so the glass still shows through.
let panelTint = Color(nsColor: NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ? NSColor(red: 0.165, green: 0.129, blue: 0.110, alpha: 0.72)
        : NSColor(red: 0.953, green: 0.902, blue: 0.847, alpha: 0.65)
})

struct MenuBarLabel: View {
    @ObservedObject var ctl: AwakeController
    var body: some View {
        if ctl.isActive {
            Image(nsImage: coffeeLabel(ctl.endDate != nil ? formatClock(ctl.remaining) : "∞"))
        } else if ctl.agentHold {
            Image(nsImage: coffeeLabel("agent"))
        } else {
            Image(systemName: "cup.and.saucer")
        }
    }

    /// The menu bar draws SwiftUI labels as monochrome templates, so color is lost.
    /// Rendering to a non-template bitmap keeps the color.
    @MainActor
    private func coffeeLabel(_ text: String) -> NSImage {
        let content = HStack(spacing: 4) {
            Image(systemName: "cup.and.saucer.fill")
                .font(.system(size: 12, weight: .semibold))
            Text(text)
                .font(.system(size: 12, weight: .semibold))
                .monospacedDigit()
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 7)
        .frame(height: 18)
        .background(Capsule().fill(coffee))

        let renderer = ImageRenderer(content: content)
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        let image = renderer.nsImage ?? NSImage()
        image.isTemplate = false
        return image
    }
}

// MARK: - Popover panel

struct PanelView: View {
    @ObservedObject var ctl: AwakeController
    @ObservedObject var login: LoginItem
    @ObservedObject var update: UpdateChecker
    @ObservedObject var agents: AgentWatcher
    @State private var customMinutes: String = ""
    @FocusState private var customFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if ctl.isActive { activeCard }
            Divider()
            Text("Keep awake for").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                presetButton("15m", 15)
                presetButton("30m", 30)
                presetButton("60m", 60)
                Button { ctl.startIndefinite() } label: {
                    Text("∞").frame(maxWidth: .infinity)
                }
                .help("Until stopped")
            }
            .controlSize(.large)

            HStack(spacing: 8) {
                TextField("Custom", text: $customMinutes)
                    .textFieldStyle(.roundedBorder)
                    .focused($customFocused)
                    .onSubmit(startCustom)
                    .onChange(of: customMinutes) { _, v in
                        let digits = v.filter(\.isNumber)
                        if digits != v { customMinutes = digits }
                    }
                Text("min").foregroundStyle(.secondary)
                Button("Start", action: startCustom)
                    .disabled((Int(customMinutes) ?? 0) <= 0)
                    .keyboardShortcut(.defaultAction)
            }

            Divider()
            VStack(alignment: .leading, spacing: 3) {
                settingRow("Keep awake while agents work", isOn: $agents.enabled)
                    .help("Stays awake while Claude Code, Codex, Gemini CLI, Kiro CLI or another coding agent is busy, and for 90 seconds after in case it resumes. Closing the lid still sleeps the Mac.")
                if agents.enabled {
                    agentStatus.font(.caption).foregroundStyle(.secondary)
                }
            }
            settingRow("Keep display on too", isOn: $ctl.keepDisplayOn)
            settingRow("Launch at login", isOn: Binding(
                get: { login.isEnabled },
                set: { login.set($0) }
            ))
            if login.needsApproval {
                Button("Allow in System Settings → Login Items") {
                    SMAppService.openSystemSettingsLoginItems()
                }
                .buttonStyle(.link)
                .font(.caption)
            } else if let err = login.lastError {
                Text(err).font(.caption).foregroundStyle(.red)
            }
            HStack {
                updateButton
                if let status = update.status {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .transition(.opacity)
                }
                Spacer()
                Button { ctl.stop(); NSApp.terminate(nil) } label: {
                    Label("Quit Awake", systemImage: "power")
                        .padding(.horizontal, 4)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .keyboardShortcut("q")
            }
        }
        .padding(16)
        .frame(width: 290)
        .background(panelTint)
        .onAppear { login.refresh() }
    }

    private var header: some View {
        HStack {
            Image(systemName: ctl.isAwake ? "cup.and.saucer.fill" : "cup.and.saucer")
                .font(.title2)
                .foregroundStyle(ctl.isAwake ? coffeeAccent : Color.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text("Awake").font(.headline)
                Text(ctl.isActive ? "Mac will stay awake"
                     : ctl.agentHold ? "Awake while agents work"
                     : "Normal sleep behavior")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("", isOn: Binding(
                get: { ctl.isActive },
                set: { $0 ? ctl.startIndefinite() : ctl.stop() }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
        }
    }

    private var activeCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                if ctl.endDate != nil {
                    Text(formatClock(ctl.remaining))
                        .font(.system(size: 28, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText(countsDown: true))
                        .animation(.default, value: Int(ctl.remaining))
                    Text("left").foregroundStyle(.secondary)
                } else {
                    Text("Until stopped")
                        .font(.system(size: 20, weight: .semibold, design: .rounded))
                }
                Spacer()
                Button("Stop") { ctl.stop() }
                    .tint(.red)
                    .buttonStyle(.borderedProminent)
            }
            if let end = ctl.endDate {
                ProgressView(value: ctl.progress).tint(coffeeAccent)
                HStack {
                    Text("Ends \(end.formatted(date: .omitted, time: .shortened))")
                    Spacer()
                    Button("+15m") { ctl.addMinutes(15) }.buttonStyle(.link)
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(coffeeAccent.opacity(0.12)))
    }

    /// Icon-only update check. Idle: refresh arrows; then spinner, check mark,
    /// or a filled download arrow (click again to open the release page).
    private var updateButton: some View {
        Button { update.tap() } label: {
            Group {
                switch update.state {
                case .idle: Image(systemName: "arrow.triangle.2.circlepath")
                case .checking: ProgressView().controlSize(.mini)
                case .upToDate: Image(systemName: "checkmark").foregroundStyle(.green)
                case .available: Image(systemName: "arrow.down.circle.fill").foregroundStyle(coffeeAccent)
                case .failed: Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }
            .frame(width: 14, height: 14)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .controlSize(.small)
        .help(update.help)
        .accessibilityLabel(update.help)
    }

    /// One line under the agent switch: who is working, or when sleep is allowed again.
    @ViewBuilder private var agentStatus: some View {
        if !agents.working.isEmpty {
            Label("\(names(agents.working)) working", systemImage: "circle.fill")
                .labelStyle(StatusDotLabel())
        } else if let left = agents.graceLeft {
            Text("\(names(agents.running.isEmpty ? ["Agent"] : agents.running)) paused · waiting \(Int(left.rounded(.up))) s in case it resumes")
        } else if !agents.running.isEmpty {
            Text("\(names(agents.running)) idle · sleep allowed")
        } else {
            Text("No coding agent running")
        }
    }

    private func names(_ list: [String]) -> String {
        list.count <= 2 ? list.joined(separator: ", ") : "\(list[0]) +\(list.count - 1)"
    }

    /// Label on the left, switch pinned to the right edge.
    private func settingRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Toggle(title, isOn: isOn)
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
        }
    }

    private func presetButton(_ title: String, _ m: Int) -> some View {
        Button { ctl.start(minutes: m) } label: {
            Text(title).frame(maxWidth: .infinity)
        }
    }

    private func startCustom() {
        guard let m = Int(customMinutes), m > 0 else { return }
        ctl.start(minutes: min(m, 60 * 24 * 7))
        customMinutes = ""
        customFocused = false
    }
}

/// Small coffee dot before the text.
struct StatusDotLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.font(.system(size: 6)).foregroundStyle(coffeeAccent)
            configuration.title
        }
    }
}

// MARK: - Single instance

/// Takes an exclusive, non-blocking lock on a per-user file. The lock lives as long as
/// the process (fd is never closed), and the kernel drops it on quit or crash.
/// Returns false if another copy of Awake already holds it.
private var instanceLockFD: Int32 = -1

func acquireSingleInstanceLock() -> Bool {
    let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("local.awake.menubar.lock")
    instanceLockFD = open(path, O_CREAT | O_RDWR, 0o600)
    guard instanceLockFD >= 0 else { return true }   // can't lock: don't block launch
    return flock(instanceLockFD, LOCK_EX | LOCK_NB) == 0
}

// MARK: - App

@main
struct AwakeApp: App {
    @StateObject private var ctl: AwakeController
    @StateObject private var login = LoginItem()
    @StateObject private var update = UpdateChecker()
    @StateObject private var agents: AgentWatcher

    init() {
        if CommandLine.arguments.contains("--scan-agents") { runAgentScanDiagnostic() }
        let controller = AwakeController()
        _ctl = StateObject(wrappedValue: controller)
        _agents = StateObject(wrappedValue: AgentWatcher(controller: controller))
        if !acquireSingleInstanceLock() {
            exit(0)   // another Awake is already in the menu bar
        }
        // Show hover tips after 0.1 s instead of the system's ~1.5 s (this app only).
        UserDefaults.standard.set(100, forKey: "NSInitialToolTipDelay")
    }

    var body: some Scene {
        MenuBarExtra {
            PanelView(ctl: ctl, login: login, update: update, agents: agents)
        } label: {
            MenuBarLabel(ctl: ctl)
        }
        .menuBarExtraStyle(.window)
    }
}
