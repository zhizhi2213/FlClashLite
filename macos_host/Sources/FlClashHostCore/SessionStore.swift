import Foundation

public enum HostLogger {
    private static let lock = NSLock()
    private static let logURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/FlClashLite", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("host.log")
    }()

    public static func log(_ message: String) {
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(message)\n"
        fputs(line, stderr)
        lock.lock()
        defer { lock.unlock() }
        guard let data = line.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: logURL.path) {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path),
               let size = attrs[.size] as? UInt64, size > 1_048_576 {
                try? data.write(to: logURL, options: .atomic)
                return
            }
            if let handle = try? FileHandle(forWritingTo: logURL) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
                try? handle.close()
            }
        } else {
            try? data.write(to: logURL, options: .atomic)
        }
    }
}

public struct HostPreferences: Codable, Equatable {
    /// Minutes after closing the UI window before automatically exiting the UI into lightweight mode.
    /// `0` = immediately on window close; `-1` = manual only (never auto-enter).
    public var autoLightweightMinutes: Int
    /// Whether to keep UI closed on startup (silent lightweight start).
    public var silentLaunch: Bool

    public init(autoLightweightMinutes: Int = 5, silentLaunch: Bool = true) {
        self.autoLightweightMinutes = autoLightweightMinutes
        self.silentLaunch = silentLaunch
    }
}

/// Snapshot of the last successful session applied by `FlClashUI` or updated from the menu bar,
/// enabling silent boot into lightweight mode without launching Flutter.
public struct LastSessionSnapshot: Codable {
    public var initParamsJSON: Data?
    public var applyParamsJSON: Data?
    public var mode: String
    public var tunEnabled: Bool
    public var engineRunning: Bool
    public var selections: [String: String]
    public var systemProxyEnabled: Bool
    public var systemProxyPort: Int
    public var systemProxyBypass: [String]
    public var systemProxyPacScript: String?

    public init(
        initParamsJSON: Data? = nil,
        applyParamsJSON: Data? = nil,
        mode: String = "rule",
        tunEnabled: Bool = false,
        engineRunning: Bool = false,
        selections: [String: String] = [:],
        systemProxyEnabled: Bool = false,
        systemProxyPort: Int = 7890,
        systemProxyBypass: [String] = [],
        systemProxyPacScript: String? = nil
    ) {
        self.initParamsJSON = initParamsJSON
        self.applyParamsJSON = applyParamsJSON
        self.mode = mode
        self.tunEnabled = tunEnabled
        self.engineRunning = engineRunning
        self.selections = selections
        self.systemProxyEnabled = systemProxyEnabled
        self.systemProxyPort = systemProxyPort
        self.systemProxyBypass = systemProxyBypass
        self.systemProxyPacScript = systemProxyPacScript
    }

    /// Merges the latest proxy group selections into the cached `config.apply` params.
    /// Note: `mode` and `tun` are applied via a follow-up `config.patch` because Concord's
    /// `HostSettings` only carries controller/credential fields.
    public func mergedApplyParams() -> [String: Any]? {
        guard let raw = applyParamsJSON,
              let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            return nil
        }
        var root = obj
        guard var source = root["source"] as? [String: Any],
              let kind = source.keys.first,
              var inner = source[kind] as? [String: Any] else {
            return root
        }
        var mergedSelection = (inner["selection"] as? [String: String]) ?? [:]
        for (group, proxy) in selections {
            mergedSelection[group] = proxy
        }
        inner["selection"] = mergedSelection
        source[kind] = inner
        root["source"] = source
        return root
    }
}

public final class SessionStore {
    public let baseDir: URL
    private let preferencesURL: URL
    private let snapshotURL: URL
    private let lock = NSLock()

    public init(baseDir: URL? = nil) {
        let dir = baseDir ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/FlClashLite", isDirectory: true)
        self.baseDir = dir
        self.preferencesURL = dir.appendingPathComponent("preferences.json")
        self.snapshotURL = dir.appendingPathComponent("last_session.json")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    public func loadPreferences() -> HostPreferences {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: preferencesURL),
              let prefs = try? JSONDecoder().decode(HostPreferences.self, from: data) else {
            return HostPreferences()
        }
        return prefs
    }

    public func savePreferences(_ prefs: HostPreferences) {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? JSONEncoder().encode(prefs) else { return }
        try? data.write(to: preferencesURL, options: .atomic)
    }

    public func loadSnapshot() -> LastSessionSnapshot {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: snapshotURL),
              let snap = try? JSONDecoder().decode(LastSessionSnapshot.self, from: data) else {
            return LastSessionSnapshot()
        }
        return snap
    }

    public func updateSnapshot(_ mutate: (inout LastSessionSnapshot) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        var snap: LastSessionSnapshot
        if let data = try? Data(contentsOf: snapshotURL),
           let decoded = try? JSONDecoder().decode(LastSessionSnapshot.self, from: data) {
            snap = decoded
        } else {
            snap = LastSessionSnapshot()
        }
        mutate(&snap)
        if let encoded = try? JSONEncoder().encode(snap) {
            try? encoded.write(to: snapshotURL, options: .atomic)
        }
    }
}
