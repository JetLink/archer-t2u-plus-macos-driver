// No privileges or network changes. Capture the exact Dynamic Store transaction.
import Foundation

let first = NetworkLease(address: "192.0.2.2", mask: "255.255.255.0", router: "192.0.2.1",
                         dns: ["192.0.2.53", "192.0.2.54"])
var transactions = [([String: [String: Any]], [String])]()
let service = NetworkState(interface: "utun47", lease: first) { values, remove in
    transactions.append((values, remove))
}
try service.update(first)
let prefix = "State:/Network/Service/\(service.id)/"
let ip = prefix + "IPv4", dns = prefix + "DNS"
let initial = transactions[0].0
precondition(Set(initial.keys) == [ip, dns] && transactions[0].1.isEmpty)
precondition(initial[ip]! as NSDictionary == ["InterfaceName": "utun47", "Addresses": [first.address],
    "SubnetMasks": [first.mask], "Router": first.router!, "DestAddresses": [first.router!]] as NSDictionary)
precondition(initial[dns]! as NSDictionary == ["ServerAddresses": first.dns] as NSDictionary)
try service.update(first)
precondition(transactions.count == 1)
var renewed = first
renewed.dns.reverse()
try service.update(renewed)
precondition(transactions.last!.0[dns]?["ServerAddresses"] as? [String] == renewed.dns)
renewed.dns = []
try service.update(renewed)
precondition(transactions.last!.1 == [dns] && transactions.last!.0[dns] == nil)
var changedIP = first, changedMask = first, changedRouter = first, noRouter = first
changedIP.address = "192.0.2.4"
changedMask.mask = "255.255.255.128"
changedRouter.router = "192.0.2.3"
noRouter.router = nil
for next in [changedIP, changedMask, changedRouter, noRouter, nil] {
    do { try service.update(next); fatalError("expected reconnect") } catch is ServiceError {}
}
precondition(transactions.count == 3)
let local = NetworkState(interface: "utun48", lease: first, write: nil)
try local.update(first)
try local.update(renewed)
precondition(local.id != service.id)
var attempts = 0
let failing = NetworkState(interface: "utun49", lease: first) { _, _ in
    attempts += 1
    throw ServiceError("simulated configd failure")
}
for _ in 0..<2 {
    do { try failing.update(first); fatalError("missing error") } catch is ServiceError {}
}
precondition(attempts == 2)
print("PASS  network state, DHCP changes, isolation and publication failure")

let settings: [String: Any] = [
    "HTTPEnable": 1, "HTTPProxy": "proxy.example", "HTTPPort": 3128,
    "HTTPSEnable": 1, "HTTPSProxy": "other.example", "HTTPSPort": 8443,
    "ExceptionsList": ["*.example", "localhost", "192.0.2.0/24"],
    "ExcludeSimpleHostnames": 1, "HTTPUser": "ignored", "HTTPPassword": "ignored"
]
let proxy = WiFiProxy.manual(settings)!
precondition(proxy["HTTPProxy"] as? String == "proxy.example" && proxy["HTTPSPort"] as? Int == 8443)
precondition(proxy["ExceptionsList"] as? [String] == ["*.example", "localhost", "192.0.2.0/24", "127.0.0.1", "::1", "localhost:*"])
precondition(proxy["HTTPUser"] == nil && proxy["HTTPPassword"] == nil)
precondition(proxy["ExcludeSimpleHostnames"] as? Int == 1)
precondition(WiFiProxy.manual(["HTTPEnable": 0]) == nil)
precondition(WiFiProxy.manual(["HTTPEnable": 1, "HTTPProxy": "bad", "HTTPPort": 65536]) == nil)
precondition(WiFiProxy.manual(settings.merging(["ProxyAutoConfigEnable": 1]) { _, b in b }) == nil)
var current: [String: Any]? = proxy
transactions.removeAll()
let mirrored = NetworkState(interface: "utun57", lease: first, readProxy: { current }) { values, remove in
    transactions.append((values, remove))
}
try mirrored.update(first)
let proxyKey = "State:/Network/Service/\(mirrored.id)/Proxies"
precondition(transactions[0].0[proxyKey]! as NSDictionary == proxy as NSDictionary)
try mirrored.refreshProxy()
precondition(transactions.count == 1)
current?["ExceptionsList"] = ["*.additional.example"]
try mirrored.refreshProxy()
precondition(Array(transactions[1].0.keys) == [proxyKey])
current = nil
try mirrored.refreshProxy()
try mirrored.refreshProxy()
precondition(transactions.count == 3 && transactions[2].1 == [proxyKey])
current = proxy
try mirrored.refreshProxy()
precondition(transactions.count == 4 && transactions[3].0[proxyKey] != nil)
let isolated = NetworkState(interface: "utun58", lease: first, readProxy: { fatalError("local mode") }, write: nil)
try isolated.update(first)
try isolated.refreshProxy()
print("PASS  proxy inheritance, live edits, removal, re-enable and local isolation")
