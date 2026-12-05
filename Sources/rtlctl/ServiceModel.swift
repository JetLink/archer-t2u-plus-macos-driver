// ServiceModel.swift: the pure logic behind `rtlctl daemon`, `install`, `uninstall` and `status`.
//
// Nothing in this file imports RTL8821AU and nothing here touches the system (no files, no processes,
// no sockets), so tools/tests/service_tests.swift compiles it with swiftc and tests it without the
// library and without a dongle. Everything with side effects lives in Supervisor.swift, Routes.swift,
// NetworkState.swift, CommandRunner.swift and ServiceInstall.swift and takes its decisions from the types below.
import Foundation

// MARK: - Errors

/// A user-facing error: the message is shown as is, so it must say what is wrong and what to do.
struct ServiceError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

// MARK: - Locations and permissions

enum ServicePaths {
    static let label = "com.rtl8821au.wifid"
    static let serviceTarget = "system/" + label
    static let configDirectory = "/Library/Application Support/rtl8821au"
    static let configFile = configDirectory + "/config.json"
    static let networkStore = configDirectory + "/networks.json"
    static let binaryDirectory = "/usr/local/libexec/rtl8821au"
    static let binary = binaryDirectory + "/rtlctl"
    static let shareDirectory = "/usr/local/share/rtl8821au"
    static let firmwareFileName = "rtwn-rtl8821aufw.bin"
    static let firmware = shareDirectory + "/" + firmwareFileName
    static let licenseFileName = "LICENSE.realtek"
    static let license = shareDirectory + "/" + licenseFileName
    static let plist = "/Library/LaunchDaemons/" + label + ".plist"
    static let logFile = "/var/log/rtl8821au.log"
    static let launchctl = "/bin/launchctl"
    static let ifconfig = "/sbin/ifconfig"
    /// Where `install` looks for the firmware when --fw is not given (relative to the current directory).
    static let defaultFirmwareSource = "firmware/" + firmwareFileName
}

/// Modes and owner of everything `install` creates. The owner is always root:wheel.
enum ServiceModes {
    static let configFile: UInt16 = 0o600      // holds the derived Wi-Fi key, root only
    static let directory: UInt16 = 0o755
    static let executable: UInt16 = 0o755
    static let firmware: UInt16 = 0o644
    static let license: UInt16 = 0o644
    static let plist: UInt16 = 0o644           // launchd refuses a LaunchDaemon plist that others can write
    static let ownerUID: UInt32 = 0            // root
    static let ownerGID: UInt32 = 0            // wheel

    static func octal(_ mode: UInt16) -> String { String(format: "%04o", mode) }
}

/// A root daemon must never run code from a place a normal user can change. These are the rules for every
/// existing directory above the files `install` writes.
enum PathSafety {
    /// Root owned and not writable by group or others.
    static func isSafeDirectory(owner: UInt32, mode: UInt16) -> Bool {
        owner == 0 && mode & 0o022 == 0
    }
}

// MARK: - Hex

enum HexCoding {
    static func encode(_ bytes: [UInt8]) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count * 2)
        for b in bytes { out.append(digits[Int(b >> 4)]); out.append(digits[Int(b & 0x0f)]) }
        return String(decoding: out, as: UTF8.self)
    }

    /// Plain hex, upper or lower case, no separators, an even number of digits. Returns nil on anything else.
    static func decode(_ text: String) -> [UInt8]? {
        let chars = Array(text.utf8)
        guard chars.count % 2 == 0 else { return nil }
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 0x30...0x39: return c - 0x30
            case 0x61...0x66: return c - 0x61 + 10
            case 0x41...0x46: return c - 0x41 + 10
            default: return nil
            }
        }
        var out: [UInt8] = []
        out.reserveCapacity(chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = nibble(chars[i]), let lo = nibble(chars[i + 1]) else { return nil }
            out.append(hi << 4 | lo)
            i += 2
        }
        return out
    }
}

// MARK: - Channels

