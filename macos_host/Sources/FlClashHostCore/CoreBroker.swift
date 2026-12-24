import Darwin
import Foundation

public struct ProxyGroupSummary: Equatable {
    public let name: String
    public let type: String
    public let now: String?
    public let all: [String]
    public let hidden: Bool

    public init(name: String, type: String, now: String?, all: [String], hidden: Bool = false) {
        self.name = name
        self.type = type
        self.now = now
        self.all = all
        self.hidden = hidden
    }
}

public struct BrokerRuntimeState {
    public var coreRunning: Bool = false
    public var corePid: Int32 = 0
    public var engineState: String = "created"
    public var mode: String = "rule"
    public var tunEnabled: Bool = false
    public var mixedPort: Int = 7890
    public var systemProxyEnabled: Bool = false
    public var uiAttached: Bool = false
    public var groups: [ProxyGroupSummary] = []

    public init() {}
}

public struct CoreRpcError: Error, CustomStringConvertible {
    public let method: String
    public let message: String

    public init(method: String, message: String) {
        self.method = method
        self.message = message
    }

    public var description: String {
        "Core RPC \(method) failed: \(message)"
    }
}

public protocol CoreBrokerDelegate: AnyObject {
    func brokerDidUpdateState(_ state: BrokerRuntimeState)
    func brokerDidReceiveOpenUIRequest()
    func brokerDidReceiveWindowVisibility(_ visible: Bool)
}

/// Hosts a single long-lived `FlClashCore` process over `concord-ipc/1` and acts as a
/// zero-disruption JSON-RPC 2.0 multiplexing broker for detachable `FlClashUI` sessions.
public final class CoreBroker {
    private static let hostRequestIdBase: Int64 = 900_000_000

    public let corePath: String
    public let runtimeDir: String
    public let coreSocketPath: String
    public let hostSocketPath: String
    public let store: SessionStore
    public let systemProxy: SystemProxyManager
    public weak var delegate: CoreBrokerDelegate?

    private let lock = NSLock()
    private let coreWriteQueue = DispatchQueue(label: "com.flclashlite.core.write")
    private let uiWriteQueue = DispatchQueue(label: "com.flclashlite.ui.write")
    private let controlQueue = DispatchQueue(label: "com.flclashlite.control", attributes: .concurrent)

    private var coreProcess: Process?
    private var coreServerFd: Int32 = -1
    private var coreFd: Int32 = -1
    private var hostServerFd: Int32 = -1
    private var stopped = false
    private var engineToggleInProgress = false

    /// Cached JSON body of `core.hello`'s `result` object so UI attach gets an instant answer.
    private var cachedHelloResultJSON: Data?

    /// Host-originated pending RPC calls.
    private var nextHostRequestId: Int64 = hostRequestIdBase
    private var hostPending: [Int64: (Result<Data, Error>) -> Void] = [:]

    /// Active UI bridge session (at most one attached Flutter UI at a time).
    private var uiEpoch: Int64 = 0
    private var uiFd: Int32 = -1
    private var uiIdBase: Int64 = 0
    /// mappedId -> (uiId, method, rawParamsForCaching)
    private var uiInflight: [Int64: (uiId: Int64, method: String?, paramsData: Data?)] = [:]
    /// subId -> mappedRequestId (used to cancel all UI watches cleanly on UI disconnect).
    private var uiActiveSubs: [Int64: Int64] = [:]

    private var state = BrokerRuntimeState()

    public init(
        corePath: String,
        runtimeDir: String? = nil,
        store: SessionStore = SessionStore(),
        systemProxy: SystemProxyManager = SystemProxyManager()
    ) {
        self.corePath = corePath
        let dir = runtimeDir ?? "/tmp/flclash-lite-\(getuid())"
        self.runtimeDir = dir
        self.coreSocketPath = (dir as NSString).appendingPathComponent("core.sock")
        self.hostSocketPath = (dir as NSString).appendingPathComponent("host.sock")
        self.store = store
        self.systemProxy = systemProxy
    }

    public func currentState() -> BrokerRuntimeState {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    public func start(replayLastSession: Bool = true) throws {
        signal(SIGPIPE, SIG_IGN)
        try startControlServer()
        try launchCore()
        if replayLastSession {
            replaySavedSessionIfPresent()
        }
        refreshRuntimeStateAsync()
    }

    public func shutdown() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        let hServer = hostServerFd
        hostServerFd = -1
        lock.unlock()

        if hServer >= 0 {
            Darwin.shutdown(hServer, SHUT_RDWR)
            close(hServer)
            unlink(hostSocketPath)
        }
        detachUIInternal(sendCancels: false)
        if systemProxy.isEnabled || store.loadSnapshot().systemProxyEnabled {
            systemProxy.disableAll()
        }
        stopCoreInternal()
    }

