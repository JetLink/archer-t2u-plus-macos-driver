import Foundation
import SystemConfiguration

struct NetworkLease {
    var address: String
    var mask: String
    var router: String?
    var dns: [String]
}

/// Owned by one connection attempt, used only on the supervisor thread.
/// Releasing the writer closes its session. configd also removes session keys on process death.
final class NetworkState {
    typealias Writer = ([String: [String: Any]], [String]) throws -> Void

    static func sessionWriter() throws -> Writer {
        let options = [kSCDynamicStoreUseSessionKeys as String: true] as CFDictionary
        guard let store = SCDynamicStoreCreateWithOptions(nil, "com.rtl8821au.wifid" as CFString,
                                                         options, nil, nil) else {
            throw ServiceError("Could not open SystemConfiguration session (SCError \(SCError()))")
        }
        return { values, remove in
            guard SCDynamicStoreSetMultiple(store, values as CFDictionary, remove as CFArray, nil) else {
                throw ServiceError("Could not publish network state (SCError \(SCError()))")
            }
        }
    }

    /// configd evaluates service state asynchronously. This is an observation, never
    /// a reason to force priority over another service or a VPN.
    static func selectionSummary(id: String) -> String {
        func global(_ entity: CFString) -> [String: Any] {
            let key = SCDynamicStoreKeyCreateNetworkGlobalEntity(nil, kSCDynamicStoreDomainState, entity)
            return SCDynamicStoreCopyValue(nil, key) as? [String: Any] ?? [:]
        }
        let primary = global(kSCEntNetIPv4)[kSCDynamicStorePropNetPrimaryService as String] as? String
        let servers = global(kSCEntNetDNS)[kSCPropNetDNSServerAddresses as String] as? [String]
        let selection = primary.map { $0 == id ? "this service" : "another service" } ?? "unknown"
        return "configd IPv4 primary: \(selection), global DNS server count: \(servers?.count ?? 0)"
    }

    let id = UUID().uuidString
    private let interface: String
    private let initial: NetworkLease
    private let write: Writer?
    private var publishedDNS: [String]?

    private let readProxy: () throws -> [String: Any]?
    private var publishedProxy: [String: Any]?
    private let proxyQueue = DispatchQueue(label: "com.rtl8821au.proxy")
    private var timer: DispatchSourceTimer?

    init(interface: String, lease: NetworkLease, readProxy: @escaping () throws -> [String: Any]? = { nil },
         write: Writer?) {
        self.readProxy = readProxy
        self.interface = interface
        initial = lease
        self.write = write
    }

    @discardableResult
    func update(_ lease: NetworkLease?) throws -> Bool {
        guard let lease else { throw ServiceError("DHCP lease lost, reconnecting") }
        guard let router = lease.router, router == initial.router,
              lease.address == initial.address, lease.mask == initial.mask else {
            throw ServiceError("DHCP address, mask or gateway changed, rebuilding tunnel")
        }
        guard let write, lease.dns != publishedDNS else { return false }
        let first = publishedDNS == nil
        let proxy = first ? try readProxy() : nil
        let ipv4: [String: Any] = [
            kSCPropInterfaceName as String: interface,
            kSCPropNetIPv4Addresses as String: [lease.address],
            kSCPropNetIPv4SubnetMasks as String: [lease.mask],
            kSCPropNetIPv4DestAddresses as String: [router],
            kSCPropNetIPv4Router as String: router
        ]
        var values = [key(kSCEntNetIPv4): ipv4]
        var remove = [String]()
        if !lease.dns.isEmpty {
            values[key(kSCEntNetDNS)] = [kSCPropNetDNSServerAddresses as String: lease.dns]
        } else if publishedDNS?.isEmpty == false {
            remove.append(key(kSCEntNetDNS))
        }
        if let proxy { values[key(kSCEntNetProxies)] = proxy }
        try write(values, remove)
        if first { publishedProxy = proxy }
        publishedDNS = lease.dns
        return true
    }

    private func key(_ entity: CFString) -> String {
        SCDynamicStoreKeyCreateNetworkServiceEntity(nil, kSCDynamicStoreDomainState,
                                                   id as CFString, entity) as String
    }

    // After the initial transaction only the proxy queue touches publishedProxy.
    // DNS renewals never rewrite Proxies. Failed writes are retried next time.
    @discardableResult
    func refreshProxy() throws -> Bool {
        guard let write else { return false }
        let next = try readProxy()
        guard (next as NSDictionary?) != (publishedProxy as NSDictionary?) else { return false }
        let name = key(kSCEntNetProxies)
        if let next { try write([name: next], []) }
        else { try write([:], [name]) }
        publishedProxy = next
        return true
    }

    private var proxySummary: String {
        guard let proxy = publishedProxy else { return "Wi-Fi manual web proxy inactive" }
        let count = (proxy["ExceptionsList"] as? [String])?.count ?? 0
        return "Wi-Fi web proxy published, bypass entries: \(count)"
    }

    func watchProxy(log: @escaping (String) -> Void) {
        guard write != nil, timer == nil else { return }
        log(proxySummary)
        let source = DispatchSource.makeTimerSource(queue: proxyQueue)
        source.schedule(deadline: .now() + 5, repeating: 5, leeway: .seconds(1))
        source.setEventHandler { [weak self] in
            guard let self else { return }
            do { if try self.refreshProxy() { log(self.proxySummary) } }
            catch { log("warning: proxy refresh failed: \(error)") }
        }
        timer = source
        source.resume()
    }

    func stopWatchingProxy() {
        timer?.cancel()
        proxyQueue.sync {} // drain in-flight updates before closing the session
        timer = nil
    }
}