/// The channels the driver can tune. Mirrors RTL8821AU.channels5GHz and channels2GHz. The daemon checks
/// the configured channel against the library lists as well, so a difference shows up at start up.
enum ServiceChannels {
    static let band2GHz: [Int] = Array(1...13)
    static let band5GHz: [Int] = [36, 40, 44, 48, 52, 56, 60, 64, 100, 104, 108, 112, 116, 120, 124, 128, 132, 136, 140, 144, 149, 153, 157, 161, 165]
    static func isValid(_ channel: Int) -> Bool { band2GHz.contains(channel) || band5GHz.contains(channel) }
}

// MARK: - Configuration file

/// The service configuration, stored as JSON in /Library/Application Support/rtl8821au/config.json.
/// It holds the derived pairwise master key (PMK, 64 hex characters) and never the passphrase.
struct ServiceConfig: Equatable {
    var ssid: String
    var pmkHex: String
    /// nil means: scan the 5 GHz channels first and use 2.4 GHz only as a fallback.
    var channel: Int?
    /// Publish DHCP IPv4/DNS and install two half-default routes. Off when the key is absent.
    var defaultRoute: Bool
    var firmwarePath: String?

    static let pmkHexLength = 64
    static let knownKeys: Set<String> = ["ssid", "pmkHex", "channel", "defaultRoute", "firmwarePath"]

    static func validateSSID(_ ssid: String) throws {
        let bytes = ssid.utf8.count
        guard bytes >= 1 else { throw ServiceError("The network name (ssid) must not be empty.") }
        guard bytes <= 32 else { throw ServiceError("The network name (ssid) is \(bytes) bytes long, the limit is 32.") }
    }

    static func validateChannel(_ channel: Int) throws {
        guard ServiceChannels.isValid(channel) else {
            throw ServiceError("Channel \(channel) is not supported. Use 1 to 13 or one of \(ServiceChannels.band5GHz.map(String.init).joined(separator: ", ")).")
        }
    }

    /// Never echoes the value: a nearly correct key is still a secret.
    static func validatePMKHex(_ pmkHex: String) throws {
        let count = pmkHex.utf8.count
        guard count == pmkHexLength else {
            throw ServiceError("pmkHex must be exactly \(pmkHexLength) hex characters (found \(count)).")
        }
        guard HexCoding.decode(pmkHex) != nil else { throw ServiceError("pmkHex must contain only the characters 0-9 and a-f.") }
    }

    func validate() throws {
        try Self.validateSSID(ssid)
        try Self.validatePMKHex(pmkHex)
        if let channel { try Self.validateChannel(channel) }
        if let firmwarePath, firmwarePath.isEmpty { throw ServiceError("firmwarePath must not be empty when it is present.") }
    }

    /// The 32 byte key as bytes.
    func pmk() throws -> [UInt8] {
        try Self.validatePMKHex(pmkHex)
        guard let bytes = HexCoding.decode(pmkHex) else { throw ServiceError("pmkHex is not valid hex.") }
        return bytes
    }

    // MARK: JSON

    func encoded() throws -> Data {
        try validate()
        var dict: [String: Any] = ["ssid": ssid, "pmkHex": pmkHex, "defaultRoute": defaultRoute]
        if let channel { dict["channel"] = channel }
        if let firmwarePath { dict["firmwarePath"] = firmwarePath }
        var data = try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(0x0a)
        return data
    }

    private static func isJSONBoolean(_ value: Any) -> Bool {
        guard let n = value as? NSNumber else { return false }
        return CFGetTypeID(n as CFTypeRef) == CFBooleanGetTypeID()
    }

    private static func parseObject(_ data: Data) throws -> [String: Any] {
        let object: Any
        do { object = try JSONSerialization.jsonObject(with: data) }
        catch { throw ServiceError("The configuration is not valid JSON.") }
        guard let dict = object as? [String: Any] else { throw ServiceError("The configuration must be a JSON object.") }
        return dict
    }

