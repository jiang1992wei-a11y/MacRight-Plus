import Foundation

// 只公开磁盘映像操作；不传命令行、设备号或任意卸载路径。
@objc(MRImageOperations)
protocol ImageOperations {
    func perform(_ data: Data, reply: @escaping (Data) -> Void)
    func cancel()
}

struct ImageRequest: Codable, Sendable {
    enum Action: String, Codable { case mount, eject, mounted, expandNewImage }
    static let service = "com.macright.app.DiskImages"
    let action: Action
    var source: URL?
    var password: String?
}

struct ImageResponse: Codable {
    var urls: [URL] = []
    var mounts: [URL: [URL]] = [:]
    var error: String?
    var needsPassword = false
    var cancelled = false
}
