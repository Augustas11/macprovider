import Darwin
import Foundation

// Newline-delimited JSON framing over a Unix domain socket connected to
// macprovider-cli's ControlSocket server. One connection, one writer, one reader.
//
// AUDIT R2 CODE H1 fix: the read loop no longer runs on the actor. Reads happen
// on a detached background task that yields decoded frames directly through the
// actor-independent AsyncStream.Continuation.
//
// #2735 audit hardening:
// - Every client socket sets SO_NOSIGPIPE and FD_CLOEXEC.
// - SocketFDHandle synchronizes shutdown/close between the actor, deinit, and
//   the detached reader loop so `Darwin.close(fd)` never races with an active
//   `Darwin.read(fd, ...)` (eliminating FD-reuse races).
// - `requestSync` uses O_NONBLOCK + bounded `poll()` across connect/write/read.

private final class SocketFDHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32
    private var readerActive = false
    private var closeRequested = false

    init(fd: Int32) {
        self.fd = fd
    }

    var isOpen: Bool {
        lock.withLock { fd >= 0 && !closeRequested }
    }

    func markReaderStarted() -> Int32? {
        lock.withLock {
            guard fd >= 0, !closeRequested else { return nil }
            readerActive = true
            return fd
        }
    }

    func markReaderFinished() {
        let toClose: Int32 = lock.withLock {
            readerActive = false
            guard fd >= 0 else { return -1 }
            let current = fd
            fd = -1
            return current
        }
        if toClose >= 0 {
            _ = Darwin.shutdown(toClose, SHUT_RDWR)
            Darwin.close(toClose)
        }
    }

    func writeAll(_ payload: Data) throws {
        try payload.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var written = 0
            let total = buffer.count
            while written < total {
                let currentFD: Int32 = lock.withLock {
                    guard fd >= 0, !closeRequested else { return -1 }
                    return fd
                }
                guard currentFD >= 0 else { throw POSIXError(.ENOTCONN) }
                let n = Darwin.write(currentFD, base.advanced(by: written), total - written)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                written += n
            }
        }
    }

    func requestClose() {
        let action: (shutdownFD: Int32, closeFD: Int32) = lock.withLock {
            closeRequested = true
            guard fd >= 0 else { return (-1, -1) }
            if readerActive {
                // Wake blocked Darwin.read(); reader's markReaderFinished() will
                // perform the final Darwin.close(fd) once it exits.
                return (fd, -1)
            }
            let current = fd
            fd = -1
            return (current, current)
        }
        if action.shutdownFD >= 0 {
            _ = Darwin.shutdown(action.shutdownFD, SHUT_RDWR)
        }
        if action.closeFD >= 0 {
            Darwin.close(action.closeFD)
        }
    }

    deinit {
        requestClose()
    }
}

