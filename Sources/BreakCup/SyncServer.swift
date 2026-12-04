import BreakCupCore
import Darwin
import Foundation
import Network

/// 两台电脑同步时 Mac 这一侧：在 47631 端口等 Windows 每秒发来自己的状态，回一份本机状态。
/// 只接 Tailscale 地址（100.64.0.0/10、fd7a:115c:a1e0::/48）和本机回环来的连接，口令不对一律拒绝。
/// Windows 那边不开任何入站端口，也就不用动 Windows 防火墙。
final class SyncServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "breakcup.sync")
    private let lock = NSLock()
    private var listener: NWListener?
    private var token = ""
    private var localState = Data()
    private var latest: (state: PeerState, receivedAt: Date)?
    private var failure: String?

    var isRunning: Bool { lock.withLock { listener != nil } }

    /// 监听失败的原因（端口被占用等），正常时为 nil
    var lastFailure: String? { lock.withLock { failure } }

    func start(token: String) {
        lock.withLock { self.token = token }
        guard !isRunning else { return }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        guard let port = NWEndpoint.Port(rawValue: PeerWire.defaultPort),
              let listener = try? NWListener(using: parameters, on: port) else {
            setFailure("无法在 \(PeerWire.defaultPort) 端口监听")
            return
        }
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.setFailure(nil)
                Log.write("同步：在 \(PeerWire.defaultPort) 端口等另一台电脑连接")
            case let .failed(error):
                self?.setFailure("监听失败：\(error.localizedDescription)")
                Log.write("同步：监听失败 \(error.localizedDescription)")
                self?.stop()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        lock.withLock { self.listener = listener }
        listener.start(queue: queue)
    }

    func stop() {
        let current = lock.withLock { () -> NWListener? in
            let current = listener
            listener = nil
            latest = nil
            return current
        }
        current?.cancel()
    }

    /// 每次 tick 后更新，有请求来时原样回给对方
    func publish(_ state: Data) {
        lock.withLock { localState = state }
    }

    /// 最近一次收到的对方状态和收到的时刻
    func latestPeer() -> (state: PeerState, receivedAt: Date)? {
        lock.withLock { latest }
    }

    private func setFailure(_ message: String?) {
        lock.withLock { failure = message }
    }

    // MARK: - 连接

    private func accept(_ connection: NWConnection) {
        guard Self.isAllowed(connection.endpoint) else {
            connection.cancel()
            return
        }
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
        // 对方卡住不发完也不能一直占着
        queue.asyncAfter(deadline: .now() + 5) { connection.cancel() }
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if error != nil || buffer.count > 65_536 {
                connection.cancel()
                return
            }
            if let request = HTTPRequest(buffer) {
                self.respond(to: request, on: connection)
            } else if isComplete {
                connection.cancel()
            } else {
                self.receive(on: connection, buffer: buffer)
            }
        }
    }

    private func respond(to request: HTTPRequest, on connection: NWConnection) {
        let (status, body): (String, Data)
        let expected = lock.withLock { token }
        if request.method != "POST" || request.path != PeerWire.path {
            (status, body) = ("404 Not Found", Data())
        } else if expected.isEmpty || request.headers[PeerWire.tokenHeader.lowercased()] != expected {
            (status, body) = ("401 Unauthorized", Data())
        } else if let state = PeerWire.decode(request.body) {
            let reply = lock.withLock { () -> Data in
                latest = (state, Date())
                return localState
            }
            (status, body) = ("200 OK", reply)
        } else {
            (status, body) = ("400 Bad Request", Data())
        }
        var response = Data("HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
    }

    static func isAllowed(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case let .ipv4(address):
            return isTailscaleOrLoopback(address)
        case let .ipv6(address):
            if address.isLoopback { return true }
            if let mapped = address.asIPv4 { return isTailscaleOrLoopback(mapped) }
            let bytes = [UInt8](address.rawValue)
            return bytes.count == 16 && bytes[0..<6] == [0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0]
        default:
            return false
        }
    }

    private static func isTailscaleOrLoopback(_ address: IPv4Address) -> Bool {
        let bytes = [UInt8](address.rawValue)
        guard bytes.count == 4 else { return false }
        return bytes[0] == 127 || (bytes[0] == 100 && bytes[1] & 0xC0 == 64)
    }

    /// 本机的 Tailscale IPv4 地址，面板上提示 Windows 该连哪里
    static func tailscaleAddress() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let sockaddr = pointer.pointee.ifa_addr, sockaddr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let address = sockaddr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            let value = UInt32(bigEndian: address.s_addr)
            if value >> 24 == 100, (value >> 16) & 0xC0 == 64 {
                return "\(value >> 24).\((value >> 16) & 0xFF).\((value >> 8) & 0xFF).\(value & 0xFF)"
            }
        }
        return nil
    }
}

/// 只够解析同步请求的最小 HTTP/1.1 请求：请求行、头部、按 Content-Length 取正文。数据没收全时返回 nil。
struct HTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data

    init?(_ data: Data) {
        let separator = Data("\r\n\r\n".utf8)
        guard let end = data.range(of: separator),
              let head = String(data: data[data.startIndex..<end.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = end.upperBound
        guard length >= 0, data.distance(from: bodyStart, to: data.endIndex) >= length else { return nil }
        method = String(requestLine[0])
        path = String(requestLine[1])
        self.headers = headers
        body = data[bodyStart..<data.index(bodyStart, offsetBy: length)]
    }
}