    /// Parse and validate. Missing "defaultRoute" means false, missing or null "channel" means automatic.
    static func decode(_ data: Data) throws -> ServiceConfig {
        let dict = try parseObject(data)
        guard let ssidValue = dict["ssid"], !(ssidValue is NSNull) else { throw ServiceError("The configuration has no \"ssid\".") }
        guard let ssid = ssidValue as? String else { throw ServiceError("\"ssid\" must be a string.") }
        guard let pmkValue = dict["pmkHex"], !(pmkValue is NSNull) else { throw ServiceError("The configuration has no \"pmkHex\".") }
        guard let pmkHex = pmkValue as? String else { throw ServiceError("\"pmkHex\" must be a string.") }

        var channel: Int?
        if let value = dict["channel"], !(value is NSNull) {
            guard let n = value as? NSNumber, !isJSONBoolean(value) else { throw ServiceError("\"channel\" must be a whole number.") }
            let d = n.doubleValue
            guard d == d.rounded(), abs(d) < 1_000_000 else { throw ServiceError("\"channel\" must be a whole number.") }
            channel = Int(d)
        }

        var defaultRoute = false
        if let value = dict["defaultRoute"], !(value is NSNull) {
            guard isJSONBoolean(value), let flag = value as? Bool else { throw ServiceError("\"defaultRoute\" must be true or false.") }
            defaultRoute = flag
        }

        var firmwarePath: String?
        if let value = dict["firmwarePath"], !(value is NSNull) {
            guard let path = value as? String else { throw ServiceError("\"firmwarePath\" must be a string.") }
            firmwarePath = path
        }

        let config = ServiceConfig(ssid: ssid, pmkHex: pmkHex, channel: channel, defaultRoute: defaultRoute, firmwarePath: firmwarePath)
        try config.validate()
        return config
    }

    /// Keys the configuration does not know, so a typo can be reported as a warning.
    static func unknownKeys(in data: Data) -> [String] {
        guard let dict = try? parseObject(data) else { return [] }
        return dict.keys.filter { !knownKeys.contains($0) }.sorted()
    }

    /// One line for logs and `status`. Contains no secret.
    var summary: String {
        "ssid \"\(ssid)\", channel \(channel.map(String.init) ?? "auto"), default route \(defaultRoute ? "on" : "off")"
    }
}

// MARK: - launchd plist

enum LaunchdPlist {
    static let throttleInterval = 10
    /// USB ids of the dongle (TP-Link Archer T2U Plus, Realtek RTL8821AU). launchd starts the service when a device with
    /// these ids appears. `RunAtLoad` covers a dongle that is already plugged in at boot or at install time.
    static let usbVendorID = 0x2357
    static let usbProductID = 0x0120
    static let eventName = "com.rtl8821au.wifid.usb-attach"

    /// With no `configPath` the daemon runs without a preset network: networks are added from the menu bar app.
    static func programArguments(binary: String, configPath: String?, firmwarePath: String) -> [String] {
        var args = [binary, "daemon"]
        if let configPath { args += ["--config", configPath] }
        return args + ["--fw", firmwarePath]
    }

    static func dictionary(binary: String = ServicePaths.binary,
                           configPath: String? = nil,
                           firmwarePath: String = ServicePaths.firmware) -> [String: Any] {
        [
            "Label": ServicePaths.label,
            "ProgramArguments": programArguments(binary: binary, configPath: configPath, firmwarePath: firmwarePath),
            "RunAtLoad": true,
            // Restart only after a crash. A normal exit (the dongle was unplugged) stays stopped until the USB
            // event below starts the service again, so nothing runs while the dongle is not there.
            "KeepAlive": ["SuccessfulExit": false],
            "LaunchEvents": [
                "com.apple.iokit.matching": [
                    eventName: [
                        "IOProviderClass": "IOUSBHostDevice",
                        "idVendor": usbVendorID,
                        "idProduct": usbProductID,
                        "IOMatchLaunchStream": true,
                    ] as [String: Any],
                ] as [String: Any],
            ] as [String: Any],
            "ThrottleInterval": throttleInterval,
            "StandardOutPath": ServicePaths.logFile,
            "StandardErrorPath": ServicePaths.logFile,
        ]
    }

    static func xml(binary: String = ServicePaths.binary,
                    configPath: String? = nil,
                    firmwarePath: String = ServicePaths.firmware) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: dictionary(binary: binary, configPath: configPath, firmwarePath: firmwarePath),
                                           format: .xml, options: 0)
    }
}

