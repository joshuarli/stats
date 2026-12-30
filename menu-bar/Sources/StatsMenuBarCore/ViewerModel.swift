import Foundation

public enum PressureHealth: String, Equatable, Sendable {
    case normal
    case warn
    case critical
    case unknown
    case stale
    case disconnected

    public var label: String {
        switch self {
        case .normal: return "OK"
        case .warn: return "WARN"
        case .critical: return "CRIT"
        case .unknown: return "?"
        case .stale: return "STALE"
        case .disconnected: return "OFF"
        }
    }
}

public enum Grouping: String, CaseIterable, Sendable {
    case agent
    case repo

    public var title: String {
        switch self {
        case .agent: return "Agent"
        case .repo: return "Repo"
        }
    }
}

public struct HistoryPoint: Equatable, Sendable {
    public var wallMs: UInt64
    public var level: String
    public var activeWarnings: Int
    public var observedProcesses: UInt32
    public var stale: Bool

    public init(wallMs: UInt64, level: String, activeWarnings: Int, observedProcesses: UInt32, stale: Bool) {
        self.wallMs = wallMs
        self.level = level
        self.activeWarnings = activeWarnings
        self.observedProcesses = observedProcesses
        self.stale = stale
    }
}

public enum NoticeKind: String, Sendable {
    case outage
    case restoration
    case stale
    case recovered
    case gap
    case warning
}

public struct Notice: Equatable, Sendable {
    public var id: String
    public var kind: NoticeKind
    public var text: String
    public var wallMs: UInt64

    public init(id: String, kind: NoticeKind, text: String, wallMs: UInt64) {
        self.id = id
        self.kind = kind
        self.text = text
        self.wallMs = wallMs
    }
}

public struct ProcessGroup: Equatable, Sendable {
    public var name: String
    public var count: Int
    public var totalBytes: UInt64
    public var cpuPercent: UInt64
    public var processes: [ProcessView]
}

public struct WarningEvent: Equatable, Sendable {
    public var id: String
    public var sequence: UInt64
    public var transition: String
    public var rule: String
    public var severity: String
    public var wallMs: UInt64
}

public struct ViewerModel: Sendable {
    public private(set) var status: StatusSnapshot?
    public private(set) var processes: [ProcessView] = []
    public private(set) var explain: [UInt32: ProcessView] = [:]
    /// Why the selected process has no evidence, when its last explain request failed.
    public private(set) var explainFailure: String?
    public private(set) var history: [HistoryPoint] = []
    public private(set) var notices: [Notice] = []
    public private(set) var warningEvents: [WarningEvent] = []
    public private(set) var disconnectedMessage: String?
    public private(set) var paused = false
    public private(set) var grouping: Grouping = .agent
    public private(set) var selectedPid: UInt32?

    private let maxHistory: Int
    private let maxNotices: Int
    private let maxWarningEvents: Int
    private let staleAfterMs: UInt64
    private var lastSuccessful: Bool
    private var seenWarningKeys: Set<String> = []
    private var lastSequence: UInt64 = 0
    private var lastJournalDropped: UInt64 = 0
    private var lastSubscriberDropped: UInt64 = 0
    private var outageOpen: Bool
    private var staleNoticeOpen: Bool

    public init(maxHistory: Int = 180, maxNotices: Int = 64, maxWarningEvents: Int = 128, staleAfterMs: UInt64 = 6_000) {
        self.maxHistory = maxHistory
        self.maxNotices = maxNotices
        self.maxWarningEvents = maxWarningEvents
        self.staleAfterMs = staleAfterMs
        self.lastSuccessful = false
        self.outageOpen = false
        self.staleNoticeOpen = false
    }

    public var freshness: PressureHealth {
        if disconnectedMessage != nil { return .disconnected }
        guard let status else { return .unknown }
        if isStale(status) { return .stale }
        switch status.pressure.level {
        case "normal": return .normal
        case "warn": return .warn
        case "critical": return .critical
        default: return .unknown
        }
    }

    public func isStale(_ status: StatusSnapshot) -> Bool {
        if status.pressure.stale { return true }
        if status.pressure.ageMs == UInt64.max || status.pressure.ageMs > staleAfterMs { return true }
        if status.coverage.processAgeMs == UInt64.max || status.coverage.processAgeMs > staleAfterMs { return true }
        return false
    }

