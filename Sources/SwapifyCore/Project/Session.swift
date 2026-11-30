import Foundation

/// What swapify knows about one running app. Stored in `.swapify/session.json`
/// next to `swapify.json`.
public struct Session: Codable, Sendable {
    /// Where an app is built for and runs.
    public enum Platform: String, Codable, Sendable {
        case simulator, device, mac

        /// The platform of a compile command's `-target` triple, or nil for another one,
        /// such as watchOS.
        init?(target: String) {
            if target.contains("-macos") { self = .mac }
            else if target.contains("-ios") { self = target.hasSuffix("-simulator") ? .simulator : .device }
            else { return nil }
        }

        /// The platform of a compile command, or nil if it does not say.
        init?(command: [String]) {
            guard let index = command.firstIndex(of: "-target"), index + 1 < command.count else { return nil }
            self.init(target: command[index + 1])
        }

        var runCommand: String { self == .device ? "swapify run --device" : self == .mac ? "swapify run --mac" : "swapify run" }
        var name: String { self == .device ? "a device" : self == .mac ? "macOS" : "the simulator" }
    }

    public var appPath: String?
    public var bundleID: String?
    public var udid: String?
    public var deviceSet: String?
    public var port: UInt16 = 0
    /// The device's name when the app runs on a device, nil on a simulator.
    public var deviceName: String?
    /// A device app: the SHA-1 of the certificate that signed it, which signs patches too.
    public var signingIdentity: String?
    /// A device app: the detached `devicectl` that holds its console and tunnel.
    public var consolePID: Int32?
    /// A device app: the CoreDevice tunnel address the agent is reached on.
    public var host: String?
    /// The token the app's agent asks for. A new random one per launch.
    public var token: String?
    public var generation = 0
    /// Source file path -> the swift-frontend command that compiled it.
    public var commands: [String: [String]] = [:]
    /// A file the build did not compile -> the compiled file whose command it borrows.
    public var borrowed: [String: String] = [:]
    /// Files reloaded since the last build, in the order of their first reload.
    public var changed: [String] = []

    /// What the last build was for. `commands` and the built copies of the files are its.
    public var builtFor: Platform?
    /// Where the app that swapify launched last runs. A run that builds for one platform
    /// and then fails to launch leaves the app of the other one: the two then differ, and
    /// the build's commands do not fit the app.
    public var runningOn: Platform?

    public init() {}

    public var builtForMac: Bool { builtFor == .mac }

    /// The command that builds and launches the app where it runs now.
    public var runCommand: String { (runningOn ?? builtFor ?? .simulator).runCommand }

    /// A random 128-bit token, as 32 hex digits. The system generator is cryptographically
    /// secure on Apple platforms and cannot fail.
    public static func newToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<2).map { _ in String(UInt64.random(in: .min ... .max, using: &generator), radix: 16) }
            .map { String(repeating: "0", count: 16 - $0.count) + $0 }.joined()
    }

    /// Missing keys keep their defaults, so files from older versions load.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        appPath = try container.decodeIfPresent(String.self, forKey: .appPath)
        bundleID = try container.decodeIfPresent(String.self, forKey: .bundleID)
        udid = try container.decodeIfPresent(String.self, forKey: .udid)
        deviceSet = try container.decodeIfPresent(String.self, forKey: .deviceSet)
        port = try container.decodeIfPresent(UInt16.self, forKey: .port) ?? 0
        deviceName = try container.decodeIfPresent(String.self, forKey: .deviceName)
        signingIdentity = try container.decodeIfPresent(String.self, forKey: .signingIdentity)
        consolePID = try container.decodeIfPresent(Int32.self, forKey: .consolePID)
        host = try container.decodeIfPresent(String.self, forKey: .host)
        token = try container.decodeIfPresent(String.self, forKey: .token)
        generation = try container.decodeIfPresent(Int.self, forKey: .generation) ?? 0
        commands = try container.decodeIfPresent([String: [String]].self, forKey: .commands) ?? [:]
        borrowed = try container.decodeIfPresent([String: String].self, forKey: .borrowed) ?? [:]
        changed = try container.decodeIfPresent([String].self, forKey: .changed) ?? []
        // Sessions of 0.2.0 and earlier have no platforms: they told them by the app's path.
        let products = appPath.map { $0.contains("-iphoneos/") ? Platform.device : $0.contains("/Build/Products/Debug/") ? .mac : .simulator }
        builtFor = try container.decodeIfPresent(Platform.self, forKey: .builtFor) ?? products
        runningOn = try container.decodeIfPresent(Platform.self, forKey: .runningOn)
            ?? (deviceName != nil ? .device : port == 0 ? nil : products)
    }
}
