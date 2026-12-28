import Foundation

enum ArchiveFormat: String, CaseIterable {
    case zip = "ZIP", seven = "7Z", tar = "TAR", gzip = "TAR.GZ", bzip2 = "TAR.BZ2", xz = "TAR.XZ"

    var suffix: String { rawValue.lowercased() }
    var supportsEncryption: Bool { self == .zip || self == .seven }
}

enum ArchiveLevel: Int, CaseIterable {
    case store = 0, fast = 1, normal = 5, maximum = 9

    var label: String {
        switch self {
        case .store: return "仅存储"
        case .fast: return "快速"
        case .normal: return "标准"
        case .maximum: return "极限"
        }
    }
}

struct ArchiveJob {
    let inputs: [URL]
    let destination: URL
    let format: ArchiveFormat
    let level: ArchiveLevel
    let name: String
    var password: String?
    let hideNames: Bool
    let extracting: Bool
    let here: Bool
    var splitMB: Int? = nil
    var smart = false
    var clean = false
    var selectedPaths: [String]? = nil
    var converting = false
    var sourcePassword: String? = nil
    var testing = false
    var image: ImageCreation? = nil
    var mountedRoot: URL? = nil
}

struct ArchiveMember: Identifiable, Hashable, Sendable {
    let path: String
    let isDirectory: Bool
    let size: Int64
    var encrypted = false
    var id: String { path }
}

struct ImageCreation: Sendable {
    let format: String
    let mode: String
}

enum ArchiveFailure: LocalizedError {
    case password
    case cancelled
    case message(String)

    var errorDescription: String? {
        switch self {
        case .password: return "此压缩包需要密码，或输入的密码不正确。"
        case .cancelled: return "任务已取消，原文件已保留。"
        case .message(let text): return text
        }
    }
}
