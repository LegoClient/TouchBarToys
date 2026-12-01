import Foundation

/// Launch-at-login via a plain LaunchAgent. SMAppService wants a Developer ID
/// signature; a user LaunchAgent works for a locally built, ad-hoc-signed app.
enum LoginItem {
    static let label = "com.touchbartoys.app"

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    /// Only writes or removes the LaunchAgent; it takes effect at next login.
    /// It used to `launchctl bootstrap` on enable, which has RunAtLoad start a
    /// second copy of the app on the spot, and `bootout` on disable, which
    /// stops the job's process: if this copy was launched at login, unticking
    /// the option quit the app.
    static func set(_ enabled: Bool) {
        let url = plistURL
        if enabled {
            let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": [exe],
                "RunAtLoad": true,
                "KeepAlive": false,
                "ProcessType": "Interactive",
            ]
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? PropertyListSerialization.data(
                fromPropertyList: plist, format: .xml, options: 0) {
                try? data.write(to: url)
            }
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
