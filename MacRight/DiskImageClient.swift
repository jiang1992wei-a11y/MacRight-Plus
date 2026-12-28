import Foundation

// 每个操作使用唯一的应用内 XPC 连接。只在后台队列等待回复，取消走独立消息。
final class DiskImageClient: @unchecked Sendable {
    private let lock = NSLock()
    private var active: NSXPCConnection?
    private var cancelled = false

    func cancel() {
        let connection = lock.withLock { cancelled = true; return active }
        (connection?.remoteObjectProxyWithErrorHandler { _ in } as? ImageOperations)?.cancel()
    }

    func contains(_ image: URL, mount: URL) throws -> Bool {
        let known = try run(ImageRequest(action: .mounted)).mounts
        let path = image.resolvingSymlinksInPath().standardizedFileURL.path
        return known.contains { file, volumes in
            file.standardizedFileURL.path == path &&
                volumes.contains { $0.standardizedFileURL.path == mount.standardizedFileURL.path }
        }
    }

    func run(_ request: ImageRequest) throws -> ImageResponse {
        let connection = NSXPCConnection(serviceName: ImageRequest.service)
        connection.remoteObjectInterface = NSXPCInterface(with: ImageOperations.self)
        connection.resume()
        defer {
            lock.withLock { active = nil }
            connection.invalidate()
        }
        try lock.withLock {
            if cancelled { throw ArchiveFailure.cancelled }
            active = connection
        }
        let data = try PropertyListEncoder().encode(request)
        var response: Data?
        var serviceError: Error?
        let proxy = connection.synchronousRemoteObjectProxyWithErrorHandler { serviceError = $0 } as? ImageOperations
        proxy?.perform(data) { response = $0 }
        guard let response, !response.isEmpty else {
            throw ArchiveFailure.message("磁盘映像服务无法响应，请重新打开 MacRight+。\n" + (serviceError?.localizedDescription ?? ""))
        }
        let result = try PropertyListDecoder().decode(ImageResponse.self, from: response)
        if result.cancelled { throw ArchiveFailure.cancelled }
        if result.needsPassword { throw ArchiveFailure.password }
        if let reason = result.error { throw ArchiveFailure.message(reason) }
        return result
    }
}
