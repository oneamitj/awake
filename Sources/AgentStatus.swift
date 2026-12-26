import Foundation

// What agents say about themselves. Preferred over guessing from CPU use, because an open
// but idle agent still runs housekeeping (Codex writes to its log database every few seconds).

// MARK: - Claude Code

/// Claude Code keeps `~/.claude/sessions/<pid>.json` for each open session, with a `status`
/// of "busy" during a turn, "waiting" at a permission prompt and "idle" otherwise.
enum ClaudeStatus {
    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/sessions")

    private struct Session: Decodable { let pid: Int32; let status: String?; let startedAt: Double? }

    /// Whether the session is in a turn, or nil if it doesn't say: no file, an unknown
    /// status, or a file left behind by an earlier process with the same pid.
    static func isWorking(pid: Int32, processStart: Date, in directory: URL = directory) -> Bool? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("\(pid).json")),
              let session = try? JSONDecoder().decode(Session.self, from: data),
              session.pid == pid else { return nil }
        if let ms = session.startedAt, ms / 1000 < processStart.timeIntervalSince1970 - 5 { return nil }
        switch session.status {
        case "busy": return true
        case "idle", "waiting": return false
        default: return nil
        }
    }
}

// MARK: - Codex

/// Codex keeps a transcript, `rollout-*.jsonl`, open for each loaded session, and logs an
/// event when a turn starts, completes or is aborted. The last such event tells whether a
/// turn is open. Only bytes added since the previous look are read.
final class CodexTurns {
    /// An open turn whose transcript hasn't changed for this long, and that uses no CPU, is
    /// most likely waiting for approval.
    static let quietLimit: TimeInterval = 10 * 60

    private struct Seen { var size: UInt64; var open: Bool? }
    private var seen: [String: Seen] = [:]

    private static let eventPrefix = Data(#""type":"event_msg","payload":{"type":""#.utf8)
    private static let events: [(name: Data, open: Bool)] = [
        ("task_started\"", true), ("turn_started\"", true),
        ("task_complete\"", false), ("turn_complete\"", false), ("turn_aborted\"", false),
    ].map { (Data($0.0.utf8), $0.1) }
    private static let longestEvent = 64           // bytes, prefix and name together
    private static let chunk: UInt64 = 1 << 20
    private static let readLimit: UInt64 = 32 << 20

    static func isTranscript(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return name.hasPrefix("rollout-") && name.hasSuffix(".jsonl")
    }

    /// Whether a turn is open in any of these transcripts, or nil if none of them says.
    /// `busy` is true when the process tree is using CPU, which keeps a quiet turn open.
    func isWorking(transcripts: [String], busy: Bool, now: Date = Date()) -> Bool? {
        var result: Bool?
        for path in transcripts {
            guard let turn = turn(in: path) else { continue }
            let active = turn.open && (busy || now.timeIntervalSince(turn.modified) < Self.quietLimit)
            result = (result ?? false) || active
        }
        return result
    }

    /// Drops what is remembered about transcripts that are no longer open.
    func keepOnly(_ paths: Set<String>) {
        seen = seen.filter { paths.contains($0.key) }
    }

    private func turn(in path: String) -> (open: Bool, modified: Date)? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attributes[.size] as? NSNumber)?.uint64Value,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        var state = seen[path] ?? Seen(size: 0, open: nil)
        if size < state.size { state = Seen(size: 0, open: nil) }   // rewritten
        if size > state.size {
            // Step back a little in case an event was only half written last time.
            let overlap = UInt64(Self.longestEvent)
            let start = state.size > overlap ? state.size - overlap : 0
            guard let file = FileHandle(forReadingAtPath: path) else { return nil }
            defer { try? file.close() }
            if let open = Self.lastEvent(file, from: start, to: size) { state.open = open }
            state.size = size
            seen[path] = state
        }
        return state.open.map { ($0, modified) }
    }

    /// Reads backwards to the last turn event. Quotes inside JSON strings are escaped, so
    /// this byte pattern can't come from message text or command output.
    private static func lastEvent(_ file: FileHandle, from start: UInt64, to size: UInt64) -> Bool? {
        let floor = max(start, size > readLimit ? size - readLimit : 0)
        var end = size
        while end > floor {
            let begin = end - floor > chunk ? end - chunk : floor
            // Read past `end` so an event across the boundary is seen whole.
            let length = min(end + UInt64(longestEvent), size) - begin
            guard (try? file.seek(toOffset: begin)) != nil,
                  let data = try? file.read(upToCount: Int(length)) else { return nil }
            var search = data.startIndex..<data.endIndex
            while let hit = data.range(of: eventPrefix, options: .backwards, in: search) {
                let rest = data[hit.upperBound...]
                if let event = events.first(where: { rest.starts(with: $0.name) }) { return event.open }
                search = data.startIndex..<hit.lowerBound
            }
            end = begin
        }
        return nil
    }
}
