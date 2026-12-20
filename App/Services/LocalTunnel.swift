import Foundation
import NetworkExtension
import SwiftProtobuf
import SystemExtensions

/// Reads only HomoProxy's own VPN entry. Activation and preference writes
/// happen solely after an explicit start, never when opening the app.
@MainActor final class LocalTunnel: NSObject, LocalProxy {
    private static let identifier = "dev.shisheng.homoproxy.tunnel"
    private static let approvalHint = "请在系统设置的“登录项与扩展”中允许 HomoProxy 网络扩展，然后再次启动。"
    private var manager: NETunnelProviderManager?
    private var activation: OSSystemExtensionRequest?
    private var activationReply: CheckedContinuation<Void, Error>?
    private var activated = false
    private var needsApproval = false
    private var needsRestart = false
    private var starting = false
    // Only the acknowledged layout is cached. Never retain an authorization
    // ticket, and never persist a command in the VPN preferences.
    private var appliedLayout: HP_TunnelCommand?

    var connected: Bool {
        switch manager?.connection.status {
        case .connected, .reasserting: true
        default: false
        }
    }

    var title: String {
        if needsRestart { return "等待重启 Mac" }
        if needsApproval { return "等待授权" }
        if starting { return "正在连接" }
        switch manager?.connection.status {
        case .connected: return "已连接"
        case .connecting: return "正在连接"
        case .reasserting: return "正在重连"
        case .disconnecting: return "正在断开"
        default: return "未连接"
        }
    }

    func prepare() async {
        guard !starting else { return }
        let existing = try? await Self.existingManager()
        if !starting, manager == nil { manager = existing }
    }

    private static func existingManager() async throws -> NETunnelProviderManager? {
        let entries = try await NETunnelProviderManager.loadAllFromPreferences()
        let ours = entries.filter {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == identifier
        }
        return ours.first { $0.connection.status == .connected } ?? ours.first
    }

    // Complete every potentially interactive operation before the caller asks
    // the daemon for a short-lived, single-use ticket.
    func authorizeStart() async throws {
        guard !starting else { throw Validation.message("本机代理正在启动。") }
        guard !connected else { return }
        appliedLayout = nil
        starting = true
        defer { starting = false }
        try await activate()
        try Task.checkCancellation()
        let entry: NETunnelProviderManager
        do {
            let existing = try await Self.existingManager()
            entry = existing ?? NETunnelProviderManager()
            let previous = entry.protocolConfiguration as? NETunnelProviderProtocol
            if existing == nil || !entry.isEnabled || previous?.includeAllNetworks == true || previous?.enforceRoutes == true || previous?.excludeLocalNetworks != true {
                let settings = NETunnelProviderProtocol()
                settings.providerBundleIdentifier = Self.identifier
                settings.serverAddress = "HomoProxy"
                settings.includeAllNetworks = false
                settings.enforceRoutes = false
                settings.excludeLocalNetworks = true
                // Neither a startup ticket nor the current network layout
                // belongs in the persistent VPN preferences.
                entry.protocolConfiguration = settings
                entry.localizedDescription = "HomoProxy 本机代理"
                entry.isEnabled = true
                try await entry.saveToPreferences()
                try await entry.loadFromPreferences()
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Validation.message("无法保存本机代理，请允许 HomoProxy 添加 VPN 配置。")
        }
        manager = entry
        try Task.checkCancellation()
        guard connected || entry.connection.status == .disconnected else {
            throw Validation.message("本机代理尚未就绪，请稍后重试。")
        }
    }

    func start(_ config: HP_LocalSettings) async throws {
        guard !starting else { throw Validation.message("本机代理正在启动。") }
        try Task.checkCancellation()
        guard !config.config.isEmpty else { throw Validation.message("请先应用代理配置。") }
        if connected {
            try await reload(config)
            return
        }
        guard config.ticket.count == 32 else {
            throw Validation.message("本机启动授权无效，请重新连接后台服务。")
        }
        guard activated, let session = manager?.connection as? NETunnelProviderSession,
              session.status == .disconnected else {
            throw Validation.message("本机代理尚未就绪，请稍后重试。")
        }
        starting = true
        defer { starting = false }
        appliedLayout = nil
        do {
            let command = Self.command(config, starting: true)
            try session.startTunnel(options: ["command": try command.serializedData() as NSData])
        } catch {
            activated = false
            throw Validation.message("无法启动本机代理，请检查网络扩展和 VPN 权限。")
        }
        let clock = ContinuousClock()
        let start = clock.now
        var beganConnecting = false
        while start.duration(to: clock.now) < .seconds(45) {
            let status = session.status
            if status == .connected {
                appliedLayout = Self.command(config, starting: false)
                return
            }
            if status == .connecting || status == .reasserting { beganConnecting = true }
            // A disconnected status immediately after startTunnel is not
            // a definitive failure until the system has begun connecting.
            if status == .invalid || status == .disconnecting || (status == .disconnected && beganConnecting) {
                activated = false
                throw Validation.message("本机代理未能连接，请检查后台服务和网口，重新启动以获取新的授权。")
            }
            do { try await Task.sleep(for: .milliseconds(150)) }
            catch {
                session.stopTunnel()
                throw error
            }
        }
        session.stopTunnel()
        throw Validation.message("本机代理连接超时，已停止本次连接。")
    }

    func stop() {
        appliedLayout = nil
        (manager?.connection as? NETunnelProviderSession)?.stopTunnel()
    }

    private static func command(_ config: HP_LocalSettings, starting: Bool) -> HP_TunnelCommand {
        var command = HP_TunnelCommand()
        command.action = starting ? "start" : "reload"
        command.config = config.config
        command.lan = config.lan
        command.lanIpv6 = config.lanIpv6
        if starting { command.ticket = config.ticket }
        return command
    }

    func reload(_ config: HP_LocalSettings) async throws {
        guard connected else { throw Validation.message("本机代理未连接。") }
        let next = Self.command(config, starting: false)
        guard next != appliedLayout else { return }
        // A timed-out command could still have been applied. Force any
        // subsequent rollback through to the provider in that case.
        appliedLayout = nil
        _ = try await exchange(next, timeout: .seconds(25))
        guard connected else { throw Validation.message("本机代理已断开。") }
        appliedLayout = next
    }

    private func exchange(_ command: HP_TunnelCommand, timeout: Duration) async throws -> HP_TunnelReply {
        guard connected, let session = manager?.connection as? NETunnelProviderSession else {
            throw Validation.message("本机代理未连接。")
        }
        let request = try command.serializedData()
        let pending = ProviderReply()
        let response: Data = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pending.wait(continuation, timeout: timeout)
                do {
                    try session.sendProviderMessage(request) { data in
                        Task { @MainActor in pending.receive(data) }
                    }
                } catch {
                    pending.receive(nil)
                }
            }
        } onCancel: {
            Task { @MainActor in pending.cancel() }
        }
        guard let reply = try? HP_TunnelReply(serializedBytes: response) else {
            throw Validation.message("无法读取本机代理的回复。")
        }
        guard reply.ok else {
            throw Validation.message(reply.error.isEmpty ? "本机代理操作失败。" : reply.error)
        }
        return reply
    }

    private func activate() async throws {
        if activated { return }
        if needsRestart { throw Validation.message("请重启 Mac 以启用新的网络扩展。") }
        if needsApproval { throw Validation.message(Self.approvalHint) }
        guard activation == nil else { throw Validation.message("网络扩展正在启用。") }
        let request = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: Self.identifier, queue: .main
        )
        request.delegate = self
        activation = request
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reply in
                activationReply = reply
                OSSystemExtensionManager.shared.submitRequest(request)
            }
        } onCancel: {
            // macOS owns an already submitted request. Stop waiting for it,
            // but keep listening for its eventual approval or rejection.
            Task { @MainActor [weak self] in
                guard let self, self.activation === request else { return }
                self.activationReply?.resume(throwing: CancellationError())
                self.activationReply = nil
            }
        }
    }
}

