import Darwin
import Foundation
import XPC

/// The XPC connection and packet stream have one lifetime. Losing either
/// invalidates this particular tunnel, including a pending authorization.
final class PacketLease: @unchecked Sendable {
    private let lock = NSLock()
    private let delivered = DispatchSemaphore(value: 0)
    private var descriptor: Int32 = -1
    private var cancelConnection: (() -> Void)?
    private let interrupt: (Int32) -> Void
    private let release: (Int32) -> Void
    private var stopped = false

    init(interrupt: @escaping (Int32) -> Void = { _ = Darwin.shutdown($0, SHUT_RDWR) },
         release: @escaping (Int32) -> Void = { _ = Darwin.close($0) }) {
        self.interrupt = interrupt
        self.release = release
    }

    deinit {
        // IO methods keep this object alive. Shutdown interrupts blocked IO,
        // while deferring close until here prevents descriptor reuse races.
        invalidate()
        if descriptor >= 0 { release(descriptor) }
    }

    var fd: Int32 { lock.withLock { stopped ? -1 : descriptor } }

    func retainConnection(cancel: @escaping () -> Void) -> Bool {
        let accepted = lock.withLock {
            guard !stopped, cancelConnection == nil else { return false }
            cancelConnection = cancel
            return true
        }
        if !accepted { cancel() }
        return accepted
    }

    func receive(_ fd: Int32) {
        guard fd >= 0 else { invalidate(); return }
        let accepted = lock.withLock {
            guard !stopped, cancelConnection != nil, descriptor < 0 else { return false }
            descriptor = fd
            return true
        }
        if accepted { delivered.signal() } else { release(fd) }
    }

    func wait(until deadline: DispatchTime) -> Int32 {
        guard delivered.wait(timeout: deadline) == .success else { invalidate(); return -1 }
        return fd
    }

    func invalidate() {
        let closing = lock.withLock { () -> (Int32, (() -> Void)?)? in
            guard !stopped else { return nil }
            stopped = true
            defer { cancelConnection = nil }
            return (descriptor, cancelConnection)
        }
        guard let (fd, cancel) = closing else { return }
        delivered.signal()
        if fd >= 0 { interrupt(fd) }
        // Cancellation may itself deliver a terminal XPC event.
        cancel?()
    }
}

/// One anonymous, full-duplex stream per tunnel. XPC carries only a protocol
/// version and one file descriptor. The ticket is sent after XPC has verified
/// the daemon's signing identity on the reply.
final class PacketChannel: @unchecked Sendable {
    private let lease = PacketLease()

    func invalidate() { lease.invalidate() }

    // Runs on the private input queue, never the provider's control queue.
    func authorize(ticket: Data) -> Bool {
        var authorized = false
        defer { if !authorized { invalidate() } }
        guard ticket.count == PacketBatch.ticketSize,
              let network = Bundle.main.infoDictionary?["NetworkExtension"] as? [String: Any],
              let provider = network["NEMachServiceName"] as? String,
              let name = PacketBatch.serviceName(for: provider) else { return false }
        let queue = DispatchQueue.global(qos: .userInitiated)
        let connection = xpc_connection_create_mach_service(name, queue, UInt64(XPC_CONNECTION_MACH_SERVICE_PRIVILEGED))
        xpc_connection_set_event_handler(connection) { [weak lease] event in
            // Never resume a replacement peer with an already consumed ticket.
            // Shutdown wakes recv; PacketPump then cancels the NE tunnel.
            if xpc_get_type(event) == XPC_TYPE_ERROR { lease?.invalidate() }
        }
        guard xpc_connection_set_peer_team_identity_requirement(connection, "dev.shisheng.homoproxy.gateway") == 0 else {
            xpc_connection_cancel(connection)
            xpc_connection_activate(connection)
            return false
        }
        xpc_connection_activate(connection)
        guard lease.retainConnection(cancel: { xpc_connection_cancel(connection) }) else { return false }
        let request = xpc_dictionary_create_empty()
        xpc_dictionary_set_uint64(request, "version", 1)
        xpc_connection_send_message_with_reply(connection, request, queue) { [weak lease] reply in
            guard let lease else { return }
            guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY else { lease.invalidate(); return }
            lease.receive(xpc_dictionary_dup_fd(reply, "stream"))
        }
        let fd = lease.wait(until: .now() + 5)
        var one: Int32 = 1
        guard fd >= 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0,
              Self.timeout(fd, SO_SNDTIMEO, 5), Self.timeout(fd, SO_RCVTIMEO, 35),
              PacketBatch.authorize(ticket: ticket, write: write, read: read),
              Self.timeout(fd, SO_RCVTIMEO, 0) else { return false }
        authorized = lease.fd == fd
        return authorized
    }

    private static func timeout(_ fd: Int32, _ option: Int32, _ seconds: Int) -> Bool {
        var value = timeval(tv_sec: seconds, tv_usec: 0)
        return setsockopt(fd, SOL_SOCKET, option, &value, socklen_t(MemoryLayout<timeval>.size)) == 0
    }

    func write(_ bytes: UnsafeRawBufferPointer) -> Int {
        let fd = lease.fd
        guard fd >= 0 else { return -1 }
        while true {
            let result = Darwin.send(fd, bytes.baseAddress, bytes.count, 0)
            if result >= 0 || errno != EINTR { return result }
        }
    }

    func read(_ bytes: UnsafeMutableRawBufferPointer) -> Int {
        let fd = lease.fd
        guard fd >= 0 else { return -1 }
        while true {
            let result = Darwin.recv(fd, bytes.baseAddress, bytes.count, 0)
            if result >= 0 || errno != EINTR { return result }
        }
    }
}
