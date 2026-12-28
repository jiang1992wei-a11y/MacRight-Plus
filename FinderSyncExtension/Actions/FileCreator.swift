import Foundation

enum FileType: String, CaseIterable {
    case txt
    case docx
    case xlsx
    case pptx
    case md, sh, sql, json, yaml

    var templateName: String { "blank" }
    var fileExtension: String { rawValue }
    var needsTemplate: Bool { [.docx, .xlsx, .pptx].contains(self) }

    var initialData: Data {
        switch self {
        case .sh: return Data("#!/bin/bash\n\n".utf8)
        case .json: return Data("{}\n".utf8)
        default: return Data()
        }
    }

    var defaultFileName: String {
        switch self {
        case .txt:  return "未命名文本.txt"
        case .docx: return "未命名文档.docx"
        case .xlsx: return "未命名表格.xlsx"
        case .pptx: return "未命名演示.pptx"
        case .md:   return "未命名文档.md"
        case .sh:   return "未命名脚本.sh"
        case .sql:  return "未命名查询.sql"
        case .json: return "未命名数据.json"
        case .yaml: return "未命名配置.yaml"
        }
    }
}

enum FileCreator {
    enum CreationError: LocalizedError {
        case invalidName
        case missingTemplate(FileType)

        var errorDescription: String? {
            switch self {
            case .invalidName:
                return "请输入单个文件名，不能使用 .、..、斜杠、冒号或控制字符。"
            case .missingTemplate(let type):
                return "找不到 \(type.fileExtension) 模板，请重新安装 MacRight+。"
            }
        }
    }

    @discardableResult
    static func createFile(type: FileType, in directory: URL) throws -> URL {
        let data: Data
        if type.needsTemplate {
            guard let template = Bundle.main.url(forResource: type.templateName,
                                                 withExtension: type.fileExtension,
                                                 subdirectory: "Templates") else {
                throw CreationError.missingTemplate(type)
            }
            do {
                data = try Data(contentsOf: template)
            } catch CocoaError.fileReadNoSuchFile {
                throw CreationError.missingTemplate(type)
            }
        } else {
            data = type.initialData
        }
        return try write(data, named: type.defaultFileName, in: directory)
    }

    @discardableResult
    static func createFile(named name: String, data: Data = Data(), in directory: URL) throws -> URL {
        guard MenuEntry.validFilename(name) else {
            throw CreationError.invalidName
        }
        return try write(data, named: name, in: directory)
    }

    static func createFolder(in directory: URL) throws -> URL {
        try createUnique(named: "未命名文件夹", in: directory, isDirectory: true) { url in
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        }
    }

    static func copyTemplate(_ entry: MenuEntry, source: URL, in directory: URL) throws -> URL {
        guard MenuEntry.validFilename(entry.filename) else { throw CreationError.invalidName }
        let size = try Transfer.regularSize(source)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        return try createUnique(named: entry.filename, in: directory) { url in
            try Transfer.write(url) { output in
                let result = try Transfer.stream(input, size: size, into: output)
                guard entry.checksum == nil || result == entry.checksum else {
                    throw SettingsError("模板校验失败，请在配置管理中检查并修复。")
                }
            }
        }
    }

    private static func write(_ data: Data, named name: String, in directory: URL) throws -> URL {
        try createUnique(named: name, in: directory) { url in
            try data.write(to: url, options: .withoutOverwriting)
        }
    }

    private static func createUnique(named name: String, in directory: URL, isDirectory: Bool = false,
                                     write: (URL) throws -> Void) throws -> URL {
        let accessing = directory.startAccessingSecurityScopedResource()
        defer {
            if accessing { directory.stopAccessingSecurityScopedResource() }
        }

        // 检查和创建必须是同一次排他操作，多个 Finder 实例才能安全地共用目录。
        let stem = (name as NSString).deletingPathExtension
        let ending = name.dropFirst(stem.count)
        var number = 1
        while true {
            let suffix = number == 1 ? "" : " \(number)"
            let candidate = number == 1 ? name : "\(stem)\(suffix)\(ending)"
            let url = directory.appendingPathComponent(candidate, isDirectory: isDirectory)
            do {
                try write(url)
                return url
            } catch CocoaError.fileWriteFileExists {
                number += 1
            }
        }
    }
}
