// Standalone tests for the pure logic of the background service: Sources/rtlctl/ServiceModel.swift,
// Routes.swift and CommandRunner.swift. They do not import RTL8821AU, never open the dongle and never
// change the system (the route and install logic is driven through fake command runners).
//
// Build and run from the package root (the file uses @main, so -parse-as-library is needed):
//
//   S=<scratch dir>
//   swiftc -O -swift-version 5 -parse-as-library -o $S/servicetest \
//       Sources/rtlctl/ServiceModel.swift Sources/rtlctl/Routes.swift Sources/rtlctl/CommandRunner.swift \
//       tools/tests/service_tests.swift && $S/servicetest
//
// Prints PASS or FAIL per test and exits with status 1 if anything failed.
import Foundation

// MARK: - Harness

final class Harness {
    var passed = 0
    var failed = 0
    private var failures: [String] = []

    func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        if !condition() { failures.append("line \(line): \(message)") }
    }

    func equal<T: Equatable>(_ actual: T, _ expected: T, _ message: String, line: Int = #line) {
        if actual != expected { failures.append("line \(line): \(message): expected \(expected), got \(actual)") }
    }

    func run(_ name: String, _ body: (Harness) throws -> Void) {
        failures = []
        do { try body(self) } catch { failures.append("threw \(error)") }
        if failures.isEmpty { passed += 1; print("PASS  \(name)") }
        else {
            failed += 1
            print("FAIL  \(name)")
            for f in failures { print("        \(f)") }
        }
    }
}

// Test fixtures. The key is made up.
let goodKey = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"

func json(_ text: String) -> Data { Data(text.utf8) }

func decodeError(_ text: String) -> String? {
    do { _ = try ServiceConfig.decode(json(text)); return nil } catch { return "\(error)" }
}

// MARK: - Fakes

/// A routing table in memory that understands the commands RouteManager issues.
final class FakeRoutingRunner: CommandRunning {
    struct Route { var destination: String; var interface: String }
    var routes: [Route] = []
    var commands: [[String]] = []
    var netstatFails = false
    var deleteDoesNothing = false
    var addFailure: String?

    private func abbreviated(_ canonical: String) -> String {
        switch canonical {
        case "0.0.0.0/1": return "0/1"
        case "128.0.0.0/1": return "128.0/1"
        default: return canonical
        }
    }

    func netstatText() -> String {
        var text = "Routing tables\n\nInternet:\nDestination        Gateway            Flags               Netif Expire\n"
        text += "default            192.168.1.1        UGScg                 en0       \n"
        text += "127                127.0.0.1          UCS                   lo0       \n"
        for r in routes { text += "\(abbreviated(r.destination).padding(toLength: 18, withPad: " ", startingAt: 0)) link#25            UCS                 \(r.interface)       \n" }
        text += "192.168.1/24       link#6             UCS                   en0      !\n"
        return text
    }

    func run(_ argv: [String]) -> CommandResult {
        commands.append(argv)
        if argv == RouteCommands.netstatArgv {
            return netstatFails ? CommandResult(status: 1, output: "netstat: failed") : CommandResult(status: 0, output: netstatText())
        }
        guard argv.count == 7, argv[0] == RouteCommands.routeTool else { return CommandResult(status: 1, output: "unexpected command") }
        let action = argv[2], destination = argv[4], interface = argv[6]
        let existing = routes.firstIndex { $0.destination == destination }
        switch action {
        case "add":
            if let addFailure { return CommandResult(status: 1, output: addFailure) }
            if existing != nil { return CommandResult(status: 1, output: "route: writing to routing socket: File exists\nadd net \(destination): gateway \(interface): File exists") }
            routes.append(Route(destination: destination, interface: interface))
            return CommandResult(status: 0, output: "add net \(destination): gateway \(interface)")
        case "delete":
            if deleteDoesNothing { return CommandResult(status: 0, output: "delete net \(destination)") }
            guard let i = existing else { return CommandResult(status: 1, output: "route: writing to routing socket: not in table\ndelete net \(destination): not in table") }
            routes.remove(at: i)
            return CommandResult(status: 0, output: "delete net \(destination)")
        default:
            return CommandResult(status: 1, output: "bad action")
        }
    }

    var deleteCommands: [[String]] { commands.filter { $0.count > 2 && $0[2] == "delete" } }
}

final class LogCollector {
    var lines: [String] = []
    func add(_ line: String) { lines.append(line) }
}

// MARK: - Tests