// MARK: - Reconnect backoff

/// Wait time between connection attempts: 1, 2, 4, 8, 16, then 30 seconds for every later failure.
/// A connection that stayed up for more than 60 seconds starts the schedule over.
struct BackoffPolicy: Equatable {
    static let schedule: [TimeInterval] = [1, 2, 4, 8, 16, 30]
    static let resetAfterConnected: TimeInterval = 60
    private(set) var failures = 0

    /// `connectedFor` is how long the link stayed up in the attempt that just ended, nil if it never came up.
    mutating func nextDelay(connectedFor: TimeInterval?) -> TimeInterval {
        if let connectedFor, connectedFor > Self.resetAfterConnected { failures = 0 }
        let delay = Self.schedule[min(failures, Self.schedule.count - 1)]
        failures += 1
        return delay
    }
}

// MARK: - Logging helpers

enum LogFormat {
    /// "2026-10-11T14:42:10+02:00 message". One line only: line breaks inside a message become " | ".
    static func line(_ message: String, at date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = timeZone
        let flat = message.replacingOccurrences(of: "\r\n", with: " | ")
            .replacingOccurrences(of: "\n", with: " | ")
            .replacingOccurrences(of: "\r", with: " | ")
        return formatter.string(from: date) + " " + flat
    }
}

/// Last line of defence for the log: replaces a secret if one ever slips into a message.
struct Redactor {
    let secrets: [String]
    static let marker = "[redacted]"

    init(secrets: [String]) { self.secrets = secrets.filter { $0.utf8.count >= 8 } }

    /// All the ways a 32 byte key is likely to be printed: plain hex, spaced hex, colon separated hex.
    static func forKey(hex: String) -> Redactor {
        let pairs = stride(from: 0, to: hex.count, by: 2).map { i -> String in
            let start = hex.index(hex.startIndex, offsetBy: i)
            let end = hex.index(start, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            return String(hex[start..<end])
        }
        return Redactor(secrets: [hex, pairs.joined(separator: " "), pairs.joined(separator: ":")])
    }

    func redact(_ message: String) -> String {
        var out = message
        for secret in secrets { out = out.replacingOccurrences(of: secret, with: Self.marker, options: .caseInsensitive) }
        return out
    }
}

// MARK: - Command line options

/// Splits `--name value` and `--flag` arguments. Anything unknown is an error, so typos are never ignored.
private struct ArgumentReader {
    let command: String
    var rest: [String]
    init(command: String, _ args: [String]) { self.command = command; self.rest = args }

    mutating func next() -> String? { rest.isEmpty ? nil : rest.removeFirst() }

    mutating func value(for option: String) throws -> String {
        guard let v = next(), !v.hasPrefix("--") else { throw ServiceError("\(command): \(option) needs a value.") }
        return v
    }

    func unknown(_ arg: String) -> ServiceError { ServiceError("\(command): unknown option \(arg).") }
}

struct DaemonOptions: Equatable {
    var configPath = ServicePaths.configFile
    var configPathGiven = false           // an explicitly named config file must exist, the default one may be absent
    var firmwarePath: String?
    var once = false
    var socketPath: String?
    var storePath: String?

    static func parse(_ args: [String]) throws -> DaemonOptions {
        var o = DaemonOptions()
        var r = ArgumentReader(command: "daemon", args)
        while let arg = r.next() {
            switch arg {
            case "--config": o.configPath = try r.value(for: arg); o.configPathGiven = true
            case "--fw": o.firmwarePath = try r.value(for: arg)
            case "--once": o.once = true
            case "--socket": o.socketPath = try r.value(for: arg)
            case "--store": o.storePath = try r.value(for: arg)
            default: throw r.unknown(arg)
            }
        }
        return o
    }
}

struct InstallOptions: Equatable {
    /// nil installs the service with no preset network (the menu bar app adds networks).
    var ssid: String?
    var channel: Int?
    var defaultRoute = false
    var firmwareSource: String?
    var dryRun = false