    public var statusAgeMs: UInt64? {
        status?.pressure.ageMs
    }

    public var activeWarnings: [WarningView] {
        status?.activeWarnings ?? []
    }

    public var groups: [ProcessGroup] {
        grouped(processes, by: grouping)
    }

    public func grouped(_ processes: [ProcessView], by grouping: Grouping) -> [ProcessGroup] {
        var buckets: [String: [ProcessView]] = [:]
        for process in processes {
            let name: String
            switch grouping {
            case .agent:
                name = process.owner?.agent ?? process.owner?.runId ?? "unowned"
            case .repo:
                name = process.owner?.repo ?? process.owner?.worktree ?? "unowned"
            }
            buckets[name, default: []].append(process)
        }
        return buckets.map { name, members in
            let totalBytes = members.reduce(UInt64(0)) { $0 &+ ($1.footprintBytes ?? $1.residentBytes ?? 0) }
            let cpu = members.reduce(UInt64(0)) { $0 &+ UInt64($1.cpuPercent ?? 0) }
            return ProcessGroup(
                name: name,
                count: members.count,
                totalBytes: totalBytes,
                cpuPercent: cpu,
                processes: members.sorted { ($0.footprintBytes ?? $0.residentBytes ?? 0) > ($1.footprintBytes ?? $1.residentBytes ?? 0) }
            )
        }.sorted {
            if $0.totalBytes != $1.totalBytes { return $0.totalBytes > $1.totalBytes }
            return $0.name < $1.name
        }
    }

    public mutating func setPaused(_ paused: Bool) {
        self.paused = paused
    }

    public mutating func setGrouping(_ grouping: Grouping) {
        self.grouping = grouping
    }

    public mutating func select(pid: UInt32?) {
        self.selectedPid = pid
        self.explainFailure = nil
    }

    public mutating func setExplain(_ process: ProcessView, for pid: UInt32) {
        explain = [pid: process]
        explainFailure = nil
    }

    /// Records that the selected process could not be explained and drops its old evidence.
    public mutating func setExplainFailure(_ message: String, for pid: UInt32) {
        guard pid == selectedPid else { return }
        explain.removeValue(forKey: pid)
        explainFailure = message
    }

    public mutating func clearExplain(pid: UInt32) {
        explain.removeValue(forKey: pid)
    }

    public mutating func apply(status: StatusSnapshot, processes: [ProcessView], nowWallMs: UInt64? = nil) {
        let wall = nowWallMs ?? status.wallMs
        if outageOpen {
            outageOpen = false
            disconnectedMessage = nil
            appendNotice(Notice(
                id: "restored-\(wall)",
                kind: .restoration,
                text: "Awareness connection restored; snapshot reconciled at sequence \(statusSequence(status)).",
                wallMs: wall
            ))
        }
        let stale = isStale(status)
        if stale && !staleNoticeOpen {
            staleNoticeOpen = true
            appendNotice(Notice(
                id: "stale-\(wall)",
                kind: .stale,
                text: "Collector evidence is stale: pressure age \(Format.ageMs(status.pressure.ageMs)), process age \(Format.ageMs(status.coverage.processAgeMs)).",
                wallMs: wall
            ))
        } else if !stale && staleNoticeOpen {
            staleNoticeOpen = false
            appendNotice(Notice(
                id: "recovered-\(wall)",
                kind: .recovered,
                text: "Fresh collector samples restored.",
                wallMs: wall
            ))
        }

        if status.coverage.journalDropped > lastJournalDropped || status.coverage.subscriberDropped > lastSubscriberDropped {
            let detail = "journal dropped \(status.coverage.journalDropped), subscriber dropped \(status.coverage.subscriberDropped)"
            appendNotice(Notice(id: "gap-\(wall)", kind: .gap, text: "Collector gap reported: \(detail).", wallMs: wall))
        }
        lastJournalDropped = status.coverage.journalDropped
        lastSubscriberDropped = status.coverage.subscriberDropped

        let sequence = statusSequence(status)
        if lastSuccessful && lastSequence > 0 && sequence > lastSequence && !stale {
            let unseen = status.recentEvents.contains { $0.sequence == lastSequence + 1 || $0.sequence > lastSequence }
            if !unseen && sequence > lastSequence + 1 {
                appendNotice(Notice(id: "seqgap-\(wall)", kind: .gap, text: "Transition gap between sequence \(lastSequence) and \(sequence).", wallMs: wall))
            }
        }
        lastSequence = max(lastSequence, sequence)

        recordWarnings(status, wallMs: wall)
        self.status = status
        self.processes = processes
        self.lastSuccessful = true

        history.append(HistoryPoint(
            wallMs: wall,
            level: status.pressure.level,
            activeWarnings: status.activeWarnings.count,
            observedProcesses: status.coverage.processesObserved,
            stale: stale
        ))
        if history.count > maxHistory {
            history.removeFirst(history.count - maxHistory)
        }
    }

