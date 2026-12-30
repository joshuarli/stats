import Foundation
import XCTest
@testable import StatsMenuBarCore

final class ViewerModelTests: XCTestCase {
    private func fixture() throws -> FixtureBundle {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let path = root.appendingPathComponent("Fixtures/fixture.json")
        let data = try Data(contentsOf: path)
        return try AwarenessDecoding.decoder().decode(FixtureBundle.self, from: data)
    }

    func testFixtureDecodingAndRendering() throws {
        let source = FixtureAwarenessSource(bundle: try fixture())
        let status = try source.fetchStatus()
        let processes = try source.fetchProcesses()
        XCTAssertEqual(status.pressure.level, "warn")
        XCTAssertEqual(status.coverage.processesObserved, 385)
        XCTAssertEqual(status.activeWarnings.count, 1)
        let warning = status.activeWarnings[0]
        let lines = Format.warningLines(warning).joined(separator: "\n")
        XCTAssertTrue(lines.contains("WARN"))
        XCTAssertTrue(lines.contains("process_memory_growth"))
        XCTAssertTrue(lines.contains("linker pid 4242"))
        XCTAssertTrue(lines.contains("owner=run-42") == false)
        XCTAssertTrue(lines.contains("run=run-42"))
        XCTAssertTrue(lines.contains("rate 768.0 MiB/min"))
        XCTAssertTrue(lines.contains("Inspect: stats explain --pid 4242"))
        XCTAssertEqual(processes.count, 3)
        let explained = try source.explain(pid: 4242)
        XCTAssertTrue(Format.explainLines(explained).joined(separator: "\n").contains("verified_descendant (verified)"))
    }

    func testFreshnessMarksMissingAndStaleEvidence() throws {
        var bundle = try fixture()
        var model = ViewerModel()
        model.apply(status: bundle.status, processes: bundle.processes, nowWallMs: bundle.status.wallMs)
        XCTAssertEqual(model.freshness, .warn)
        XCTAssertEqual(model.history.count, 1)
        XCTAssertEqual(model.notices.map(\.kind), [.warning], "a fresh first snapshot reports its active warning and nothing else")

        bundle.status.pressure.stale = true
        bundle.status.pressure.ageMs = 9000
        model.apply(status: bundle.status, processes: bundle.processes, nowWallMs: bundle.status.wallMs + 2000)
        XCTAssertEqual(model.freshness, .stale)
        XCTAssertEqual(model.notices.last?.kind, .stale)
        let count = model.notices.count
        model.apply(status: bundle.status, processes: bundle.processes, nowWallMs: bundle.status.wallMs + 4000)
        XCTAssertEqual(model.notices.count, count, "stale notice must not repeat every poll")

        bundle.status.pressure.stale = false
        bundle.status.pressure.ageMs = 100
        bundle.status.coverage.processAgeMs = 100
        bundle.status.pressure.level = "normal"
        bundle.status.activeWarnings = []
        bundle.status.recentEvents = []
        model.apply(status: bundle.status, processes: bundle.processes, nowWallMs: bundle.status.wallMs + 6000)
        XCTAssertEqual(model.freshness, .normal)
        XCTAssertEqual(model.notices.last?.kind, .recovered)

        model.applyFailure("socket missing", nowWallMs: bundle.status.wallMs + 8000)
        XCTAssertEqual(model.freshness, .disconnected)
        XCTAssertEqual(model.notices.last?.kind, .outage)
        let outageNotices = model.notices.count
        model.applyFailure("socket missing", nowWallMs: bundle.status.wallMs + 10000)
        XCTAssertEqual(model.notices.count, outageNotices, "outage must coalesce")
        model.apply(status: bundle.status, processes: bundle.processes, nowWallMs: bundle.status.wallMs + 12000)
        XCTAssertNil(model.disconnectedMessage)
        XCTAssertEqual(model.notices.last?.kind, .restoration)
    }

    func testGroupingTotalsDoNotDoubleCount() throws {
        let bundle = try fixture()
        var model = ViewerModel()
        model.apply(status: bundle.status, processes: bundle.processes)
        let agents = model.grouped(bundle.processes, by: .agent)
        XCTAssertEqual(agents.map(\.name), ["codex", "unowned"])
        let codex = agents.first { $0.name == "codex" }!
        XCTAssertEqual(codex.count, 2)
        XCTAssertEqual(codex.totalBytes, 2_415_919_104)
        XCTAssertEqual(codex.cpuPercent, 515)
        let repos = model.grouped(bundle.processes, by: .repo)
        XCTAssertEqual(repos.first { $0.name == "stats" }?.count, 2)
        let unowned = agents.first { $0.name == "unowned" }!
        XCTAssertEqual(unowned.totalBytes, 104_857_600)
        XCTAssertEqual(unowned.cpuPercent, 0)
    }

    func testHistoryAndWarningEventsAreBoundedAndDeduplicated() throws {
        let bundle = try fixture()
        var model = ViewerModel(maxHistory: 3, maxNotices: 4, maxWarningEvents: 2)
        for index in 0..<6 {
            model.apply(status: bundle.status, processes: bundle.processes, nowWallMs: bundle.status.wallMs + UInt64(index) * 1000)
        }
        XCTAssertEqual(model.history.count, 3)
        XCTAssertEqual(model.warningEvents.count, 1, "same episode transition must not duplicate")
        XCTAssertEqual(model.notices.filter { $0.kind == .warning }.count, 1)
    }

    func testGapAndDroppedCountersProduceOnce() throws {
        var bundle = try fixture()
        var model = ViewerModel()
        model.apply(status: bundle.status, processes: bundle.processes)
        bundle.status.coverage.journalDropped = 4
        model.apply(status: bundle.status, processes: bundle.processes)
        XCTAssertEqual(model.notices.filter { $0.kind == .gap }.count, 1)
        model.apply(status: bundle.status, processes: bundle.processes)
        XCTAssertEqual(model.notices.filter { $0.kind == .gap }.count, 1)
    }

    func testExplainFailureReplacesOldEvidenceUntilReselection() throws {
        let bundle = try fixture()
        var model = ViewerModel()
        model.select(pid: 4242)
        model.setExplain(bundle.processes[0], for: 4242)
        model.setExplainFailure("pid 4242 is not currently observed", for: 4242)
        XCTAssertNil(model.explain[4242])
        XCTAssertEqual(model.explainFailure, "pid 4242 is not currently observed")
        model.setExplainFailure("late reply", for: 7)
        XCTAssertEqual(model.explainFailure, "pid 4242 is not currently observed", "a reply for another selection is ignored")
        model.select(pid: 900)
        XCTAssertNil(model.explainFailure)
    }

    func testFixtureSourceExplainRejectsAbsentPid() throws {
        let source = FixtureAwarenessSource(bundle: try fixture())
        XCTAssertThrowsError(try source.explain(pid: 999_999))
    }
}
