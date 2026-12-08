import Darwin
import Foundation

// SPEC-049 §4.13 v2 attestor channel: one Mach message per request. The kernel
// attaches the sending process's audit token to the message itself, and the
// attestor identifies the requester from nothing else (SPEC-049-R035 item 3).
// Shared via the `MalibuIPCProtocol` SwiftPM target (and compiled into
// Malibu.app from the same path in phase3-binary/app/project.yml). Malibu.app
// has no launchd job, so it cannot host an XPC service; this is the same kernel
// identity XPC uses.

public enum PrivacyCodeBoundMach {
    public static let serviceName = "tech.malibu.app.privacy-code-bound"
    public static let requestID: mach_msg_id_t = 0x4D50_4331
    public static let replyID: mach_msg_id_t = 0x4D50_4332

    private static let headerBytes = MemoryLayout<mach_msg_header_t>.size
    private static let maxFrameBytes = PrivacyCodeBoundFrame.headerBytes + PrivacyCodeBoundConstants.maxChannelFrameBytes
    /// `MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT)`.
    private static let receiveAuditTrailer: mach_msg_option_t = 3 << 24
    /// `<mach/port.h>` MPO_REPLY_PORT.
    private static let replyPortFlag: UInt32 = 0x1000
    /// `<mach/message.h>` MACH_MSG_TYPE_* dispositions.
    private static let moveSendOnce: UInt32 = 18
    private static let copySend: UInt32 = 19
    private static let makeSendOnce: UInt32 = 21

    public struct Message {
        public let id: mach_msg_id_t
        /// The right to answer on, owned by the receiver; 0 when there is none
        /// or the sender has already given up.
        public let replyPort: mach_port_t
        /// The kernel's audit token of the process that sent this message.
        public let sender: audit_token_t
        public let object: [String: Any]

        public init(id: mach_msg_id_t, replyPort: mach_port_t, sender: audit_token_t, object: [String: Any]) {
            self.id = id
            self.replyPort = replyPort
            self.sender = sender
            self.object = object
        }
    }

    // MARK: Names

    /// The receive right for name in this login session, or nil.
    public static func checkIn(_ name: String) -> mach_port_t? {
        bootstrap("bootstrap_check_in", name)
    }

    /// A send right to name, owned by the caller, or nil when nothing serves it.
    public static func lookUp(_ name: String) -> mach_port_t? {
        bootstrap("bootstrap_look_up", name)
    }