    public mutating func applyFailure(_ message: String, nowWallMs: UInt64) {
        disconnectedMessage = message
        if !outageOpen {
            outageOpen = true
            appendNotice(Notice(id: "outage-\(nowWallMs)", kind: .outage, text: "Awareness unavailable: \(message)", wallMs: nowWallMs))
        }
    }

    private func statusSequence(_ status: StatusSnapshot) -> UInt64 {
        let active = status.activeWarnings.map(\.sequence).max() ?? 0
        let recent = status.recentEvents.map(\.sequence).max() ?? 0
        return max(active, recent)
    }

    private mutating func recordWarnings(_ status: StatusSnapshot, wallMs: UInt64) {
        var candidates: [WarningView] = status.activeWarnings + status.recentEvents
        candidates.sort { $0.sequence < $1.sequence }
        for warning in candidates {
            let key = "\(warning.id):\(warning.sequence):\(warning.transition)"
            if seenWarningKeys.contains(key) { continue }
            seenWarningKeys.insert(key)
            if seenWarningKeys.count > 4_096 {
                seenWarningKeys = ["\(warning.id):\(warning.sequence):\(warning.transition)"]
            }
            warningEvents.append(WarningEvent(
                id: warning.id,
                sequence: warning.sequence,
                transition: warning.transition,
                rule: warning.rule,
                severity: warning.severity,
                wallMs: warning.updatedWallMs
            ))
            if maxWarningEvents > 0 && warningEvents.count > maxWarningEvents {
                warningEvents.removeFirst(warningEvents.count - maxWarningEvents)
            }
            if warning.transition == "opening" || warning.transition == "escalation" || warning.transition == "recovery" || warning.transition == "lost" {
                let text = "\(warning.severity) \(warning.rule) \(warning.transition) (seq \(warning.sequence))"
                appendNotice(Notice(id: "warning-\(key)", kind: .warning, text: text, wallMs: wallMs))
            }
        }
    }

    private mutating func appendNotice(_ notice: Notice) {
        notices.append(notice)
        if maxNotices > 0 && notices.count > maxNotices {
            notices.removeFirst(notices.count - maxNotices)
        }
    }
}

public enum Format {
    public static func bytes(_ value: UInt64?) -> String {
        guard let value else { return "missing" }
        let double = Double(value)
        if double >= 1_073_741_824 { return String(format: "%.2f GiB", double / 1_073_741_824) }
        if double >= 1_048_576 { return String(format: "%.1f MiB", double / 1_048_576) }
        if double >= 1_024 { return String(format: "%.1f KiB", double / 1_024) }
        return "\(value) B"
    }

    public static func ageMs(_ value: UInt64?) -> String {
        guard let value, value != UInt64.max else { return "missing" }
        if value < 1_000 { return "\(value) ms" }
        if value < 60_000 { return String(format: "%.1f s", Double(value) / 1_000) }
        return String(format: "%.1f min", Double(value) / 60_000)
    }

    public static func rate(_ value: UInt64?) -> String {
        guard let value else { return "missing" }
        return bytes(value) + "/min"
    }

    public static func percent(_ value: UInt32?) -> String {
        guard let value else { return "missing" }
        return "\(value)%"
    }

