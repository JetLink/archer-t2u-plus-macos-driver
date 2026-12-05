// Routes.swift: the optional "send everything through the dongle" setting of the daemon.
//
// The existing default route is never touched. Instead two half-default routes are added through the
// tunnel interface:
//
//     0.0.0.0/1    and    128.0.0.0/1
//
// Together they cover every IPv4 address, and because they are more specific than 0.0.0.0/0 they win
// over the system default route while they exist. The utun is a point to point interface, so the
// interface itself is the gateway: `route add -net ... -interface utunN`.
//
// Removal is the reverse and is idempotent. If the daemon is killed hard (SIGKILL, crash, power loss
// of the process) nothing is left behind: the kernel removes every route that points at an interface
// when that interface goes away, and the utun goes away when the daemon's file descriptor for it is
// closed at process exit. So the worst case after a crash is that the system default route is used
// again, never a black hole.
//
// IPv6 is not carried by the tunnel (the driver bridges IPv4 only). The routes below are IPv4 only, so
// IPv6 traffic keeps using the other interfaces.
//
// Foundation only: tests give RouteManager a fake CommandRunning and check the exact commands.
import Foundation

enum RouteCommands {
    static let routeTool = "/sbin/route"
    static let netstatArgv = ["/usr/sbin/netstat", "-rn", "-f", "inet"]
    /// The two halves of the IPv4 address space.
    static let halfDefaults = ["0.0.0.0/1", "128.0.0.0/1"]

    /// Only kernel tunnel names are accepted, so a route command can never be built from stray input.
    static func isValidInterfaceName(_ name: String) -> Bool {
        guard name.hasPrefix("utun") else { return false }
        let digits = name.dropFirst(4)
        return !digits.isEmpty && digits.allSatisfy { $0 >= "0" && $0 <= "9" }
    }

    /// `/sbin/route -n add -net 0.0.0.0/1 -interface utunN` and the same for 128.0.0.0/1.
    static func addArgv(interface: String) -> [[String]] {
        halfDefaults.map { [routeTool, "-n", "add", "-net", $0, "-interface", interface] }
    }

    /// `/sbin/route -n delete -net 0.0.0.0/1 -interface utunN` and the same for 128.0.0.0/1.
    static func deleteArgv(interface: String) -> [[String]] {
        halfDefaults.map { [routeTool, "-n", "delete", "-net", $0, "-interface", interface] }
    }

    /// Errors that mean "nothing to do" when cleaning up, or "already there" when adding.
    static func isBenign(_ output: String) -> Bool {
        let text = output.lowercased()
        return ["not in table", "no such process", "file exists", "already in table", "already in use", "already exists"]
            .contains { text.contains($0) }
    }

    /// The log line written once the routes are in place.
    static func installedLogLine(interface: String) -> String {
        "default route installed via \(interface) (\(halfDefaults.joined(separator: " and "))); the tunnel carries IPv4 only, IPv6 traffic keeps using your other interfaces"
    }

    /// netstat prints abbreviated destinations ("0/1", "128.0/1"). This expands them to "a.b.c.d/len",
    /// "default" becomes 0.0.0.0/0, a plain address is a /32. Anything else (link#, IPv6) gives nil.
    static func canonicalDestination(_ text: String) -> String? {
        if text == "default" { return "0.0.0.0/0" }
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard let address = parts.first, parts.count <= 2 else { return nil }
        let octets = address.split(separator: ".", omittingEmptySubsequences: false).compactMap { Int($0) }
        guard octets.count == address.split(separator: ".", omittingEmptySubsequences: false).count,
              (1...4).contains(octets.count), octets.allSatisfy({ (0...255).contains($0) }) else { return nil }
        var length = 32
        if parts.count == 2 {
            guard let l = Int(parts[1]), (0...32).contains(l) else { return nil }
            length = l
        } else if octets.count < 4 {
            return nil
        }
        let padded = octets + [Int](repeating: 0, count: 4 - octets.count)
        return padded.map(String.init).joined(separator: ".") + "/\(length)"
    }