    private static func bootstrap(_ symbolName: String, _ name: String) -> mach_port_t? {
        typealias Bootstrap = @convention(c) (mach_port_t, UnsafePointer<CChar>, UnsafeMutablePointer<mach_port_t>) -> kern_return_t
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), symbolName) else { return nil }
        let function = unsafeBitCast(symbol, to: Bootstrap.self)
        var session: mach_port_t = 0
        guard task_get_special_port(mach_task_self_, TASK_BOOTSTRAP_PORT, &session) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(mach_task_self_, session) }
        var port: mach_port_t = 0
        let result = name.withCString { function(session, $0, &port) }
        return result == KERN_SUCCESS && port != 0 ? port : nil
    }

    // MARK: Messages

    /// Receives one message. Anything that is not one plain channel frame with
    /// an audit trailer is destroyed and reported as nil.
    public static func receive(on port: mach_port_t, timeoutMilliseconds: UInt32) -> Message? {
        let capacity = headerBytes + maxFrameBytes + MemoryLayout<mach_msg_max_trailer_t>.size
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        defer { buffer.deallocate() }
        memset(buffer, 0, capacity)
        let header = buffer.bindMemory(to: mach_msg_header_t.self, capacity: 1)
        let options = MACH_RCV_MSG | MACH_RCV_TIMEOUT | receiveAuditTrailer
        guard mach_msg(header, options, 0, mach_msg_size_t(capacity), port, timeoutMilliseconds, 0) == KERN_SUCCESS else {
            return nil
        }
        let size = Int(header.pointee.msgh_size)
        let trailerOffset = (size + 3) & ~3
        guard header.pointee.msgh_bits & 0x8000_0000 == 0,  // MACH_MSGH_BITS_COMPLEX
              size > headerBytes, size <= headerBytes + maxFrameBytes,
              let object = try? PrivacyCodeBoundFrame.decode(paddedFrame: Data(bytes: buffer + headerBytes, count: size - headerBytes)) else {
            mach_msg_destroy(header)
            return nil
        }
        let trailer = buffer.load(fromByteOffset: trailerOffset, as: mach_msg_audit_trailer_t.self)
        guard trailer.msgh_trailer_type == 0,  // MACH_MSG_TRAILER_FORMAT_0
              Int(trailer.msgh_trailer_size) >= MemoryLayout<mach_msg_audit_trailer_t>.size else {
            mach_msg_destroy(header)
            return nil
        }
        let remote = header.pointee.msgh_remote_port
        // MACH_PORT_DEAD is a value, not a right.
        return Message(id: header.pointee.msgh_id, replyPort: remote == .max ? 0 : remote, sender: trailer.msgh_audit, object: object)
    }

    /// Answers a request, consuming its reply right.
    public static func reply(_ object: [String: Any], to message: Message) {
        guard message.replyPort != 0 else { return }
        if !send(object, id: replyID, to: message.replyPort, disposition: moveSendOnce, replyPort: 0, timeoutMilliseconds: 0) {
            mach_port_deallocate(mach_task_self_, message.replyPort)
        }
    }

    /// Sends one frame. The caller still owns `port` when this returns false.
    private static func send(
        _ object: [String: Any],
        id: mach_msg_id_t,
        to port: mach_port_t,
        disposition: UInt32,
        replyPort: mach_port_t,
        timeoutMilliseconds: UInt32
    ) -> Bool {
        guard let frame = try? PrivacyCodeBoundFrame.encode(object) else { return false }
        let size = headerBytes + (frame.count + 3) & ~3
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { buffer.deallocate() }
        memset(buffer, 0, size)
        frame.copyBytes(to: UnsafeMutableRawBufferPointer(start: buffer + headerBytes, count: frame.count))
        let header = buffer.bindMemory(to: mach_msg_header_t.self, capacity: 1)
        header.pointee.msgh_bits = disposition | (replyPort == 0 ? 0 : makeSendOnce << 8)
        header.pointee.msgh_size = mach_msg_size_t(size)
        header.pointee.msgh_remote_port = port
        header.pointee.msgh_local_port = replyPort
        header.pointee.msgh_id = id
        let result = mach_msg(header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, mach_msg_size_t(size), 0, 0, timeoutMilliseconds, 0)
        // A timed-out request hands its destination right back in the buffer.
        // A reply cannot time out: a send-once right always has room.
        if result == MACH_SEND_TIMED_OUT { mach_msg_destroy(header) }
        return result == KERN_SUCCESS
    }

    /// Sends one request to name and returns the reply, within one deadline.
    public static func exchange(_ object: [String: Any], name: String, timeout: TimeInterval) -> [String: Any]? {
        let deadline = DispatchTime.now() + timeout
        guard let service = lookUp(name) else { return nil }
        defer { mach_port_deallocate(mach_task_self_, service) }
        var options = mach_port_options_t()
        options.flags = replyPortFlag
        var replyPort: mach_port_name_t = 0
        guard mach_port_construct(mach_task_self_, &options, 0, &replyPort) == KERN_SUCCESS else { return nil }
        defer { mach_port_destruct(mach_task_self_, replyPort, 0, 0) }
        guard send(object, id: requestID, to: service, disposition: copySend, replyPort: replyPort, timeoutMilliseconds: remaining(deadline)),
              let message = receive(on: replyPort, timeoutMilliseconds: remaining(deadline)) else {
            return nil
        }
        if message.replyPort != 0 { mach_port_deallocate(mach_task_self_, message.replyPort) }
        return message.id == replyID ? message.object : nil
    }

    private static func remaining(_ deadline: DispatchTime) -> UInt32 {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < deadline.uptimeNanoseconds else { return 0 }
        return UInt32(min(UInt64(UInt32.max), (deadline.uptimeNanoseconds - now) / 1_000_000))
    }
}
