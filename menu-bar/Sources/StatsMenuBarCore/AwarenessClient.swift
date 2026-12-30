import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct AwarenessRequest: Codable, Sendable {
    public var version: UInt32 = 1
    public var op: String
    public var pid: UInt32?
}

public enum AwarenessClientError: Error, LocalizedError, Equatable {
    case unavailable(String)
    case rejected(String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let message): return message
        case .rejected(let message): return message
        case .invalidResponse(let message): return message
        }
    }
}

public protocol AwarenessSource: Sendable {
    func fetchStatus() throws -> StatusSnapshot
    func fetchProcesses() throws -> [ProcessView]
    func explain(pid: UInt32) throws -> ProcessView
}

public struct LiveAwarenessSource: AwarenessSource {
    public var socketPath: String

    public init(socketPath: String) {
        self.socketPath = socketPath
    }

    public static func defaultSocketPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let runtime = environment["XDG_RUNTIME_DIR"], runtime.hasPrefix("/"), !runtime.isEmpty {
            return runtime + "/stats/awareness-v1.sock"
        }
        let home = environment["HOME"] ?? NSHomeDirectory()
        return home + "/.local/state/stats/awareness-v1.sock"
    }

    public func call(_ request: AwarenessRequest) throws -> ResponseEnvelope {
        let path = socketPath
        if path.utf8.count >= MemoryLayout<sockaddr_un>.size - MemoryLayout<UInt16>.size {
            throw AwarenessClientError.unavailable("socket path is too long")
        }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw AwarenessClientError.unavailable("cannot create socket: \(String(cString: strerror(errno)))")
        }
        defer { close(descriptor) }

        #if canImport(Darwin)
        var noSignal: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        #endif
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8CString)
        _ = withUnsafeMutablePointer(to: &address.sun_path) { sunPath in
            sunPath.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { pointer in
                pathBytes.withUnsafeBufferPointer { buffer in
                    memcpy(pointer, buffer.baseAddress!, pathBytes.count)
                }
            }
        }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connected = withUnsafePointer(to: &address) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketPointer in
                connect(descriptor, socketPointer, length)
            }
        }
        guard connected == 0 else {
            throw AwarenessClientError.unavailable("awareness service unavailable: \(String(cString: strerror(errno)))")
        }

        var line = try AwarenessDecoding.encoder().encode(request)
        line.append(0x0a)
        let sent = line.withUnsafeBytes { buffer -> Int in
            var offset = 0
            while offset < buffer.count {
                let written = write(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if written <= 0 { return -1 }
                offset += written
            }
            return offset
        }
        guard sent == line.count else {
            throw AwarenessClientError.unavailable("awareness service write failed")
        }

        var response = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let limit = 1 << 20
        while response.count <= limit {
            let got = read(descriptor, &chunk, chunk.count)
            if got > 0 {
                response.append(chunk, count: got)
                if let newline = response.firstIndex(of: 0x0a) {
                    response = response.prefix(upTo: newline)
                    break
                }
            } else if got == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw AwarenessClientError.unavailable("awareness service read failed: \(String(cString: strerror(errno)))")
            }
        }
        guard !response.isEmpty, response.count <= limit else {
            throw AwarenessClientError.invalidResponse("empty or oversized response")
        }
        do {
            let envelope = try AwarenessDecoding.decoder().decode(ResponseEnvelope.self, from: response)
            guard envelope.ok else {
                throw AwarenessClientError.rejected(envelope.error ?? "request rejected")
            }
            return envelope
        } catch let error as AwarenessClientError {
            throw error
        } catch {
            throw AwarenessClientError.invalidResponse("invalid awareness response: \(error)")
        }
    }

    public func fetchStatus() throws -> StatusSnapshot {
        let response = try call(AwarenessRequest(op: "status"))
        guard let status = response.status else {
            throw AwarenessClientError.invalidResponse("status response is missing status")
        }
        return status
    }

    public func fetchProcesses() throws -> [ProcessView] {
        let response = try call(AwarenessRequest(op: "ps"))
        guard let processes = response.processes else {
            throw AwarenessClientError.invalidResponse("ps response is missing processes")
        }
        return processes
    }

    public func explain(pid: UInt32) throws -> ProcessView {
        let response = try call(AwarenessRequest(op: "explain", pid: pid))
        guard let process = response.processes?.first else {
            throw AwarenessClientError.invalidResponse("explain response is missing process")
        }
        return process
    }
}

public struct FixtureAwarenessSource: AwarenessSource {
    public var bundle: FixtureBundle

    public init(bundle: FixtureBundle) {
        self.bundle = bundle
    }

    public init(path: String) throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        self.bundle = try AwarenessDecoding.decoder().decode(FixtureBundle.self, from: data)
    }

    public func fetchStatus() throws -> StatusSnapshot { bundle.status }

    public func fetchProcesses() throws -> [ProcessView] { bundle.processes }

    public func explain(pid: UInt32) throws -> ProcessView {
        if let found = bundle.explain?.first(where: { $0.key.pid == pid }) { return found }
        if let found = bundle.processes.first(where: { $0.key.pid == pid }) { return found }
        throw AwarenessClientError.rejected("pid \(pid) is not currently observed")
    }
}
