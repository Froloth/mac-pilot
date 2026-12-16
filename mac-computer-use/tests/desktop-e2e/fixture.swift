import AppKit

@main final class DesktopFixture: NSObject, NSApplicationDelegate {
    private let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MAC_CU_DESKTOP_CHECK"]!)
    private let search = NSTextField(string: "initial")
    private let result = NSTextField(labelWithString: "Ready")
    private let relabel = NSButton(title: "Target A", target: nil, action: nil)
    private var window: NSWindow!
    private var count = 0

    static func main() {
        admitNativeSelfcheck()
        let app = NSApplication.shared
        let delegate = DesktopFixture()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        window = NSWindow(contentRect: NSRect(x: 120, y: 180, width: 380, height: 244),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Desktop AX fixture"
        let submit = NSButton(title: "Submit", target: self, action: #selector(submitValue))
        let controls: [(NSControl, String)] = [
            (search, "search-field"), (submit, "submit-button"), (relabel, "relabel-button"),
            (NSSecureTextField(), "secure-field"), (result, "result-label")
        ]
        for (index, entry) in controls.enumerated() {
            let (control, identifier) = entry
            control.setAccessibilityIdentifier(identifier)
            control.frame = NSRect(x: 20, y: 194 - 44 * index, width: 340, height: 30)
            window.contentView?.addSubview(control)
        }
        window.initialFirstResponder = search
        window.orderBack(nil)
        window.makeFirstResponder(search)
        try! String(getpid()).write(to: directory.appendingPathComponent("ready"), atomically: true, encoding: .utf8)
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            if self.relabel.title == "Target A", FileManager.default.fileExists(atPath: self.directory.appendingPathComponent("relabel").path) {
                self.relabel.title = "Target B"
            }
            if FileManager.default.fileExists(atPath: self.directory.appendingPathComponent("done").path) { NSApp.terminate(nil) }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // Catch even transient activation followed by act restoring the previous app.
        FileManager.default.createFile(atPath: directory.appendingPathComponent("activated").path, contents: nil)
    }

    @objc private func submitValue() {
        count += 1
        result.stringValue = "Submitted: \(search.stringValue) (#\(count))"
    }
}