    static func parse(_ args: [String]) throws -> InstallOptions {
        var o = InstallOptions()
        var r = ArgumentReader(command: "install", args)
        while let arg = r.next() {
            switch arg {
            case "--ssid": o.ssid = try r.value(for: arg)
            case "--channel":
                let text = try r.value(for: arg)
                guard let n = Int(text) else { throw ServiceError("install: --channel needs a number, got \"\(text)\".") }
                o.channel = n
            case "--default-route": o.defaultRoute = true
            case "--fw": o.firmwareSource = try r.value(for: arg)
            case "--dry-run": o.dryRun = true
            default: throw r.unknown(arg)
            }
        }
        if let ssid = o.ssid { try ServiceConfig.validateSSID(ssid) }
        else if o.channel != nil || o.defaultRoute { throw ServiceError("install: --channel and --default-route only apply together with --ssid.") }
        if let c = o.channel { try ServiceConfig.validateChannel(c) }
        return o
    }
}

struct UninstallOptions: Equatable {
    var dryRun = false
    var keepConfig = false

    static func parse(_ args: [String]) throws -> UninstallOptions {
        var o = UninstallOptions()
        var r = ArgumentReader(command: "uninstall", args)
        while let arg = r.next() {
            switch arg {
            case "--dry-run": o.dryRun = true
            case "--keep-config": o.keepConfig = true
            default: throw r.unknown(arg)
            }
        }
        return o
    }
}

struct StatusOptions: Equatable {
    /// Testing aid: print the commands status would run instead of running them.
    var dryRun = false

    static func parse(_ args: [String]) throws -> StatusOptions {
        var o = StatusOptions()
        var r = ArgumentReader(command: "status", args)
        while let arg = r.next() {
            switch arg {
            case "--dry-run": o.dryRun = true
            default: throw r.unknown(arg)
            }
        }
        return o
    }
}

// MARK: - Passphrase policy

enum PassphrasePolicy {
    static let minLength = 8
    static let maxLength = 63

    /// nil if the length is acceptable, otherwise the message to show.
    static func problem(byteCount: Int) -> String? {
        (minLength...maxLength).contains(byteCount) ? nil : "A WPA2 passphrase is \(minLength) to \(maxLength) characters."
    }
}

// MARK: - Install and uninstall plans

/// What a plan writes into a file whose content is produced at run time.
enum PlannedPayload: Equatable {
    /// The configuration JSON. The text says what it contains, it never contains the key itself.
    case config(summary: String)
    case launchdPlist
}

/// One step of an install or uninstall. The same list is printed by --dry-run and executed otherwise,
/// so the dry run can never drift from what really happens.
enum PlannedAction: Equatable {
    case makeDirectory(path: String, mode: UInt16)
    case writeFile(path: String, mode: UInt16, payload: PlannedPayload)
    case copyFile(from: String, to: String, mode: UInt16)
    case run(argv: [String], ignoreFailure: Bool, retries: Int)
    case removeFile(path: String)
    case removeTree(path: String)
    case removeDirectoryIfEmpty(path: String)

    private static var owner: String { "root:wheel" }

    var text: String {
        switch self {
        case let .makeDirectory(path, mode):
            return "create directory \(path) (mode \(ServiceModes.octal(mode)), owner \(Self.owner))"
        case let .writeFile(path, mode, payload):
            switch payload {
            case let .config(summary):
                return "write \(path) atomically (mode \(ServiceModes.octal(mode)), owner \(Self.owner)): JSON with \(summary), and the derived key (never the passphrase, not shown here)"
            case .launchdPlist:
                return "write \(path) atomically (mode \(ServiceModes.octal(mode)), owner \(Self.owner)): the LaunchDaemon plist"
            }
        case let .copyFile(from, to, mode):
            return "copy \(from) to \(to) (mode \(ServiceModes.octal(mode)), owner \(Self.owner))"
        case let .run(argv, ignoreFailure, retries):
            var t = "run " + argv.joined(separator: " ")
            if ignoreFailure { t += " (failure ignored)" }
            if retries > 0 { t += " (up to \(retries) retries)" }
            return t
        case let .removeFile(path): return "remove file \(path)"
        case let .removeTree(path): return "remove directory \(path) and everything in it"
        case let .removeDirectoryIfEmpty(path): return "remove directory \(path) if it is empty"
        }
    }
}

enum ServicePlans {
    static func launchctl(_ args: [String], ignoreFailure: Bool, retries: Int = 0) -> PlannedAction {
        .run(argv: [ServicePaths.launchctl] + args, ignoreFailure: ignoreFailure, retries: retries)
    }

