import AppKit
import StatsMenuBarCore

let version = "stats-menu-bar 0.1.0"

func helpText() -> String {
    """
    \(version)

    Lightweight AppKit menu-bar viewer for the Stats awareness local socket.
    It reads the same socket as `stats status` and `stats ps` and never samples
    system metrics itself.

    usage: stats-menu-bar [--help] [--version] [--socket PATH] [--fixture FILE] [--once | --capture PNG]

    options:
      --help          show this help and exit
      --version       show version and exit
      --socket PATH   awareness Unix socket (default: $XDG_RUNTIME_DIR/stats/awareness-v1.sock
                      or $HOME/.local/state/stats/awareness-v1.sock)
      --fixture FILE  read a deterministic fixture JSON instead of the live socket
      --once          with --fixture, print the rendered summary and exit
      --capture PNG   with --fixture, write the rendered popup to a PNG and exit
    """
}

func fixtureSummary(_ source: FixtureAwarenessSource) throws -> String {
    let status = try source.fetchStatus()
    let processes = try source.fetchProcesses()
    var model = ViewerModel()
    let now = status.wallMs
    model.apply(status: status, processes: processes, nowWallMs: now)
    var lines = [Format.pressureSummary(status)]
    if !status.activeWarnings.isEmpty {
        lines.append("")
        for warning in status.activeWarnings {
            lines.append(contentsOf: Format.warningLines(warning))
        }
    } else {
        lines.append("No active warnings.")
    }
    lines.append("")
    lines.append("Groups (\(model.grouping.title)):")
    for group in model.groups {
        lines.append("  \(group.name): \(group.count) processes, \(Format.bytes(group.totalBytes)), \(group.cpuPercent)% CPU")
    }
    lines.append("")
    lines.append("Processes:")
    for process in processes.prefix(12) {
        lines.append("  \(Format.processLine(process))")
    }
    if let first = processes.first {
        let explained = try source.explain(pid: first.key.pid)
        lines.append("")
        lines.append(contentsOf: Format.explainLines(explained))
    }
    return lines.joined(separator: "\n") + "\n"
}

@MainActor
func capturePopup(_ source: FixtureAwarenessSource, to path: String) throws {
    let status = try source.fetchStatus()
    let processes = try source.fetchProcesses()
    var model = ViewerModel()
    model.apply(status: status, processes: processes, nowWallMs: status.wallMs)
    if let first = processes.first {
        model.select(pid: first.key.pid)
        model.setExplain(try source.explain(pid: first.key.pid), for: first.key.pid)
    }
    let view = StatsPopupView(frame: NSRect(x: 0, y: 0, width: 440, height: 716))
    let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = view
    view.update(model: model, warning: nil)
    view.layoutSubtreeIfNeeded()
    guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
        throw CocoaError(.fileWriteUnknown)
    }
    view.cacheDisplay(in: view.bounds, to: bitmap)
    guard let png = bitmap.representation(using: .png, properties: [:]) else {
        throw CocoaError(.fileWriteUnknown)
    }
    try png.write(to: URL(fileURLWithPath: path))
}

var arguments = Array(CommandLine.arguments.dropFirst())
var socketPath = LiveAwarenessSource.defaultSocketPath()
var fixturePath: String?
var once = false
var capturePath: String?
while let argument = arguments.first {
    arguments.removeFirst()
    switch argument {
    case "--help", "-h":
        FileHandle.standardOutput.write(Data(helpText().utf8))
        exit(0)
    case "--version":
        print(version)
        exit(0)
    case "--once":
        once = true
    case "--socket":
        guard let value = arguments.first else {
            FileHandle.standardError.write(Data("stats-menu-bar: --socket needs a path\n".utf8))
            exit(2)
        }
        arguments.removeFirst()
        socketPath = value
    case "--capture":
        guard let value = arguments.first else {
            FileHandle.standardError.write(Data("stats-menu-bar: --capture needs a file\n".utf8))
            exit(2)
        }
        arguments.removeFirst()
        capturePath = value
    case "--fixture":
        guard let value = arguments.first else {
            FileHandle.standardError.write(Data("stats-menu-bar: --fixture needs a file\n".utf8))
            exit(2)
        }
        arguments.removeFirst()
        fixturePath = value
    default:
        FileHandle.standardError.write(Data("stats-menu-bar: unknown argument \(argument)\n".utf8))
        exit(2)
    }
}

if (once || capturePath != nil) && fixturePath == nil {
    FileHandle.standardError.write(Data("stats-menu-bar: --once and --capture need --fixture\n".utf8))
    exit(2)
}

let source: AwarenessSource
do {
    if let fixturePath {
        let fixture = try FixtureAwarenessSource(path: fixturePath)
        source = fixture
        if once {
            FileHandle.standardOutput.write(Data(try fixtureSummary(fixture).utf8))
            exit(0)
        }
        if let capturePath {
            try MainActor.assumeIsolated { try capturePopup(fixture, to: capturePath) }
            exit(0)
        }
    } else {
        source = LiveAwarenessSource(socketPath: socketPath)
    }
} catch {
    FileHandle.standardError.write(Data("stats-menu-bar: \(error.localizedDescription)\n".utf8))
    exit(1)
}

@MainActor
func runApplication() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate(source: source)
    app.delegate = delegate
    app.run()
}

MainActor.assumeIsolated {
    runApplication()
}
