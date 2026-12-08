import BreakCupCore
import Darwin
import Foundation
import Network

/// 两台电脑同步时 Mac 这一侧：在 47631 端口等 Windows 每秒发来自己的状态，回一份本机状态。
/// 只接同一局域网段和本机回环来的连接（不接 Tailscale 等隧道），口令不对一律拒绝。
/// Windows 那边不开任何入站端口，也就不用动 Windows 防火墙。
///
/// macOS 的本地网络权限会拦住没获授权的应用和局域网之间的往来，实测连入站握手都回不去。
/// 所以启动时顺带用 Bonjour 公布并查找 `_breakcup._tcp`：这一步会让系统弹出授权框，
/// 也能从查找的状态里看出权限是不是被拒了，面板上据此提示去系统设置里打开。
final class SyncServer: @unchecked Sendable {
    static let serviceType = "_breakcup._tcp"
    /// dns_sd.h 里的 kDNSServiceErr_PolicyDenied：本地网络权限没开
    private static let policyDenied: Int32 = -65570

    private let queue = DispatchQueue(label: "breakcup.sync")
    private let lock = NSLock()
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var token = ""
    private var localState = Data()
    private var latest: (state: PeerState, receivedAt: Date, address: String)?
    private var failure: String?
    /// nil 表示还没查到结果
    private var denied: Bool?

    var isRunning: Bool { lock.withLock { listener != nil } }

    /// 监听失败的原因（端口被占用等），正常时为 nil
    var lastFailure: String? { lock.withLock { failure } }