    /// Which of the two half-default routes the table shows on `interface`.
    static func halfDefaultsPresent(inNetstat text: String, interface: String) -> Set<String> {
        var found = Set<String>()
        for line in text.split(separator: "\n") {
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard tokens.count >= 4, let destination = canonicalDestination(tokens[0]), halfDefaults.contains(destination) else { continue }
            if tokens.dropFirst(2).contains(interface) { found.insert(destination) }
        }
        return found
    }
}

/// Every route manager that currently owns routes, so a shutdown that is running late can still
/// clean up from another thread.
enum RouteRegistry {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var active: [ObjectIdentifier: RouteManager] = [:]   // guarded by `lock`

    static func add(_ m: RouteManager) { lock.lock(); active[ObjectIdentifier(m)] = m; lock.unlock() }
    static func remove(_ m: RouteManager) { lock.lock(); active[ObjectIdentifier(m)] = nil; lock.unlock() }

    /// Last resort for the signal path: remove the routes of every manager still registered.
    static func removeAll() {
        lock.lock(); let managers = Array(active.values); lock.unlock()
        for m in managers { m.remove() }
    }
}

final class RouteManager {
    let interface: String
    private let runner: CommandRunning
    private let log: (String) -> Void
    private let lock = NSRecursiveLock()
    private(set) var installed = false
    private var added = Set<String>()

    init(interface: String, runner: CommandRunning = ProcessRunner(), log: @escaping (String) -> Void) throws {
        guard RouteCommands.isValidInterfaceName(interface) else {
            throw ServiceError("Refusing to add routes for \"\(interface)\": not a utun interface name.")
        }
        self.interface = interface
        self.runner = runner
        self.log = log
    }

    /// The half-default routes the table shows on our interface, nil if the table could not be read.
    func presentRoutes() -> Set<String>? {
        let r = runner.run(RouteCommands.netstatArgv)
        guard r.succeeded else { return nil }
        return RouteCommands.halfDefaultsPresent(inNetstat: r.output, interface: interface)
    }

    func install() throws {
        lock.lock(); defer { lock.unlock() }
        guard !installed else { return }
        RouteRegistry.add(self)               // registered first, so a half finished install is cleaned up too
        for (destination, argv) in zip(RouteCommands.halfDefaults, RouteCommands.addArgv(interface: interface)) {
            let r = runner.run(argv)
            if r.succeeded { added.insert(destination); continue }
            let why = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if RouteCommands.isBenign(why) { log("warning: route already present (\(argv.dropFirst(4).joined(separator: " "))): \(why)"); continue }
            remove()
            throw ServiceError("Could not add the default route (\(argv.joined(separator: " "))): \(why)")
        }
        // Verify that the routes are ours. A route that "already exists" may belong to another VPN.
        if let present = presentRoutes() {
            let missing = RouteCommands.halfDefaults.filter { !present.contains($0) }
            if !missing.isEmpty {
                remove()
                throw ServiceError("The default route did not take effect: \(missing.joined(separator: ", ")) is not routed through \(interface). Another VPN or tool may own that route.")
            }
        } else {
            remove()
            throw ServiceError("Could not verify the default route, refusing to assume ownership.")
        }
        installed = true
        log(RouteCommands.installedLogLine(interface: interface))
    }

    /// Only while the original tunnel is alive. A failed netstat is not permission
    /// to delete by prefix. The kernel will retire remaining routes with the utun.
    @discardableResult
    func remove() -> Bool {
        lock.lock(); defer { lock.unlock() }
        defer {
            installed = false
            RouteRegistry.remove(self)
        }
        let deletes = RouteCommands.deleteArgv(interface: interface)
        for pass in 0...2 {
            if added.isEmpty { return true }
            guard let present = presentRoutes() else {
                log("warning: could not read the routing table, leaving cleanup to tunnel close")
                return false
            }
            added.formIntersection(present)
            if added.isEmpty { return true }
            if pass == 2 { break }
            for (destination, argv) in zip(RouteCommands.halfDefaults, deletes) where added.contains(destination) {
                let r = runner.run(argv)
                if !r.succeeded { log("warning: route removal failed for \(destination) on \(interface): \(r.output)") }
            }
        }
        log("warning: routes still present on \(interface) after removal: \(added.sorted())")
        return false
    }
}
