import Foundation
import NetworkExtension

// NEPacketTunnelFlow is thread safe. One pending read preserves input order.
// The separate output worker blocks in recv until data or shutdown.
final class PacketPump: @unchecked Sendable {
    let token = UInt64.random(in: 1...UInt64.max)
    private let flow: NEPacketTunnelFlow
    private let channel = PacketChannel()
    private let inputQueue = DispatchQueue(label: "dev.shisheng.homoproxy.tunnel.read")
    private let lock = NSLock()
    private var stopped = false
    private let failed: @Sendable (UInt64) -> Void

    init(_ flow: NEPacketTunnelFlow, failed: @escaping @Sendable (UInt64) -> Void) {
        self.flow = flow
        self.failed = failed
    }

    func authorize(ticket: Data, completion: @escaping @Sendable (Bool) -> Void) {
        inputQueue.async { [self] in
            let ok = running && channel.authorize(ticket: ticket)
            if !ok { invalidate() }
            completion(ok)
        }
    }

    func start() {
        readNext()
        Thread.detachNewThread { [self] in
            Thread.current.name = "HomoProxy packet output"
            var stream = PacketBatch.Stream()
            while running {
                let ok = autoreleasepool {
                    guard let packets = stream.receive(channel.read), running else { return false }
                    return packets.isEmpty || flow.writePacketObjects(packets)
                }
                if !ok {
                    fail()
                    return
                }
            }
        }
    }

    private var running: Bool { lock.withLock { !stopped } }

    func invalidate() {
        lock.withLock { stopped = true }
        channel.invalidate()
    }

    private func fail() {
        let active = lock.withLock {
            let wasActive = !stopped
            stopped = true
            return wasActive
        }
        if active {
            channel.invalidate()
            failed(token)
        }
    }

    private func readNext() {
        guard running else { return }
        flow.readPackets { [weak self] packets, _ in
            guard let self else { return }
            self.inputQueue.async {
                guard self.running else { return }
                let ok = PacketBatch.submit(packets) { batch in
                    PacketBatch.writeAll(batch, write: self.channel.write)
                }
                if ok {
                    self.readNext()
                } else {
                    self.fail()
                }
            }
        }
    }
}
