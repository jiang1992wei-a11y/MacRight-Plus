import Foundation
import AppKit

final class CmuxLauncher {

    static let bundleIdentifier = "com.cmuxterm.app"

    static var isInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) != nil
    }

    static func open(at directory: URL) {
        TerminalLauncher.open(at: directory, bundleID: bundleIdentifier, name: "cmux")
    }
}
