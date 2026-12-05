import Foundation
import SystemConfiguration

/// Read saved Wi-Fi preferences even when the radio is off. Reading global
/// proxies instead could feed our own output or a VPN's policy back into utun.
enum WiFiProxy {
    static func current() throws -> [String: Any]? {
        guard let prefs = SCPreferencesCreate(nil, "rtlctl proxy reader" as CFString, nil),
              let location = SCNetworkSetCopyCurrent(prefs),
              let services = SCNetworkSetCopyServices(location) as? [SCNetworkService] else {
            throw ServiceError("Cannot read current network location (SCError \(SCError()))")
        }
        let wifi = services.filter { service in
            guard SCNetworkServiceGetEnabled(service), let interface = SCNetworkServiceGetInterface(service)
                else { return false }
            return SCNetworkInterfaceGetInterfaceType(interface) == kSCNetworkInterfaceTypeIEEE80211
        }
        // Never choose an arbitrary service when several Wi-Fi profiles exist.
        guard wifi.count == 1,
              let proto = SCNetworkServiceCopyProtocol(wifi[0], kSCNetworkProtocolTypeProxies),
              SCNetworkProtocolGetEnabled(proto),
              let settings = SCNetworkProtocolGetConfiguration(proto) as? [String: Any]
        else { return nil }
        return manual(settings)
    }

    static func manual(_ settings: [String: Any]) -> [String: Any]? {
        // Only mirror explicit web proxies. Do not copy credentials, PAC scripts or VPN scopes.
        guard settings["ProxyAutoConfigEnable"] as? Int != 1,
              settings["ProxyAutoDiscoveryEnable"] as? Int != 1 else { return nil }
        var result = [String: Any]()
        for scheme in ["HTTP", "HTTPS"] {
            guard settings[scheme + "Enable"] as? Int == 1,
                  let host = settings[scheme + "Proxy"] as? String, !host.isEmpty,
                  !host.contains("@"), !host.contains("/"),
                  let port = settings[scheme + "Port"] as? Int, (1...65535).contains(port)
            else { continue }
            result[scheme + "Enable"] = 1
            result[scheme + "Proxy"] = host
            result[scheme + "Port"] = port
        }
        guard !result.isEmpty else { return nil }
        var exceptions = settings["ExceptionsList"] as? [String] ?? []
        // Python urllib matches nonnumeric names against host:port.
        for local in ["localhost", "127.0.0.1", "::1", "localhost:*"] where !exceptions.contains(local) {
            exceptions.append(local)
        }
        result["ExceptionsList"] = exceptions
        result["ExcludeSimpleHostnames"] = settings["ExcludeSimpleHostnames"] as? Int ?? 0
        return result
    }
}