@main
enum ServiceTests {
    static func main() {
        let h = Harness()

        // ---- configuration ----

        h.run("config round trip, all fields") { h in
            let c = ServiceConfig(ssid: "ExampleNet", pmkHex: goodKey, channel: 149, defaultRoute: true, firmwarePath: "/usr/local/share/rtl8821au/rtwn-rtl8821aufw.bin")
            let back = try ServiceConfig.decode(try c.encoded())
            h.equal(back, c, "round trip")
        }

        h.run("config round trip, automatic channel and no firmware path") { h in
            let c = ServiceConfig(ssid: "Café ☕", pmkHex: goodKey, channel: nil, defaultRoute: false, firmwarePath: nil)
            let data = try c.encoded()
            let back = try ServiceConfig.decode(data)
            h.equal(back, c, "round trip")
            let text = String(decoding: data, as: UTF8.self)
            h.check(!text.contains("channel"), "an absent channel is not written")
            h.check(!text.contains("firmwarePath"), "an absent firmware path is not written")
            h.check(text.hasSuffix("\n"), "ends with a newline")
        }

        h.run("config JSON keys and types") { h in
            let c = ServiceConfig(ssid: "Net", pmkHex: goodKey, channel: 36, defaultRoute: true, firmwarePath: "/fw.bin")
            let obj = try JSONSerialization.jsonObject(with: try c.encoded()) as? [String: Any]
            h.equal(Set(obj?.keys.map { $0 } ?? []), ["ssid", "pmkHex", "channel", "defaultRoute", "firmwarePath"], "keys")
            h.equal(obj?["ssid"] as? String, "Net", "ssid")
            h.equal(obj?["pmkHex"] as? String, goodKey, "pmkHex")
            h.equal(obj?["channel"] as? Int, 36, "channel")
            h.equal(obj?["defaultRoute"] as? Bool, true, "defaultRoute")
        }

        h.run("config defaults: defaultRoute false, channel null means automatic") { h in
            let c = try ServiceConfig.decode(json("{\"ssid\":\"A\",\"pmkHex\":\"\(goodKey)\",\"channel\":null}"))
            h.equal(c.defaultRoute, false, "defaultRoute default")
            h.equal(c.channel, nil, "null channel")
            h.equal(c.firmwarePath, nil, "no firmware path")
        }

        h.run("config validation: pmkHex") { h in
            for (label, key) in [("63 characters", String(goodKey.dropLast())), ("65 characters", goodKey + "0"), ("empty", ""), ("short", "abcd")] {
                let err = decodeError("{\"ssid\":\"A\",\"pmkHex\":\"\(key)\"}")
                h.check(err?.contains("64 hex characters") == true, "\(label) is rejected with the length message, got \(err ?? "no error")")
                if !key.isEmpty { h.check(err?.contains(key) == false, "\(label): the error does not echo the key") }
            }
            let nonHex = String(repeating: "g", count: 64)
            h.check(decodeError("{\"ssid\":\"A\",\"pmkHex\":\"\(nonHex)\"}")?.contains("0-9 and a-f") == true, "non hex characters are rejected")
            h.check(decodeError("{\"ssid\":\"A\",\"pmkHex\":12345}")?.contains("must be a string") == true, "a number is rejected")
            h.check(decodeError("{\"ssid\":\"A\"}")?.contains("pmkHex") == true, "missing pmkHex")
            // Upper case hex is accepted.
            h.check(decodeError("{\"ssid\":\"A\",\"pmkHex\":\"\(goodKey.uppercased())\"}") == nil, "upper case hex is valid")
        }

        h.run("config validation: ssid") { h in
            h.check(decodeError("{\"pmkHex\":\"\(goodKey)\"}")?.contains("no \"ssid\"") == true, "missing ssid")
            h.check(decodeError("{\"ssid\":null,\"pmkHex\":\"\(goodKey)\"}")?.contains("no \"ssid\"") == true, "null ssid")
            h.check(decodeError("{\"ssid\":\"\",\"pmkHex\":\"\(goodKey)\"}")?.contains("empty") == true, "empty ssid")
            h.check(decodeError("{\"ssid\":7,\"pmkHex\":\"\(goodKey)\"}")?.contains("must be a string") == true, "numeric ssid")
            let long = String(repeating: "a", count: 33)
            h.check(decodeError("{\"ssid\":\"\(long)\",\"pmkHex\":\"\(goodKey)\"}")?.contains("limit is 32") == true, "33 byte ssid")
            let ok32 = String(repeating: "a", count: 32)
            h.check(decodeError("{\"ssid\":\"\(ok32)\",\"pmkHex\":\"\(goodKey)\"}") == nil, "32 byte ssid is fine")
            // The limit counts bytes, not characters: 17 two byte characters are 34 bytes.
            let multibyte = String(repeating: "é", count: 17)
            h.check(decodeError("{\"ssid\":\"\(multibyte)\",\"pmkHex\":\"\(goodKey)\"}")?.contains("34 bytes") == true, "multi byte ssid counted in bytes")
        }

        h.run("config validation: channel") { h in
            for ch in [0, -1, 14, 35, 37, 166, 200, 1000] {
                h.check(decodeError("{\"ssid\":\"A\",\"pmkHex\":\"\(goodKey)\",\"channel\":\(ch)}")?.contains("not supported") == true, "channel \(ch) is rejected")
            }
            for ch in ServiceChannels.band2GHz + ServiceChannels.band5GHz {
                h.check(decodeError("{\"ssid\":\"A\",\"pmkHex\":\"\(goodKey)\",\"channel\":\(ch)}") == nil, "channel \(ch) is accepted")
            }
            h.check(decodeError("{\"ssid\":\"A\",\"pmkHex\":\"\(goodKey)\",\"channel\":36.5}")?.contains("whole number") == true, "fractional channel")
            h.check(decodeError("{\"ssid\":\"A\",\"pmkHex\":\"\(goodKey)\",\"channel\":\"36\"}")?.contains("whole number") == true, "string channel")
            h.check(decodeError("{\"ssid\":\"A\",\"pmkHex\":\"\(goodKey)\",\"channel\":true}")?.contains("whole number") == true, "boolean channel")
        }

        h.run("config validation: other fields and malformed input") { h in
            h.check(decodeError("{\"ssid\":\"A\",\"pmkHex\":\"\(goodKey)\",\"defaultRoute\":1}")?.contains("true or false") == true, "numeric defaultRoute")
            h.check(decodeError("{\"ssid\":\"A\",\"pmkHex\":\"\(goodKey)\",\"defaultRoute\":\"yes\"}")?.contains("true or false") == true, "string defaultRoute")
            h.check(decodeError("{\"ssid\":\"A\",\"pmkHex\":\"\(goodKey)\",\"firmwarePath\":\"\"}")?.contains("firmwarePath") == true, "empty firmwarePath")
            h.check(decodeError("{\"ssid\":\"A\",\"pmkHex\":\"\(goodKey)\",\"firmwarePath\":5}")?.contains("firmwarePath") == true, "numeric firmwarePath")
            h.check(decodeError("not json")?.contains("not valid JSON") == true, "garbage")
            h.check(decodeError("[1,2]")?.contains("JSON object") == true, "array")
            h.check(decodeError("")?.contains("not valid JSON") == true, "empty file")
        }

        h.run("config: unknown keys are reported, known keys are not") { h in
            let data = json("{\"ssid\":\"A\",\"pmkHex\":\"\(goodKey)\",\"defualtRoute\":true,\"channel\":36,\"extra\":1}")
            h.equal(ServiceConfig.unknownKeys(in: data), ["defualtRoute", "extra"], "unknown keys")
            h.equal(ServiceConfig.unknownKeys(in: json("garbage")), [], "garbage has none")
        }

        h.run("config summary and errors contain no key") { h in
            let c = ServiceConfig(ssid: "Net", pmkHex: goodKey, channel: nil, defaultRoute: true, firmwarePath: nil)
            h.check(!c.summary.contains(goodKey), "summary has no key")
            h.equal(c.summary, "ssid \"Net\", channel auto, default route on", "summary text")
            var bad = c; bad.pmkHex = String(goodKey.dropLast(2))
            do { _ = try bad.encoded(); h.check(false, "encoding an invalid config must throw") } catch { h.check(!"\(error)".contains(bad.pmkHex), "error has no key") }
        }

        // ---- hex ----

        h.run("PMK hex encode and decode") { h in
            h.equal(HexCoding.encode([0x00, 0x0f, 0xa0, 0xff]), "000fa0ff", "encode")
            h.equal(HexCoding.encode([]), "", "encode empty")
            h.equal(HexCoding.decode("000fa0ff") ?? [], [0x00, 0x0f, 0xa0, 0xff], "decode")
            h.equal(HexCoding.decode("000FA0FF") ?? [], [0x00, 0x0f, 0xa0, 0xff], "decode upper case")
            h.equal(HexCoding.decode("") ?? [1], [], "decode empty")
            h.check(HexCoding.decode("abc") == nil, "odd length")
            h.check(HexCoding.decode("zz") == nil, "non hex")
            h.check(HexCoding.decode("0x00") == nil, "prefix is not accepted")
            h.check(HexCoding.decode("00 11") == nil, "separators are not accepted")
            h.check(HexCoding.decode("é0") == nil, "non ASCII")
            let all = (0...255).map { UInt8($0) }
            h.equal(HexCoding.decode(HexCoding.encode(all)) ?? [], all, "all byte values round trip")
            let c = ServiceConfig(ssid: "A", pmkHex: goodKey, channel: nil, defaultRoute: false, firmwarePath: nil)
            h.equal(try c.pmk().count, 32, "pmk is 32 bytes")
            h.equal(HexCoding.encode(try c.pmk()), goodKey, "pmk hex round trip")
        }

        // ---- plist ----

        h.run("launchd plist: every key, parsed back") { h in
            let data = try LaunchdPlist.xml()
            h.check(String(decoding: data.prefix(60), as: UTF8.self).contains("<?xml"), "XML plist")
            var format = PropertyListSerialization.PropertyListFormat.xml
            let obj = try PropertyListSerialization.propertyList(from: data, options: [], format: &format)
            guard let dict = obj as? [String: Any] else { h.check(false, "plist is a dictionary"); return }
            h.equal(Set(dict.keys), ["Label", "ProgramArguments", "RunAtLoad", "KeepAlive", "LaunchEvents", "ThrottleInterval", "StandardOutPath", "StandardErrorPath"], "exactly these keys")
            h.equal(dict["Label"] as? String, "com.rtl8821au.wifid", "Label")
            h.equal(dict["ProgramArguments"] as? [String] ?? [],
                    ["/usr/local/libexec/rtl8821au/rtlctl", "daemon", "--fw", "/usr/local/share/rtl8821au/rtwn-rtl8821aufw.bin"], "ProgramArguments, no preset network")
            let withConfig = try LaunchdPlist.xml(configPath: ServicePaths.configFile)
            var f2 = PropertyListSerialization.PropertyListFormat.xml
            let d2 = try PropertyListSerialization.propertyList(from: withConfig, options: [], format: &f2) as? [String: Any]
            h.equal(d2?["ProgramArguments"] as? [String] ?? [],
                    ["/usr/local/libexec/rtl8821au/rtlctl", "daemon", "--config", "/Library/Application Support/rtl8821au/config.json", "--fw", "/usr/local/share/rtl8821au/rtwn-rtl8821aufw.bin"], "ProgramArguments with a preset network")
            h.equal(dict["RunAtLoad"] as? Bool, true, "RunAtLoad is a boolean true")
            // Restart after a crash only: a clean exit (dongle unplugged) must stay stopped until the USB event fires.
            let keepAlive = dict["KeepAlive"] as? [String: Any]
            h.equal(keepAlive?["SuccessfulExit"] as? Bool, false, "KeepAlive restarts only after an unsuccessful exit")
            let events = (dict["LaunchEvents"] as? [String: Any])?["com.apple.iokit.matching"] as? [String: Any]
            let attach = events?["com.rtl8821au.wifid.usb-attach"] as? [String: Any]
            h.equal(attach?["IOProviderClass"] as? String, "IOUSBHostDevice", "event matches USB host devices")
            h.equal(attach?["idVendor"] as? Int, 0x2357, "event vendor id")
            h.equal(attach?["idProduct"] as? Int, 0x0120, "event product id")
            h.equal(attach?["IOMatchLaunchStream"] as? Bool, true, "event launches the job")
            h.equal(dict["ThrottleInterval"] as? Int, 10, "ThrottleInterval")
            h.equal(dict["StandardOutPath"] as? String, "/var/log/rtl8821au.log", "StandardOutPath")
            h.equal(dict["StandardErrorPath"] as? String, "/var/log/rtl8821au.log", "StandardErrorPath")
            // A boolean must be stored as <true/>, not as an integer.
            let text = String(decoding: data, as: UTF8.self)
            h.check(text.contains("<true/>"), "booleans are written as <true/>")
        }

        h.run("launchd plist: custom paths are used, spaces survive") { h in
            let data = try LaunchdPlist.xml(binary: "/opt/x/rtlctl", configPath: "/tmp/a b/config.json", firmwarePath: "/tmp/fw.bin")
            var format = PropertyListSerialization.PropertyListFormat.xml
            let dict = try PropertyListSerialization.propertyList(from: data, options: [], format: &format) as? [String: Any]
            h.equal(dict?["ProgramArguments"] as? [String] ?? [], ["/opt/x/rtlctl", "daemon", "--config", "/tmp/a b/config.json", "--fw", "/tmp/fw.bin"], "arguments")
        }

        // ---- routes ----

        h.run("route argv, exact") { h in
            h.equal(RouteCommands.addArgv(interface: "utun4"), [
                ["/sbin/route", "-n", "add", "-net", "0.0.0.0/1", "-interface", "utun4"],
                ["/sbin/route", "-n", "add", "-net", "128.0.0.0/1", "-interface", "utun4"],
            ], "add")
            h.equal(RouteCommands.deleteArgv(interface: "utun12"), [
                ["/sbin/route", "-n", "delete", "-net", "0.0.0.0/1", "-interface", "utun12"],
                ["/sbin/route", "-n", "delete", "-net", "128.0.0.0/1", "-interface", "utun12"],
            ], "delete")
            h.equal(RouteCommands.netstatArgv, ["/usr/sbin/netstat", "-rn", "-f", "inet"], "netstat")
        }

        h.run("route: interface name check") { h in
            for ok in ["utun0", "utun4", "utun123"] { h.check(RouteCommands.isValidInterfaceName(ok), "\(ok) is valid") }
            for bad in ["", "utun", "en0", "utun4;reboot", "utunx", "utun-1", " utun4", "utun4 "] { h.check(!RouteCommands.isValidInterfaceName(bad), "\"\(bad)\" is invalid") }
            do { _ = try RouteManager(interface: "en0", runner: FakeRoutingRunner(), log: { _ in }); h.check(false, "must throw") } catch { h.check("\(error)".contains("not a utun"), "message") }
        }

        h.run("route: netstat destination parsing") { h in
            h.equal(RouteCommands.canonicalDestination("0/1"), "0.0.0.0/1", "0/1")
            h.equal(RouteCommands.canonicalDestination("128.0/1"), "128.0.0.0/1", "128.0/1")
            h.equal(RouteCommands.canonicalDestination("128.0.0.0/1"), "128.0.0.0/1", "full form")
            h.equal(RouteCommands.canonicalDestination("default"), "0.0.0.0/0", "default")
            h.equal(RouteCommands.canonicalDestination("10.0.0.1"), "10.0.0.1/32", "host")
            h.equal(RouteCommands.canonicalDestination("192.168.1/24"), "192.168.1.0/24", "abbreviated net")
            h.check(RouteCommands.canonicalDestination("link#25") == nil, "link layer")
            h.check(RouteCommands.canonicalDestination("10") == nil, "bare number")
            h.check(RouteCommands.canonicalDestination("300.0/1") == nil, "bad octet")
            h.check(RouteCommands.canonicalDestination("1.2.3.4/40") == nil, "bad length")
            h.check(RouteCommands.canonicalDestination("fe80::1") == nil, "IPv6")
            h.check(RouteCommands.canonicalDestination("Destination") == nil, "header word")
        }

        h.run("route: half defaults found only on our interface") { h in
            let fake = FakeRoutingRunner()
            fake.routes = [.init(destination: "0.0.0.0/1", interface: "utun4"), .init(destination: "128.0.0.0/1", interface: "utun9")]
            let found4 = RouteCommands.halfDefaultsPresent(inNetstat: fake.netstatText(), interface: "utun4")
            let found9 = RouteCommands.halfDefaultsPresent(inNetstat: fake.netstatText(), interface: "utun9")
            h.equal(found4, ["0.0.0.0/1"], "utun4")
            h.equal(found9, ["128.0.0.0/1"], "utun9")
            h.equal(RouteCommands.halfDefaultsPresent(inNetstat: fake.netstatText(), interface: "utun44"), [], "utun44 must not match utun4")
            h.equal(RouteCommands.halfDefaultsPresent(inNetstat: "", interface: "utun4"), [], "empty table")
        }

        h.run("route: benign error recognition") { h in
            for text in ["route: writing to routing socket: not in table", "delete net 0.0.0.0/1: not in table", "route: writing to routing socket: File exists",
                         "route: writing to routing socket: No such process", "route already in use"] {
                h.check(RouteCommands.isBenign(text), "\"\(text)\" is benign")
            }
            for text in ["route: bad address", "Operation not permitted", ""] { h.check(!RouteCommands.isBenign(text), "\"\(text)\" is not benign") }
        }

        h.run("RouteManager: install issues the exact commands and verifies") { h in
            let fake = FakeRoutingRunner(), log = LogCollector()
            let m = try RouteManager(interface: "utun4", runner: fake, log: log.add)
            try m.install()
            h.check(m.installed, "installed")
            h.equal(Array(fake.commands.prefix(2)), RouteCommands.addArgv(interface: "utun4"), "first two commands are the adds")
            h.check(fake.commands.contains(RouteCommands.netstatArgv), "verified with netstat")
            h.equal(Set(fake.routes.map { $0.destination }), ["0.0.0.0/1", "128.0.0.0/1"], "both halves in the table")
            h.check(log.lines.contains { $0.contains("IPv6") && $0.contains("utun4") }, "the log line mentions IPv6")
            m.remove()
        }

        h.run("RouteManager: remove deletes both routes and verifies") { h in
            let fake = FakeRoutingRunner(), log = LogCollector()
            let m = try RouteManager(interface: "utun4", runner: fake, log: log.add)
            try m.install()
            fake.commands = []
            h.check(m.remove(), "remove reports clean")
            h.equal(fake.deleteCommands, RouteCommands.deleteArgv(interface: "utun4"), "exact delete commands")
            h.equal(fake.routes.count, 0, "table is empty")
            h.check(!m.installed, "not installed any more")
            h.check(!log.lines.contains { $0.contains("warning") }, "no warnings")
        }

        h.run("RouteManager: remove is idempotent") { h in
            let fake = FakeRoutingRunner(), log = LogCollector()
            let m = try RouteManager(interface: "utun4", runner: fake, log: log.add)
            h.check(m.remove(), "remove without install is clean")      // nothing was ever added
            h.equal(fake.deleteCommands.count, 0, "nothing to delete, nothing issued")
            try m.install()
            h.check(m.remove(), "first remove")
            fake.commands = []
            h.check(m.remove(), "second remove")
            h.equal(fake.deleteCommands.count, 0, "second remove issues no delete")
            h.check(!log.lines.contains { $0.contains("warning") }, "no warnings")
        }

        h.run("RouteManager: never deletes routes of another interface") { h in
            let fake = FakeRoutingRunner(), log = LogCollector()
            fake.routes = [.init(destination: "0.0.0.0/1", interface: "utun9"), .init(destination: "128.0.0.0/1", interface: "utun9")]   // some other VPN
            let m = try RouteManager(interface: "utun4", runner: fake, log: log.add)
            h.check(m.remove(), "remove is clean")
            h.equal(fake.deleteCommands.count, 0, "no delete issued")
            h.equal(fake.routes.count, 2, "the other routes are untouched")
            // Installing must refuse when the halves belong to someone else, and must not touch them.
            do { try m.install(); h.check(false, "install must throw") } catch { h.check("\(error)".contains("did not take effect"), "message: \(error)") }
            h.equal(fake.routes.filter { $0.interface == "utun9" }.count, 2, "the other routes survive a failed install")
        }

        h.run("RouteManager: add failure rolls back") { h in
            let fake = FakeRoutingRunner()
            let m = try RouteManager(interface: "utun4", runner: fake, log: { _ in })
            fake.addFailure = "route: writing to routing socket: Network is unreachable"
            do { try m.install(); h.check(false, "must throw") } catch { h.check("\(error)".contains("Network is unreachable"), "message has the reason") }
            h.equal(fake.routes.count, 0, "nothing left behind")
            h.check(!m.installed, "not installed")
        }

        h.run("RouteManager: half installed state is rolled back") { h in
            final class OneShotRunner: CommandRunning {
                let base = FakeRoutingRunner(); var adds = 0
                func run(_ argv: [String]) -> CommandResult {
                    if argv.count > 2, argv[2] == "add" { adds += 1; if adds == 2 { return CommandResult(status: 1, output: "route: writing to routing socket: Operation not permitted") } }
                    return base.run(argv)
                }
            }
            let runner = OneShotRunner()
            let m = try RouteManager(interface: "utun4", runner: runner, log: { _ in })
            do { try m.install(); h.check(false, "must throw") } catch { h.check("\(error)".contains("Operation not permitted"), "message") }
            h.equal(runner.base.routes.count, 0, "the first route was removed again")
        }

        h.run("RouteManager: routes that cannot be removed are reported") { h in
            let fake = FakeRoutingRunner(), log = LogCollector()
            let m = try RouteManager(interface: "utun4", runner: fake, log: log.add)
            try m.install()
            fake.deleteDoesNothing = true
            h.check(!m.remove(), "remove reports failure")
            h.check(log.lines.contains { $0.contains("warning: routes still present on utun4") }, "warning logged: \(log.lines)")
            h.equal(fake.deleteCommands.count, 4, "two passes of two deletes")
        }

        h.run("RouteManager: unreadable routing table, leave cleanup to utun") { h in
            let fake = FakeRoutingRunner(), log = LogCollector()
            let m = try RouteManager(interface: "utun4", runner: fake, log: log.add)
            try m.install()
            fake.netstatFails = true
            fake.commands = []
            h.check(!m.remove(), "ownership cannot be verified")
            h.check(fake.deleteCommands.isEmpty, "no blind delete")
            h.check(log.lines.contains { $0.contains("could not read the routing table") }, "the missing verification is logged")
        }

        h.run("RouteManager: never adopt a pre-existing half on our interface") { h in
            let fake = FakeRoutingRunner()
            fake.routes = [.init(destination: "128.0.0.0/1", interface: "utun4")]
            let m = try RouteManager(interface: "utun4", runner: fake, log: { _ in })
            try m.install()
            h.check(m.remove(), "clean")
            h.equal(fake.routes.map { $0.destination }, ["128.0.0.0/1"], "only our add was undone")
        }

        h.run("RouteManager: cannot verify installation during a VPN conflict") { h in
            let fake = FakeRoutingRunner()
            fake.netstatFails = true
            fake.routes = [.init(destination: "128.0.0.0/1", interface: "utun9")]
            let m = try RouteManager(interface: "utun4", runner: fake, log: { _ in })
            do { try m.install(); h.check(false, "must fail closed") } catch {}
            h.check(fake.deleteCommands.isEmpty, "no blind rollback")
            fake.netstatFails = false
            m.remove()
            h.equal(fake.routes.map { $0.interface }, ["utun9"], "VPN survives")
        }

        h.run("RouteRegistry removes routes of a late shutdown") { h in
            let fake = FakeRoutingRunner()
            let m = try RouteManager(interface: "utun4", runner: fake, log: { _ in })
            try m.install()
            h.equal(fake.routes.count, 2, "installed")
            RouteRegistry.removeAll()
            h.equal(fake.routes.count, 0, "removed through the registry")
        }

        // ---- backoff ----

        h.run("backoff schedule 1 2 4 8 16 30 30") { h in
            var b = BackoffPolicy()
            var delays: [TimeInterval] = []
            for _ in 0..<9 { delays.append(b.nextDelay(connectedFor: nil)) }
            h.equal(delays, [1, 2, 4, 8, 16, 30, 30, 30, 30], "schedule")
            h.equal(BackoffPolicy.schedule, [1, 2, 4, 8, 16, 30], "constant schedule")
        }

        h.run("backoff resets only after a connection longer than 60 s") { h in
            var b = BackoffPolicy()
            for _ in 0..<5 { _ = b.nextDelay(connectedFor: nil) }          // 1 2 4 8 16
            h.equal(b.nextDelay(connectedFor: 59), 30, "59 s does not reset")
            h.equal(b.nextDelay(connectedFor: 60), 30, "exactly 60 s does not reset")
            h.equal(b.nextDelay(connectedFor: 60.5), 1, "more than 60 s resets")
            h.equal(b.nextDelay(connectedFor: nil), 2, "and the schedule continues from the start")
            h.equal(b.nextDelay(connectedFor: 3600), 1, "a long connection resets again")
            h.equal(b.nextDelay(connectedFor: 5), 2, "a short one does not")
        }

        // ---- command line options ----

        h.run("options: install") { h in
            let o = try InstallOptions.parse(["--ssid", "ExampleNet", "--channel", "149", "--default-route", "--fw", "/x/fw.bin", "--dry-run"])
            h.equal(o, InstallOptions(ssid: "ExampleNet", channel: 149, defaultRoute: true, firmwareSource: "/x/fw.bin", dryRun: true), "all options")
            let min = try InstallOptions.parse(["--ssid", "A"])
            h.equal(min, InstallOptions(ssid: "A", channel: nil, defaultRoute: false, firmwareSource: nil, dryRun: false), "defaults")
            let bare = try InstallOptions.parse([])
            h.equal(bare, InstallOptions(ssid: nil, channel: nil, defaultRoute: false, firmwareSource: nil, dryRun: false), "no preset network is allowed")
            for (args, text) in [(["--channel", "36"], "only apply together with --ssid"), (["--default-route"], "only apply together with --ssid"), (["--ssid"], "needs a value"), (["--ssid", "A", "--bogus"], "unknown option --bogus"),
                                 (["--ssid", "A", "--channel", "abc"], "needs a number"), (["--ssid", "A", "--channel", "99"], "not supported"),
                                 (["--ssid", ""], "must not be empty"), (["--ssid", "A", "--channel"], "needs a value"),
                                 (["--ssid", "A", "--fw", "--dry-run"], "--fw needs a value")] {
                do { _ = try InstallOptions.parse(args); h.check(false, "\(args) must be rejected") } catch { h.check("\(error)".contains(text), "\(args): expected \"\(text)\" in \"\(error)\"") }
            }
        }

        h.run("options: the passphrase is not an option") { h in
            for flag in ["--passphrase", "--password", "--psk", "--pmk"] {
                do { _ = try InstallOptions.parse(["--ssid", "A", flag, "secret123"]); h.check(false, "\(flag) must be rejected") } catch { h.check("\(error)".contains("unknown option"), "\(flag) rejected") }
            }
        }

        h.run("options: uninstall, status, daemon") { h in
            h.equal(try UninstallOptions.parse([]), UninstallOptions(dryRun: false, keepConfig: false), "uninstall defaults")
            h.equal(try UninstallOptions.parse(["--keep-config", "--dry-run"]), UninstallOptions(dryRun: true, keepConfig: true), "uninstall flags")
            h.check((try? UninstallOptions.parse(["--all"])) == nil, "uninstall rejects unknown")
            h.equal(try StatusOptions.parse([]), StatusOptions(dryRun: false), "status defaults")
            h.equal(try StatusOptions.parse(["--dry-run"]), StatusOptions(dryRun: true), "status dry run")
            h.check((try? StatusOptions.parse(["-v"])) == nil, "status rejects unknown")
            h.equal(try DaemonOptions.parse([]), DaemonOptions(configPath: ServicePaths.configFile, configPathGiven: false, firmwarePath: nil, once: false, socketPath: nil, storePath: nil), "daemon defaults")
            h.equal(try DaemonOptions.parse(["--config", "/tmp/c.json", "--fw", "/tmp/f.bin", "--once"]), DaemonOptions(configPath: "/tmp/c.json", configPathGiven: true, firmwarePath: "/tmp/f.bin", once: true, socketPath: nil, storePath: nil), "daemon options")
            let paths = try DaemonOptions.parse(["--socket", "/tmp/s.sock", "--store", "/tmp/n.json"])
            h.equal(paths.socketPath, "/tmp/s.sock", "socket path"); h.equal(paths.storePath, "/tmp/n.json", "store path")
            h.check((try? DaemonOptions.parse(["--config"])) == nil, "daemon needs a value")
        }

        h.run("passphrase length policy") { h in
            h.check(PassphrasePolicy.problem(byteCount: 7) != nil, "7 is too short")
            h.check(PassphrasePolicy.problem(byteCount: 0) != nil, "0 is too short")
            h.check(PassphrasePolicy.problem(byteCount: 8) == nil, "8 is fine")
            h.check(PassphrasePolicy.problem(byteCount: 63) == nil, "63 is fine")
            h.check(PassphrasePolicy.problem(byteCount: 64) != nil, "64 is too long")
            h.check(PassphrasePolicy.problem(byteCount: 127) != nil, "127 is too long")
        }

        // ---- plans ----

        let installOptions = InstallOptions(ssid: "ExampleNet", channel: 149, defaultRoute: true, firmwareSource: nil, dryRun: true)

        h.run("install plan: steps, order, paths and modes") { h in
            let plan = ServicePlans.install(installOptions, executableSource: "/work/rtlctl", firmwareSource: "firmware/rtwn-rtl8821aufw.bin", licenseSource: "firmware/LICENSE.realtek")
            h.equal(plan, [
                .makeDirectory(path: "/Library/Application Support/rtl8821au", mode: 0o755),
                .writeFile(path: "/Library/Application Support/rtl8821au/config.json", mode: 0o600, payload: .config(summary: "ssid \"ExampleNet\", channel 149, default route on, firmware /usr/local/share/rtl8821au/rtwn-rtl8821aufw.bin")),
                .makeDirectory(path: "/usr/local/libexec/rtl8821au", mode: 0o755),
                .copyFile(from: "/work/rtlctl", to: "/usr/local/libexec/rtl8821au/rtlctl", mode: 0o755),
                .makeDirectory(path: "/usr/local/share/rtl8821au", mode: 0o755),
                .copyFile(from: "firmware/rtwn-rtl8821aufw.bin", to: "/usr/local/share/rtl8821au/rtwn-rtl8821aufw.bin", mode: 0o644),
                .copyFile(from: "firmware/LICENSE.realtek", to: "/usr/local/share/rtl8821au/LICENSE.realtek", mode: 0o644),
                .writeFile(path: "/Library/LaunchDaemons/com.rtl8821au.wifid.plist", mode: 0o644, payload: .launchdPlist),
                .run(argv: ["/bin/launchctl", "bootout", "system/com.rtl8821au.wifid"], ignoreFailure: true, retries: 0),
                .run(argv: ["/bin/launchctl", "bootstrap", "system", "/Library/LaunchDaemons/com.rtl8821au.wifid.plist"], ignoreFailure: false, retries: 3),
                .run(argv: ["/bin/launchctl", "kickstart", "-k", "system/com.rtl8821au.wifid"], ignoreFailure: false, retries: 0),
            ], "install plan")
        }

        h.run("install plan: the license is copied next to the firmware, before the service starts") { h in
            let plan = ServicePlans.install(installOptions, executableSource: "/work/rtlctl", firmwareSource: "fw/a.bin", licenseSource: "fw/LICENSE.realtek")
            let texts = plan.map { $0.text }
            guard let fw = texts.firstIndex(where: { $0.contains("rtwn-rtl8821aufw.bin") && $0.hasPrefix("copy") }),
                  let lic = texts.firstIndex(where: { $0.contains("LICENSE.realtek") && $0.hasPrefix("copy") }),
                  let start = texts.firstIndex(where: { $0.contains("bootstrap") }) else { h.check(false, "steps present"); return }
            h.check(fw < start && lic < start, "files are in place before bootstrap")
            h.check(texts[lic].contains("/usr/local/share/rtl8821au/LICENSE.realtek"), "license destination")
        }

        h.run("install plan: dry run text shows every step and never a key") { h in
            let plan = ServicePlans.install(installOptions, executableSource: "/work/rtlctl", firmwareSource: "firmware/rtwn-rtl8821aufw.bin", licenseSource: "firmware/LICENSE.realtek")
            let text = plan.map { $0.text }.joined(separator: "\n")
            h.check(text.contains("create directory /Library/Application Support/rtl8821au (mode 0755, owner root:wheel)"), "directory step")
            h.check(text.contains("mode 0600, owner root:wheel"), "config mode")
            h.check(text.contains("copy /work/rtlctl to /usr/local/libexec/rtl8821au/rtlctl (mode 0755, owner root:wheel)"), "binary step")
            h.check(text.contains("run /bin/launchctl bootout system/com.rtl8821au.wifid (failure ignored)"), "bootout is allowed to fail")
            h.check(text.contains("run /bin/launchctl kickstart -k system/com.rtl8821au.wifid"), "kickstart")
            h.check(text.contains("never the passphrase"), "says the passphrase is not stored")
            h.check(!text.contains(goodKey), "no key in the plan")
            h.equal(plan.filter { if case .run = $0 { return true } else { return false } }.count, 3, "three launchctl commands")
        }

        h.run("install plan: automatic channel and route off are described") { h in
            let plan = ServicePlans.install(InstallOptions(ssid: "N", channel: nil, defaultRoute: false, firmwareSource: nil, dryRun: true), executableSource: "/b", firmwareSource: "f", licenseSource: "l")
            h.check(plan[1].text.contains("channel auto, default route off"), plan[1].text)
        }

        h.run("uninstall plan") { h in
            let full = ServicePlans.uninstall(UninstallOptions(dryRun: true, keepConfig: false))
            h.equal(full, [
                .run(argv: ["/bin/launchctl", "bootout", "system/com.rtl8821au.wifid"], ignoreFailure: true, retries: 0),
                .removeFile(path: "/Library/LaunchDaemons/com.rtl8821au.wifid.plist"),
                .removeTree(path: "/usr/local/libexec/rtl8821au"),
                .removeTree(path: "/usr/local/share/rtl8821au"),
                .removeFile(path: "/Library/Application Support/rtl8821au/config.json"),
                .removeFile(path: "/Library/Application Support/rtl8821au/networks.json"),
                .removeDirectoryIfEmpty(path: "/Library/Application Support/rtl8821au"),
            ], "full uninstall")
            let keep = ServicePlans.uninstall(UninstallOptions(dryRun: true, keepConfig: true))
            h.equal(keep, Array(full.prefix(4)), "--keep-config stops before the config")
            h.check(!keep.contains { $0.text.contains("config.json") }, "config is not mentioned")
            h.check(full[0].text.hasSuffix("(failure ignored)"), "bootout failure is ignored")
        }

        h.run("license lookup candidates") { h in
            h.equal(ServicePlans.licenseCandidates(firmwareSource: "firmware/rtwn-rtl8821aufw.bin"), ["firmware/LICENSE.realtek", "firmware/LICENSE.realtek"], "default location")
            h.equal(ServicePlans.licenseCandidates(firmwareSource: "/opt/fw/x.bin"), ["/opt/fw/LICENSE.realtek", "firmware/LICENSE.realtek"], "next to the firmware first")
            h.equal(ServicePlans.licenseCandidates(firmwareSource: "x.bin"), ["./LICENSE.realtek", "firmware/LICENSE.realtek"], "firmware in the current directory")
        }

        // ---- constants ----

        h.run("permission mode and path constants") { h in
            h.equal(ServiceModes.configFile, 0o600, "config 0600")
            h.equal(ServiceModes.directory, 0o755, "directories 0755")
            h.equal(ServiceModes.executable, 0o755, "binary 0755")
            h.equal(ServiceModes.firmware, 0o644, "firmware 0644")
            h.equal(ServiceModes.license, 0o644, "license 0644")
            h.equal(ServiceModes.plist, 0o644, "plist 0644")
            h.equal(ServiceModes.ownerUID, 0, "owner root")
            h.equal(ServiceModes.ownerGID, 0, "group wheel")
            h.equal(ServiceModes.octal(0o600), "0600", "octal text")
            h.equal(ServiceModes.octal(0o755), "0755", "octal text")
            h.check(ServiceModes.configFile & 0o077 == 0, "the config is closed to group and others")
            h.check(ServiceModes.plist & 0o022 == 0 && ServiceModes.executable & 0o022 == 0, "nothing root runs is writable by others")
            h.equal(ServicePaths.configFile, "/Library/Application Support/rtl8821au/config.json", "config path")
            h.equal(ServicePaths.binary, "/usr/local/libexec/rtl8821au/rtlctl", "binary path")
            h.equal(ServicePaths.firmware, "/usr/local/share/rtl8821au/rtwn-rtl8821aufw.bin", "firmware path")
            h.equal(ServicePaths.license, "/usr/local/share/rtl8821au/LICENSE.realtek", "license path")
            h.equal(ServicePaths.plist, "/Library/LaunchDaemons/com.rtl8821au.wifid.plist", "plist path")
            h.equal(ServicePaths.logFile, "/var/log/rtl8821au.log", "log path")
            h.equal(ServicePaths.serviceTarget, "system/com.rtl8821au.wifid", "service target")
        }

        h.run("install safety: only root owned, closed directories are accepted") { h in
            h.check(PathSafety.isSafeDirectory(owner: 0, mode: 0o755), "root 0755")
            h.check(PathSafety.isSafeDirectory(owner: 0, mode: 0o750), "root 0750")
            h.check(!PathSafety.isSafeDirectory(owner: 501, mode: 0o755), "user owned")
            h.check(!PathSafety.isSafeDirectory(owner: 0, mode: 0o775), "group writable")
            h.check(!PathSafety.isSafeDirectory(owner: 0, mode: 0o757), "world writable")
            h.check(!PathSafety.isSafeDirectory(owner: 0, mode: 0o777), "sticky world writable is still not safe for a binary directory")
        }

        // ---- logging ----

        h.run("log line: ISO-8601 timestamp, one line") { h in
            let epoch = Date(timeIntervalSince1970: 0)
            h.equal(LogFormat.line("hello", at: epoch, timeZone: TimeZone(identifier: "UTC") ?? .current), "1970-01-01T00:00:00Z hello", "UTC")
            h.equal(LogFormat.line("hello", at: epoch, timeZone: TimeZone(secondsFromGMT: 3600) ?? .current), "1970-01-01T01:00:00+01:00 hello", "offset")
            let multi = LogFormat.line("a\nb\r\nc", at: epoch, timeZone: TimeZone(identifier: "UTC") ?? .current)
            h.check(!multi.contains("\n") && !multi.contains("\r"), "no line breaks")
            h.check(multi.hasSuffix("a | b | c"), "joined with a bar: \(multi)")
        }

        h.run("redactor removes the key in every common spelling") { h in
            let r = Redactor.forKey(hex: goodKey)
            let spaced = stride(from: 0, to: goodKey.count, by: 2).map { i -> String in
                let s = goodKey.index(goodKey.startIndex, offsetBy: i); return String(goodKey[s..<goodKey.index(s, offsetBy: 2)])
            }
            for text in [goodKey, goodKey.uppercased(), spaced.joined(separator: " "), spaced.joined(separator: ":")] {
                let out = r.redact("pmk=\(text) end")
                h.check(out == "pmk=[redacted] end", "redacted: \(out)")
            }
            h.equal(r.redact("nothing secret here"), "nothing secret here", "other text is untouched")
            h.equal(Redactor(secrets: ["abc"]).redact("abc"), "abc", "very short secrets are ignored")
        }

        // ---- status parsing ----

        h.run("launchctl print summary") { h in
            let sample = """
            system/com.rtl8821au.wifid = {
            \tactive count = 1
            \tpath = /Library/LaunchDaemons/com.rtl8821au.wifid.plist
            \ttype = LaunchDaemon
            \tstate = running

            \tprogram = /usr/local/libexec/rtl8821au/rtlctl
            \targuments = {
            \t\t/usr/local/libexec/rtl8821au/rtlctl
            \t\tdaemon
            \t}
            \tdefault environment = {
            \t\tPATH => /usr/bin:/bin:/usr/sbin:/sbin
            \t}
            \truns = 3
            \tpid = 4242
            \timmediate reason = inefficient
            \tlast exit code = 75
            \tproperties = keepalive | runatload
            }
            """
            let s = LaunchctlSummary.parse(sample)
            h.equal(s, LaunchctlSummary(state: "running", pid: "4242", lastExit: "75", runs: "3"), "summary")
            h.equal(LaunchctlSummary.parse("Could not find service"), LaunchctlSummary(), "no data")
            h.equal(LaunchctlSummary.parse("\tlast exit code = (never exited)").lastExit, "(never exited)", "never exited")
        }

        h.run("ifconfig tunnel parsing") { h in
            let sample = """
            lo0: flags=8049<UP,LOOPBACK,RUNNING,MULTICAST> mtu 16384
            \tinet 127.0.0.1 netmask 0xff000000
            en0: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
            \tinet 192.168.1.20 netmask 0xffffff00 broadcast 192.168.1.255
            utun3: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1380
            \tinet6 fe80::1%utun3 prefixlen 64 scopeid 0x10
            utun4: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1400
            \tinet 10.0.0.88 --> 10.0.0.1 netmask 0xffffff00
            utun5: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500
            """
            h.equal(IfconfigParser.tunnelInterfaces(sample), [TunnelInterface(name: "utun4", address: "10.0.0.88", peer: "10.0.0.1")], "only utun with IPv4")
            h.equal(IfconfigParser.tunnelInterfaces(""), [], "empty")
        }

        h.run("log tail and the tunnel line the daemon writes") { h in
            let line = LogTail.tunnelUpLine(name: "utun4", address: "10.0.0.88", peer: "10.0.0.1", netmask: "255.255.255.0", mtu: 1400)
            h.equal(line, "tunnel utun4 up, address 10.0.0.88 peer 10.0.0.1 netmask 255.255.255.0 mtu 1400", "line format")
            let stamped = ["2026-10-11T14:00:00+02:00 daemon starting", "2026-10-11T14:00:05+02:00 " + line, "2026-10-11T14:09:00+02:00 link lost after 60 s: x"]
            h.equal(LogTail.lastTunnelAddress(in: stamped), "10.0.0.88", "address found in a timestamped line")
            h.equal(LogTail.lastTunnelAddress(in: ["nothing"]), nil, "none")
            let later = stamped + ["2026-10-11T14:10:00+02:00 " + LogTail.tunnelUpLine(name: "utun5", address: "10.0.0.99", peer: "10.0.0.1", netmask: "255.255.255.0", mtu: 1400)]
            h.equal(LogTail.lastTunnelAddress(in: later), "10.0.0.99", "the latest lease wins")
            let text = (1...40).map { "line \($0)" }.joined(separator: "\n") + "\n\n"
            let tail = LogTail.lastLines(text, count: 15)
            h.equal(tail.count, 15, "15 lines")
            h.equal(tail.first, "line 26", "first of the tail")
            h.equal(tail.last, "line 40", "last of the tail")
            h.equal(LogTail.lastLines("a\nb", count: 15), ["a", "b"], "fewer lines than asked")
        }

        h.run("status report never shows the key") { h in
            var r = StatusReport()
            r.plistExists = true; r.configExists = true
            r.config = ServiceConfig(ssid: "ExampleNet", pmkHex: goodKey, channel: 149, defaultRoute: true, firmwarePath: nil)
            r.launchctl = LaunchctlSummary(state: "running", pid: "77", lastExit: "0", runs: "1")
            r.dongleCheck = "present (USB 2357:0120)"
            r.leasedAddress = "10.0.0.88"
            r.tunnels = [TunnelInterface(name: "utun4", address: "10.0.0.88", peer: "10.0.0.1")]
            r.logLines = ["one", "two"]
            let text = r.render().joined(separator: "\n")
            h.check(!text.contains(goodKey) && !text.lowercased().contains("pmk"), "no key and no key field")
            for needle in ["service plist   : present", "ssid          : ExampleNet", "channel       : 149", "default route : on", "state running, pid 77, last exit 0, runs 1",
                           "dongle          : present", "utun4 is up with the leased address 10.0.0.88", "last 2 lines"] {
                h.check(text.contains(needle), "contains \"\(needle)\"")
            }
            var missing = StatusReport()
            missing.dongleCheck = "not present"
            missing.logProblem = "no log file yet"
            let t2 = missing.render().joined(separator: "\n")
            for needle in ["service plist   : missing", "config          : missing", "launchd         : not loaded", "no utun interface", "no log file yet"] {
                h.check(t2.contains(needle), "missing state contains \"\(needle)\"")
            }
            var stale = r; stale.tunnels = []
            h.check(stale.render().joined(separator: "\n").contains("no utun interface has the last leased address 10.0.0.88"), "stale lease noticed")
            var unreadable = StatusReport(); unreadable.configExists = true; unreadable.configProblem = "cannot be read (it is root only, try sudo)"
            h.check(unreadable.render().joined(separator: "\n").contains("try sudo"), "unreadable config explained")
        }

        // ---- command runner (harmless programs only) ----

        h.run("process runner: output, status, missing program, timeout") { h in
            let runner = ProcessRunner(timeout: 5)
            let echo = runner.run(["/bin/echo", "hello"])
            h.check(echo.succeeded && echo.output == "hello\n", "echo: \(echo)")
            let no = runner.run(["/usr/bin/false"])
            h.equal(no.status, 1, "false exits 1")
            let missing = runner.run(["/nonexistent/program"])
            h.equal(missing.status, -1, "missing program")
            h.check(missing.output.contains("cannot run"), "missing program message")
            let slow = ProcessRunner(timeout: 0.5).run(["/bin/sleep", "5"])
            h.equal(slow.status, -1, "timeout kills the program")
            h.check(slow.output.contains("did not finish"), "timeout message")
            let big = runner.run(["/bin/sh", "-c", "head -c 300000 /dev/zero | tr '\\0' x"])
            h.check(big.succeeded && big.output.utf8.count == 300_000, "large output does not block: \(big.output.utf8.count)")
        }

        print("\n\(h.passed) passed, \(h.failed) failed")
        exit(h.failed == 0 ? 0 : 1)
    }
}