    static func install(_ o: InstallOptions, executableSource: String, firmwareSource: String, licenseSource: String) -> [PlannedAction] {
        var plan: [PlannedAction] = [.makeDirectory(path: ServicePaths.configDirectory, mode: ServiceModes.directory)]
        if let ssid = o.ssid {
            let summary = "ssid \"\(ssid)\", channel \(o.channel.map(String.init) ?? "auto"), default route \(o.defaultRoute ? "on" : "off"), firmware \(ServicePaths.firmware)"
            plan.append(.writeFile(path: ServicePaths.configFile, mode: ServiceModes.configFile, payload: .config(summary: summary)))
        }
        return plan + [
            .makeDirectory(path: ServicePaths.binaryDirectory, mode: ServiceModes.directory),
            .copyFile(from: executableSource, to: ServicePaths.binary, mode: ServiceModes.executable),
            .makeDirectory(path: ServicePaths.shareDirectory, mode: ServiceModes.directory),
            .copyFile(from: firmwareSource, to: ServicePaths.firmware, mode: ServiceModes.firmware),
            .copyFile(from: licenseSource, to: ServicePaths.license, mode: ServiceModes.license),
            .writeFile(path: ServicePaths.plist, mode: ServiceModes.plist, payload: .launchdPlist),
            // bootout fails when the service is not loaded yet, which is fine on a first install.
            launchctl(["bootout", ServicePaths.serviceTarget], ignoreFailure: true),
            // bootstrap can fail for a moment while the old instance is still being removed.
            launchctl(["bootstrap", "system", ServicePaths.plist], ignoreFailure: false, retries: 3),
            launchctl(["kickstart", "-k", ServicePaths.serviceTarget], ignoreFailure: false),
        ]
    }

    /// The firmware directory is removed too: `install` created it, and a reinstall copies the files again.
    static func uninstall(_ o: UninstallOptions) -> [PlannedAction] {
        var plan: [PlannedAction] = [
            launchctl(["bootout", ServicePaths.serviceTarget], ignoreFailure: true),
            .removeFile(path: ServicePaths.plist),
            .removeTree(path: ServicePaths.binaryDirectory),
            .removeTree(path: ServicePaths.shareDirectory),
        ]
        if !o.keepConfig {
            plan.append(.removeFile(path: ServicePaths.configFile))
            plan.append(.removeFile(path: ServicePaths.networkStore))
            plan.append(.removeDirectoryIfEmpty(path: ServicePaths.configDirectory))
        }
        return plan
    }

    /// Where the license notice for a firmware file is expected: next to the firmware, then in ./firmware.
    static func licenseCandidates(firmwareSource: String) -> [String] {
        let dir = (firmwareSource as NSString).deletingLastPathComponent
        let beside = (dir.isEmpty ? "." : dir) + "/" + ServicePaths.licenseFileName
        return [beside, "firmware/" + ServicePaths.licenseFileName]
    }
}

// MARK: - Status parsing

struct LaunchctlSummary: Equatable {
    var state: String?
    var pid: String?
    var lastExit: String?
    var runs: String?

    /// Reads the interesting lines of `launchctl print system/<label>`.
    static func parse(_ text: String) -> LaunchctlSummary {
        var s = LaunchctlSummary()
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let eq = line.range(of: " = ") else { continue }
            let key = String(line[line.startIndex..<eq.lowerBound])
            let value = String(line[eq.upperBound...]).trimmingCharacters(in: .whitespaces)
            if value == "{" { continue }
            switch key {
            case "state": if s.state == nil { s.state = value }
            case "pid": if s.pid == nil { s.pid = value }
            case "last exit code": if s.lastExit == nil { s.lastExit = value }
            case "runs": if s.runs == nil { s.runs = value }
            default: break
            }
        }
        return s
    }
}