actor ControlSocketClient {
    private let socketPath: String
    private var socketHandle: SocketFDHandle?
    private var streamContinuation: AsyncStream<ControlFrame>.Continuation?
    private var readerTask: Task<Void, Never>?

    let stream: AsyncStream<ControlFrame>

    init(socketPath: String) {
        self.socketPath = socketPath
        var localContinuation: AsyncStream<ControlFrame>.Continuation!
        self.stream = AsyncStream { localContinuation = $0 }
        self.streamContinuation = localContinuation
    }

    deinit {
        readerTask?.cancel()
        socketHandle?.requestClose()
        streamContinuation?.finish()
    }

    private static func configureSocket(_ fd: Int32) {
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let fdFlags = fcntl(fd, F_GETFD)
        if fdFlags >= 0 {
            _ = fcntl(fd, F_SETFD, fdFlags | FD_CLOEXEC)
        }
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
                    Self.configureSocket(sock)
                    var addr = sockaddr_un()
                    addr.sun_family = sa_family_t(AF_UNIX)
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
        guard let handle = socketHandle, handle.isOpen else { throw POSIXError(.ENOTCONN) }
        let payload = try ControlSocketLineFraming.framePayload(try ControlCodec.encode(frame))
        try handle.writeAll(payload)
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
        readerTask?.cancel()
        readerTask = nil
        socketHandle?.requestClose()
        socketHandle = nil
        streamContinuation?.finish()
    }

    // MARK: - private

    private func attach(fd: Int32) {
        let handle = SocketFDHandle(fd: fd)
        self.socketHandle = handle
        let capturedContinuation = self.streamContinuation
        readerTask = Task.detached(priority: .utility) { [weak self] in
            guard let activeFD = handle.markReaderStarted() else {
                capturedContinuation?.finish()
                return
            }
            defer { handle.markReaderFinished() }
            Self.blockingReadLoop(fd: activeFD, continuation: capturedContinuation)
            await self?.readerDidTerminate(handle: handle)
        }
    }

    private func readerDidTerminate(handle: SocketFDHandle) {
        guard socketHandle === handle else { return }
        socketHandle = nil
        readerTask = nil
    }

    func hasOpenFileDescriptorForTesting() -> Bool {
        socketHandle?.isOpen ?? false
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
            if n < 0 && errno == EINTR { continue }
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

    /// Bounded synchronous one-shot exchange over `ctl.sock` using `O_NONBLOCK`
    /// + `poll()` across connect, write, and read so it cannot block past
    /// `timeout` or trigger SIGPIPE.
    static func requestSync(
        _ frame: ControlFrame,
        socketPath: String,
        timeout: TimeInterval = 0.5
    ) -> ControlFrame? {
        guard case let .frame(reply) = requestSyncOutcome(frame, socketPath: socketPath, timeout: timeout) else {
            return nil
        }
        return reply
    }

    /// The outcome of one synchronous exchange. `closedWithoutReply` means the
    /// daemon accepted the connection and the request, then closed it without
    /// answering: how a daemon rejects a frame type it does not know (#2773).
    enum SyncOutcome: Equatable {
        case frame(ControlFrame)
        case closedWithoutReply
        case failed
    }

    static func requestSyncOutcome(
        _ frame: ControlFrame,
        socketPath: String,
        timeout: TimeInterval = 0.5
    ) -> SyncOutcome {
        guard let payload = try? ControlSocketLineFraming.framePayload(try ControlCodec.encode(frame)) else {
            return .failed
        }
        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { return .failed }
        defer { Darwin.close(sock) }
        configureSocket(sock)

        let statusFlags = fcntl(sock, F_GETFL)
        guard statusFlags >= 0, fcntl(sock, F_SETFL, statusFlags | O_NONBLOCK) == 0 else {
            return .failed
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathCapacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard socketPath.utf8.count < pathCapacity else { return .failed }
        socketPath.withCString { src in
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: pathCapacity) { dst in
                    _ = strncpy(dst, src, pathCapacity - 1)
                }
            }
        }

        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0.05, timeout) * 1_000_000_000)
        func pollReady(_ events: Int16) -> Bool {
            while true {
                let now = DispatchTime.now().uptimeNanoseconds
                guard now < deadline else { return false }
                let remainingMs = Int32(min(Int64(Int32.max), max(1, Int64((deadline - now) / 1_000_000))))
                var pfd = pollfd(fd: sock, events: events, revents: 0)
                let rc = Darwin.poll(&pfd, 1, remainingMs)
                if rc < 0 && errno == EINTR { continue }
                guard rc > 0 else { return false }
                if (pfd.revents & Int16(POLLERR | POLLNVAL)) != 0 { return false }
                return (pfd.revents & (events | Int16(POLLHUP))) != 0
            }
        }

        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connectRC = withUnsafePointer(to: &addr) { rawPtr -> Int32 in
            rawPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                Darwin.connect(sock, sockaddrPtr, len)
            }
        }
        if connectRC != 0 {
            guard errno == EINPROGRESS || errno == EAGAIN else { return .failed }
            guard pollReady(Int16(POLLOUT)) else { return .failed }
            var soError: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(sock, SOL_SOCKET, SO_ERROR, &soError, &soLen) == 0, soError == 0 else {
                return .failed
            }
        }

        let wroteAll: Bool = payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < payload.count {
                guard pollReady(Int16(POLLOUT)) else { return false }
                let n = Darwin.write(sock, base.advanced(by: offset), payload.count - offset)
                if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
        guard wroteAll else { return .failed }

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            guard pollReady(Int16(POLLIN)) else { return .failed }
            let n = chunk.withUnsafeMutableBufferPointer { Darwin.read(sock, $0.baseAddress, $0.count) }
            if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
            if n == 0 { return buffer.isEmpty ? .closedWithoutReply : .failed }
            guard n > 0 else { return .failed }
            buffer.append(chunk, count: n)
            guard let lines = try? ControlSocketLineFraming.extractLines(from: &buffer) else { return .failed }
            if let first = lines.first {
                guard let decoded = try? ControlCodec.decode(first) else { return .failed }
                return .frame(decoded)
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
