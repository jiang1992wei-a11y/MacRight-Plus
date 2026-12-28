import Foundation
import Darwin

// 应用专属、按需启动的用户进程。只允许同一应用包内的 MacRight 进程连接。
@main
final class ImageService: NSObject, NSXPCListenerDelegate {
    static func main() {
        let service = ImageService()
        let listener = NSXPCListener.service()
        listener.delegate = service
        withExtendedLifetime(service) { listener.resume() }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard connection.effectiveUserIdentifier == geteuid(), app.pathExtension == "app",
              proc_pidpath(connection.processIdentifier, &path, UInt32(path.count)) > 0,
              URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath().path ==
                app.appendingPathComponent("Contents/MacOS/MacRight").resolvingSymlinksInPath().path else { return false }
        let handler = Handler()
        connection.exportedInterface = NSXPCInterface(with: ImageOperations.self)
        connection.exportedObject = handler
        connection.invalidationHandler = { [weak handler] in handler?.cancel() }
        connection.resume()
        return true
    }
}

private final class Handler: NSObject, ImageOperations, @unchecked Sendable {
    private let engine = DiskImageEngine()
    private let worker = DispatchQueue(label: "com.macright.disk.operation", qos: .userInitiated)
    private let invalid = ArchiveFailure.message("磁盘映像请求无效。")

    func cancel() { engine.cancel() }

    func perform(_ data: Data, reply: @escaping (Data) -> Void) {
        worker.async { [self] in
            let result: ImageResponse
            do {
                guard data.count <= 32768 else { throw invalid }
                result = try run(PropertyListDecoder().decode(ImageRequest.self, from: data))
            } catch ArchiveFailure.password { result = ImageResponse(needsPassword: true) }
            catch ArchiveFailure.cancelled { result = ImageResponse(cancelled: true) }
            catch { result = ImageResponse(error: error.localizedDescription) }
            reply((try? PropertyListEncoder().encode(result)) ?? Data())
        }
    }

    private func run(_ request: ImageRequest) throws -> ImageResponse {
        if request.action == .mounted { return ImageResponse(mounts: try engine.mounted()) }
        guard let first = request.source, first.isFileURL, first.path.hasPrefix("/"),
              !first.path.contains("\0"), ["dmg","iso"].contains(first.pathExtension.lowercased()) else { throw invalid }
        if let pass = request.password {
            guard !pass.isEmpty, pass.utf8.count <= 1024, pass.rangeOfCharacter(from: .controlCharacters) == nil else { throw invalid }
        }
        switch request.action {
        case .mount: return ImageResponse(urls: try engine.mount(first, password: request.password))
        case .eject: try engine.eject(first)
        case .expandNewImage:
            // 只为本应用尚未发布的临时读写映像预留固定空间。
            let folder = first.deletingLastPathComponent().lastPathComponent
            let prefix = ".MacRight-Image-"
            guard first.lastPathComponent == "image.dmg", folder.hasPrefix(prefix),
                  UUID(uuidString: String(folder.dropFirst(prefix.count))) != nil else { throw invalid }
            try engine.expandReadWrite(first, password: request.password)
        default: throw invalid
        }
        return ImageResponse()
    }
}
