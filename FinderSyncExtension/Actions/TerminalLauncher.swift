import AppKit

enum TerminalLauncher {
    static func open(at directory: URL, using app: TerminalApp) {
        open(at: directory, bundleID: app.bundleIdentifier, name: app.displayName)
    }

    static func open(at directory: URL, bundleID: String, name: String) {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            FinderSync.reportFailure("无法打开 \(name)", message: "未找到应用，请检查安装情况。")
            return
        }
        open([directory], with: appURL, name: name)
    }

    static func open(_ urls: [URL], with appURL: URL, name: String) {
        NSWorkspace.shared.open(urls, withApplicationAt: appURL,
                                configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error {
                FinderSync.reportFailure("无法打开 \(name)", message: error.localizedDescription)
            }
        }
    }
}
