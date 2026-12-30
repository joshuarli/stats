import Foundation

public struct Owner: Codable, Equatable, Sendable {
    public var runId: String?
    public var agent: String?
    public var repo: String?
    public var worktree: String?
    public var branch: String?
    public var campaign: String?
    public var session: String?
    public var parent: String?
    public var lane: String?
    public var coordinator: String?

    public init(runId: String? = nil, agent: String? = nil, repo: String? = nil, worktree: String? = nil, branch: String? = nil, campaign: String? = nil, session: String? = nil, parent: String? = nil, lane: String? = nil, coordinator: String? = nil) {
        self.runId = runId
        self.agent = agent
        self.repo = repo
        self.worktree = worktree
        self.branch = branch
        self.campaign = campaign
        self.session = session
        self.parent = parent
        self.lane = lane
        self.coordinator = coordinator
    }

    public var labels: [(String, String)] {
        [
            ("run", runId), ("agent", agent), ("repo", repo), ("worktree", worktree),
            ("branch", branch), ("campaign", campaign), ("session", session),
            ("parent", parent), ("lane", lane), ("coordinator", coordinator),
        ].compactMap { key, value in value.map { (key, $0) } }
    }

    public var summary: String {
        let parts = labels.map { "\($0.0)=\($0.1)" }
        return parts.isEmpty ? "none" : parts.joined(separator: " ")
    }
}

public struct ProcessKey: Codable, Equatable, Hashable, Sendable {
    public var pid: UInt32
    public var start: UInt64
}

public struct PressureView: Codable, Equatable, Sendable {
    public var level: String
    public var totalBytes: UInt64
    public var availableBytes: UInt64?
    public var swapInBytes: UInt64?
    public var swapOutBytes: UInt64?
    public var observedMonoMs: UInt64
    public var observedWallMs: UInt64
    public var ageMs: UInt64
    public var stale: Bool
}

public struct CoverageView: Codable, Equatable, Sendable {
    public var processesListed: UInt32
    public var processesObserved: UInt32
    public var processesDenied: UInt32
    public var processesAttributed: UInt32
    public var registrations: UInt32
    public var processScanMs: UInt64
    public var processAgeMs: UInt64
    public var pressureAgeMs: UInt64
    public var processScans: UInt64
    public var processFailures: UInt64
    public var pressureReads: UInt64
    public var pressureFailures: UInt64
    public var journalDropped: UInt64
    public var subscriberDropped: UInt64
    public var skippedTicks: UInt64
}

public struct Evidence: Codable, Equatable, Sendable {
    public var metric: String
    public var observed: UInt64?
    public var baseline: UInt64?
    public var rateBytesPerMin: UInt64?
    public var threshold: UInt64
    public var unit: String
    public var sampleAgeMs: UInt64
    public var trend: String
}

public struct ProcessSubject: Codable, Equatable, Sendable {
    public var key: ProcessKey
    public var name: String
    public var ppid: UInt32?
    public var owner: Owner?
    public var attribution: String
}

public struct WarningView: Codable, Equatable, Sendable {
    public var id: String
    public var rule: String
    public var severity: String
    public var status: String
    public var transition: String
    public var sequence: UInt64
    public var openedMonoMs: UInt64
    public var openedWallMs: UInt64
    public var updatedMonoMs: UInt64
    public var updatedWallMs: UInt64
    public var durationMs: UInt64
    public var confidence: String
    public var stale: Bool
    public var staleForMs: UInt64
    public var subject: ProcessSubject?
    public var owner: Owner?
    public var evidence: Evidence
}

public struct ProcessView: Codable, Equatable, Sendable {
    public var key: ProcessKey
    public var ppid: UInt32
    public var pgid: UInt32
    public var uid: UInt32
    public var name: String
    public var footprintBytes: UInt64?
    public var residentBytes: UInt64?
    public var peakBytes: UInt64?
    public var cpuTimeNs: UInt64?
    public var cpuPercent: UInt32?
    public var owner: Owner?
    public var attribution: String
    public var attributionConfidence: String?
    public var growthBytesPerMin: UInt64?
    public var observedAgeMs: UInt64
    public var stale: Bool
}

public struct StatusSnapshot: Codable, Equatable, Sendable {
    public var version: UInt32
    public var bootId: String?
    public var hostId: String?
    public var monoMs: UInt64
    public var wallMs: UInt64
    public var pressure: PressureView
    public var coverage: CoverageView
    public var activeWarnings: [WarningView]
    public var recentEvents: [WarningView]
}

public struct ResponseEnvelope: Codable, Sendable {
    public var version: UInt32
    public var ok: Bool
    public var error: String?
    public var status: StatusSnapshot?
    public var processes: [ProcessView]?
    public var warnings: [WarningView]?
    public var event: WarningView?
    public var gapFromSequence: UInt64?
    public var coverage: CoverageView?
}

public struct FixtureBundle: Codable, Sendable {
    public var status: StatusSnapshot
    public var processes: [ProcessView]
    public var explain: [ProcessView]?

    public init(status: StatusSnapshot, processes: [ProcessView], explain: [ProcessView]? = nil) {
        self.status = status
        self.processes = processes
        self.explain = explain
    }
}

public enum AwarenessDecoding {
    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }

    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }
}
