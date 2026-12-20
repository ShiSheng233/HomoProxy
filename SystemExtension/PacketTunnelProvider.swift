import Foundation
import Logging
import NetworkExtension
import SwiftProtobuf

// The extension owns only macOS network settings and packetFlow. The daemon
// owns the shared proxy, its configuration, and all connection accounting.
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
        let data = options?["command"] as? Data
        control.async { [self] in
            guard self.pump == nil else { return completionHandler(TunnelFailure.busy) }
            guard let data, let request = Self.command(data, starting: true) else {
                return completionHandler(TunnelFailure.profile)
            }
            let next: TunnelLayout
            do {
                next = try TunnelLayout(config: request.config, lan: request.lan, lan6: request.lanIpv6)
            } catch {
                return completionHandler(error)
            }
            let pump = PacketPump(self.packetFlow) { [weak self] token in
                self?.outputFailed(token)
            }
            self.pump = pump
            self.changing = true
            // No redirect of traffic or DNS until the authorized daemon has
            // consumed the one-time ticket and confirmed the core is ready.
            pump.authorize(ticket: request.ticket) { authorized in
                self.control.async {
                    guard self.pump === pump else { return completionHandler(TunnelFailure.stopped) }
                    guard authorized else {
                        self.close()
                        return completionHandler(TunnelFailure.start)
                    }
                    self.setTunnelNetworkSettings(next.settings()) { error in
                        self.control.async {
                            guard self.pump === pump else { return completionHandler(TunnelFailure.stopped) }
                            guard error == nil else {
                                self.close()
                                return completionHandler(TunnelFailure.start)
                            }
                            self.layout = next
                            self.changing = false
                            pump.start()
                            self.log.info("Local tunnel started")
                            completionHandler(nil)
                        }
                    }
                }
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
        log.info("Local tunnel stopped")
    }

    private func outputFailed(_ token: UInt64) {
        control.async {
            guard self.pump?.token == token else { return }
            self.close()
            self.cancelTunnelWithError(TunnelFailure.output)
        }
    }

    private static func command(_ data: Data, starting: Bool) -> HP_TunnelCommand? {
        // Allow for the LAN prefixes in addition to the network layout.
        guard data.count <= TunnelLayout.configLimit + 16 * 1024,
              let request = try? HP_TunnelCommand(serializedBytes: data),
              request.action == (starting ? "start" : "reload"),
              request.ticket.count == (starting ? PacketBatch.ticketSize : 0) else { return nil }
        return request
    }

    override func handleAppMessage(_ data: Data, completionHandler: ((Data?) -> Void)?) {
        let respond: (HP_TunnelReply) -> Void = { reply in
            completionHandler?(try? reply.serializedData())
        }
        control.async {
            guard !self.changing else { return respond(.failure(.busy)) }
            guard let pump = self.pump, let layout = self.layout else { return respond(.failure(.stopped)) }
            guard let request = Self.command(data, starting: false) else { return respond(.failure(.message)) }
            do {
                let next = try TunnelLayout(config: request.config, lan: request.lan, lan6: request.lanIpv6)
                guard next != layout else { return respond(.success) }
                self.changeSettings(from: layout, to: next, pump: pump, respond: respond)
            } catch {
                respond(.failure(error as? TunnelFailure ?? .reload))
            }
        }
    }

    // Reload changes routes only. Keep the same authenticated channel. If
    // macOS cannot restore the old layout, release the tunnel completely.
    private func changeSettings(
        from previous: TunnelLayout,
        to next: TunnelLayout,
        pump: PacketPump,
        respond: @escaping (HP_TunnelReply) -> Void
    ) {
        changing = true
        setTunnelNetworkSettings(next.settings()) { error in
            self.control.async {
                guard self.pump === pump else { return respond(.failure(.stopped)) }
                if error == nil {
                    self.layout = next
                    self.changing = false
                    return respond(.success)
                }
                self.setTunnelNetworkSettings(previous.settings()) { restoreError in
                    self.control.async {
                        guard self.pump === pump else { return respond(.failure(.stopped)) }
                        self.changing = false
                        if restoreError != nil {
                            self.close()
                            self.cancelTunnelWithError(TunnelFailure.reload)
                            return respond(.failure(.stopped))
                        }
                        respond(.failure(.reload))
                    }
                }
            }
        }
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
