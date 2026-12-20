import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import ServiceManagement

protocol GatewayTransport: Sendable {
    func status() async throws -> HP_Status
    func watch(_ receive: @Sendable @escaping (HP_Status) async -> Void) async throws
    func apply(_ value: HP_Change) async throws -> HP_Status
    func action(_ value: HP_Action) async throws -> HP_Status
    func testLatency(_ request: HP_LatencyRequest) async throws -> HP_LatencyReply
    func local() async throws -> HP_LocalSettings
}

struct ServiceClient: GatewayTransport {
    static let label = "dev.shisheng.homoproxy.gateway"
    static var service: SMAppService { SMAppService.daemon(plistName: "\(label).plist") }
    // Only root may create a listener here. The daemon checks each peer's code signature.
    private let path = "/var/run/dev.shisheng.homoproxy.gateway.sock"
    typealias Client = HP_Gateway.Client<HTTP2ClientTransport.Posix>

    private func call<T: Sendable>(_ body: @escaping @Sendable (Client) async throws -> T) async throws -> T {
        do {
            return try await withGRPCClient(transport: .http2NIOPosix(
                target: .unixDomainSocket(path: path), transportSecurity: .plaintext
            )) { client in
                try await body(Client(wrapping: client))
            }
        } catch let error as RPCError {
            switch error.code {
            case .invalidArgument, .failedPrecondition, .aborted: throw Validation.message(error.message)
            case .permissionDenied, .unauthenticated: throw Validation.message("家庭服务未授权此应用。")
            case .deadlineExceeded: throw Validation.message("家庭服务响应超时。")
            default: throw Validation.message("无法连接家庭服务。")
            }
        }
    }

    private static func options(_ seconds: Int? = 30) -> CallOptions {
        var opts = CallOptions.defaults
        opts.timeout = seconds.map { .seconds($0) }
        opts.maxRequestMessageBytes = 4 << 20
        opts.maxResponseMessageBytes = 12 << 20
        opts.waitForReady = false
        return opts
    }
    func status() async throws -> HP_Status {
        try await call { try await $0.inspect(HP_Empty(), options: Self.options(4)) }
    }
    func watch(_ receive: @Sendable @escaping (HP_Status) async -> Void) async throws {
        try await call { client in
            try await client.watch(HP_Empty(), options: Self.options(nil)) { response in
                for try await status in response.messages { await receive(status) }
            }
        }
    }
    func apply(_ value: HP_Change) async throws -> HP_Status {
        try await call { try await $0.apply(value, options: Self.options()) }
    }
    func action(_ value: HP_Action) async throws -> HP_Status {
        try await call { try await $0.setState(value, options: Self.options()) }
    }
    func testLatency(_ request: HP_LatencyRequest) async throws -> HP_LatencyReply {
        // Each wave of eight nodes has its own timeout. A batch may outlast an Apply.
        try await call { try await $0.testLatency(request, options: Self.options(nil)) }
    }
    func local() async throws -> HP_LocalSettings {
        try await call { try await $0.localProfile(HP_Empty(), options: Self.options()) }
    }
}

extension GatewaySettings {
    var wire: HP_Settings {
        var v = HP_Settings()
        v.port = port; v.host = host; v.prefix = Int32(clamping: prefix)
        v.router = router; v.vm = vm; v.dns = dns; v.first = first; v.last = last
        v.leaseHours = Int32(clamping: leaseHours); v.excluded = excluded; v.ipv6 = ipv6
        v.devices = devices.mapValues { item in
            HP_Policy.with {
                $0.alias = item.alias; $0.icon = item.icon; $0.fixed = item.fixed
                $0.managed = item.managed; $0.outbound = item.outbound
            }
        }
        v.rules = rules.map { item in
            HP_Rule.with { $0.mac = item.mac; $0.kind = item.kind; $0.value = item.value; $0.outbound = item.outbound }
        }
        v.selections = selections
        return v
    }
}
