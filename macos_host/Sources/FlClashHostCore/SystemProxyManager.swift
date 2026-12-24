import Foundation

/// Manages macOS system HTTP/HTTPS/SOCKS proxy via `networksetup` concurrently across
/// active network services, guaranteeing fast (~100ms) and reliable restoration on stop/exit.
public final class SystemProxyManager {
    private let queue = DispatchQueue(label: "com.flclashlite.systemproxy")
    private var appliedServices: [String] = []
    private var active = false

    public init() {}

    public var isEnabled: Bool {
        queue.sync { active }
    }

    public func apply(
        enabled: Bool,
        port: Int,
        bypassDomain: [String] = [],
        pacScript: String? = nil
    ) -> String? {
        queue.sync {
            if enabled {
                return enableLocked(port: port, bypassDomain: bypassDomain, pacScript: pacScript)
            } else {
                return disableLocked()
            }
        }
    }

    /// Unconditionally disables system proxy across all active macOS network services,
    /// even if `active` was false (e.g. inherited from a prior run or UI toggle).
    public func disableAll() {
        queue.sync {
            _ = disableLocked()
        }
    }

    public func restoreIfNeeded() {
        queue.sync {
            if active {
                _ = disableLocked()
            }
        }
    }

    private func enableLocked(port: Int, bypassDomain: [String], pacScript: String?) -> String? {
        guard port > 0 && port <= 65535 else {
            return "Invalid proxy port: \(port)"
        }
        let services = activeNetworkServices()
        guard !services.isEmpty else {
            return "No active macOS network service found"
        }

        let portStr = String(port)
        let bypass = bypassDomain.filter { $0 != "<local>" }
        let finalBypass = bypass.isEmpty
            ? ["127.0.0.1", "localhost", "::1", "*.local"]
            : bypass

        let errLock = NSLock()
        var errors: [String] = []
        let group = DispatchGroup()

        for service in services {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                var localErrors: [String] = []
                if let pac = pacScript, !pac.isEmpty {
                    _ = self.runNetworkSetup(["-setwebproxystate", service, "off"])
                    _ = self.runNetworkSetup(["-setsecurewebproxystate", service, "off"])
                    _ = self.runNetworkSetup(["-setsocksfirewallproxystate", service, "off"])
                    if let err = self.runNetworkSetup(["-setautoproxyurl", service, pac]) {
                        localErrors.append(err)
                    }
                    if let err = self.runNetworkSetup(["-setautoproxystate", service, "on"]) {
                        localErrors.append(err)
                    }
                } else {
                    _ = self.runNetworkSetup(["-setautoproxystate", service, "off"])
                    if let err = self.runNetworkSetup(["-setwebproxy", service, "127.0.0.1", portStr]) {
                        localErrors.append(err)
                    }
                    if let err = self.runNetworkSetup(["-setsecurewebproxy", service, "127.0.0.1", portStr]) {
                        localErrors.append(err)
                    }
                    if let err = self.runNetworkSetup(["-setsocksfirewallproxy", service, "127.0.0.1", portStr]) {
                        localErrors.append(err)
                    }
                    _ = self.runNetworkSetup(["-setproxybypassdomains", service] + finalBypass)
                    _ = self.runNetworkSetup(["-setwebproxystate", service, "on"])
                    _ = self.runNetworkSetup(["-setsecurewebproxystate", service, "on"])
                    _ = self.runNetworkSetup(["-setsocksfirewallproxystate", service, "on"])
                }
                if !localErrors.isEmpty {
                    errLock.lock()
                    errors.append(contentsOf: localErrors)
                    errLock.unlock()
                }
            }
        }
        group.wait()

        appliedServices = services
        active = true
        return errors.isEmpty ? nil : errors.joined(separator: "; ")
    }

    private func disableLocked() -> String? {
        let services = activeNetworkServices()
        let targets = services.isEmpty ? appliedServices : services
        guard !targets.isEmpty else {
            appliedServices = []
            active = false
            return nil
        }

        let errLock = NSLock()
        var errors: [String] = []
        let group = DispatchGroup()

        for service in targets {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                var localErrors: [String] = []
                _ = self.runNetworkSetup(["-setautoproxystate", service, "off"])
                if let err = self.runNetworkSetup(["-setwebproxystate", service, "off"]) {
                    localErrors.append(err)
                }
                if let err = self.runNetworkSetup(["-setsecurewebproxystate", service, "off"]) {
                    localErrors.append(err)
                }
                if let err = self.runNetworkSetup(["-setsocksfirewallproxystate", service, "off"]) {
                    localErrors.append(err)
                }
                _ = self.runNetworkSetup(["-setproxybypassdomains", service, "Empty"])
                if !localErrors.isEmpty {
                    errLock.lock()
                    errors.append(contentsOf: localErrors)
                    errLock.unlock()
                }
            }
        }
        group.wait()

        appliedServices = []
        active = false
        return errors.isEmpty ? nil : errors.joined(separator: "; ")
    }

    private func activeNetworkServices() -> [String] {
        guard let output = runCommand("/usr/sbin/networksetup", ["-listallnetworkservices"]) else {
            return []
        }
        let candidates = output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("*") && !$0.hasPrefix("An asterisk ") }

        let preferred = candidates.filter { name in
            let lower = name.lowercased()
            return !lower.contains("bluetooth") && !lower.contains("thunderbolt bridge")
        }
        return preferred.isEmpty ? candidates : preferred
    }

    private func runNetworkSetup(_ args: [String], timeout: TimeInterval = 3.0) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        proc.arguments = args
        let errPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe

        let done = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in done.signal() }
        do {
            try proc.run()
        } catch {
            return error.localizedDescription
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            proc.terminate()
            return "networksetup \(args.first ?? "") timed out"
        }
        if proc.terminationStatus == 0 {
            return nil
        }
        let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return "networksetup \(args.first ?? "") failed (\(proc.terminationStatus)): \(errText)"
    }

    private func runCommand(_ path: String, _ args: [String], timeout: TimeInterval = 3.0) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let outPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        let done = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in done.signal() }
        do {
            try proc.run()
        } catch {
            return nil
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            proc.terminate()
            return nil
        }
        guard proc.terminationStatus == 0 else { return nil }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)
    }
}
