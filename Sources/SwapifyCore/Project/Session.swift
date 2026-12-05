import Foundation

/// What swapify knows about a project's app: the last build, and the app that swapify
/// launched last. Stored in `.swapify/session.json` next to `swapify.json`.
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

        var runCommand: String { self == .device ? "swapify run --device" : self == .mac ? "swapify run --mac" : "swapify run" }
        var name: String { self == .device ? "a device" : self == .mac ? "macOS" : "the simulator" }
    }

    /// The last build: what it made, and what a patch needs of it.
    public struct Build: Codable, Sendable {
        /// What the build was for. `commands` and the built copies of the files are its.
        /// Nil before the first build.
        public var platform: Platform?
        public var appPath: String?
        public var bundleID: String?
        /// Source file path -> the swift-frontend command that compiled it.
        public var commands: [String: CompileCommand] = [:]
        /// A file the build did not compile -> the compiled file whose command it borrows.
        public var borrowed: [String: String] = [:]
        /// Files reloaded since the last build, in the order of their first reload.
        public var changed: [String] = []

        public init() {}

        /// `commands` are not in `session.json`: `Workspace` keeps them in `commands.json`.
        /// A session of swapify 0.5.0 has them, and they still load.
        private enum CodingKeys: String, CodingKey {
            case platform, appPath, bundleID, commands, borrowed, changed
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            platform = try container.decodeIfPresent(Platform.self, forKey: .platform)
            appPath = try container.decodeIfPresent(String.self, forKey: .appPath)
            bundleID = try container.decodeIfPresent(String.self, forKey: .bundleID)
            commands = try container.decodeIfPresent([String: CompileCommand].self, forKey: .commands) ?? [:]
            borrowed = try container.decodeIfPresent([String: String].self, forKey: .borrowed) ?? [:]
            changed = try container.decodeIfPresent([String].self, forKey: .changed) ?? []
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(platform, forKey: .platform)
            try container.encodeIfPresent(appPath, forKey: .appPath)
            try container.encodeIfPresent(bundleID, forKey: .bundleID)
            try container.encode(borrowed, forKey: .borrowed)
            try container.encode(changed, forKey: .changed)
        }
    }

    /// The app that swapify launched last. Each launch makes a new one, so nothing of an
    /// earlier launch stays.
    public struct Launch: Codable, Sendable {
        /// Where the app runs, with what only that place has.
        public enum Place: Codable, Sendable {
            case simulator(udid: String, deviceSet: String?)
            case device(OnDevice)
            case mac
        }

        public struct OnDevice: Codable, Sendable {
            public var udid: String
            public var name: String
            /// The SHA-1 of the certificate that signed the app, which signs patches too.
            public var signingIdentity: String
            /// The detached `devicectl` that holds the app's console and tunnel.
            public var consolePID: Int32?
            /// The CoreDevice tunnel address the agent is reached on.
            public var host: String?

            public init(udid: String, name: String, signingIdentity: String, consolePID: Int32? = nil, host: String? = nil) {
                self.udid = udid
                self.name = name
                self.signingIdentity = signingIdentity
                self.consolePID = consolePID
                self.host = host
            }
        }

        public var place: Place
        /// The port the app's agent listens on.
        public var port: UInt16
        /// The token the agent asks for. A new random one per launch.
        public var token: String
        /// The app's count of loaded patches.
        public var generation = 0

        public init(place: Place, port: UInt16, token: String = Session.newToken()) {
            self.place = place
            self.port = port
            self.token = token
        }

        public var platform: Platform {
            switch place {
            case .simulator: .simulator
            case .device: .device
            case .mac: .mac
            }
        }

        /// What a launch on a device has, or nil for another place.
        public var device: OnDevice? {
            get { if case .device(let device) = place { device } else { nil } }
            set { if let newValue { place = .device(newValue) } }
        }
    }

    public var build = Build()
    /// Nil until swapify has launched the app. A run that builds for one platform and then
    /// fails to launch leaves the app of the other one: the platforms of `build` and
    /// `launch` then differ, and the build's commands do not fit the app.
    public var launch: Launch?

    public init() {}

    /// The command that builds and launches the app where it runs now.
    public var runCommand: String { (launch?.platform ?? build.platform ?? .simulator).runCommand }

    /// A random 128-bit token, as 32 hex digits. The system generator is cryptographically
    /// secure on Apple platforms and cannot fail.
    public static func newToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<2).map { _ in String(UInt64.random(in: .min ... .max, using: &generator), radix: 16) }
            .map { String(repeating: "0", count: 16 - $0.count) + $0 }.joined()
    }
}
