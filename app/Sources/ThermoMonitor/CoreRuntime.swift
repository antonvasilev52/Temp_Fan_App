import AppKit
import Foundation

/// Owns the core's lifetime, the single sampling timer (D3) and the
/// sleep/wake observers. The core itself owns no threads and no timers;
/// every schedule lives here, in one place (spec sections 3 and 7).
final class CoreRuntime {

    private static let sampleInterval: TimeInterval = 10        // SAMPLE_INTERVAL_S
    private static let lowPowerInterval: TimeInterval = 30      // Low Power Mode
    private static let flushInterval: TimeInterval = 60         // FLUSH_INTERVAL_S

    /// Called on the main queue after every tick. Set only while the popover
    /// is open, so a closed popover means the UI does no work at all (spec 9).
    var onTick: (() -> Void)?

    private let queue = DispatchQueue(label: "com.tempfan.thermomonitor.sampler", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var lastFlush = Date.distantPast
    private var observers: [NSObjectProtocol] = []

    // MARK: - Lifecycle

    func start() {
        Core.initDB(path: Self.databasePath())  // core writes event 3 (app start)
        observePowerState()
        observeSleepWake()
        startTimer()
    }

    func shutdown() {
        stopTimer()
        for observer in observers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        Core.shutdown()  // flush + event 4 (quit) + close
    }

    // MARK: - Sampling timer

    private func startTimer() {
        stopTimer()
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let interval = lowPower ? Self.lowPowerInterval : Self.sampleInterval
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + interval, repeating: interval, leeway: .seconds(1))
        source.setEventHandler { [weak self] in self?.tick() }
        source.resume()
        timer = source
    }

    private func stopTimer() {
        timer?.setEventHandler {}
        timer?.cancel()
        timer = nil
    }

    private func tick() {
        let now = Date()
        Core.tick(now)
        if now.timeIntervalSince(lastFlush) >= Self.flushInterval {
            Core.flush(now)
            lastFlush = now
        }
        DispatchQueue.main.async { [weak self] in self?.onTick?() }
    }

    /// Spec section 3: an extra immediate tick when the popover opens (and
    /// after wake, which is handled by `core_on_did_wake` itself).
    func tickNow() {
        queue.async { [weak self] in self?.tick() }
    }

    // MARK: - Observers

    private func observeSleepWake() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter

        // Will sleep: stop the timer, flush + event 1. Synchronous, ms (spec 7).
        observers.append(workspaceCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.stopTimer()
            Core.willSleep(Date())
        })

        // Did wake: event 2 + immediate tick, then restart the timer.
        observers.append(workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Core.didWake(Date())
            self?.lastFlush = Date()
            self?.startTimer()
            self?.onTick?()
        })

        // Power off: flush (the app is about to die).
        observers.append(workspaceCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main
        ) { _ in
            Core.flush(Date())
        })
    }

    private func observePowerState() {
        // Low Power Mode: resample every 30 s instead of 10 s (spec section 3).
        observers.append(NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            self?.startTimer()
        })
    }

    // MARK: - Database location

    /// `~/Library/Application Support/ThermoMonitor/history.sqlite` (spec 6).
    /// Mock mode (THERMO_MOCK=1) gets a sibling file so synthetic data can
    /// never mix into real history — the core writes to whatever path it is
    /// given, so the shell owns this decision.
    static func databasePath() -> String {
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support")
        let directory = base.appendingPathComponent("ThermoMonitor", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = ProcessInfo.processInfo.environment["THERMO_MOCK"] == "1"
            ? "history-mock.sqlite"
            : "history.sqlite"
        return directory.appendingPathComponent(name).path
    }
}