extension LocalTunnel: @preconcurrency OSSystemExtensionRequestDelegate {
    func request(
        _ request: OSSystemExtensionRequest,
        actionForReplacingExtension existing: OSSystemExtensionProperties,
        withExtension replacement: OSSystemExtensionProperties
    ) -> OSSystemExtensionRequest.ReplacementAction {
        guard request === activation, existing.bundleIdentifier == Self.identifier,
              replacement.bundleIdentifier == Self.identifier else { return .cancel }
        return .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        guard request === activation else { return }
        // The system keeps the request pending after this callback. Release
        // the UI, but keep listening for the eventual approval or rejection.
        needsApproval = true
        activationReply?.resume(throwing: Validation.message(Self.approvalHint))
        activationReply = nil
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        guard request === activation else { return }
        activation = nil
        needsApproval = false
        needsRestart = result == .willCompleteAfterReboot
        activated = result == .completed
        if activated {
            activationReply?.resume()
        } else {
            activationReply?.resume(throwing: Validation.message("请重启 Mac 以启用网络扩展。"))
        }
        activationReply = nil
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        guard request === activation else { return }
        activation = nil
        needsApproval = false
        let message: String
        switch (error as NSError).code {
        case OSSystemExtensionError.Code.unsupportedParentBundleLocation.rawValue:
            message = "请将 HomoProxy 移到“应用程序”文件夹后重试。"
        case OSSystemExtensionError.Code.authorizationRequired.rawValue:
            message = Self.approvalHint
        case OSSystemExtensionError.Code.requestCanceled.rawValue:
            message = "已取消网络扩展授权。"
        case OSSystemExtensionError.Code.forbiddenBySystemPolicy.rawValue:
            message = "系统管理策略不允许启用此网络扩展。"
        case OSSystemExtensionError.Code.extensionNotFound.rawValue:
            message = "找不到本机网络扩展，请检查应用是否完整。"
        case OSSystemExtensionError.Code.missingEntitlement.rawValue,
             OSSystemExtensionError.Code.codeSignatureInvalid.rawValue:
            message = "当前版本缺少有效的网络扩展签名。"
        default:
            message = "macOS 未能启用 HomoProxy 网络扩展。"
        }
        activationReply?.resume(throwing: Validation.message(message))
        activationReply = nil
    }
}

// NetworkExtension may call its reply handler after timeout or cancellation.
// All paths complete the suspended operation at most once on the main actor.
@MainActor private final class ProviderReply {
    private var continuation: CheckedContinuation<Data, Error>?
    private var timer: Task<Void, Never>?

    func wait(_ continuation: CheckedContinuation<Data, Error>, timeout: Duration) {
        self.continuation = continuation
        timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            finish(.failure(Validation.message("本机代理响应超时。")))
        }
    }

    func receive(_ data: Data?) {
        if let data { finish(.success(data)) }
        else { finish(.failure(Validation.message("本机代理没有响应。"))) }
    }

    func cancel() { finish(.failure(CancellationError())) }

    private func finish(_ result: Result<Data, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timer?.cancel()
        timer = nil
        continuation.resume(with: result)
    }
}
