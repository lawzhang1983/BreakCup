import Testing
import BreakCupCore

/// 家里 Wi‑Fi 一块网卡：192.168.1.0/24，外加 fe80::/64 链路本地地址
private let home: [LocalNetwork.Subnet] = [
    LocalNetwork.Subnet(address: [192, 168, 1, 10], mask: [255, 255, 255, 0]),
    LocalNetwork.Subnet(address: [0xFE, 0x80, 0, 0, 0, 0, 0, 0, 0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80],
                        mask: [UInt8](repeating: 0xFF, count: 8) + [UInt8](repeating: 0, count: 8))
]

struct LocalNetworkTests {
    @Test func acceptsSameSubnetAndLoopbackOnly() {
        // 同一网段的 Windows、本机回环
        #expect(LocalNetwork.isAllowed([192, 168, 1, 20], subnets: home))
        #expect(LocalNetwork.isAllowed([127, 0, 0, 1], subnets: home))
        #expect(LocalNetwork.isAllowed([UInt8](repeating: 0, count: 15) + [1], subnets: home))
        // IPv4 映射成 IPv6 的形式（双栈监听收到的就是这种）
        #expect(LocalNetwork.isAllowed([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 192, 168, 1, 20], subnets: home))
        // 链路本地 IPv6
        #expect(LocalNetwork.isAllowed([0xFE, 0x80, 0, 0, 0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8], subnets: home))

        // 别的网段、Tailscale、公网都不接
        #expect(!LocalNetwork.isAllowed([192, 168, 2, 20], subnets: home))
        #expect(!LocalNetwork.isAllowed([100, 101, 2, 3], subnets: home))
        #expect(!LocalNetwork.isAllowed([0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1], subnets: home))
        #expect(!LocalNetwork.isAllowed([8, 8, 8, 8], subnets: home))
        // 不在任何局域网时，只剩回环
        #expect(!LocalNetwork.isAllowed([192, 168, 1, 20], subnets: []))
        #expect(LocalNetwork.isAllowed([127, 0, 0, 1], subnets: []))
    }

    @Test func malformedSubnetsAcceptNothing() {
        // 掩码全零等于放行所有地址，不认；长度对不上的也不认
        let open = LocalNetwork.Subnet(address: [0, 0, 0, 0], mask: [0, 0, 0, 0])
        #expect(!open.contains([8, 8, 8, 8]))
        let broken = LocalNetwork.Subnet(address: [192, 168, 1, 1], mask: [255, 255, 255])
        #expect(!broken.contains([192, 168, 1, 2]))
        #expect(!home[0].contains([0xFE, 0x80, 0, 0, 0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8]))
        #expect(LocalNetwork.unmapped([192, 168, 1, 20]) == [192, 168, 1, 20])
    }
}
