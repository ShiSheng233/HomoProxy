import Foundation
import NetworkExtension

// NEPacketTunnelFlow is thread safe. One pending read preserves input order.
// The separate output worker sleeps in the Go queue until data or shutdown.
final class PacketPump: @unchecked Sendable {
    let token = UInt64.random(in: 1...UInt64.max)
    private let flow: NEPacketTunnelFlow
    private let inputQueue = DispatchQueue(label: "dev.shisheng.homoproxy.tunnel.read")
    private let lock = NSLock()
    private var stopped = false
    private let failed: @Sendable (UInt64) -> Void

    init(_ flow: NEPacketTunnelFlow, failed: @escaping @Sendable (UInt64) -> Void) {
        self.flow = flow
        self.failed = failed
    }

    func start() {
        readNext()
        Thread.detachNewThread { [self] in
            Thread.current.name = "HomoProxy packet output"
            var storage = [UInt8](repeating: 0, count: PacketBatch.capacity)
            while running {
                let n = storage.withUnsafeMutableBufferPointer {
                    HPTunnelRead(token, $0.baseAddress, Int32($0.count))
                }
                guard running else { return }
                let ok = autoreleasepool {
                    guard n > 0, n <= storage.count else { return false }
                    return storage.withUnsafeBytes { raw -> Bool in
                        guard let packets = PacketBatch.decode(UnsafeRawBufferPointer(rebasing: raw.prefix(Int(n)))) else {
                            return false
                        }
                        return flow.writePacketObjects(packets)
                    }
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
    }

    private func fail() {
        let active = lock.withLock {
            let wasActive = !stopped
            stopped = true
            return wasActive
        }
        if active { failed(token) }
    }

    private func readNext() {
        guard running else { return }
        flow.readPackets { [weak self] packets, _ in
            guard let self else { return }
            self.inputQueue.async {
                guard self.running else { return }
                let ok = PacketBatch.submit(packets) { batch in
                    batch.withUnsafeMutableBytes { raw in
                        HPTunnelInput(self.token, raw.bindMemory(to: UInt8.self).baseAddress, Int32(raw.count)) >= 0
                    }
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