    /// 系统没给本地网络权限（被拒或还没点允许）
    var isLocalNetworkDenied: Bool { lock.withLock { denied == true } }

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
        listener.service = NWListener.Service(type: Self.serviceType)
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.setFailure(nil)
                Log.write("同步：在 \(PeerWire.defaultPort) 端口等局域网里的另一台电脑连接")
            case let .failed(error):
                self?.setFailure("监听失败：\(error.localizedDescription)")
                Log.write("同步：监听失败 \(error.localizedDescription)")
                self?.stop()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }

        let browser = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: NWParameters())
        browser.stateUpdateHandler = { [weak self] state in self?.noteBrowser(state) }

        lock.withLock {
            self.listener = listener
            self.browser = browser
        }
        listener.start(queue: queue)
        browser.start(queue: queue)
    }

    func stop() {
        let (current, currentBrowser) = lock.withLock { () -> (NWListener?, NWBrowser?) in
            let pair = (listener, browser)
            listener = nil
            browser = nil
            latest = nil
            denied = nil
            return pair
        }
        current?.cancel()
        currentBrowser?.cancel()
    }

    /// 每次 tick 后更新，有请求来时原样回给对方
    func publish(_ state: Data) {
        lock.withLock { localState = state }
    }

    /// 最近一次收到的对方状态、收到的时刻和对方的地址
    func latestPeer() -> (state: PeerState, receivedAt: Date, address: String)? {
        lock.withLock { latest }
    }

    private func setFailure(_ message: String?) {
        lock.withLock { failure = message }
    }

    /// 查找自己公布的服务：被策略拒绝说明本地网络权限没开；之后用户点了允许，系统会自动重试并转为 ready
    private func noteBrowser(_ state: NWBrowser.State) {
        let isDenied: Bool
        switch state {
        case let .waiting(error), let .failed(error):
            guard case let .dns(code) = error, code == Self.policyDenied else { return }
            isDenied = true
        case .ready:
            isDenied = false
        default:
            return
        }
        let changed = lock.withLock { () -> Bool in
            defer { denied = isDenied }
            return denied != isDenied
        }
        if changed {
            Log.write(isDenied
                ? "同步：本地网络权限没开，局域网里的另一台连不进来（系统设置 › 隐私与安全性 › 本地网络）"
                : "同步：本地网络权限已允许")
        }
    }

    // MARK: - 连接

    private func accept(_ connection: NWConnection) {
        guard Self.isAllowed(connection.endpoint) else {
            connection.cancel()
            return
        }
        let address: String
        if case let .hostPort(host, _) = connection.endpoint {
            address = "\(host)".components(separatedBy: "%").first ?? "\(host)"
        } else {
            address = "\(connection.endpoint)"
        }
        connection.start(queue: queue)
        receive(on: connection, from: address, buffer: Data())
        // 对方卡住不发完也不能一直占着
        queue.asyncAfter(deadline: .now() + 5) { connection.cancel() }
    }

    private func receive(on connection: NWConnection, from address: String, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if error != nil || buffer.count > 65_536 {
                connection.cancel()
                return
            }
            if let request = HTTPRequest(buffer) {
                self.respond(to: request, from: address, on: connection)
            } else if isComplete {
                connection.cancel()
            } else {
                self.receive(on: connection, from: address, buffer: buffer)
            }
        }
    }

    private func respond(to request: HTTPRequest, from address: String, on connection: NWConnection) {
        let (status, body): (String, Data)
        let expected = lock.withLock { token }
        if request.method != "POST" || request.path != PeerWire.path {
            (status, body) = ("404 Not Found", Data())
        } else if expected.isEmpty || request.headers[PeerWire.tokenHeader.lowercased()] != expected {
            (status, body) = ("401 Unauthorized", Data())
        } else if let state = PeerWire.decode(request.body) {
            let reply = lock.withLock { () -> Data in
                latest = (state, Date(), address)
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
        let bytes: [UInt8]
        switch host {
        case let .ipv4(address):
            bytes = [UInt8](address.rawValue)
        case let .ipv6(address):
            bytes = [UInt8](address.rawValue)
        default:
            return false
        }
        return LocalNetwork.isAllowed(bytes, subnets: localSubnets().map(\.subnet))
    }

    // MARK: - 本机网卡

    /// 本机开着的局域网网卡上的地址和掩码；跳过回环和点对点隧道（Tailscale、代理软件的 utun）
    static func localSubnets() -> [(name: String, subnet: LocalNetwork.Subnet)] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var result: [(String, LocalNetwork.Subnet)] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            let flags = Int32(entry.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, flags & IFF_POINTOPOINT == 0,
                  let address = entry.ifa_addr, let netmask = entry.ifa_netmask,
                  let bytes = rawAddress(address), let mask = rawAddress(netmask), bytes.count == mask.count else { continue }
            result.append((String(cString: entry.ifa_name), LocalNetwork.Subnet(address: bytes, mask: mask)))
        }
        return result
    }

    /// 本机的局域网 IPv4 地址，面板上提示 Windows 连哪里；优先有线和 Wi‑Fi（en 开头的网卡）
    static func lanAddress() -> String? {
        let candidates = localSubnets().filter { $0.subnet.address.count == 4 && $0.subnet.address[0] != 169 }
        let chosen = candidates.first { $0.name.hasPrefix("en") } ?? candidates.first
        return chosen.map { $0.subnet.address.map(String.init).joined(separator: ".") }
    }

    private static func rawAddress(_ sockaddr: UnsafeMutablePointer<sockaddr>) -> [UInt8]? {
        switch Int32(sockaddr.pointee.sa_family) {
        case AF_INET:
            return sockaddr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
                withUnsafeBytes(of: pointer.pointee.sin_addr) { [UInt8]($0) }
            }
        case AF_INET6:
            var bytes = sockaddr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
                withUnsafeBytes(of: pointer.pointee.sin6_addr) { [UInt8]($0) }
            }
            // 内核在 fe80:: 链路本地地址的第 2、3 字节里嵌了网卡序号，对比网段前清掉
            if bytes.count == 16, bytes[0] == 0xFE, bytes[1] & 0xC0 == 0x80 {
                bytes[2] = 0
                bytes[3] = 0
            }
            return bytes
        default:
            return nil
        }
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
