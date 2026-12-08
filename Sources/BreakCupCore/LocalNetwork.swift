import Foundation

/// 同步端口只接本机回环和同一局域网段来的连接。
/// 「同一局域网段」按本机各块局域网网卡（不含 Tailscale、代理这类点对点隧道）的地址和子网掩码判断，
/// 两台电脑不在一个局域网时连不上，各自独立计时。
public enum LocalNetwork {
    /// 本机一块网卡上的地址和子网掩码，IPv4 为 4 字节，IPv6 为 16 字节
    public struct Subnet: Equatable, Sendable {
        public var address: [UInt8]
        public var mask: [UInt8]

        public init(address: [UInt8], mask: [UInt8]) {
            self.address = address
            self.mask = mask
        }

        public func contains(_ peer: [UInt8]) -> Bool {
            // 掩码全零等于放行所有地址，不认
            guard peer.count == address.count, mask.count == address.count, mask.contains(where: { $0 != 0 }) else {
                return false
            }
            for index in peer.indices where peer[index] & mask[index] != address[index] & mask[index] {
                return false
            }
            return true
        }
    }

    /// IPv4 映射的 IPv6 地址（::ffff:a.b.c.d）还原成 4 字节，其余原样返回
    public static func unmapped(_ bytes: [UInt8]) -> [UInt8] {
        guard bytes.count == 16, bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF else {
            return bytes
        }
        return Array(bytes[12...])
    }

    public static func isLoopback(_ bytes: [UInt8]) -> Bool {
        if bytes.count == 4 { return bytes[0] == 127 }
        return bytes.count == 16 && bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1
    }

    /// 回环，或与本机任一局域网网卡在同一网段
    public static func isAllowed(_ peer: [UInt8], subnets: [Subnet]) -> Bool {
        let bytes = unmapped(peer)
        return isLoopback(bytes) || subnets.contains { $0.contains(bytes) }
    }
}
