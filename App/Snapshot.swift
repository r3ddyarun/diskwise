import AppKit

/// Debug aid for screenshots without Screen Recording permission:
/// `--args -scanPath ~/code -snapshotPath /tmp/shot.png` writes the window to a PNG once the scan finishes.
enum Snapshot {
    static var path: String? { UserDefaults.standard.string(forKey: "snapshotPath") }

    @MainActor static func capture(to path: String) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }),
              let frameView = window.contentView?.superview else { return }
        let bounds = frameView.bounds
        guard let rep = frameView.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        frameView.cacheDisplay(in: bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
