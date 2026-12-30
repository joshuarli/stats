import AppKit
import StatsMenuBarCore

/// One poll of the collector. Processes are requested only while the popup is visible.
private struct PollResult: Sendable {
    let status: StatusSnapshot
    let processes: [ProcessView]
    let explained: Result<ProcessView, Error>?
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let source: AwarenessSource
    private var model = ViewerModel()
    private var statusItem: NSStatusItem!
    private var statusView: PressureStatusItemView!
    private var panel: NSPanel?
    private var popup: StatsPopupView?
    private var timer: DispatchSourceTimer?
    private var refreshInFlight = false
    private var pendingRefresh = false
    private var refreshGeneration: UInt64 = 0
    private var explainPid: UInt32?
    private var lastWarningBanner: String?
    private let queue = DispatchQueue(label: "stats-menu-bar.refresh", qos: .utility)

    init(source: AwarenessSource) {
        self.source = source
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: 62)
        if let button = statusItem.button {
            statusView = PressureStatusItemView(frame: CGRect(x: 0, y: 2, width: 62, height: NSStatusBar.system.thickness - 4))
            statusView.update(freshness: .unknown, ageMs: nil, paused: false)
            button.addSubview(statusView)
            button.action = #selector(statusItemClicked(_:))
            button.target = self
            button.sendAction(on: .leftMouseUp)
        }

        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(systemDidWake), name: NSWorkspace.didWakeNotification, object: nil)
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.closePanel() }
        }

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .seconds(2), leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in self?.requestRefresh() }
        timer.resume()
        self.timer = timer
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.cancel()
        timer = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func systemDidWake(_ notification: Notification) {
        requestRefresh()
    }

    private func requestRefresh() {
        guard !model.paused else { return }
        if refreshInFlight {
            pendingRefresh = true
            return
        }
        refreshInFlight = true
        let generation = refreshGeneration
        let source = self.source
        let popupVisible = panel?.isVisible ?? false
        let explainPid = popupVisible ? self.explainPid : nil
        let now = UInt64(max(0, Date().timeIntervalSince1970 * 1000))
        queue.async { [weak self] in
            let result: Result<PollResult, Error>
            do {
                let status = try source.fetchStatus()
                let processes = popupVisible ? try source.fetchProcesses() : []
                let explained = explainPid.map { pid in Result { try source.explain(pid: pid) } }
                result = .success(PollResult(status: status, processes: processes, explained: explained))
            } catch {
                result = .failure(error)
            }
            Task { @MainActor [weak self] in
                self?.finishRefresh(result, generation: generation, explainPid: explainPid, now: now)
            }
        }
    }

    private func finishRefresh(_ result: Result<PollResult, Error>, generation: UInt64, explainPid: UInt32?, now: UInt64) {
        refreshInFlight = false
        guard generation == refreshGeneration else {
            if pendingRefresh { pendingRefresh = false; requestRefresh() }
            return
        }
        switch result {
        case .success(let poll):
            model.apply(status: poll.status, processes: poll.processes)
            if let pid = explainPid, pid == model.selectedPid {
                switch poll.explained {
                case .success(let process): model.setExplain(process, for: pid)
                case .failure(let error): model.setExplainFailure(error.localizedDescription, for: pid)
                case nil: break
                }
            }
            lastWarningBanner = model.activeWarnings.first.map { warning in
                "\(warning.severity.uppercased()) \(warning.rule): \(Format.warningLines(warning).first ?? warning.transition)"
            }
        case .failure(let error):
            model.applyFailure(error.localizedDescription, nowWallMs: now)
        }
        render()
        if pendingRefresh && !model.paused {
            pendingRefresh = false
            requestRefresh()
        }
    }

    private func render() {
        statusView.update(freshness: model.freshness, ageMs: model.statusAgeMs, paused: model.paused)
        popup?.update(model: model, warning: lastWarningBanner)
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        if let panel, panel.isVisible {
            closePanel()
            return
        }
        let panel = ensurePanel()
        render()
        if let window = sender.window, let screen = window.screen ?? NSScreen.main {
            let rect = window.convertToScreen(sender.convert(sender.bounds, to: nil))
            let size = panel.frame.size
            var x = rect.minX
            var y = rect.minY - size.height - 2
            if x + size.width > screen.visibleFrame.maxX { x = screen.visibleFrame.maxX - size.width }
            if y < screen.visibleFrame.minY { y = rect.maxY + 2 }
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }
        panel.makeKeyAndOrderFront(nil)
        requestRefresh()
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let content = StatsPopupView(frame: NSRect(x: 0, y: 0, width: 440, height: 716))
        content.onPause = { [weak self] in
            guard let self else { return }
            self.model.setPaused(!self.model.paused)
            self.refreshGeneration &+= 1
            self.pendingRefresh = false
            self.render()
            if !self.model.paused { self.requestRefresh() }
        }
        content.onRefresh = { [weak self] in self?.requestRefresh() }
        content.onQuit = { NSApp.terminate(nil) }
        content.onGrouping = { [weak self] grouping in
            self?.model.setGrouping(grouping)
            self?.render()
        }
        content.onSelectProcess = { [weak self] pid in
            guard let self else { return }
            self.model.select(pid: pid)
            self.explainPid = pid
            if let pid { self.model.clearExplain(pid: pid) }
            self.render()
            if pid != nil { self.requestRefresh() }
        }
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 716),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.contentView = content
        self.panel = panel
        self.popup = content
        return panel
    }

    private func closePanel() {
        panel?.orderOut(nil)
    }
}
