import Darwin

enum CameraNetwork: String, CaseIterable, Identifiable {
    case automatic, home, hotspot
    var id: Self { self }
    var name: String {
        switch self {
        case .automatic: return "Auto"
        case .home: return "Wi-Fi"
        case .hotspot: return "Hotspot"
        }
    }

    static let hotspotIP = "170.128.88.1"

    static func detected(from address: in_addr? = wifiAddress) -> Self {
        guard let address else { return .home }
        let prefix = UInt32(bigEndian: address.s_addr) >> 8
        return prefix == UInt32(bigEndian: inet_addr(hotspotIP)) >> 8 ? .hotspot : .home
    }

    static var wifiAddress: in_addr? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return nil }
        defer { freeifaddrs(first) }
        var node: UnsafeMutablePointer<ifaddrs>? = first
        while let item = node?.pointee {
            node = item.ifa_next
            guard String(cString: item.ifa_name) == "en0", let address = item.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }
            return UnsafeRawPointer(address).load(as: sockaddr_in.self).sin_addr
        }
        return nil
    }
}
