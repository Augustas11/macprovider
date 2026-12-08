import Darwin
import Foundation

// Newline-delimited JSON framing over a Unix domain socket connected to
// macprovider-cli's ControlSocket server. One connection, one writer, one reader.
//
// AUDIT R2 CODE H1 fix: the read loop no longer runs on the actor. Previously
// `Task { await self.readLoop(...) }` was actor-isolated, so a blocking
// `Darwin.read` held the actor and starved every other call (`send`, `close`).
// The typical failure was launchd handoff — the bootstrap-child shutdown frame
// would queue behind the blocked read and the handoff could not complete.
//
// The new design: reads happen on a detached background task that yields
// decoded frames directly through the actor-independent
// AsyncStream.Continuation. The actor still owns the fd (for send/close) but
// never awaits the read.

actor ControlSocketClient {
    private let socketPath: String
    private var fd: Int32 = -1
    private var streamContinuation: AsyncStream<ControlFrame>.Continuation?
    private var readerTask: Task<Void, Never>?

    let stream: AsyncStream<ControlFrame>

    init(socketPath: String) {
        self.socketPath = socketPath
        var localContinuation: AsyncStream<ControlFrame>.Continuation!
        self.stream = AsyncStream { localContinuation = $0 }
        self.streamContinuation = localContinuation
    }

    func connect(timeout: TimeInterval = 5) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global().async {
                let deadline = Date().addingTimeInterval(timeout)
                repeat {
                    let sock = socket(AF_UNIX, SOCK_STREAM, 0)
                    guard sock >= 0 else {
                        cont.resume(throwing: POSIXError(.EACCES)); return
                    }
                    var addr = sockaddr_un()
                    addr.sun_family = sa_family_t(AF_UNIX)
                    // E2E note: Xcode 26 -strict-concurrency=complete flagged
                    // an exclusive-access overlap here — MemoryLayout.size(ofValue:)
                    // was evaluated inside the same closure that held
                    // &addr.sun_path. Hoist the size to a local so the
                    // read/write don't overlap.
                    let pathCapacity = MemoryLayout.size(ofValue: addr.sun_path)
                    let pathBytes = self.socketPath.utf8.count
                    guard pathBytes < pathCapacity else {
                        Darwin.close(sock)
                        cont.resume(throwing: POSIXError(.ENAMETOOLONG))
                        return
                    }
                    self.socketPath.withCString { src in
                        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                            ptr.withMemoryRebound(to: CChar.self, capacity: pathCapacity) { dst in
                                _ = strncpy(dst, src, pathCapacity - 1)
                            }
                        }
                    }
                    let len = socklen_t(MemoryLayout<sockaddr_un>.size)
                    let result = withUnsafePointer(to: &addr) { rawPtr -> Int32 in
                        rawPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                            Darwin.connect(sock, sockaddrPtr, len)
                        }
                    }
                    if result == 0 {
                        Task { await self.attach(fd: sock); cont.resume() }
                        return
                    }
                    Darwin.close(sock)
                    Thread.sleep(forTimeInterval: 0.2)
                } while Date() < deadline
                cont.resume(throwing: POSIXError(.ETIMEDOUT))
            }
        }
    }

    func send(_ frame: ControlFrame) throws {
        guard fd >= 0 else { throw POSIXError(.ENOTCONN) }
        let payload = try ControlSocketLineFraming.framePayload(try ControlCodec.encode(frame))
        try payload.withUnsafeBytes { buffer in
            var written = 0
            let total = buffer.count
            let base = buffer.baseAddress!
            while written < total {
                let n = Darwin.write(fd, base.advanced(by: written), total - written)
                if n <= 0 { throw POSIXError(.EIO) }
                written += n
            }
        }
    }

    /// Waits for one frame without holding the actor or leaving its detached
    /// reader alive after the deadline. Intended for short-lived, single-
    /// request control connections such as reward history.
    func receiveOne(timeout: TimeInterval) async throws -> ControlFrame {
        let responseStream = stream
        let nanoseconds = UInt64(max(0, timeout) * 1_000_000_000)
        let outcome = try await withThrowingTaskGroup(of: OneFrameOutcome.self) { group in
            group.addTask {
                var iterator = responseStream.makeAsyncIterator()
                if let frame = await iterator.next() {
                    return .frame(frame)
                }
                return .closed
            }
            group.addTask {
                try await Task.sleep(nanoseconds: nanoseconds)
                return .timedOut
            }
            let first = try await group.next() ?? .closed
            group.cancelAll()
            if case .frame = first {
                // The caller owns the short-lived connection after success.
            } else {
                // Wake the detached read before the task-group scope waits for
                // its cancelled reader child to finish.
                close()
            }
            return first
        }
        switch outcome {
        case let .frame(frame): return frame
        case .closed: throw ControlSocketClientRequestError.closed
        case .timedOut: throw ControlSocketClientRequestError.timedOut
        }
    }

    func close() {
        // Cancel reader FIRST so the detached task exits before we free the fd.
        readerTask?.cancel(); readerTask = nil
        if fd >= 0 {
            // Shutdown wakes any blocked read(); close finalizes.
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
            fd = -1
        }
        streamContinuation?.finish()
    }

    // MARK: - private

    private func attach(fd: Int32) {
        self.fd = fd
        // AUDIT R2 CODE H1 fix: detach the read loop from the actor. Capture
        // the fd and the Sendable continuation; do the blocking read + parse
        // on a background thread without ever awaiting the actor.
        let capturedContinuation = self.streamContinuation
        readerTask = Task.detached(priority: .utility) { [weak self] in
            Self.blockingReadLoop(fd: fd, continuation: capturedContinuation)
            await self?.readerDidTerminate(fd: fd)
        }
    }

    private func readerDidTerminate(fd terminatedFD: Int32) {
        guard fd == terminatedFD else { return }
        _ = Darwin.shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
        fd = -1
        readerTask = nil
    }

    func hasOpenFileDescriptorForTesting() -> Bool {
        fd >= 0
    }

    static func blockingReadLoop(
        fd: Int32,
        continuation: AsyncStream<ControlFrame>.Continuation?
    ) {
        var buffer = Data()
        let chunk = 4096
        // AUDIT R1 LOW L1 hardening carried into R2: cap the accumulated
        // pre-newline buffer at 1 MiB so a malformed peer cannot OOM the app.
        var raw = [UInt8](repeating: 0, count: chunk)
        while !Task.isCancelled {
            let n = raw.withUnsafeMutableBufferPointer { Darwin.read(fd, $0.baseAddress, chunk) }
            if n <= 0 { break }
            buffer.append(raw, count: n)
            guard let lines = try? ControlSocketLineFraming.extractLines(from: &buffer) else { break }
            for line in lines {
                guard let frame = try? ControlCodec.decode(line) else {
                    continuation?.finish()
                    return
                }
                continuation?.yield(frame)
            }
        }
        continuation?.finish()
    }

    /// One-shot authenticated request/response over `ctl.sock` (#2735).
    static func request(
        _ frame: ControlFrame,
        socketPath: String,
        connectTimeout: TimeInterval = 0.75,
        responseTimeout: TimeInterval = 2.5
    ) async throws -> ControlFrame {
        let client = ControlSocketClient(socketPath: socketPath)
        do {
            try await client.connect(timeout: connectTimeout)
            try await client.send(frame)
            let reply = try await client.receiveOne(timeout: responseTimeout)
            await client.close()
            return reply
        } catch {
            await client.close()
            throw error
        }
    }

    /// Bounded synchronous one-shot exchange over `ctl.sock` for synchronous
    /// callers (e.g., `InstalledProviderMonitor` / `ModelManagement`) so they
    /// prefer the live daemon over `/bin/launchctl` without blocking indefinitely.
    static func requestSync(
        _ frame: ControlFrame,
        socketPath: String,
        timeout: TimeInterval = 0.5
    ) -> ControlFrame? {
        guard let payload = try? ControlSocketLineFraming.framePayload(try ControlCodec.encode(frame)) else {
            return nil
        }
        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }
        defer { Darwin.close(sock) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathCapacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard socketPath.utf8.count < pathCapacity else { return nil }
        socketPath.withCString { src in
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: pathCapacity) { dst in
                    _ = strncpy(dst, src, pathCapacity - 1)
                }
            }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connected = withUnsafePointer(to: &addr) { rawPtr -> Int32 in
            rawPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                Darwin.connect(sock, sockaddrPtr, len)
            }
        }
        guard connected == 0 else { return nil }

        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0.05, timeout) * 1_000_000_000)
        func pollReady(_ events: Int16) -> Bool {
            while true {
                let now = DispatchTime.now().uptimeNanoseconds
                guard now < deadline else { return false }
                let remainingMs = Int32(min(Int64(Int32.max), max(1, Int64((deadline - now) / 1_000_000))))
                var pfd = pollfd(fd: sock, events: events, revents: 0)
                let rc = Darwin.poll(&pfd, 1, remainingMs)
                if rc < 0 && errno == EINTR { continue }
                return rc > 0 && (pfd.revents & events) != 0
            }
        }

        let wroteAll: Bool = payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < payload.count {
                guard pollReady(Int16(POLLOUT)) else { return false }
                let n = Darwin.write(sock, base.advanced(by: offset), payload.count - offset)
                if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
        guard wroteAll else { return nil }

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            guard pollReady(Int16(POLLIN)) else { return nil }
            let n = chunk.withUnsafeMutableBufferPointer { Darwin.read(sock, $0.baseAddress, $0.count) }
            if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard n > 0 else { return nil }
            buffer.append(chunk, count: n)
            guard let lines = try? ControlSocketLineFraming.extractLines(from: &buffer) else { return nil }
            if let first = lines.first {
                return try? ControlCodec.decode(first)
            }
        }
    }
}

private enum OneFrameOutcome: Sendable {
    case frame(ControlFrame)
    case closed
    case timedOut

}

enum ControlSocketClientRequestError: Error, Equatable {
    case closed
    case timedOut
}
