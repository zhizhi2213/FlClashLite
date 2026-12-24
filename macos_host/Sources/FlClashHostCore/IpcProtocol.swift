import CryptoKit
import Darwin
import Foundation

public enum IpcError: Error, CustomStringConvertible {
    case socketCreateFailed(Int32)
    case pathTooLong(String)
    case bindFailed(String, Int32)
    case listenFailed(Int32)
    case acceptFailed(Int32)
    case acceptTimeout
    case connectFailed(String, Int32)
    case eof
    case ioFailed(Int32)
    case frameTooLarge(UInt32)
    case malformedHandshake(String)
    case authRejected
    case invalidToken

    public var description: String {
        switch self {
        case .socketCreateFailed(let code): return "socket() failed: \(String(cString: strerror(code)))"
        case .pathTooLong(let path): return "Unix socket path exceeds 103 bytes: \(path)"
        case .bindFailed(let path, let code): return "bind(\(path)) failed: \(String(cString: strerror(code)))"
        case .listenFailed(let code): return "listen() failed: \(String(cString: strerror(code)))"
        case .acceptFailed(let code): return "accept() failed: \(String(cString: strerror(code)))"
        case .acceptTimeout: return "Timed out waiting for IPC peer connection"
        case .connectFailed(let path, let code): return "connect(\(path)) failed: \(String(cString: strerror(code)))"
        case .eof: return "IPC peer disconnected (EOF)"
        case .ioFailed(let code): return "IPC I/O error: \(String(cString: strerror(code)))"
        case .frameTooLarge(let len): return "IPC frame too large: \(len) bytes"
        case .malformedHandshake(let msg): return "Malformed handshake: \(msg)"
        case .authRejected: return "IPC HMAC verification rejected"
        case .invalidToken: return "Session token must be 32 lowercase hex digits"
        }
    }
}

public enum UnixSocket {
    public static func makeAddress(path: String) throws -> (sockaddr_un, socklen_t) {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = path.utf8CString
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count <= maxLen else {
            throw IpcError.pathTooLong(path)
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dest in
                for i in 0..<bytes.count {
                    dest[i] = bytes[i]
                }
            }
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return (addr, socklen_t(MemoryLayout<sockaddr_un>.size))
    }

    public static func bindAndListen(path: String, backlog: Int32 = 16) throws -> Int32 {
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw IpcError.socketCreateFailed(errno)
        }
        var nosigpipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))

        do {
            var (addr, len) = try makeAddress(path: path)
            let bindResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    bind(fd, sockPtr, len)
                }
            }
            guard bindResult == 0 else {
                throw IpcError.bindFailed(path, errno)
            }
            chmod(path, 0o600)
            guard listen(fd, backlog) == 0 else {
                throw IpcError.listenFailed(errno)
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    public static func acceptClient(serverFd: Int32, timeoutMs: Int32 = -1) throws -> Int32 {
        while true {
            if timeoutMs >= 0 {
                var pfd = pollfd(fd: serverFd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, timeoutMs)
                if ready == 0 {
                    throw IpcError.acceptTimeout
                }
                if ready < 0 {
                    if errno == EINTR { continue }
                    throw IpcError.acceptFailed(errno)
                }
            }
            let clientFd = accept(serverFd, nil, nil)
            if clientFd >= 0 {
                var nosigpipe: Int32 = 1
                setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))
                return clientFd
            }
            if errno == EINTR {
                continue
            }
            throw IpcError.acceptFailed(errno)
        }
    }

    public static func connect(path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw IpcError.socketCreateFailed(errno)
        }
        var nosigpipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))

        do {
            var (addr, len) = try makeAddress(path: path)
            while true {
                let res = withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        Darwin.connect(fd, sockPtr, len)
                    }
                }
                if res == 0 {
                    return fd
                }
                if errno == EINTR {
                    continue
                }
                throw IpcError.connectFailed(path, errno)
            }
        } catch {
            close(fd)
            throw error
        }
    }

    public static func setTimeouts(fd: Int32, seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    public static func clearTimeouts(fd: Int32) {
        setTimeouts(fd: fd, seconds: 0)
    }

    public static func readExact(fd: Int32, count: Int) throws -> Data {
        if count == 0 {
            return Data()
        }
        var buffer = Data(count: count)
        var offset = 0
        try buffer.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while offset < count {
                let n = Darwin.read(fd, base.advanced(by: offset), count - offset)
                if n > 0 {
                    offset += n
                } else if n == 0 {
                    throw IpcError.eof
                } else if errno == EINTR {
                    continue
                } else {
                    throw IpcError.ioFailed(errno)
                }
            }
        }
        return buffer
    }

    public static func writeAll(fd: Int32, data: Data) throws {
        if data.isEmpty {
            return
        }
        var offset = 0
        let total = data.count
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while offset < total {
                let n = Darwin.write(fd, base.advanced(by: offset), total - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw IpcError.ioFailed(n == 0 ? EPIPE : errno)
                }
            }
        }
    }

    public static func readLine(fd: Int32, maxBytes: Int = 1_048_576) throws -> String {
        var result = Data()
        var byte: UInt8 = 0
        while result.count < maxBytes {
            let n = Darwin.read(fd, &byte, 1)
            if n == 1 {
                if byte == 0x0A { // \n
                    break
                }
                result.append(byte)
            } else if n == 0 {
                if result.isEmpty {
                    throw IpcError.eof
                }
                break
            } else if errno == EINTR {
                continue
            } else {
                throw IpcError.ioFailed(errno)
            }
        }
        return String(data: result, encoding: .utf8) ?? ""
    }
}

