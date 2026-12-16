import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let runtime = CoreRuntime()
    private var statusController: StatusItemController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        runtime.start()
        statusController = StatusItemController(runtime: runtime)
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Flush + event 4 (app quit) + close; fast and synchronous (spec 7).
        runtime.shutdown()
    }
}
