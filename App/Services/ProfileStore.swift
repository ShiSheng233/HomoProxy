import Foundation

struct Workspace: Codable, Equatable {
    /// An offline edit is a draft until the service accepts it. Keep one
    /// non-recursive baseline for rollback, even across application restarts.
    struct Applied: Codable, Equatable {
        let settings: GatewaySettings
        let profile: String
        var fileRouting: Bool?
        var allowEndpointAccess: Bool?
    }
    var settings = GatewaySettings()
    var profile = ProxyProfile.direct
    var subscription = ""
    var autoUpdate = false
    var updated: Date?
    var previousProfile: String?
    // Local approvals belong to this exact document, never to a remote URL.
    var fileRouting: Bool?
    var allowEndpointAccess: Bool?
    var pendingBaseline: Applied?
}

protocol WorkspaceStore {
    func load() throws -> Workspace
    func save(_ workspace: Workspace) throws
}

struct ProfileStore: WorkspaceStore {
    let directory: URL
    init(directory: URL? = nil) {
        self.directory = directory ?? URL.applicationSupportDirectory.appending(path: "dev.shisheng.homoproxy", directoryHint: .isDirectory)
    }
    var file: URL { directory.appending(path: "settings.json") }
    func load() throws -> Workspace {
        guard FileManager.default.fileExists(atPath: file.path) else { return Workspace() }
        return try JSONDecoder().decode(Workspace.self, from: Data(contentsOf: file))
    }
    func save(_ workspace: Workspace) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let data = try JSONEncoder().encode(workspace)
        try data.write(to: file, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

enum Subscription {
    static func address(_ text: String) throws -> URL {
        guard let url = URL(string: text), url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil else {
            throw Validation.message("订阅应使用 HTTPS 地址，不能包含明文用户名与密码。")
        }
        return url
    }
    static func allowsRedirect(from: URL, to: URL) -> Bool {
        guard let origin = from.host?.lowercased(), !origin.isEmpty,
              to.host?.lowercased() == origin,
              (from.port ?? 443) == (to.port ?? 443) else { return false }
        return [from, to].allSatisfy { $0.scheme?.lowercased() == "https" && $0.user == nil && $0.password == nil }
    }
    static func fetch(_ source: String) async throws -> String {
        let url = try address(source)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 40
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: SecureRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("sing-box/1.14.10 HomoProxy", forHTTPHeaderField: "User-Agent")
        do {
            let (stream, response) = try await session.bytes(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Validation.message("订阅服务器未返回有效配置。") }
            var data = Data()
            for try await byte in stream {
                guard data.count < 2_097_152 else { throw Validation.message("订阅超过 2 MB。") }
                data.append(byte)
            }
            guard let text = String(data: data, encoding: .utf8) else { throw Validation.message("订阅内容需要使用 UTF-8 编码。") }
            return text
        } catch let e as Validation { throw e }
        catch { throw Validation.message("无法更新订阅，请检查网络或订阅有效期。") }
    }
    final class SecureRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            guard let from = task.originalRequest?.url, let to = request.url else { completionHandler(nil); return }
            completionHandler(Subscription.allowsRedirect(from: from, to: to) ? request : nil)
        }
    }
}
