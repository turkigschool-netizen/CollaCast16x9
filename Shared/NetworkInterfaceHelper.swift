import Foundation
import Darwin

enum NetworkInterfaceHelper {
    /// Returns the device's active Wi-Fi IPv4 address (typically `en0`), falling back to any non-loopback IPv4.
    /// AirPlay receivers require a LAN-reachable IP rather than `127.0.0.1`.
    static func currentWiFiIPv4Address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else {
            return nil
        }
        defer { freeifaddrs(ifaddr) }

        var fallbackIP: String?
        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr

        while let ptr = cursor {
            defer { cursor = ptr.pointee.ifa_next }

            let flags = Int32(ptr.pointee.ifa_flags)
            let isUp = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            guard isUp, !isLoopback, let addr = ptr.pointee.ifa_addr else {
                continue
            }

            if addr.pointee.sa_family == UInt8(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let result = getnameinfo(
                    addr,
                    socklen_t(addr.pointee.sa_len),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if result == 0 {
                    let ip = String(cString: hostname)
                    let name = String(cString: ptr.pointee.ifa_name)
                    if name == "en0" {
                        return ip
                    }
                    if fallbackIP == nil && !ip.hasPrefix("169.254.") {
                        fallbackIP = ip
                    }
                }
            }
        }
        return fallbackIP
    }
}
