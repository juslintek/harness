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
        case .windows: "Windows Service (PowerShell)"
        case .android: "Android APK (Control-Plane Hub)"
        case .ios: "iOS App (Remote Setup + Foreground Hub)"
        }
    }

    public var installCommand: String {
        switch self {
        case .macos, .linux:
            "curl -fsSL https://github.com/juslintek/harness/releases/latest/download/install.sh | sh"
        case .windows:
            "irm https://github.com/juslintek/harness/releases/latest/download/install.ps1 | iex"
        case .android:
            "Download harness-android-debug.apk from https://github.com/juslintek/harness/releases/latest"
        case .ios:
            "Install Harness iOS app from https://github.com/juslintek/harness/releases/latest"
        }
    }

    public var serviceCommand: String {
        switch self {
        case .macos, .linux: "harness service install --port 4100"
        case .windows: "harness.exe service install --port 4100"
        case .android: "Open Harness app -> Host server on this Android device"
        case .ios: "Open Harness app -> Onboarding Wizard -> Start Local Hub or Set Up Remote Host"
        }
    }

    public var summary: String {
        switch self {
        case .macos: "Full control plane + sandbox-exec agent workers as a LaunchAgent."
        case .linux: "Full control plane + bubblewrap agent workers as a systemd user service."
        case .windows: "Control plane + Web UI natively as a Windows background task/service."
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
        let fm = FileManager.default
        try fm.createDirectory(at: spec.plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: spec.logDirURL, withIntermediateDirectories: true)
        try spec.plistContent.write(to: spec.plistURL, atomically: true, encoding: .utf8)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        let uid = getuid()
        proc.arguments = ["bootstrap", "gui/\(uid)", spec.plistURL.path]
        let bootout = Process()
        bootout.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        bootout.arguments = ["bootout", "gui/\(uid)/\(label)"]
        try? bootout.run()
        bootout.waitUntilExit()
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            throw NSError(domain: "ServiceInstaller", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "launchctl bootstrap failed with exit code \(proc.terminationStatus)"])
        }
    }
}
