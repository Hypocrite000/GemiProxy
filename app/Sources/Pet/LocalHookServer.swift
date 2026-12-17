import Darwin
import Foundation

/// Minimal zero-dependency HTTP/1.1 server over a user-private POSIX Unix Domain Socket.
/// Replies `200 OK {}` to `POST /hook` immediately (< 2 ms) before asynchronous JSON decoding.
final class LocalHookServer {
    enum ServerError: LocalizedError {
        case socketPathTooLong(String)
        case directoryCreationFailed(String)
        case alreadyRunning(String)
        case pathOccupiedByNonSocket(String)
        case syscallFailed(String, Int32)

        var errorDescription: String? {
            switch self {
            case .socketPathTooLong(let path):
                return "Unix Socket 路径过长（超过 sun_path 限制）：\(path)"
            case .directoryCreationFailed(let path):
                return "无法创建 Socket 目录：\(path)"
            case .alreadyRunning(let path):
                return "已有另一个 GemiProxy 实例正在监听：\(path)"
            case .pathOccupiedByNonSocket(let path):
                return "目标路径被非 Socket 文件占用，已拒绝覆盖：\(path)"
            case .syscallFailed(let name, let code):
                return "\(name) 失败（errno=\(code): \(String(cString: strerror(code)))）"
            }
        }
    }

    static let maxRequestBytes = 256 * 1024 // 256 KB cap per hook request
    static let maxSunPathBytes = 100        // Safe margin below macOS 104-byte sun_path limit

    let socketPath: String
    var onHookPayload: ((Data) -> Void)?
    var healthProvider: (() -> [String: Any])?

    private let acceptQueue = DispatchQueue(label: "com.gemiproxy.pet.hookserver.accept", qos: .userInitiated)
    private let clientQueue = DispatchQueue(
        label: "com.gemiproxy.pet.hookserver.client",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var ownsSocketFile = false
    private(set) var isRunning = false

    init(socketPath: String = LocalHookServer.defaultSocketPath()) {
        self.socketPath = socketPath
    }

    deinit {
        stop()
    }

    /// Computes the user-private socket path, falling back to `/tmp/gemiproxy-<uid>/pet.sock`
    /// if the primary path approaches macOS's 104-byte `sun_path` limit.
    static func defaultSocketPath() -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let primary = "\(home)/Library/Caches/com.gemiproxy.app/pet.sock"
        if primary.utf8.count < maxSunPathBytes {
            return primary
        }
        return "/tmp/gemiproxy-\(getuid())/pet.sock"
    }

    func start() throws {
        guard !isRunning else { return }

        guard socketPath.utf8.count < Self.maxSunPathBytes else {
            throw ServerError.socketPathTooLong(socketPath)
        }

        let parentDir = (socketPath as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(
                atPath: parentDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            _ = chmod(parentDir, 0o700)
        } catch {
            throw ServerError.directoryCreationFailed(parentDir)
        }

        // Strictly probe existing path: only unlink verified stale sockets (S_IFSOCK + ECONNREFUSED/ENOENT).
        switch Self.probeExistingPath(at: socketPath) {
        case .absent:
            break
        case .staleSocket:
            _ = unlink(socketPath)
        case .activeListener:
            throw ServerError.alreadyRunning(socketPath)
        case .notASocket:
            throw ServerError.pathOccupiedByNonSocket(socketPath)
        case .probeFailed(let err):
            throw ServerError.syscallFailed("connect", err)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw ServerError.syscallFailed("socket", errno)
        }

        var cleanupFD = true
        defer {
            if cleanupFD {
                close(fd)
            }
        }

        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var addr = try Self.makeSockAddrUn(path: socketPath)
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            throw ServerError.syscallFailed("bind", errno)
        }

        _ = chmod(socketPath, 0o600)

        guard listen(fd, 32) == 0 else {
            _ = unlink(socketPath)
            throw ServerError.syscallFailed("listen", errno)
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        source.setCancelHandler { [fd] in
            close(fd)
        }

        cleanupFD = false
        listenFD = fd
        acceptSource = source
        ownsSocketFile = true
        isRunning = true
        source.resume()
    }

    func stop() {
        guard isRunning || listenFD >= 0 else { return }
        isRunning = false

        if let source = acceptSource {
            acceptSource = nil
            listenFD = -1
            source.cancel()
        } else if listenFD >= 0 {
            close(listenFD)
            listenFD = -1
        }

        if ownsSocketFile {
            ownsSocketFile = false
            _ = unlink(socketPath)
        }
    }

    // MARK: - Connection Handling

    private func acceptPendingConnections() {
        guard listenFD >= 0 else { return }
        while true {
            var clientAddr = sockaddr()
            var clientLen = socklen_t(MemoryLayout<sockaddr>.size)
            let clientFD = accept(listenFD, &clientAddr, &clientLen)
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    break
                }
                if errno == EINTR {
                    continue
                }
                break
            }

            clientQueue.async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }

        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        // Ensure blocking mode with short 500ms read/write timeouts and no SIGPIPE.
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 && (flags & O_NONBLOCK) != 0 {
            _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var timeout = timeval(tv_sec: 0, tv_usec: 500_000)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        switch readHTTPRequest(fd: fd) {
        case .payloadTooLarge:
            writeHTTPResponse(fd: fd, status: "413 Payload Too Large", body: Data("{\"error\":\"payload_too_large\"}".utf8))
        case .badRequest:
            writeHTTPResponse(fd: fd, status: "400 Bad Request", body: Data("{\"error\":\"bad_request\"}".utf8))
        case .success(let request):
            route(request: request, fd: fd)
        }
    }