/// 4-byte little-endian length-prefixed framing matching `concord/crates/ipc/src/frame.rs`.
public enum IpcFraming {
    public static let maxFrameBytes: UInt32 = 67_108_864 * 2

    public static func readFrame(fd: Int32) throws -> Data {
        let header = try UnixSocket.readExact(fd: fd, count: 4)
        let length = header.withUnsafeBytes { ptr -> UInt32 in
            UInt32(littleEndian: ptr.loadUnaligned(as: UInt32.self))
        }
        guard length <= maxFrameBytes else {
            throw IpcError.frameTooLarge(length)
        }
        return try UnixSocket.readExact(fd: fd, count: Int(length))
    }

    public static func writeFrame(fd: Int32, payload: Data) throws {
        var lengthLE = UInt32(payload.count).littleEndian
        var packet = Data(capacity: 4 + payload.count)
        withUnsafeBytes(of: &lengthLE) { packet.append(contentsOf: $0) }
        packet.append(payload)
        try UnixSocket.writeAll(fd: fd, data: packet)
    }
}

/// Implements `concord-ipc/1` mutual HMAC-SHA256 authentication matching
/// `concord/crates/ipc/src/auth.rs` and `FlClash/lib/core/desktop/ipc_auth.dart`.
public enum ConcordHandshake {
    private static let label = Data("concord-ipc/1".utf8)
    private static let nonceLen = 16
    private static let proofLen = 32
    private static let initiatorRole: UInt8 = 1
    private static let responderRole: UInt8 = 2