struct TunnelInterface: Equatable {
    var name: String
    var address: String
    var peer: String?
}

enum IfconfigParser {
    /// The utun interfaces that carry an IPv4 address, from the output of `ifconfig`.
    static func tunnelInterfaces(_ text: String) -> [TunnelInterface] {
        var result: [TunnelInterface] = []
        var current: String?
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if let first = line.first, first != "\t", first != " " {
                if let colon = line.firstIndex(of: ":") { current = String(line[line.startIndex..<colon]) } else { current = nil }
                continue
            }
            guard let name = current, name.hasPrefix("utun") else { continue }
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard tokens.count >= 2, tokens[0] == "inet" else { continue }
            let peer = tokens.count >= 4 && tokens[2] == "-->" ? tokens[3] : nil
            result.append(TunnelInterface(name: name, address: tokens[1], peer: peer))
        }
        return result
    }
}

enum LogTail {
    /// The last `count` non-empty lines of a text.
    static func lastLines(_ text: String, count: Int) -> [String] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        return Array(lines.suffix(count))
    }

    /// The line the daemon writes when the tunnel is configured. `status` finds the leased address in it.
    static func tunnelUpLine(name: String, address: String, peer: String, netmask: String, mtu: Int) -> String {
        "tunnel \(name) up, address \(address) peer \(peer) netmask \(netmask) mtu \(mtu)"
    }

    /// The address of the most recent "tunnel ... up, address A" line, so `status` can compare it with ifconfig.
    static func lastTunnelAddress(in lines: [String]) -> String? {
        for line in lines.reversed() {
            guard let up = line.range(of: " up, address ") else { continue }
            let rest = line[up.upperBound...]
            if let token = rest.split(separator: " ").first { return String(token) }
        }
        return nil
    }
}

/// Everything `status` reports, collected first and rendered here so the output can be tested.
struct StatusReport {
    var plistExists = false
    var configExists = false
    /// nil when the configuration could not be read, with the reason in `configProblem`.
    var config: ServiceConfig?
    var configProblem: String?
    var launchctl: LaunchctlSummary?
    var launchctlProblem: String?
    var dongleCheck: String = "not checked"
    var leasedAddress: String?
    var tunnels: [TunnelInterface] = []
    var logLines: [String] = []
    var logProblem: String?

    func render() -> [String] {
        var out: [String] = []
        out.append("service plist   : \(plistExists ? "present" : "missing") (\(ServicePaths.plist))")
        out.append("config          : \(configExists ? "present" : "missing") (\(ServicePaths.configFile))")
        if let config {
            out.append("  ssid          : \(config.ssid)")
            out.append("  channel       : \(config.channel.map(String.init) ?? "auto (5 GHz first, then 2.4 GHz)")")
            out.append("  default route : \(config.defaultRoute ? "on" : "off")")
        } else if let configProblem {
            out.append("  details       : \(configProblem)")
        }
        if let l = launchctl {
            out.append("launchd         : state \(l.state ?? "unknown"), pid \(l.pid ?? "none"), last exit \(l.lastExit ?? "unknown"), runs \(l.runs ?? "unknown")")
        } else {
            out.append("launchd         : \(launchctlProblem ?? "not loaded")")
        }
        out.append("dongle          : \(dongleCheck)")
        if let leased = leasedAddress {
            if let t = tunnels.first(where: { $0.address == leased }) {
                out.append("tunnel          : \(t.name) is up with the leased address \(leased)" + (t.peer.map { " (peer \($0))" } ?? ""))
            } else {
                out.append("tunnel          : no utun interface has the last leased address \(leased)")
            }
        } else if tunnels.isEmpty {
            out.append("tunnel          : no utun interface with an IPv4 address found, and the log shows no lease")
        } else {
            out.append("tunnel          : the log shows no lease; utun interfaces with an IPv4 address: " + tunnels.map { "\($0.name) \($0.address)" }.joined(separator: ", "))
        }
        out.append("log (last \(logLines.count) lines of \(ServicePaths.logFile)):")
        if let logProblem { out.append("  \(logProblem)") }
        for l in logLines { out.append("  " + l) }
        return out
    }
}
