import AppKit
import SwiftUI
import ServiceManagement

/// The menu bar status item, its menu and the popover (D2: `NSStatusItem` +
/// `NSPopover` .transient, content in an `NSHostingController` that is created
/// on open and released in `popoverDidClose`).
final class StatusItemController: NSObject, NSPopoverDelegate, NSMenuDelegate {

    private static let size = NSSize(width: 360, height: 440)

    private let runtime: CoreRuntime
    private let statusItem: NSStatusItem
    private let popover = NSPopover()
    private let menu = NSMenu()
    private var viewModel: MonitorViewModel?

    init(runtime: CoreRuntime) {
        self.runtime = runtime
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        let symbol = NSImage(systemSymbolName: "thermometer.medium", accessibilityDescription: "ThermoMonitor")
            ?? NSImage(systemSymbolName: "thermometer", accessibilityDescription: "ThermoMonitor")
        symbol?.isTemplate = true
        statusItem.button?.image = symbol
        statusItem.button?.toolTip = "ThermoMonitor"
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusButtonClicked(_:))

        popover.behavior = .transient
        popover.delegate = self
        popover.contentSize = Self.size

        menu.delegate = self
        buildMenu()
    }

    // MARK: - Menu (right-click: Quit and Launch at login, spec section 9)

    private func buildMenu() {
        let login = NSMenuItem(
            title: "Launch at Login",
            action: #selector(toggleLaunchAtLogin(_:)),
            keyEquivalent: ""
        )
        login.target = self
        menu.addItem(login)
        menu.addItem(.separator())

        let quit = NSMenuItem(
            title: "Quit ThermoMonitor",
            action: #selector(quit(_:)),
            keyEquivalent: "q"
        )
        quit.target = self
        menu.addItem(quit)
    }

    func menuWillOpen(_ menu: NSMenu) {
        menu.items.first?.state = launchAtLoginEnabled ? .on : .off
    }

    private var launchAtLoginEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    @objc private func toggleLaunchAtLogin(_ sender: Any?) {
        do {
            if launchAtLoginEnabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSSound.beep()
        }
    }

    @objc private func quit(_ sender: Any?) {
        NSApp.terminate(nil)
    }

    // MARK: - Status item click

    @objc private func statusButtonClicked(_ sender: Any?) {
        let event = NSApp.currentEvent
        let isSecondary = event?.type == .rightMouseUp
            || event?.modifierFlags.contains(.control) == true
        if isSecondary {
            // Swap in the menu for this click only, so a left click still
            // toggles the popover afterwards.
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            togglePopover()
        }
    }

    // MARK: - Popover

    private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        openPopover()
    }

    private func openPopover() {
        // Spec section 3: an extra immediate tick so the UI shows fresh values.
        runtime.tickNow()

        let model = MonitorViewModel()
        viewModel = model
        let hosting = NSHostingController(rootView: ContentView(viewModel: model))
        hosting.preferredContentSize = Self.size
        hosting.view.frame = NSRect(origin: .zero, size: Self.size)
        popover.contentViewController = hosting

        // While open: re-query on every tick (spec section 9).
        runtime.onTick = { [weak model] in model?.refresh() }
        model.refresh()

        if let button = statusItem.button {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    // Spec section 2 / D2: the hosting controller, view model and observers are
    // dropped when the popover closes - a closed popover does no work.
    func popoverDidClose(_ notification: Notification) {
        popover.contentViewController = nil
        runtime.onTick = nil
        viewModel = nil
    }
}