    public static func duration(_ value: UInt64) -> String {
        if value < 1_000 { return "\(value) ms" }
        if value < 60_000 { return String(format: "%.0f s", Double(value) / 1_000) }
        return String(format: "%.1f min", Double(value) / 60_000)
    }

    public static func pressureSummary(_ status: StatusSnapshot) -> String {
        var lines = [
            "Pressure: \(status.pressure.level.uppercased())  sample age \(ageMs(status.pressure.ageMs))\(status.pressure.stale ? " (stale)" : "")",
            "Memory: total \(bytes(status.pressure.totalBytes)), available \(bytes(status.pressure.availableBytes))",
        ]
        if let swapIn = status.pressure.swapInBytes, let swapOut = status.pressure.swapOutBytes {
            lines.append("Swap: in \(bytes(swapIn)), out \(bytes(swapOut))")
        }
        lines.append("Processes: \(status.coverage.processesObserved) observed / \(status.coverage.processesListed) listed, \(status.coverage.processesDenied) denied, \(status.coverage.processesAttributed) attributed, \(status.coverage.registrations) registrations")
        lines.append("Collector: scan \(ageMs(status.coverage.processAgeMs)), scan time \(status.coverage.processScanMs) ms, skipped \(status.coverage.skippedTicks), dropped journal \(status.coverage.journalDropped), subscribers \(status.coverage.subscriberDropped)")
        return lines.joined(separator: "\n")
    }

    public static func warningLines(_ warning: WarningView) -> [String] {
        let evidence = warning.evidence
        var lines: [String] = []
        let subject = warning.subject.map { "\($0.name) pid \($0.key.pid) start \($0.key.start) (\($0.attribution))" } ?? "host"
        lines.append("\(warning.severity.uppercased()) \(warning.rule) — \(warning.transition) — \(warning.status)")
        lines.append("  Episode \(warning.id) seq \(warning.sequence) duration \(duration(warning.durationMs)) confidence \(warning.confidence)\(warning.stale ? " STALE \(ageMs(warning.staleForMs))" : "")")
        lines.append("  Subject: \(subject)")
        lines.append("  Owner: \(warning.owner?.summary ?? "none")")
        var metric = "  Evidence: \(evidence.metric) observed \(evidence.observed.map { "\($0)" } ?? "missing") \(evidence.unit), baseline \(evidence.baseline.map { "\($0)" } ?? "missing"), rate \(rate(evidence.rateBytesPerMin)), threshold \(evidence.threshold) \(evidence.unit), sample age \(ageMs(evidence.sampleAgeMs)), trend \(evidence.trend)"
        metric = metric.replacingOccurrences(of: "rate missing", with: "rate n/a")
        lines.append(metric)
        if let pid = warning.subject?.key.pid {
            lines.append("  Inspect: stats explain --pid \(pid)")
        } else {
            lines.append("  Inspect: stats status --json")
        }
        return lines
    }

    public static func processLine(_ process: ProcessView) -> String {
        let memory = bytes(process.footprintBytes ?? process.residentBytes)
        let cpu = percent(process.cpuPercent)
        let owner = process.owner?.agent ?? process.owner?.runId ?? "unowned"
        return "\(process.name) [\(process.key.pid)]  \(memory)  \(cpu)  \(owner)  \(process.attribution)  age \(ageMs(process.observedAgeMs))\(process.stale ? " stale" : "")"
    }

    public static func explainLines(_ process: ProcessView) -> [String] {
        [
            "\(process.name) pid \(process.key.pid) start \(process.key.start)",
            "Attribution: \(process.attribution)\(process.attributionConfidence.map { " (\($0))" } ?? "")",
            "Owner: \(process.owner?.summary ?? "none")",
            "Memory: footprint \(bytes(process.footprintBytes)), resident \(bytes(process.residentBytes)), peak \(bytes(process.peakBytes))",
            "CPU: \(percent(process.cpuPercent)), time \(process.cpuTimeNs.map { duration($0 / 1_000_000) } ?? "missing"), growth \(rate(process.growthBytesPerMin))",
            "Parent \(process.ppid), group \(process.pgid), uid \(process.uid), age \(ageMs(process.observedAgeMs))\(process.stale ? " (stale)" : "")",
            "Inspect: stats explain --pid \(process.key.pid)",
        ]
    }
}
