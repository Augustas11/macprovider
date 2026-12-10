import Darwin
import Foundation

/// #2773: Malibu.app ships apart from macprovider-cli, so it can run against a
/// daemon older than `service_status_request` (#2735). Such a daemon logs a
/// decode error and closes the connection without a reply. This remembers
/// that per daemon instance, so polls go straight to the `/bin/launchctl`
/// fallback instead of sending the frame again every tick.
///
/// A daemon instance is identified by its control socket file: every start
/// (a restart or an upgrade) binds a fresh socket, so a new device/inode/birth
/// time asks again.
final class ControlServiceStatusSupport: @unchecked Sendable {
    struct SocketIdentity: Hashable, Sendable {
        let device: UInt64
        let inode: UInt64
        let birthSeconds: Int
        let birthNanoseconds: Int
    }

    /// A query about to be sent, carrying the identity of the daemon it is
    /// sent to (nil when the socket cannot be identified).
    struct Daemon: Sendable {
        let identity: SocketIdentity?
    }

    static let shared = ControlServiceStatusSupport()

    private let lock = NSLock()
    private var rejectedBy: [String: SocketIdentity] = [:]
    private let identify: @Sendable (String) -> SocketIdentity?

    init(identify: @escaping @Sendable (String) -> SocketIdentity? = { @Sendable path in ControlServiceStatusSupport.socketIdentity(path) }) {
        self.identify = identify
    }

    /// Nil when the daemon now listening already rejected the request.
    func daemonToQuery(socketPath: String) -> Daemon? {
        let identity = identify(socketPath)
        return lock.withLock {
            if let identity, rejectedBy[socketPath] == identity { return nil }
            // A different daemon is listening now; forget the old rejection.
            rejectedBy[socketPath] = nil
            return Daemon(identity: identity)
        }
    }

    /// Records that `daemon` closed the connection without answering. Keyed by
    /// the identity read before the query, so a daemon that restarted
    /// mid-query is never marked.
    func recordRejected(socketPath: String, daemon: Daemon) {
        guard let identity = daemon.identity else { return }
        lock.withLock { rejectedBy[socketPath] = identity }
    }

    func reset() {
        lock.withLock { rejectedBy.removeAll() }
    }

    static func socketIdentity(_ path: String) -> SocketIdentity? {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK else { return nil }
        return SocketIdentity(
            device: UInt64(bitPattern: Int64(info.st_dev)),
            inode: UInt64(info.st_ino),
            birthSeconds: Int(info.st_birthtimespec.tv_sec),
            birthNanoseconds: Int(info.st_birthtimespec.tv_nsec)
        )
    }
}
