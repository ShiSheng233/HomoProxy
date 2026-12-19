import Foundation
import Logging
import NetworkExtension
import SwiftProtobuf

// Keep command processing off the packet queues. The Core receives only
// settings compiled by the local service, never subscription responses.
final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private let control = DispatchQueue(label: "dev.shisheng.homoproxy.tunnel.control")
    private let log = Logger(label: "LocalTunnel")
    private var pump: PacketPump?
    private var layout: TunnelLayout?
    private var changing = false

    override func startTunnel(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let config = options?["config"] as? String
        let prefixes = options?["lan6"] as? [String] ?? []
        let catalog = options?["book"] as? Data
        let lan = options?["lan"] as? String ?? ""
        control.async { [self] in
            guard self.pump == nil else { return completionHandler(TunnelFailure.busy) }
            guard let config, let catalog, catalog.count <= (4 << 20), let book = try? HP_RouteBook(serializedBytes: catalog) else { return completionHandler(TunnelFailure.profile) }
            do {
                let next = try TunnelLayout(config: config, lan: lan,lan6:prefixes)
                let pump = PacketPump(self.packetFlow) { [weak self] token in
                    self?.outputFailed(token)
                }
                try TunnelCore.start(config, book: book, token: pump.token)
                self.pump = pump
                self.changing = true
                self.setTunnelNetworkSettings(next.settings()) { error in
                    self.control.async {
                        guard self.pump === pump else { return completionHandler(TunnelFailure.stopped) }
                        if let error {
                            self.close()
                            return completionHandler(error)
                        }
                        self.layout = next
                        self.changing = false
                        pump.start()
                        self.log.info("Local tunnel started")
                        completionHandler(nil)
                    }
                }
            } catch {
                self.log.error("Local tunnel could not start")
                completionHandler(error)
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        control.async {
            self.close()
            completionHandler()
        }
    }

    private func close() {
        guard let pump else { return }
        self.pump = nil
        self.layout = nil
        self.changing = false
        pump.invalidate()
        if let failure = HPTunnelStop() {
            HPTunnelFree(failure)
            log.error("Local tunnel reported a shutdown error")
        } else {
            log.info("Local tunnel stopped")
        }
    }

    private func outputFailed(_ token: UInt64) {
        control.async {
            guard self.pump?.token == token else { return }
            self.close()
            self.cancelTunnelWithError(TunnelFailure.output)
        }
    }

    override func handleAppMessage(_ data: Data, completionHandler: ((Data?) -> Void)?) {
        let respond: (HP_TunnelReply) -> Void = { reply in
            completionHandler?(try? reply.serializedData())
        }
        control.async {
            guard !self.changing else { return respond(.failure(.busy)) }
            guard let pump = self.pump, let layout = self.layout else {
                return respond(.failure(.stopped))
            }
            guard data.count <= TunnelLayout.configLimit + (4 << 20) + 1024,
                  let request = try? HP_TunnelCommand(serializedBytes: data) else {
                return respond(.failure(.message))
            }
            switch request.action {
            case "snapshot":
                guard let traffic = TunnelCore.snapshot() else { return respond(.failure(.message)) }
                var reply = HP_TunnelReply()
                reply.ok = true
                reply.traffic = traffic
                respond(reply)
            case "reload":
                do {
                    let next = try TunnelLayout(config: request.config, lan: request.lan,lan6:request.lanIpv6)
                    if next == layout {
                        try TunnelCore.reload(request.config, book: request.book)
                        respond(.success)
                    } else {
                        self.changeSettings(request.config, book: request.book, from: layout, to: next, pump: pump, respond: respond)
                    }
                } catch {
                    respond(.failure(error as? TunnelFailure ?? .reload))
                }
            default:
                respond(.failure(.message))
            }
        }
    }

    // A failed sing-box reload leaves its old instance running. Restore the
    // corresponding OS routes and DNS too. If that fails, close the tunnel
    // instead of leaving the Mac with an unreachable DNS address.
    private func changeSettings(
        _ config: String,
        book: HP_RouteBook,
        from previous: TunnelLayout,
        to next: TunnelLayout,
        pump: PacketPump,
        respond: @escaping (HP_TunnelReply) -> Void
    ) {
        changing = true
        setTunnelNetworkSettings(next.settings()) { error in
            self.control.async {
                guard self.pump === pump else { return respond(.failure(.stopped)) }
                if error != nil {
                    self.changing = false
                    return respond(.failure(.reload))
                }
                do {
                    try TunnelCore.reload(config, book: book)
                    self.layout = next
                    self.changing = false
                    respond(.success)
                } catch {
                    self.setTunnelNetworkSettings(previous.settings()) { restoreError in
                        self.control.async {
                            guard self.pump === pump else { return respond(.failure(.stopped)) }
                            self.changing = false
                            if let restoreError {
                                self.close()
                                self.cancelTunnelWithError(restoreError)
                                return respond(.failure(.stopped))
                            }
                            respond(.failure(.reload))
                        }
                    }
                }
            }
        }
    }
}

private enum TunnelCore {
    static func start(_ config: String, book: HP_RouteBook, token: UInt64) throws {
        var payload = try HP_TracedConfig.with { $0.config = config; $0.book = book }.serializedData()
        let error = payload.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            HPTunnelStartFlow(bytes.bindMemory(to: UInt8.self).baseAddress, Int32(bytes.count), token)
        }
        if let error {
            HPTunnelFree(error)
            throw TunnelFailure.start
        }
    }

    static func reload(_ config: String, book: HP_RouteBook) throws {
        var payload = try HP_TracedConfig.with { $0.config = config; $0.book = book }.serializedData()
        let error = payload.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            HPTunnelReload(bytes.bindMemory(to: UInt8.self).baseAddress, Int32(bytes.count))
        }
        if let error {
            HPTunnelFree(error)
            throw TunnelFailure.reload
        }
    }

    static func snapshot() -> HP_Traffic? {
        var size: Int32 = 0
        guard let bytes = HPTunnelSnapshot(&size) else { return nil }
        defer { HPTunnelFree(bytes) }
        guard size >= 0 else { return nil }
        return try? HP_Traffic(serializedBytes: Data(bytes: bytes, count: Int(size)))
    }
}

private extension HP_TunnelReply {
    static var success: Self {
        var reply = Self()
        reply.ok = true
        return reply
    }

    static func failure(_ reason: TunnelFailure) -> Self {
        var reply = Self()
        reply.error = reason.localizedDescription
        return reply
    }
}
