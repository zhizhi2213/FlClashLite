import Foundation

/// Manages macOS system HTTP/HTTPS/SOCKS proxy via `networksetup` and guarantees
/// clean restoration when exiting or when macOS shuts down.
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

        var errors: [String] = []
        let portStr = String(port)
        let bypass = bypassDomain.isEmpty
            ? ["127.0.0.1", "localhost", "::1", "*.local"]
            : bypassDomain

        for service in services {
            if let pac = pacScript, !pac.isEmpty {
                // Keep direct host proxy off when PAC URL is provided.
                _ = runNetworkSetup(["-setautoproxyurl", service, pac])
                _ = runNetworkSetup(["-setautoproxystate", service, "on"])
            } else {
                if let err = runNetworkSetup(["-setwebproxy", service, "127.0.0.1", portStr]) {
                    errors.append(err)
                }
                if let err = runNetworkSetup(["-setsecurewebproxy", service, "127.0.0.1", portStr]) {
                    errors.append(err)
                }
                if let err = runNetworkSetup(["-setsocksfirewallproxy", service, "127.0.0.1", portStr]) {
                    errors.append(err)
                }
                _ = runNetworkSetup(["-setwebproxystate", service, "on"])
                _ = runNetworkSetup(["-setsecurewebproxystate", service, "on"])
                _ = runNetworkSetup(["-setsocksfirewallproxystate", service, "on"])
                _ = runNetworkSetup(["-setproxybypassdomains", service] + bypass)
            }
        }
        appliedServices = services
        active = true
        return errors.isEmpty ? nil : errors.joined(separator: "; ")
    }

    private func disableLocked() -> String? {
        let services = appliedServices.isEmpty ? activeNetworkServices() : appliedServices
        var errors: [String] = []
        for service in services {
            if let err = runNetworkSetup(["-setwebproxystate", service, "off"]) {
                errors.append(err)
            }
            if let err = runNetworkSetup(["-setsecurewebproxystate", service, "off"]) {
                errors.append(err)
            }
            if let err = runNetworkSetup(["-setsocksfirewallproxystate", service, "off"]) {
                errors.append(err)
            }
            _ = runNetworkSetup(["-setautoproxystate", service, "off"])
        }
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
            .dropFirst() // header line "An asterisk (*) denotes..."
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("*") }

        // Prefer services that look like standard active interfaces (Wi-Fi / Ethernet / USB LAN).
        let preferred = candidates.filter { name in
            let lower = name.lowercased()
            return !lower.contains("bluetooth") && !lower.contains("thunderbolt bridge")
        }
        return preferred.isEmpty ? candidates : preferred
    }

    private func runNetworkSetup(_ args: [String]) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        proc.arguments = args
        let errPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe
        do {
            try proc.run()
            proc.waitUntilExit()
            if proc.terminationStatus == 0 {
                return nil
            }
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return "networksetup \(args.first ?? "") failed (\(proc.terminationStatus)): \(errText)"
        } catch {
            return error.localizedDescription
        }
    }

    private func runCommand(_ path: String, _ args: [String]) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return nil }
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }
}