    public static func generateSessionToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func validateToken(_ token: String) throws -> SymmetricKey {
        let utf8 = Array(token.utf8)
        guard utf8.count == 32,
              utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }) else {
            throw IpcError.invalidToken
        }
        return SymmetricKey(data: Data(utf8))
    }

    public static func computeProof(
        key: SymmetricKey,
        role: UInt8,
        initiatorNonce: Data,
        responderNonce: Data
    ) -> Data {
        var hmac = HMAC<SHA256>(key: key)
        hmac.update(data: label)
        hmac.update(data: Data([role]))
        hmac.update(data: initiatorNonce)
        hmac.update(data: responderNonce)
        return Data(hmac.finalize())
    }

    private static func randomNonce() -> Data {
        var bytes = [UInt8](repeating: 0, count: nonceLen)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes)
    }

    private static func constantTimeEquals(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<lhs.count {
            diff |= lhs[lhs.index(lhs.startIndex, offsetBy: i)] ^ rhs[rhs.index(rhs.startIndex, offsetBy: i)]
        }
        return diff == 0
    }

    /// Server/listener side: accepts a connection from `FlClashCore` (which speaks first).
    public static func respond(fd: Int32, token: String) throws {
        let key = try validateToken(token)
        UnixSocket.setTimeouts(fd: fd, seconds: 5)
        defer { UnixSocket.clearTimeouts(fd: fd) }

        let initiatorNonce = try IpcFraming.readFrame(fd: fd)
        guard initiatorNonce.count == nonceLen else {
            throw IpcError.malformedHandshake("expected \(nonceLen)-byte initiator nonce, got \(initiatorNonce.count)")
        }
        let responderNonce = randomNonce()
        let responderProof = computeProof(
            key: key,
            role: responderRole,
            initiatorNonce: initiatorNonce,
            responderNonce: responderNonce
        )
        var reply = Data(capacity: nonceLen + proofLen)
        reply.append(responderNonce)
        reply.append(responderProof)
        try IpcFraming.writeFrame(fd: fd, payload: reply)

        let claimedProof = try IpcFraming.readFrame(fd: fd)
        guard claimedProof.count == proofLen else {
            throw IpcError.malformedHandshake("expected \(proofLen)-byte initiator proof, got \(claimedProof.count)")
        }
        let expectedProof = computeProof(
            key: key,
            role: initiatorRole,
            initiatorNonce: initiatorNonce,
            responderNonce: responderNonce
        )
        guard constantTimeEquals(expectedProof, claimedProof) else {
            throw IpcError.authRejected
        }
    }

    /// Client/dialer side: dials into `FlClashUI`'s `IpcServer` and proves knowledge of `token`.
    public static func initiate(fd: Int32, token: String) throws {
        let key = try validateToken(token)
        UnixSocket.setTimeouts(fd: fd, seconds: 5)
        defer { UnixSocket.clearTimeouts(fd: fd) }

        let initiatorNonce = randomNonce()
        try IpcFraming.writeFrame(fd: fd, payload: initiatorNonce)

        let reply = try IpcFraming.readFrame(fd: fd)
        guard reply.count == nonceLen + proofLen else {
            throw IpcError.malformedHandshake("expected \(nonceLen + proofLen)-byte responder reply, got \(reply.count)")
        }
        let responderNonce = reply.subdata(in: 0..<nonceLen)
        let claimedProof = reply.subdata(in: nonceLen..<(nonceLen + proofLen))
        let expectedProof = computeProof(
            key: key,
            role: responderRole,
            initiatorNonce: initiatorNonce,
            responderNonce: responderNonce
        )
        guard constantTimeEquals(expectedProof, claimedProof) else {
            throw IpcError.authRejected
        }

        let initiatorProof = computeProof(
            key: key,
            role: initiatorRole,
            initiatorNonce: initiatorNonce,
            responderNonce: responderNonce
        )
        try IpcFraming.writeFrame(fd: fd, payload: initiatorProof)
    }
}

/// Surgical byte-level JSON-RPC `id` rewriter so large snapshots (e.g. `proxy.watch`)
/// keep their exact field ordering (`{"jsonrpc":"2.0","id":1,"result":{"sub":2,"snapshot":...}}`)
/// required by FlClash's zero-copy `_readEncodedOpen` parser.
public enum JsonRpcFrameCodec {
    private static let idKeyBytes: [UInt8] = Array("\"id\"".utf8)

    public struct HeaderInfo {
        public let id: Int64?
        public let method: String?
        public let sub: Int64?
        public let isResponse: Bool
    }

