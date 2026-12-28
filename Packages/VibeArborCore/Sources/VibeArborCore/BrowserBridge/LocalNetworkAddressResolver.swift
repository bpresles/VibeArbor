import Darwin
import Foundation

/// Resolves the active local network IPv4 interface address (preferring Wi-Fi `en0`) for LAN dev-server previews.
public enum LocalNetworkAddressResolver: Sendable {
    /// Returns the active non-loopback IPv4 address, preferring `en0` (Wi-Fi on iPadOS).
    public static func currentIPv4Address() -> String? {
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let firstAddr = ifaddrPointer else {
            return nil
        }
        defer { freeifaddrs(ifaddrPointer) }

        var fallbackAddress: String?
        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr

        while let interface = cursor {
            defer { cursor = interface.pointee.ifa_next }

            let flags = Int32(interface.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            guard
                isUp,
                isRunning,
                !isLoopback,
                let addrPointer = interface.pointee.ifa_addr,
                addrPointer.pointee.sa_family == UInt8(AF_INET)
            else {
                continue
            }

            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let status = getnameinfo(
                addrPointer,
                socklen_t(addrPointer.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard status == 0 else { continue }

            let utf8Bytes = hostname.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
            let address = String(decoding: utf8Bytes, as: UTF8.self)
            guard !address.isEmpty, !address.hasPrefix("169.254.") else {
                continue
            }

            let interfaceName = String(cString: interface.pointee.ifa_name)
            if interfaceName == "en0" {
                return address
            }
            if fallbackAddress == nil {
                fallbackAddress = address
            }
        }

        return fallbackAddress
    }

    /// Computes the preview URL for a local dev-server port depending on whether LAN exposure is enabled.
    public static func previewURL(port: UInt16, allowLAN: Bool) -> String {
        previewURL(port: port, allowLAN: allowLAN, lanAddress: currentIPv4Address())
    }

    /// Deterministic overload useful for testing LAN vs loopback URL construction.
    public static func previewURL(port: UInt16, allowLAN: Bool, lanAddress: String?) -> String {
        if allowLAN, let lanAddress, !lanAddress.isEmpty {
            return "http://\(lanAddress):\(port)"
        }
        return "http://127.0.0.1:\(port)"
    }
}
