import Foundation

public struct OnboardingStatus: Codable, Sendable, Equatable {
    public struct TunnelState: Codable, Sendable, Equatable {
        public let running: String?
        public let origin: String?
    }

    public let initialized: Bool
    public let hasUsers: Bool
    public let instanceId: String
    public let version: String
    public let platform: String
    public let origin: String
    public let tunnel: TunnelState
    public let cloudflareAccessEnabled: Bool
    public let oidcProviderCount: Int
}

public enum TargetPlatform: String, CaseIterable, Identifiable, Sendable {
    case macos, linux, windows, android, ios

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .macos: "macOS Service (launchd)"
        case .linux: "Linux Service (systemd)"
        case .windows: "Windows (WSL2)"
        case .android: "Android APK (Control-Plane Hub)"
        case .ios: "iOS App (Remote Setup + Foreground Hub)"
        }
    }

    public var installCommand: String {
        switch self {
        case .macos, .linux:
            "curl -fsSL https://github.com/juslintek/harness/releases/latest/download/install.sh | sh"
        case .windows:
            "curl -fsSL https://github.com/juslintek/harness/releases/latest/download/install.sh | sh"
        case .android:
            "Download harness-android-debug.apk from https://github.com/juslintek/harness/releases/latest"
        case .ios:
            "On a Mac, run xcodegen generate in the ios directory. Open Harness.xcodeproj in Xcode, select your signing team and run on your device. The release IPA is unsigned."
        }
    }

    public var serviceCommand: String {
        switch self {
        case .macos, .linux: "harness service install --port 4100"
        case .windows: "~/.local/bin/harness service install --port 4100"
        case .android: "Open Harness app -> Host server on this Android device"
        case .ios: "Open Harness app -> Onboarding Wizard -> Start Local Hub or Set Up Remote Host"
        }
    }

    public var summary: String {
        switch self {
        case .macos: "Full control plane + sandbox-exec agent workers as a LaunchAgent."
        case .linux: "Full control plane + bubblewrap agent workers as a systemd user service."
        case .windows: "Run both commands inside a WSL2 Linux distribution with systemd enabled."
        case .android: "Control-plane hub in an Android Foreground Service (LAN / Tailscale)."
        case .ios: "Remote host setup wizard + optional foreground-only local hub."
        }
    }
}

public struct ServiceInstallSpec: Sendable, Equatable {
    public let plistURL: URL
    public let logDirURL: URL
    public let plistContent: String
    public let commandArguments: [String]
}

public enum ServiceInstaller {
    public static let label = "dev.harness.server"

    public static func makeLaunchdSpec(
        binaryPath: String,
        homeDirectory: URL,
        port: Int = 4100,
        host: String = "127.0.0.1",
        launchAgentsDir: URL? = nil
    ) throws -> ServiceInstallSpec {
        guard (1...65535).contains(port) else {
            throw NSError(domain: "ServiceInstaller", code: 1, userInfo: [NSLocalizedDescriptionKey: "Port must be 1..65535"])
        }
        let safePattern = try NSRegularExpression(pattern: "^[A-Za-z0-9_@+=:,./-]+$")
        for value in [binaryPath, homeDirectory.path, host] {
            let range = NSRange(value.startIndex..<value.endIndex, in: value)
            if safePattern.firstMatch(in: value, range: range) == nil {
                throw NSError(domain: "ServiceInstaller", code: 2, userInfo: [NSLocalizedDescriptionKey: "Unsafe path character in \(value)"])
            }
        }
        let baseAgents = launchAgentsDir ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents")
        let plistURL = baseAgents.appendingPathComponent("\(label).plist")
        let logDirURL = homeDirectory.appendingPathComponent("logs")
        let logPath = logDirURL.appendingPathComponent("harness.log").path
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>Label</key>
          <string>\(label)</string>
          <key>ProgramArguments</key>
          <array>
            <string>\(binaryPath)</string>
            <string>serve</string>
          </array>
          <key>EnvironmentVariables</key>
          <dict>
            <key>HARNESS_HOME</key>
            <string>\(homeDirectory.path)</string>
            <key>HARNESS_PORT</key>
            <string>\(port)</string>
            <key>HARNESS_HOST</key>
            <string>\(host)</string>
          </dict>
          <key>RunAtLoad</key>
          <true/>
          <key>KeepAlive</key>
          <true/>
          <key>ThrottleInterval</key>
          <integer>10</integer>
          <key>StandardOutPath</key>
          <string>\(logPath)</string>
          <key>StandardErrorPath</key>
          <string>\(logPath)</string>
        </dict>
        </plist>
        """
        return ServiceInstallSpec(
            plistURL: plistURL,
            logDirURL: logDirURL,
            plistContent: plist,
            commandArguments: [binaryPath, "service", "install", "--port", "\(port)", "--host", host, "--home", homeDirectory.path]
        )
    }

    public static func installLaunchdService(spec: ServiceInstallSpec) throws {
        try installLaunchdService(spec: spec, launchctl: runLaunchctl)
    }

    static func installLaunchdService(spec: ServiceInstallSpec, launchctl: ([String]) throws -> Void) throws {
        let fm = FileManager.default
        guard let binary = spec.commandArguments.first, binary.hasPrefix("/"),
              fm.isExecutableFile(atPath: binary),
              try URL(fileURLWithPath: binary).resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw NSError(domain: "ServiceInstaller", code: 3, userInfo: [NSLocalizedDescriptionKey: "Harness needs an executable server binary to install the service."])
        }
        let directory = spec.plistURL.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try fm.createDirectory(at: spec.logDirURL, withIntermediateDirectories: true)
        let staged = directory.appendingPathComponent(".harness-\(UUID().uuidString)")
        let contents = Data(spec.plistContent.utf8)
        try contents.write(to: staged, options: .withoutOverwriting)
        defer { try? fm.removeItem(at: staged) }
        try fm.linkItem(at: staged, to: spec.plistURL)
        do {
            try launchctl(["bootstrap", "gui/\(getuid())", spec.plistURL.path])
        } catch {
            var original = stat()
            var installed = stat()
            if lstat(staged.path, &original) == 0, lstat(spec.plistURL.path, &installed) == 0,
               original.st_dev == installed.st_dev, original.st_ino == installed.st_ino,
               (try? Data(contentsOf: staged)) == contents {
                try fm.removeItem(at: spec.plistURL)
            }
            throw error
        }
    }

    private static func runLaunchctl(_ arguments: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = arguments
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            throw NSError(domain: "ServiceInstaller", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "launchctl bootstrap failed with exit code \(proc.terminationStatus)"])
        }
    }
}