    // MARK: - Core Process Lifecycle

    public func launchCore() throws {
        stopCoreInternal()

        let token = ConcordHandshake.generateSessionToken()
        let serverFd = try UnixSocket.bindAndListen(path: coreSocketPath, backlog: 4)
        lock.lock()
        coreServerFd = serverFd
        cachedHelloResultJSON = nil
        lock.unlock()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: corePath)
        proc.arguments = [coreSocketPath]
        let stdinPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = stderrPipe

        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty, let msg = String(data: data, encoding: .utf8) {
                fputs("[FlClashCore] \(msg)", stderr)
            }
        }

        do {
            try proc.run()
        } catch {
            close(serverFd)
            unlink(coreSocketPath)
            throw error
        }

        let tokenLine = Data("\(token)\n".utf8)
        stdinPipe.fileHandleForWriting.write(tokenLine)
        try? stdinPipe.fileHandleForWriting.close()

        // Accept the Core's dial-back connection with a poll-based timeout
        // (macOS ignores SO_RCVTIMEO on listening sockets).
        let clientFd: Int32
        do {
            clientFd = try UnixSocket.acceptClient(serverFd: serverFd, timeoutMs: 10_000)
            try ConcordHandshake.respond(fd: clientFd, token: token)
        } catch {
            proc.terminate()
            close(serverFd)
            unlink(coreSocketPath)
            throw error
        }

        close(serverFd)
        unlink(coreSocketPath)

        lock.lock()
        coreServerFd = -1
        coreProcess = proc
        coreFd = clientFd
        state.coreRunning = true
        state.corePid = proc.processIdentifier
        state.engineState = "created"
        lock.unlock()

        startCoreReadLoop(fd: clientFd, process: proc)

        // Immediately perform `core.hello` and cache its result for future UI attaches.
        let helloResponse = try sendHostRpcSync(
            method: "core.hello",
            params: [
                "protocol": ["min": 1, "max": 1],
                "client": ["name": "flclash", "version": "lite-host"],
            ],
            timeout: 10
        )
        if let obj = try? JSONSerialization.jsonObject(with: helloResponse) as? [String: Any],
           let result = obj["result"],
           let resultData = try? JSONSerialization.data(withJSONObject: result) {
            lock.lock()
            cachedHelloResultJSON = resultData
            lock.unlock()
        }
        notifyStateChanged()
    }

    public func restartCore() throws {
        detachUIInternal(sendCancels: false)
        try launchCore()
        replaySavedSessionIfPresent()
        refreshRuntimeStateAsync()
    }

    private func stopCoreInternal() {
        lock.lock()
        let proc = coreProcess
        let fd = coreFd
        let sfd = coreServerFd
        coreProcess = nil
        coreFd = -1
        coreServerFd = -1
        state.coreRunning = false
        state.corePid = 0
        state.engineState = "created"
        let pending = hostPending
        hostPending.removeAll()
        lock.unlock()

        for (_, cb) in pending {
            cb(.failure(IpcError.eof))
        }
        if fd >= 0 {
            // SHUT_RDWR wakes any thread blocked in read(fd) and immediately sends EOF to FlClashCore.
            Darwin.shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        if sfd >= 0 {
            Darwin.shutdown(sfd, SHUT_RDWR)
            close(sfd)
            unlink(coreSocketPath)
        }
        if let proc = proc, proc.isRunning {
            proc.terminate()
            let deadline = Date().addingTimeInterval(1.5)
            while proc.isRunning && Date() < deadline {
                usleep(20_000)
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
        }
    }

    // MARK: - Silent Boot Replay

    @discardableResult
    private func replaySavedConfigIfPresent() -> Bool {
        let snap = store.loadSnapshot()
        guard let initRaw = snap.initParamsJSON,
              let initObj = try? JSONSerialization.jsonObject(with: initRaw) as? [String: Any],
              let applyParams = snap.mergedApplyParams() else {
            return false
        }
        do {
            let st = fetchEngineStateSync()
            if st == "created" {
                _ = try sendHostRpcSync(method: "core.init", params: initObj, timeout: 15)
            }
            _ = try sendHostRpcSync(method: "config.apply", params: applyParams, timeout: 30)
            _ = try? sendHostRpcSync(
                method: "config.patch",
                params: [
                    "mode": snap.mode,
                    "tun": ["enable": snap.tunEnabled],
                ],
                timeout: 10
            )
            return true
        } catch {
            HostLogger.log("Silent config replay failed: \(error)")
            return false
        }
    }

    private func replaySavedSessionIfPresent() {
        guard replaySavedConfigIfPresent() else { return }
        let snap = store.loadSnapshot()
        guard snap.engineRunning else { return }
        do {
            _ = try sendHostRpcSync(method: "engine.start", params: nil, timeout: 15)
            lock.lock()
            state.engineState = "running"
            lock.unlock()
            if snap.systemProxyEnabled && snap.systemProxyPort > 0 {
                _ = systemProxy.apply(
                    enabled: true,
                    port: snap.systemProxyPort,
                    bypassDomain: snap.systemProxyBypass,
                    pacScript: snap.systemProxyPacScript
                )
            }
        } catch {
            HostLogger.log("Silent engine.start replay failed: \(error)")
        }
    }

    private func fetchEngineStateSync() -> String {
        guard let (reqId, resp) = try? sendHostRpcSyncWithId(method: "engine.state", params: nil, timeout: 5) else {
            return currentState().engineState
        }
        sendHostNotification(method: "$/cancel", params: ["id": reqId])
        if let obj = try? JSONSerialization.jsonObject(with: resp) as? [String: Any],
           let result = obj["result"] as? [String: Any],
           let snap = result["snapshot"] as? [String: Any],
           let st = snap["state"] as? String {
            return st
        }
        return currentState().engineState
    }

    // MARK: - Host High-Level Controls (called by MenuBar)

    public func toggleEngineRunning(completion: ((Bool) -> Void)? = nil) {
        lock.lock()
        if engineToggleInProgress {
            lock.unlock()
            return
        }
        engineToggleInProgress = true
        lock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            defer {
                self.lock.lock()
                self.engineToggleInProgress = false
                self.lock.unlock()
            }
            let liveState = self.fetchEngineStateSync()
            let isCurrentlyRunning = (liveState == "running")
            do {
                if isCurrentlyRunning {
                    _ = try self.sendHostRpcSync(method: "engine.stop", params: nil, timeout: 10)
                    self.lock.lock()
                    self.state.engineState = "configured"
                    self.state.systemProxyEnabled = false
                    self.lock.unlock()
                    self.notifyStateChanged()

                    self.systemProxy.disableAll()
                    self.store.updateSnapshot { $0.engineRunning = false }
                    self.refreshRuntimeStateSync()
                    completion?(true)
                } else {
                    if liveState != "configured" {
                        guard self.replaySavedConfigIfPresent() else {
                            HostLogger.log("Cannot start engine: no saved profile snapshot; opening UI")
                            DispatchQueue.main.async {
                                self.delegate?.brokerDidReceiveOpenUIRequest()
                            }
                            completion?(false)
                            return
                        }
                    }
                    _ = try self.sendHostRpcSync(method: "engine.start", params: nil, timeout: 10)
                    self.lock.lock()
                    self.state.engineState = "running"
                    self.lock.unlock()
                    self.notifyStateChanged()

                    let snap = self.store.loadSnapshot()
                    self.store.updateSnapshot { $0.engineRunning = true }
                    if snap.systemProxyEnabled {
                        let port = self.currentState().mixedPort > 0
                            ? self.currentState().mixedPort
                            : snap.systemProxyPort
                        if port > 0 {
                            _ = self.systemProxy.apply(
                                enabled: true,
                                port: port,
                                bypassDomain: snap.systemProxyBypass,
                                pacScript: snap.systemProxyPacScript
                            )
                        }
                    }
                    self.refreshRuntimeStateSync()
                    completion?(true)
                }
            } catch {
                HostLogger.log("toggleEngineRunning(\(isCurrentlyRunning ? "stop" : "start")) failed: \(error)")
                self.refreshRuntimeStateSync()
                completion?(false)
            }
        }
    }

    public func setMode(_ mode: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                _ = try self.sendHostRpcSync(method: "config.patch", params: ["mode": mode], timeout: 10)
                self.store.updateSnapshot { $0.mode = mode }
                self.refreshRuntimeStateSync()
            } catch {
                fputs("[FlClashHost] setMode(\(mode)) failed: \(error)\n", stderr)
            }
        }
    }

    public func setTunEnabled(_ enabled: Bool) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                _ = try self.sendHostRpcSync(
                    method: "config.patch",
                    params: ["tun": ["enable": enabled]],
                    timeout: 10
                )
                self.store.updateSnapshot { $0.tunEnabled = enabled }
                self.refreshRuntimeStateSync()
            } catch {
                fputs("[FlClashHost] setTun(\(enabled)) failed: \(error)\n", stderr)
            }
        }
    }

    public func selectProxy(group: String, proxy: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                _ = try self.sendHostRpcSync(
                    method: "proxy.select",
                    params: ["group": group, "proxy": proxy],
                    timeout: 10
                )
                self.store.updateSnapshot { $0.selections[group] = proxy }
                self.refreshRuntimeStateSync()
            } catch {
                fputs("[FlClashHost] selectProxy(\(group) -> \(proxy)) failed: \(error)\n", stderr)
            }
        }
    }

    public func setSystemProxyEnabled(_ enabled: Bool) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let snap = self.store.loadSnapshot()
            let st = self.currentState()
            let port = st.mixedPort > 0 ? st.mixedPort : snap.systemProxyPort
            _ = self.systemProxy.apply(
                enabled: enabled,
                port: port,
                bypassDomain: snap.systemProxyBypass,
                pacScript: snap.systemProxyPacScript
            )
            self.store.updateSnapshot {
                $0.systemProxyEnabled = enabled
                if port > 0 { $0.systemProxyPort = port }
            }
            self.lock.lock()
            self.state.systemProxyEnabled = self.systemProxy.isEnabled
            self.lock.unlock()
            self.notifyStateChanged()
        }
    }

    public func refreshRuntimeStateAsync() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.refreshRuntimeStateSync()
        }
    }

    public func refreshRuntimeStateSync() {
        guard currentState().coreRunning else { return }

        var newEngineState = currentState().engineState
        if let (reqId, resp) = try? sendHostRpcSyncWithId(method: "engine.state", params: nil, timeout: 5) {
            sendHostNotification(method: "$/cancel", params: ["id": reqId])
            if let obj = try? JSONSerialization.jsonObject(with: resp) as? [String: Any],
               let result = obj["result"] as? [String: Any],
               let snap = result["snapshot"] as? [String: Any],
               let st = snap["state"] as? String {
                newEngineState = st
            }
        }

        var mode = currentState().mode
        var tunEnabled = currentState().tunEnabled
        var mixedPort = currentState().mixedPort
        if let resp = try? sendHostRpcSync(method: "config.general", params: nil, timeout: 5),
           let obj = try? JSONSerialization.jsonObject(with: resp) as? [String: Any],
           let result = obj["result"] as? [String: Any] {
            if let m = result["mode"] as? String { mode = m }
            if let p = result["mixedPort"] as? Int, p > 0 { mixedPort = p }
            if let tun = result["tun"] as? [String: Any], let en = tun["enable"] as? Bool {
                tunEnabled = en
            }
        }

        var groups = currentState().groups
        if newEngineState == "running" || newEngineState == "configured",
           let (reqId, resp) = try? sendHostRpcSyncWithId(method: "proxy.watch", params: nil, timeout: 5) {
            sendHostNotification(method: "$/cancel", params: ["id": reqId])
            if let obj = try? JSONSerialization.jsonObject(with: resp) as? [String: Any],
               let result = obj["result"] as? [String: Any],
               let snap = result["snapshot"] as? [String: Any] {
                groups = parseProxyGroups(snapshot: snap)
            }
        }

        lock.lock()
        state.engineState = newEngineState
        state.mode = mode
        state.tunEnabled = tunEnabled
        state.mixedPort = mixedPort
        state.systemProxyEnabled = systemProxy.isEnabled
        state.groups = groups
        lock.unlock()
        notifyStateChanged()
    }

    private func parseProxyGroups(snapshot: [String: Any]) -> [ProxyGroupSummary] {
        let order = (snapshot["order"] as? [String]) ?? []
        let rawGroups = (snapshot["groups"] as? [[String: Any]]) ?? []
        var byName: [String: ProxyGroupSummary] = [:]
        for g in rawGroups {
            guard let name = g["name"] as? String else { continue }
            let hidden = (g["hidden"] as? Bool) ?? false
            let type = (g["type"] as? String) ?? ""
            let now = g["now"] as? String
            let all = (g["all"] as? [String]) ?? []
            byName[name] = ProxyGroupSummary(name: name, type: type, now: now, all: all, hidden: hidden)
        }
        var ordered: [ProxyGroupSummary] = []
        var seen = Set<String>()
        for name in order {
            if let item = byName[name] {
                ordered.append(item)
                seen.insert(name)
            }
        }
        for (name, item) in byName where !seen.contains(name) {
            ordered.append(item)
        }
        return ordered
    }

    // MARK: - Core Read/Write & Multiplexing

    private func sendFrameToCore(_ payload: Data) {
        coreWriteQueue.async { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let fd = self.coreFd
            self.lock.unlock()
            guard fd >= 0 else { return }
            do {
                try IpcFraming.writeFrame(fd: fd, payload: payload)
            } catch {
                fputs("[FlClashHost] Write to core failed: \(error)\n", stderr)
            }
        }
    }

    private func sendFrameToUI(_ payload: Data, expectedFd: Int32? = nil) {
        uiWriteQueue.async { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let fd = self.uiFd
            self.lock.unlock()
            guard fd >= 0 else { return }
            if let exp = expectedFd, exp != fd { return }
            do {
                try IpcFraming.writeFrame(fd: fd, payload: payload)
            } catch {
                // UI likely exited; read loop handles cleanup.
            }
        }
    }

    private func sendHostNotification(method: String, params: [String: Any]) {
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "method": method,
            "params": params,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: body) {
            sendFrameToCore(data)
        }
    }

    public func sendHostRpcSync(method: String, params: [String: Any]?, timeout: TimeInterval = 10) throws -> Data {
        try sendHostRpcSyncWithId(method: method, params: params, timeout: timeout).1
    }

    private func sendHostRpcSyncWithId(
        method: String,
        params: [String: Any]?,
        timeout: TimeInterval
    ) throws -> (Int64, Data) {
        let sem = DispatchSemaphore(value: 0)
        var outcome: Result<Data, Error> = .failure(IpcError.eof)

        lock.lock()
        guard coreFd >= 0 else {
            lock.unlock()
            throw IpcError.eof
        }
        let reqId = nextHostRequestId
        nextHostRequestId += 1
        hostPending[reqId] = { res in
            outcome = res
            sem.signal()
        }
        lock.unlock()

        var body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": reqId,
            "method": method,
        ]
        if let params = params {
            body["params"] = params
        }
        let data = try JSONSerialization.data(withJSONObject: body)
        sendFrameToCore(data)

        if sem.wait(timeout: .now() + timeout) == .timedOut {
            lock.lock()
            hostPending.removeValue(forKey: reqId)
            lock.unlock()
            sendHostNotification(method: "$/cancel", params: ["id": reqId])
            throw NSError(domain: "FlClashHost", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Core RPC \(method) timed out",
            ])
        }
        let responseData = try outcome.get()
        if let errMsg = extractRpcErrorMessage(responseData) {
            throw CoreRpcError(method: method, message: errMsg)
        }
        return (reqId, responseData)
    }

    private func extractRpcErrorMessage(_ data: Data) -> String? {
        let prefixLen = min(data.count, 512)
        guard let head = String(data: data.subdata(in: 0..<prefixLen), encoding: .utf8),
              head.contains("\"error\""),
              !head.contains("\"result\"") else {
            return nil
        }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = obj["error"] as? [String: Any] {
            let msg = (err["message"] as? String) ?? "unknown rpc error"
            if let dataObj = err["data"] as? [String: Any], let code = dataObj["code"] as? String {
                return "[\(code)] \(msg)"
            }
            return msg
        }
        return "JSON-RPC error response"
    }

    private func startCoreReadLoop(fd: Int32, process: Process) {
        let thread = Thread { [weak self] in
            guard let self = self else { return }
            while true {
                do {
                    let frame = try IpcFraming.readFrame(fd: fd)
                    self.handleCoreFrame(frame)
                } catch {
                    break
                }
            }
            self.handleCoreDisconnected(fd: fd, process: process)
        }
        thread.name = "com.flclashlite.core.reader"
        thread.start()
    }

    private func handleCoreFrame(_ frame: Data) {
        // 1. Check if this is a `$/event` stream notification.
        if let sub = JsonRpcFrameCodec.inspectEventSub(in: frame) {
            lock.lock()
            let belongsToUI = uiActiveSubs[sub] != nil
            let currentUiFd = uiFd
            lock.unlock()
            if belongsToUI && currentUiFd >= 0 {
                sendFrameToUI(frame, expectedFd: currentUiFd)
            }
            return
        }

        // 2. Otherwise it's a JSON-RPC response with top-level integer `id`.
        guard let (_, mappedId) = JsonRpcFrameCodec.findTopLevelIntIdRange(in: frame) else {
            return
        }

        // 2a. Host-originated RPC reply?
        lock.lock()
        if let callback = hostPending.removeValue(forKey: mappedId) {
            lock.unlock()
            callback(.success(frame))
            return
        }

        // 2b. UI-originated RPC reply?
        guard let meta = uiInflight.removeValue(forKey: mappedId) else {
            lock.unlock()
            return
        }
        let currentUiFd = uiFd
        if let openedSub = JsonRpcFrameCodec.inspectOpenedSub(in: frame) {
            uiActiveSubs[openedSub] = mappedId
        }
        lock.unlock()

        // Capture session snapshot updates when UI mutates Core state successfully.
        if let method = meta.method {
            captureUIMutationIfSucceeded(method: method, paramsData: meta.paramsData, responseFrame: frame)
        }

        guard currentUiFd >= 0,
              let rewritten = JsonRpcFrameCodec.rewriteTopLevelId(in: frame, to: meta.uiId) else {
            return
        }
        sendFrameToUI(rewritten, expectedFd: currentUiFd)
    }

    private func captureUIMutationIfSucceeded(method: String, paramsData: Data?, responseFrame: Data) {
        // Ignore error responses (quick prefix scan avoids decoding large snapshots).
        let headLen = min(responseFrame.count, 256)
        if let head = String(data: responseFrame.subdata(in: 0..<headLen), encoding: .utf8),
           head.contains("\"error\"") && !head.contains("\"result\"") {
            return
        }
        switch method {
        case "core.init":
            if let paramsData = paramsData {
                store.updateSnapshot { $0.initParamsJSON = paramsData }
            }
        case "config.apply":
            if let paramsData = paramsData {
                store.updateSnapshot { snap in
                    snap.applyParamsJSON = paramsData
                    if let obj = try? JSONSerialization.jsonObject(with: paramsData) as? [String: Any],
                       let source = obj["source"] as? [String: Any],
                       let first = source.values.first as? [String: Any] {
                        if let sel = first["selection"] as? [String: String] {
                            snap.selections = sel
                        }
                        if let host = first["host"] as? [String: Any] {
                            if let m = host["mode"] as? String { snap.mode = m }
                            if let p = host["mixedPort"] as? Int, p > 0 { snap.systemProxyPort = p }
                            if let tun = host["tun"] as? [String: Any], let en = tun["enable"] as? Bool {
                                snap.tunEnabled = en
                            }
                        }
                    }
                }
                refreshRuntimeStateAsync()
            }
        case "config.patch":
            if let paramsData = paramsData,
               let obj = try? JSONSerialization.jsonObject(with: paramsData) as? [String: Any] {
                store.updateSnapshot { snap in
                    if let m = obj["mode"] as? String { snap.mode = m }
                    if let p = obj["mixedPort"] as? Int, p > 0 { snap.systemProxyPort = p }
                    if let tun = obj["tun"] as? [String: Any], let en = tun["enable"] as? Bool {
                        snap.tunEnabled = en
                    }
                }
                refreshRuntimeStateAsync()
            }
        case "proxy.select":
            if let paramsData = paramsData,
               let obj = try? JSONSerialization.jsonObject(with: paramsData) as? [String: Any],
               let group = obj["group"] as? String,
               let proxy = obj["proxy"] as? String {
                store.updateSnapshot { $0.selections[group] = proxy }
                refreshRuntimeStateAsync()
            }
        case "engine.start":
            store.updateSnapshot { $0.engineRunning = true }
            refreshRuntimeStateAsync()
        case "engine.stop":
            store.updateSnapshot { $0.engineRunning = false }
            refreshRuntimeStateAsync()
        default:
            break
        }
    }

    private func handleCoreDisconnected(fd: Int32, process: Process) {
        lock.lock()
        guard coreFd == fd else {
            lock.unlock()
            return
        }
        coreFd = -1
        state.coreRunning = false
        state.corePid = 0
        let pending = hostPending
        hostPending.removeAll()
        let shouldRestart = !stopped
        lock.unlock()

        close(fd)
        for (_, cb) in pending {
            cb(.failure(IpcError.eof))
        }
        detachUIInternal(sendCancels: false)
        notifyStateChanged()

        if shouldRestart {
            fputs("[FlClashHost] FlClashCore exited unexpectedly (status=\(process.terminationStatus)); waiting before relaunch\n", stderr)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self = self else { return }
                self.lock.lock()
                let stillStopped = self.stopped
                let alreadyUp = self.coreFd >= 0
                self.lock.unlock()
                guard !stillStopped && !alreadyUp else { return }
                do {
                    try self.launchCore()
                    self.replaySavedSessionIfPresent()
                    self.refreshRuntimeStateAsync()
                } catch {
                    fputs("[FlClashHost] Core auto-relaunch failed: \(error)\n", stderr)
                }
            }
        }
    }

    // MARK: - UI Bridge (Dial-Back Handshake & Clean Subscription Teardown)

    public func attachUI(address: String, sessionId: String) throws -> Int32 {
        detachUIInternal(sendCancels: true)

        let fd = try UnixSocket.connect(path: address)
        do {
            try ConcordHandshake.initiate(fd: fd, token: sessionId)
        } catch {
            close(fd)
            throw error
        }

        lock.lock()
        uiEpoch += 1
        let epoch = uiEpoch
        uiFd = fd
        uiIdBase = epoch * 1_000_000
        uiInflight.removeAll()
        uiActiveSubs.removeAll()
        state.uiAttached = true
        let pid = state.corePid
        lock.unlock()

        startUIReadLoop(fd: fd, epoch: epoch)
        notifyStateChanged()
        return pid
    }

    public func detachUI() {
        detachUIInternal(sendCancels: true)
    }

    private func detachUIInternal(sendCancels: Bool) {
        lock.lock()
        let fd = uiFd
        let subs = Array(uiActiveSubs.values)
        let inflight = Array(uiInflight.keys)
        uiFd = -1
        uiActiveSubs.removeAll()
        uiInflight.removeAll()
        let wasAttached = state.uiAttached
        state.uiAttached = false
        lock.unlock()

        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        if sendCancels {
            let uniqueIds = Set(subs).union(inflight)
            for mappedId in uniqueIds {
                sendHostNotification(method: "$/cancel", params: ["id": mappedId])
            }
        }
        if wasAttached {
            notifyStateChanged()
        }
    }

    private func startUIReadLoop(fd: Int32, epoch: Int64) {
        let thread = Thread { [weak self] in
            guard let self = self else { return }
            while true {
                do {
                    let frame = try IpcFraming.readFrame(fd: fd)
                    self.handleUIFrame(frame, fd: fd, epoch: epoch)
                } catch {
                    break
                }
            }
            self.lock.lock()
            let stillCurrent = (self.uiFd == fd && self.uiEpoch == epoch)
            self.lock.unlock()
            if stillCurrent {
                self.detachUIInternal(sendCancels: true)
            }
        }
        thread.name = "com.flclashlite.ui.reader"
        thread.start()
    }

    private func handleUIFrame(_ frame: Data, fd: Int32, epoch: Int64) {
        guard let obj = try? JSONSerialization.jsonObject(with: frame) as? [String: Any],
              let method = obj["method"] as? String else {
            return
        }

        // Notifications from UI (`$/cancel`, `$/credit`)
        if obj["id"] == nil {
            if method == "$/cancel",
               let params = obj["params"] as? [String: Any],
               let uiId = (params["id"] as? NSNumber)?.int64Value {
                lock.lock()
                guard uiEpoch == epoch else { lock.unlock(); return }
                let mappedId = uiIdBase + uiId
                uiInflight.removeValue(forKey: mappedId)
                let matchingSubs = uiActiveSubs.filter { $0.value == mappedId }.map { $0.key }
                for s in matchingSubs { uiActiveSubs.removeValue(forKey: s) }
                lock.unlock()
                sendHostNotification(method: "$/cancel", params: ["id": mappedId])
                return
            }
            if method == "$/credit" {
                sendFrameToCore(frame)
                return
            }
            return
        }

        guard let uiId = (obj["id"] as? NSNumber)?.int64Value else { return }

        // Answer `core.hello` immediately from our cached Core hello result so we never
        // re-run `core.hello` on an already-initialized Core connection.
        if method == "core.hello" {
            lock.lock()
            let cached = cachedHelloResultJSON
            lock.unlock()
            if let cached = cached,
               let cachedStr = String(data: cached, encoding: .utf8) {
                let replyStr = "{\"jsonrpc\":\"2.0\",\"id\":\(uiId),\"result\":\(cachedStr)}"
                sendFrameToUI(Data(replyStr.utf8), expectedFd: fd)
                return
            }
        }

        // Rewrite `id` surgically and track in-flight UI requests.
        lock.lock()
        guard uiEpoch == epoch else { lock.unlock(); return }
        let mappedId = uiIdBase + uiId
        let captureParams: Data?
        if method == "core.init" || method == "config.apply" || method == "config.patch" || method == "proxy.select",
           let params = obj["params"] {
            captureParams = try? JSONSerialization.data(withJSONObject: params)
        } else {
            captureParams = nil
        }
        uiInflight[mappedId] = (uiId: uiId, method: method, paramsData: captureParams)
        lock.unlock()

        guard let rewritten = JsonRpcFrameCodec.rewriteTopLevelId(in: frame, to: mappedId) else {
            return
        }
        sendFrameToCore(rewritten)
    }

    // MARK: - Host Control Socket (`host.sock`)

    private func startControlServer() throws {
        let serverFd = try UnixSocket.bindAndListen(path: hostSocketPath, backlog: 16)
        lock.lock()
        hostServerFd = serverFd
        lock.unlock()

        let thread = Thread { [weak self] in
            guard let self = self else { return }
            while true {
                do {
                    let clientFd = try UnixSocket.acceptClient(serverFd: serverFd)
                    self.controlQueue.async {
                        self.handleControlClient(fd: clientFd)
                    }
                } catch {
                    self.lock.lock()
                    let isStopped = self.stopped
                    self.lock.unlock()
                    if isStopped { break }
                    usleep(50_000)
                }
            }
        }
        thread.name = "com.flclashlite.control.accept"
        thread.start()
    }

    private func handleControlClient(fd: Int32) {
        defer { close(fd) }
        UnixSocket.setTimeouts(fd: fd, seconds: 15)
        do {
            let line = try UnixSocket.readLine(fd: fd)
            guard let data = line.data(using: .utf8),
                  let req = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let cmd = req["cmd"] as? String else {
                sendControlReply(fd: fd, ["ok": false, "error": "invalid request"])
                return
            }

            switch cmd {
            case "attach":
                guard let address = req["address"] as? String,
                      let sessionId = req["sessionId"] as? String else {
                    sendControlReply(fd: fd, ["ok": false, "error": "missing address or sessionId"])
                    return
                }
                let pid = try attachUI(address: address, sessionId: sessionId)
                sendControlReply(fd: fd, ["ok": true, "corePid": pid])

            case "detach":
                detachUI()
                sendControlReply(fd: fd, ["ok": true])

            case "restartCore":
                try restartCore()
                sendControlReply(fd: fd, ["ok": true, "corePid": currentState().corePid])

            case "windowVisibility":
                let visible = (req["visible"] as? Bool) ?? true
                DispatchQueue.main.async { [weak self] in
                    self?.delegate?.brokerDidReceiveWindowVisibility(visible)
                }
                sendControlReply(fd: fd, ["ok": true])

            case "openUI":
                DispatchQueue.main.async { [weak self] in
                    self?.delegate?.brokerDidReceiveOpenUIRequest()
                }
                sendControlReply(fd: fd, ["ok": true])

            case "setSystemProxy":
                let enabled = (req["enabled"] as? Bool) ?? false
                let port = (req["port"] as? Int) ?? 0
                let bypass = (req["bypassDomain"] as? [String]) ?? []
                let pacScript = req["pacScript"] as? String
                let err = systemProxy.apply(
                    enabled: enabled,
                    port: port,
                    bypassDomain: bypass,
                    pacScript: pacScript
                )
                store.updateSnapshot { snap in
                    snap.systemProxyEnabled = enabled
                    if port > 0 { snap.systemProxyPort = port }
                    if !bypass.isEmpty { snap.systemProxyBypass = bypass }
                    snap.systemProxyPacScript = pacScript
                }
                lock.lock()
                state.systemProxyEnabled = systemProxy.isEnabled
                lock.unlock()
                notifyStateChanged()
                if let err = err {
                    sendControlReply(fd: fd, ["ok": false, "error": err])
                } else {
                    sendControlReply(fd: fd, ["ok": true])
                }

            default:
                sendControlReply(fd: fd, ["ok": false, "error": "unknown cmd: \(cmd)"])
            }
        } catch {
            sendControlReply(fd: fd, ["ok": false, "error": "\(error)"])
        }
    }

    private func sendControlReply(fd: Int32, _ payload: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        data.append(0x0A)
        try? UnixSocket.writeAll(fd: fd, data: data)
    }

    private func notifyStateChanged() {
        let snapshot = currentState()
        DispatchQueue.main.async { [weak self] in
            self?.delegate?.brokerDidUpdateState(snapshot)
        }
    }

    /// Used by a second launched instance to ask the already-running `FlClashHost` to open UI.
    public static func notifyExistingInstanceOpenUI(socketPath: String) -> Bool {
        guard let fd = try? UnixSocket.connect(path: socketPath) else { return false }
        defer { close(fd) }
        UnixSocket.setTimeouts(fd: fd, seconds: 2)
        let req = Data("{\"cmd\":\"openUI\"}\n".utf8)
        guard (try? UnixSocket.writeAll(fd: fd, data: req)) != nil else { return false }
        _ = try? UnixSocket.readLine(fd: fd)
        return true
    }
}