    /// Finds the byte range of the top-level integer value for `"id": <digits>` in a JSON object.
    public static func findTopLevelIntIdRange(in data: Data) -> (Range<Int>, Int64)? {
        let bytes = [UInt8](data)
        let n = bytes.count
        var i = 0
        var depth = 0
        var inString = false
        var escaped = false

        while i < n {
            let b = bytes[i]
            if inString {
                if escaped {
                    escaped = false
                } else if b == 0x5C { // \
                    escaped = true
                } else if b == 0x22 { // "
                    inString = false
                }
                i += 1
                continue
            }

            if b == 0x7B { // {
                depth += 1
                i += 1
                continue
            } else if b == 0x7D { // }
                depth -= 1
                i += 1
                continue
            } else if b == 0x5B { // [
                depth += 1
                i += 1
                continue
            } else if b == 0x5D { // ]
                depth -= 1
                i += 1
                continue
            }

            if b == 0x22 { // "
                if depth == 1 && i + idKeyBytes.count <= n &&
                    Array(bytes[i..<(i + idKeyBytes.count)]) == idKeyBytes {
                    var j = i + idKeyBytes.count
                    while j < n && isSpace(bytes[j]) { j += 1 }
                    if j < n && bytes[j] == 0x3A { // :
                        j += 1
                        while j < n && isSpace(bytes[j]) { j += 1 }
                        let start = j
                        if j < n && bytes[j] == 0x2D { j += 1 } // optional '-'
                        let digitsStart = j
                        while j < n && bytes[j] >= 0x30 && bytes[j] <= 0x39 {
                            j += 1
                        }
                        if j > digitsStart,
                           let str = String(bytes: bytes[start..<j], encoding: .utf8),
                           let value = Int64(str) {
                            return (start..<j, value)
                        }
                    }
                }
                inString = true
                i += 1
                continue
            }
            i += 1
        }
        return nil
    }

    public static func rewriteTopLevelId(in data: Data, to newId: Int64) -> Data? {
        guard let (range, _) = findTopLevelIntIdRange(in: data) else {
            return nil
        }
        let replacement = Data(String(newId).utf8)
        var out = Data(capacity: data.count - range.count + replacement.count)
        out.append(data.subdata(in: 0..<range.lowerBound))
        out.append(replacement)
        out.append(data.subdata(in: range.upperBound..<data.count))
        return out
    }

    /// Fast header inspection without decoding multi-megabyte `snapshot` payloads.
    public static func inspectEventSub(in data: Data) -> Int64? {
        // Check quickly if this frame is a `$/event` notification.
        let prefixLen = min(data.count, 256)
        let head = data.subdata(in: 0..<prefixLen)
        guard let headStr = String(data: head, encoding: .utf8),
              headStr.contains("\"$/event\"") else {
            return nil
        }
        guard let range = headStr.range(of: "\"sub\"") else {
            return nil
        }
        var idx = range.upperBound
        while idx < headStr.endIndex && (headStr[idx] == " " || headStr[idx] == "\t" || headStr[idx] == ":") {
            idx = headStr.index(after: idx)
        }
        var end = idx
        while end < headStr.endIndex && headStr[end].isNumber {
            end = headStr.index(after: end)
        }
        guard end > idx else { return nil }
        return Int64(headStr[idx..<end])
    }

    /// Fast check for `{"jsonrpc":"2.0","id":...,"result":{"sub":N,...}}`.
    public static func inspectOpenedSub(in data: Data) -> Int64? {
        let prefixLen = min(data.count, 160)
        let head = data.subdata(in: 0..<prefixLen)
        guard let headStr = String(data: head, encoding: .utf8),
              let resultRange = headStr.range(of: "\"result\""),
              let subRange = headStr.range(of: "\"sub\"", range: resultRange.upperBound..<headStr.endIndex) else {
            return nil
        }
        var idx = subRange.upperBound
        while idx < headStr.endIndex && (headStr[idx] == " " || headStr[idx] == "\t" || headStr[idx] == ":") {
            idx = headStr.index(after: idx)
        }
        var end = idx
        while end < headStr.endIndex && headStr[end].isNumber {
            end = headStr.index(after: end)
        }
        guard end > idx else { return nil }
        return Int64(headStr[idx..<end])
    }

    private static func isSpace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D
    }
}
