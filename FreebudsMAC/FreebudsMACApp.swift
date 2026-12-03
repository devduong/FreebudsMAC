// FreebudsMAC/FreebudsMACApp.swift

import SwiftUI
import Combine
import OFBCore
import OFBPlatform
import OFBBluetooth
import UserNotifications

@main
struct FreebudsMACApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        // macOS Menu Bar Extra (tray icon)
        MenuBarExtra {
            MenuBarView(manager: appDelegate.manager, config: appDelegate.config)
        } label: {
            MenuBarLabelView(appDelegate: appDelegate)
        }
    }
}

struct MenuBarLabelView: View {
    @ObservedObject var appDelegate: AppDelegate
    @ObservedObject var config = AppConfig.shared

    var body: some View {
        if config.showBatteryInTray,
           appDelegate.manager.state == .connected,
           let text = appDelegate.batteryText,
           !text.isEmpty {
            (Text(Image(systemName: "headphones")) + Text("  \(text)"))
        } else {
            Image(systemName: "headphones")
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate, ObservableObject {
    let manager = DeviceManager()
    let config = AppConfig.shared
    private let rpcServer = RPCServer()

    @Published var batteryPercentage: Int? = nil
    @Published var batteryText: String? = nil
    private var doubleClickMonitor: Any?
    private var cancellables = Set<AnyCancellable>()
    private var workspaceObservers: [NSObjectProtocol] = []
    private var btAutoDiscoverTask: Task<Void, Never>?
    private var xpcRecoveryTask: Task<Void, Never>?
    private let xpcRecoveryGuard = XPCRecoveryGuard()
    private var didNotify20: Bool = false
    private var didNotify10: Bool = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        SettingsWindowManager.shared.applyTheme(config.appTheme)
        if isAutostart {
            NSApplication.shared.setActivationPolicy(.accessory)
        } else {
            NSApplication.shared.setActivationPolicy(.regular)
        }
        UNUserNotificationCenter.current().delegate = self

        manager.onRequireXPCRecovery = { [weak self] reason in
            self?.scheduleSilentXPCRecovery(reason: reason)
        }

        setupDoubleClickHandler()
        setupConfigObservers()
        setupSleepWakeAndActivationObservers()
        setupBluetoothAutoDiscovery()

        Task { @MainActor in
            setupBatteryMonitoring()
            await autoStartDevice()
            scheduleBootAutoStartRetries()
            try? await rpcServer.start(manager: manager)
            GlobalHotkeyManager.shared.setup(manager: manager)
            requestNotificationPermission()

            // Open Main Window (with Dock icon) on manual launch; keep silent in Menu Bar on autostart
            if !isAutostart {
                SettingsWindowManager.shared.showWindow(manager: manager, config: config)
            }

            // Skip redundant update check on silent XPC recovery relaunches
            if !isXPCRecoveryLaunch {
                await UpdateChecker.shared.checkForUpdates(isManual: false)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        SettingsWindowManager.shared.showWindow(manager: manager, config: config)
        Task { @MainActor in
            await manager.nudgeReconnectIfNeeded()
        }
        return true
    }

    private var isAutostart: Bool {
        let args = ProcessInfo.processInfo.arguments
        return args.contains("--autostart") || args.contains("--onlogin") || args.contains("-autostart") || args.contains("-onlogin") || args.contains("autostart") || args.contains("onlogin")
    }

    private var isXPCRecoveryLaunch: Bool {
        ProcessInfo.processInfo.arguments.contains("--xpc-recovery")
    }

    private func setupConfigObservers() {
        config.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor in
                    await self?.updateBatteryInfo()
                }
            }
            .store(in: &cancellables)
    }

    private func setupSleepWakeAndActivationObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        let sleepObs = wsCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.manager.handleSystemWillSleep()
            }
        }
        let wakeObs = wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.manager.handleSystemDidWake()
                await self?.autoStartDeviceIfNeeded()
            }
        }
        let activeObs = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.manager.nudgeReconnectIfNeeded()
            }
        }
        workspaceObservers.append(contentsOf: [sleepObs, wakeObs, activeObs])
    }

    private func setupBluetoothAutoDiscovery() {
        let (_, stream) = BluetoothEventMonitor.shared.events()
        btAutoDiscoverTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self = self, !Task.isCancelled else { break }
                switch event {
                case .deviceConnected(let addr, let name):
                    guard self.config.autoSetup, self.manager.deviceAddress.isEmpty else { continue }
                    if !name.isEmpty && DeviceRegistry.isSupported(name) {
                        self.config.setDeviceData(name: name, address: addr)
                        try? await self.manager.start(deviceName: name, deviceAddress: addr)
                    } else {
                        await self.autoStartDeviceIfNeeded()
                    }
                case .bluetoothDaemonReset:
                    if self.manager.deviceAddress.isEmpty {
                        self.scheduleSilentXPCRecovery(reason: "bluetoothd_xpc_reset")
                    }
                default:
                    break
                }
            }
        }
    }

    /// Silently relaunches the `.app` bundle after a `bluetoothd` XPC reset or poisoned `IOBluetooth` shim
    /// so macOS allocates a fresh `IOBluetoothCoreBluetoothCoordinator` / `CBClassicPeer` session.
    private func scheduleSilentXPCRecovery(reason: String) {
        let bundlePath = Bundle.main.bundlePath
        guard bundlePath.hasSuffix(".app"),
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            NSLog("[OFB-App] Skipping XPC recovery relaunch (not running from .app bundle or inside tests)")
            manager.clearXPCRecoveryHold()
            return
        }

        xpcRecoveryTask?.cancel()
        xpcRecoveryTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            let settleSeconds: UInt64 = (reason == "bluetoothd_xpc_reset") ? 2_500_000_000 : 300_000_000
            try? await Task.sleep(nanoseconds: settleSeconds)
            guard !Task.isCancelled else { return }

            if self.manager.state == .connected {
                self.manager.clearXPCRecoveryHold()
                return
            }

            guard self.xpcRecoveryGuard.canRelaunch() else {
                NSLog("[OFB-App] ⚠️ XPC recovery rate limit reached — falling back to normal retry loop")
                self.manager.clearXPCRecoveryHold()
                return
            }

            self.xpcRecoveryGuard.recordRelaunch()
            let keepWindowVisible = SettingsWindowManager.shared.isWindowVisible
            NSLog("[OFB-App] 🔄 Performing silent XPC recovery relaunch (reason=%@, keepWindowVisible=%d)", reason, keepWindowVisible ? 1 : 0)

            await self.manager.stop()
            await self.rpcServer.stop()

            let pid = ProcessInfo.processInfo.processIdentifier
            let escapedBundlePath = bundlePath.replacingOccurrences(of: "'", with: "'\\''")
            let argsList = keepWindowVisible ? "--xpc-recovery" : "--autostart --xpc-recovery"

            let script = """
            (
                for i in $(seq 1 25); do
                    if ! kill -0 \(pid) 2>/dev/null; then
                        break
                    fi
                    sleep 0.2
                done
                /usr/bin/open -n -a '\(escapedBundlePath)' --args \(argsList)
            ) >/dev/null 2>&1 &
            """

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = ["-c", script]
            do {
                try proc.run()
                try? await Task.sleep(nanoseconds: 250_000_000)
                NSApplication.shared.terminate(nil)
                exit(0)
            } catch {
                NSLog("[OFB-App] ❌ Failed to spawn XPC recovery relaunch: %@", error.localizedDescription)
                self.manager.clearXPCRecoveryHold()
            }
        }
    }

    private func scheduleBootAutoStartRetries() {
        Task { @MainActor [weak self] in
            for delaySeconds in [3, 10] {
                try? await Task.sleep(nanoseconds: UInt64(delaySeconds) * 1_000_000_000)
                guard let self = self, !Task.isCancelled else { return }
                await self.autoStartDeviceIfNeeded()
            }
        }
    }

    private func autoStartDeviceIfNeeded() async {
        guard manager.deviceAddress.isEmpty else { return }
        await autoStartDevice()
    }

    private func setupDoubleClickHandler() {
        doubleClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
            guard let self = self else { return event }
            let winClass = event.window?.className ?? ""
            if winClass.contains("StatusBar") || winClass.contains("StatusItem") {
                if event.clickCount == 2 {
                    Task { @MainActor in
                        try? await self.manager.shortcuts.execute(.nextMode)
                    }
                }
            }
            return event
        }
    }

    // MARK: - Battery Monitoring & Low Battery Notification

    private func setupBatteryMonitoring() {
        Task { @MainActor in
            let (id, stream) = await manager.eventBus.subscribe()
            await updateBatteryInfo()
            for await event in stream {
                if event.kind == OfbEventKind.stateChanged || event.kind == OfbEventKind.deviceChanged ||
                   (event.kind == OfbEventKind.propertyChanged && (event.group == "battery" || event.group == nil)) {
                    await updateBatteryInfo()
                    if event.kind == OfbEventKind.stateChanged && manager.state == .connected && self.batteryPercentage == nil {
                        await manager.requestBatteryUpdate()
                    }
                }
            }
            await manager.eventBus.unsubscribe(id: id)
        }

        Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                if manager.state == .connected {
                    await manager.requestBatteryUpdate()
                    await updateBatteryInfo()
                }
            }
        }
    }

    public func updateBatteryInfo() async {
        guard manager.state == .connected else {
            self.batteryPercentage = nil
            self.batteryText = nil
            self.didNotify20 = false
            self.didNotify10 = false
            return
        }

        if let battery = await manager.getProperty(group: "battery", prop: nil, fallback: nil) as? [String: Any] {
            let global = battery["global"] as? Int
            let left = battery["left"] as? Int
            let right = battery["right"] as? Int
            let caseBat = battery["case"] as? Int

            var parts: [String] = []
            if config.showLeftBatteryInTray, let l = left {
                parts.append("L:\(l)%")
            }
            if config.showRightBatteryInTray, let r = right {
                parts.append("R:\(r)%")
            }
            if config.showCaseBatteryInTray, let c = caseBat {
                parts.append("C:\(c)%")
            }

            if !parts.isEmpty {
                self.batteryText = parts.joined(separator: " ")
            } else if let g = global, g > 0 {
                self.batteryText = "\(g)%"
            } else if let l = left {
                self.batteryText = "L:\(l)%"
            } else if let r = right {
                self.batteryText = "R:\(r)%"
            } else {
                self.batteryText = nil
            }

            let validPcts = [left, right, global].compactMap { $0 }
            self.batteryPercentage = validPcts.isEmpty ? nil : validPcts.min()

            if let pct = self.batteryPercentage {
                checkLowBattery(pct)
            }
        } else {
            self.batteryText = nil
            self.batteryPercentage = nil
        }
    }

    private func checkLowBattery(_ percentage: Int) {
        guard config.notifyLowBattery else { return }
        if percentage <= 0 {
            return
        }
        let devName = manager.deviceName.isEmpty ? AppVersion.appName : manager.deviceName
        if percentage <= 10 && !didNotify10 {
            didNotify10 = true
            sendLowBatteryNotification(
                title: "\(L10n.tr("low_battery_critical_title")) (\(devName))",
                body: L10n.tr("low_battery_critical_body", percentage)
            )
        } else if percentage <= 20 && !didNotify20 {
            didNotify20 = true
            sendLowBatteryNotification(
                title: "\(L10n.tr("low_battery_title")) (\(devName))",
                body: L10n.tr("low_battery_body", percentage)
            )
        } else if percentage > 20 {
            didNotify20 = false
            didNotify10 = false
        }
    }

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Show banner + list + sound even when app is active (critical for menu bar apps)
        if #available(macOS 11.0, *) {
            completionHandler([.banner, .list, .sound, .badge])
        } else {
            completionHandler([.alert, .sound, .badge])
        }
    }

    private func sendLowBatteryNotification(title: String, body: String) {
        guard config.notifyLowBattery else { return }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if #available(macOS 12.0, *) {
            content.interruptionLevel = .timeSensitive
        }

        let notifId = "low_battery_\(UUID().uuidString)"
        let request = UNNotificationRequest(
            identifier: notifId,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)

        // Auto hide notification after 5 seconds
        Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [notifId])
        }
    }

    // MARK: - Auto Start

    private func autoStartDevice() async {
        if !config.deviceName.isEmpty && !config.deviceAddress.isEmpty {
            do {
                try await manager.start(deviceName: config.deviceName, deviceAddress: config.deviceAddress)
            } catch {}
            return
        }

        if config.autoSetup {
            let paired = await BluetoothManager.shared.listPairedDevices()
            // Prefer connected supported device first, then any supported paired device
            if let target = paired.first(where: { DeviceRegistry.isSupported($0.name) && $0.isConnected }) ?? paired.first(where: { DeviceRegistry.isSupported($0.name) }) {
                config.setDeviceData(name: target.name, address: target.address)
                try? await manager.start(deviceName: target.name, deviceAddress: target.address)
            }
        }
    }
}
