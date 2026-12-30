import AppKit
import StatsMenuBarCore

final class StatsPopupView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    var onPause: (() -> Void)?
    var onRefresh: (() -> Void)?
    var onQuit: (() -> Void)?
    var onGrouping: ((Grouping) -> Void)?
    var onSelectProcess: ((UInt32?) -> Void)?

    private let width: CGFloat = 440
    private let pressureLabel = NSTextField(labelWithString: "Waiting for awareness collector")
    private let pressureDetail = NSTextField(labelWithString: "No snapshot yet")
    private let bannerLabel = NSTextField(labelWithString: "")
    private let statusText = NSTextView()
    private let warningsText = NSTextView()
    private let historyChart = HistoryChartView(frame: .zero)
    private let groupSummary = NSTextField(labelWithString: "")
    private let groupControl = NSSegmentedControl(labels: ["Agent", "Repo"], trackingMode: .selectOne, target: nil, action: nil)
    private let processTable = NSTableView()
    private let explainText = NSTextView()
    private let footerLabel = NSTextField(labelWithString: "")
    private let pauseButton = NSButton(title: "Pause", target: nil, action: nil)
    private let refreshButton = NSButton(title: "Refresh", target: nil, action: nil)
    private let quitButton = NSButton(title: "Quit", target: nil, action: nil)
    private var rows: [ProcessView] = []
    private var selectedPid: UInt32?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        layer?.cornerRadius = 10
        build()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
        ])

        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        pressureLabel.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        pressureDetail.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        pressureDetail.textColor = .secondaryLabelColor
        header.addArrangedSubview(pressureLabel)
        header.addArrangedSubview(pressureDetail)
        stack.addArrangedSubview(header)

        bannerLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        bannerLabel.textColor = .systemOrange
        bannerLabel.isEditable = false
        bannerLabel.isBordered = false
        bannerLabel.drawsBackground = false
        bannerLabel.maximumNumberOfLines = 2
        stack.addArrangedSubview(bannerLabel)

        let statusScroll = NSScrollView()
        statusScroll.documentView = statusText
        statusScroll.hasVerticalScroller = true
        statusScroll.drawsBackground = false
        statusScroll.translatesAutoresizingMaskIntoConstraints = false
        statusScroll.heightAnchor.constraint(equalToConstant: 74).isActive = true
        statusScroll.widthAnchor.constraint(equalToConstant: width - 20).isActive = true
        statusText.isEditable = false
        statusText.isSelectable = true
        statusText.drawsBackground = false
        statusText.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        statusText.autoresizingMask = [.width]
        stack.addArrangedSubview(statusScroll)

        let warningHeader = NSTextField(labelWithString: "Warnings")
        warningHeader.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        warningHeader.textColor = .secondaryLabelColor
        stack.addArrangedSubview(warningHeader)
        let warningScroll = NSScrollView()
        warningScroll.documentView = warningsText
        warningScroll.hasVerticalScroller = true
        warningScroll.drawsBackground = false
        warningScroll.translatesAutoresizingMaskIntoConstraints = false
        warningScroll.heightAnchor.constraint(equalToConstant: 120).isActive = true
        warningScroll.widthAnchor.constraint(equalToConstant: width - 20).isActive = true
        warningsText.isEditable = false
        warningsText.isSelectable = true
        warningsText.drawsBackground = false
        warningsText.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        warningsText.autoresizingMask = [.width]
        stack.addArrangedSubview(warningScroll)

        let historyHeader = NSTextField(labelWithString: "History")
        historyHeader.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        historyHeader.textColor = .secondaryLabelColor
        stack.addArrangedSubview(historyHeader)
        historyChart.translatesAutoresizingMaskIntoConstraints = false
        historyChart.heightAnchor.constraint(equalToConstant: 64).isActive = true
        historyChart.widthAnchor.constraint(equalToConstant: width - 20).isActive = true
        stack.addArrangedSubview(historyChart)

        let groupRow = NSStackView()
        groupRow.orientation = .horizontal
        groupRow.alignment = .centerY
        groupControl.selectedSegment = 0
        groupControl.target = self
        groupControl.action = #selector(groupChanged)
        groupSummary.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        groupSummary.lineBreakMode = .byTruncatingTail
        groupSummary.maximumNumberOfLines = 2
        groupSummary.isEditable = false
        groupSummary.isBordered = false
        groupSummary.drawsBackground = false
        groupSummary.widthAnchor.constraint(equalToConstant: width - 190).isActive = true
        groupRow.addArrangedSubview(groupControl)
        groupRow.addArrangedSubview(groupSummary)
        stack.addArrangedSubview(groupRow)

        let tableScroll = NSScrollView()
        tableScroll.translatesAutoresizingMaskIntoConstraints = false
        tableScroll.hasVerticalScroller = true
        tableScroll.heightAnchor.constraint(equalToConstant: 150).isActive = true
        tableScroll.widthAnchor.constraint(equalToConstant: width - 20).isActive = true
        processTable.usesAlternatingRowBackgroundColors = true
        processTable.rowHeight = 18
        processTable.headerView = NSTableHeaderView()
        processTable.addTableColumn(column("name", title: "Process", width: 130))
        processTable.addTableColumn(column("memory", title: "Memory", width: 85))
        processTable.addTableColumn(column("cpu", title: "CPU", width: 50))
        processTable.addTableColumn(column("owner", title: "Owner / attribution", width: 150))
        processTable.dataSource = self
        processTable.delegate = self
        processTable.target = self
        processTable.action = #selector(rowSelected)
        tableScroll.documentView = processTable
        stack.addArrangedSubview(tableScroll)

        let explainScroll = NSScrollView()
        explainScroll.documentView = explainText
        explainScroll.hasVerticalScroller = true
        explainScroll.drawsBackground = false
        explainScroll.translatesAutoresizingMaskIntoConstraints = false
        explainScroll.heightAnchor.constraint(equalToConstant: 96).isActive = true
        explainScroll.widthAnchor.constraint(equalToConstant: width - 20).isActive = true
        explainText.isEditable = false
        explainText.isSelectable = true
        explainText.drawsBackground = false
        explainText.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        explainText.string = "Select a process row to load stats explain evidence."
        explainText.autoresizingMask = [.width]
        stack.addArrangedSubview(explainScroll)

        let controls = NSStackView()
        controls.orientation = .horizontal
        controls.spacing = 8
        pauseButton.target = self
        pauseButton.action = #selector(pauseClicked)
        refreshButton.target = self
        refreshButton.action = #selector(refreshClicked)
        quitButton.target = self
        quitButton.action = #selector(quitClicked)
        controls.addArrangedSubview(pauseButton)
        controls.addArrangedSubview(refreshButton)
        controls.addArrangedSubview(quitButton)
        stack.addArrangedSubview(controls)

        footerLabel.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
        footerLabel.textColor = .secondaryLabelColor
        footerLabel.lineBreakMode = .byTruncatingMiddle
        footerLabel.widthAnchor.constraint(equalToConstant: width - 20).isActive = true
        stack.addArrangedSubview(footerLabel)
    }

    private func column(_ identifier: String, title: String, width: CGFloat) -> NSTableColumn {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(identifier))
        column.title = title
        column.width = width
        return column
    }

    func update(model: ViewerModel, warning: String?) {
        if let status = model.status {
            pressureLabel.stringValue = "Memory pressure: \(status.pressure.level.uppercased())"
            pressureDetail.stringValue = "sample age \(Format.ageMs(status.pressure.ageMs))"
        } else {
            pressureLabel.stringValue = "Waiting for awareness collector"
            pressureDetail.stringValue = model.disconnectedMessage ?? "No snapshot"
        }

        var banners: [String] = []
        if let warning { banners.append(warning) }
        if model.paused { banners.append("Paused — collector and agents continue unaffected.") }
        if let disconnected = model.disconnectedMessage { banners.append("Disconnected: \(disconnected)") }
        if let status = model.status, model.isStale(status), model.disconnectedMessage == nil {
            banners.append("STALE evidence — showing last sample age \(Format.ageMs(status.pressure.ageMs)); not healthy.")
        }
        bannerLabel.stringValue = banners.joined(separator: "\n")

        if let status = model.status {
            var statusLines = [Format.pressureSummary(status)]
            if !model.notices.isEmpty {
                statusLines.append("")
                statusLines.append("Recent viewer notices:")
                statusLines.append(contentsOf: model.notices.suffix(4).map { "  \($0.text)" })
            }
            statusText.string = statusLines.joined(separator: "\n")
        } else {
            statusText.string = "No recent evidence. Last error: \(model.disconnectedMessage ?? "none")"
        }

        if model.activeWarnings.isEmpty {
            let events = model.warningEvents.suffix(4)
            if events.isEmpty {
                warningsText.string = model.status == nil ? "No evidence yet." : "No active warnings."
            } else {
                warningsText.string = events.map { "\($0.severity) \($0.rule) \($0.transition) seq \($0.sequence)" }.joined(separator: "\n")
            }
        } else {
            warningsText.string = model.activeWarnings.map { Format.warningLines($0).joined(separator: "\n") }.joined(separator: "\n\n")
        }

        historyChart.points = model.history
        groupControl.selectedSegment = model.grouping == .agent ? 0 : 1
        let groups = model.groups.prefix(5).map { "\($0.name): \($0.count) proc, \(Format.bytes($0.totalBytes)), \($0.cpuPercent)% CPU" }
        groupSummary.stringValue = groups.isEmpty ? "no observed processes" : groups.joined(separator: " | ")

        rows = model.processes.sorted { ($0.footprintBytes ?? $0.residentBytes ?? 0) > ($1.footprintBytes ?? $1.residentBytes ?? 0) }
        selectedPid = model.selectedPid
        processTable.reloadData()
        if let pid = model.selectedPid, let row = rows.firstIndex(where: { $0.key.pid == pid }) {
            processTable.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else {
            processTable.deselectAll(nil)
        }
        if let pid = model.selectedPid {
            if let process = model.explain[pid] {
                explainText.string = Format.explainLines(process).joined(separator: "\n")
            } else if let failure = model.explainFailure {
                explainText.string = "No evidence for pid \(pid): \(failure)"
            } else {
                explainText.string = "Loading stats explain --pid \(pid)…"
            }
        } else {
            explainText.string = "Select a process row to load stats explain evidence."
        }
        pauseButton.title = model.paused ? "Resume" : "Pause"
        let updated = model.history.last.map { Format.ageMs(UInt64(max(0, Int64(Date().timeIntervalSince1970 * 1000) - Int64($0.wallMs)))) } ?? "never"
        footerLabel.stringValue = "Updated \(updated) ago • health \(model.freshness.label) • snapshots \(model.history.count)"
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < rows.count, let tableColumn else { return nil }
        let process = rows[row]
        let cell = NSTextField(labelWithString: "")
        cell.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
        cell.lineBreakMode = .byTruncatingTail
        switch tableColumn.identifier.rawValue {
        case "name": cell.stringValue = "\(process.name) [\(process.key.pid)]"
        case "memory": cell.stringValue = Format.bytes(process.footprintBytes ?? process.residentBytes)
        case "cpu": cell.stringValue = Format.percent(process.cpuPercent)
        case "owner": cell.stringValue = "\(process.owner?.agent ?? process.owner?.runId ?? "unowned") · \(process.attribution)"
        default: cell.stringValue = ""
        }
        return cell
    }

    @objc private func rowSelected() {
        let row = processTable.selectedRow
        onSelectProcess?(row >= 0 && row < rows.count ? rows[row].key.pid : nil)
    }

    @objc private func groupChanged() {
        onGrouping?(groupControl.selectedSegment == 0 ? .agent : .repo)
    }

    @objc private func pauseClicked() { onPause?() }
    @objc private func refreshClicked() { onRefresh?() }
    @objc private func quitClicked() { onQuit?() }
}
