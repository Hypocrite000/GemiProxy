import Foundation
import Darwin

struct DaemonStatus: Codable {
    let ok: Bool
    let error: String?
    let enabled: Bool
    let upstream_mode: String
    let resolved_upstream: String?
    let fake_ip_cidr: String?
    let domains: [String]
    let active_connections: Int
    let total_connections: UInt64
    let recent_logs: [String]
}

enum IPCClient {
    static let socketPath = "/var/run/gemiproxyd.sock"

    static func send(payload: [String: Any]) -> Result<DaemonStatus, Error> {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return .failure(NSError(domain: "GemiProxy.IPC", code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "socket() failed"
            ]))
        }
        defer { close(fd) }

        // 3-second read/write timeout so UI never hangs
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            return .failure(NSError(domain: "GemiProxy.IPC", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Socket path too long"
            ]))
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            for (i, b) in pathBytes.enumerated() {
                rawBuf[i] = UInt8(bitPattern: b)
            }
        }

        let connectRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectRes == 0 else {
            return .failure(NSError(domain: "GemiProxy.IPC", code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "后台服务未运行或未安装"
            ]))
        }

        guard var jsonData = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            return .failure(NSError(domain: "GemiProxy.IPC", code: -2, userInfo: [
                NSLocalizedDescriptionKey: "JSON encode failed"
            ]))
        }
        jsonData.append(0x0A) // '\n'

        let sent = jsonData.withUnsafeBytes { rawBuf -> Int in
            guard let base = rawBuf.baseAddress else { return -1 }
            return write(fd, base, jsonData.count)
        }
        guard sent == jsonData.count else {
            return .failure(NSError(domain: "GemiProxy.IPC", code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "Failed to write IPC command"
            ]))
        }

        var responseData = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            responseData.append(contentsOf: chunk[0..<n])
            if responseData.contains(0x0A) { break }
        }

        guard !responseData.isEmpty else {
            return .failure(NSError(domain: "GemiProxy.IPC", code: -3, userInfo: [
                NSLocalizedDescriptionKey: "Empty response from daemon"
            ]))
        }

        do {
            let status = try JSONDecoder().decode(DaemonStatus.self, from: responseData)
            return .success(status)
        } catch {
            return .failure(error)
        }
    }

    static func status() -> DaemonStatus? {
        if case .success(let s) = send(payload: ["cmd": "status"]) {
            return s
        }
        return nil
    }

    static func enable(upstream: String, domains: [String]) -> Result<DaemonStatus, Error> {
        send(payload: [
            "cmd": "enable",
            "upstream": upstream,
            "domains": domains,
        ])
    }

    static func disable() -> Result<DaemonStatus, Error> {
        send(payload: ["cmd": "disable"])
    }

    static func setConfig(upstream: String, domains: [String]) -> Result<DaemonStatus, Error> {
        send(payload: [
            "cmd": "set_config",
            "upstream": upstream,
            "domains": domains,
        ])
    }
}