    private struct HTTPRequest {
        let method: String
        let path: String
        let body: Data
    }

    private enum ReadResult {
        case success(HTTPRequest)
        case badRequest
        case payloadTooLarge
    }

    private func readHTTPRequest(fd: Int32) -> ReadResult {
        var buffer = Data()
        buffer.reserveCapacity(4096)
        var chunk = [UInt8](repeating: 0, count: 4096)
        let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n

        var headerEndRange: Range<Data.Index>?
        var expectedContentLength = 0
        var method = ""
        var path = ""

        while true {
            let n = read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                return .badRequest
            }
            if n == 0 {
                break
            }

            if buffer.count + n > Self.maxRequestBytes {
                return .payloadTooLarge
            }
            buffer.append(contentsOf: chunk[0..<n])

            if headerEndRange == nil, let range = buffer.range(of: headerDelimiter) {
                headerEndRange = range
                let headerData = buffer[..<range.lowerBound]
                guard let headerText = String(data: headerData, encoding: .utf8) else {
                    return .badRequest
                }
                let lines = headerText.components(separatedBy: "\r\n")
                guard let requestLine = lines.first else {
                    return .badRequest
                }
                let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
                guard parts.count >= 2 else {
                    return .badRequest
                }
                method = String(parts[0]).uppercased()
                let rawTarget = String(parts[1])
                path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget

                for line in lines.dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        if key == "content-length" {
                            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                            guard let parsed = Int(val), parsed >= 0 else {
                                return .badRequest
                            }
                            if parsed > Self.maxRequestBytes {
                                return .payloadTooLarge
                            }
                            expectedContentLength = parsed
                        }
                    }
                }
            }

            if let range = headerEndRange {
                let bodyLength = buffer.count - range.upperBound
                if bodyLength >= expectedContentLength {
                    let bodyEnd = range.upperBound + expectedContentLength
                    let body = Data(buffer[range.upperBound..<bodyEnd])
                    return .success(HTTPRequest(method: method, path: path, body: body))
                }
            }
        }

        if let range = headerEndRange {
            let bodyLength = buffer.count - range.upperBound
            if bodyLength >= expectedContentLength {
                let bodyEnd = range.upperBound + expectedContentLength
                let body = Data(buffer[range.upperBound..<bodyEnd])
                return .success(HTTPRequest(method: method, path: path, body: body))
            }
        }
        return .badRequest
    }

    private func route(request: HTTPRequest, fd: Int32) {
        switch (request.method, request.path) {
        case ("POST", "/hook"):
            // Reply immediately before dispatching payload so curl exits in < 2 ms.
            writeHTTPResponse(fd: fd, status: "200 OK", body: Data("{}".utf8))
            if !request.body.isEmpty, let callback = onHookPayload {
                let payload = request.body
                callback(payload)
            }
        case ("GET", "/health"):
            let info = healthProvider?() ?? ["ok": true]
            let body = (try? JSONSerialization.data(withJSONObject: info, options: [])) ?? Data("{\"ok\":true}".utf8)
            writeHTTPResponse(fd: fd, status: "200 OK", body: body)
        default:
            writeHTTPResponse(fd: fd, status: "404 Not Found", body: Data("{\"error\":\"not_found\"}".utf8))
        }
    }

    private func writeHTTPResponse(fd: Int32, status: String, body: Data) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(body)

        response.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var totalSent = 0
            while totalSent < response.count {
                let written = write(fd, base.advanced(by: totalSent), response.count - totalSent)
                if written < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if written == 0 { break }
                totalSent += written
            }
        }
    }

    // MARK: - POSIX Helpers

    private enum ExistingPathState {
        case absent
        case staleSocket
        case activeListener
        case notASocket
        case probeFailed(Int32)
    }

    private static func probeExistingPath(at path: String) -> ExistingPathState {
        var st = stat()
        if lstat(path, &st) != 0 {
            return errno == ENOENT ? .absent : .probeFailed(errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFSOCK else {
            return .notASocket
        }

        guard let addr = try? makeSockAddrUn(path: path) else {
            return .probeFailed(ENAMETOOLONG)
        }
        let probeFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard probeFD >= 0 else { return .probeFailed(errno) }
        defer { close(probeFD) }

        _ = fcntl(probeFD, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(probeFD, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(probeFD, F_SETFL, flags | O_NONBLOCK)
        }

        var mutableAddr = addr
        let res = withUnsafePointer(to: &mutableAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(probeFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if res == 0 {
            return .activeListener
        }
        let err = errno
        switch err {
        case ECONNREFUSED, ENOENT:
            return .staleSocket
        case EINPROGRESS, EAGAIN, EWOULDBLOCK:
            return .activeListener
        default:
            return .probeFailed(err)
        }
    }

    private static func makeSockAddrUn(path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard bytes.count <= maxLen else {
            throw ServerError.socketPathTooLong(path)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawPtr in
            rawPtr.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in bytes.enumerated() {
                rawPtr[i] = b
            }
        }
        return addr
    }
}
