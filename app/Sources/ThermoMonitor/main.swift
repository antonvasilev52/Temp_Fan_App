// ThermoMonitor entry point.
//
// AppKit shell, SwiftUI content (D2): the process is a plain AppKit
// application whose only window is the popover owned by the status item.
// LSUIElement in Info.plist makes the bundled app an accessory; the explicit
// activation policy keeps bare debug binaries behaviourally identical.
import AppKit

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
