// OFBCore/DeviceManager.swift

import Foundation
import Combine
import OFBBluetooth

@MainActor
public final class DeviceManager: ObservableObject {
    @Published public private(set) var state: DeviceState = .stopped
    @Published public private(set) var deviceName: String = ""
    @Published public private(set) var deviceAddress: String = ""

    public let eventBus = EventBus()
    public private(set) lazy var shortcuts = Shortcuts(manager: self)
    public var onRequireXPCRecovery: (@MainActor @Sendable (String) -> Void)?

    private var driver: OfbDriver?
    private var mainTask: Task<Void, Never>?
    private var btMonitorTask: Task<Void, Never>?
    private var btMonitorSubId: UUID?
    private var connectAttemptTask: Task<Void, Error>?
    private var sleepTask: Task<Void, Never>?

    private var isPaused: Bool = false
    private var consecutiveFailures: Int = 0
    private var consecutiveAllTimeoutSweeps: Int = 0
    private var bluetoothDaemonDidReset: Bool = false
    private var recentBluetoothConnectAt: Date?
    private var recentTransportDropAt: Date?
    private var recentPowerOnAt: Date?
    private var wakeupFlag: Bool = false
    private var watchedAddress: String = ""

    public init() {}

    deinit {
        mainTask?.cancel()
        btMonitorTask?.cancel()
        connectAttemptTask?.cancel()
        sleepTask?.cancel()
    }

    // MARK: - Lifecycle

    public func start(deviceName: String, deviceAddress: String) async throws {
        await stop()
        guard let newDriver = DeviceRegistry.createDriver(name: deviceName, address: deviceAddress) else {
            throw NSError(domain: "OFBCore", code: 404, userInfo: [NSLocalizedDescriptionKey: "Unknown device \(deviceName)"])
        }

        newDriver.attachEventBus(self.eventBus)
        newDriver.onTransportDisconnected = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.handleTransportDropped()
            }
        }

        self.driver = newDriver
        self.deviceName = deviceName
        self.deviceAddress = deviceAddress
        self.consecutiveFailures = 0
        self.consecutiveAllTimeoutSweeps = 0
        self.bluetoothDaemonDidReset = false
        self.isPaused = false
        self.recentBluetoothConnectAt = nil

        let canonicalAddr = PairedDevice.canonicalAddress(deviceAddress)
        self.watchedAddress = canonicalAddr
        BluetoothEventMonitor.shared.watchDevice(address: canonicalAddr)

        let (subId, stream) = BluetoothEventMonitor.shared.events()
        self.btMonitorSubId = subId
        self.btMonitorTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self = self, !Task.isCancelled else { break }
                switch event {
                case .deviceConnected(let addr, _):
                    if PairedDevice.canonicalAddress(addr) == canonicalAddr {
                        await self.handleBluetoothConnected()
                    }
                case .deviceDisconnected(let addr, _):
                    if PairedDevice.canonicalAddress(addr) == canonicalAddr {
                        await self.handleBluetoothDisconnected()
                    }
                case .bluetoothDaemonReset:
                    await self.handleBluetoothDaemonReset()
                case .bluetoothPoweredOff:
                    await self.handleBluetoothDisconnected()
                case .bluetoothPoweredOn:
                    await self.handleBluetoothPoweredOn()
                }
            }
        }

        mainTask = Task { @MainActor [weak self] in
            await self?.mainloop()
        }

        await eventBus.send(OfbEvent(kind: OfbEventKind.deviceChanged))
    }

    public func stop(newState: DeviceState = .stopped) async {
        await setState(newState)

        connectAttemptTask?.cancel()
        connectAttemptTask = nil

        sleepTask?.cancel()
        sleepTask = nil
        wakeupFlag = false

        btMonitorTask?.cancel()
        btMonitorTask = nil
        if let subId = btMonitorSubId {
            btMonitorSubId = nil
            BluetoothEventMonitor.shared.unsubscribe(id: subId)
        }
        if !watchedAddress.isEmpty {
            BluetoothEventMonitor.shared.unwatchDevice(address: watchedAddress)
            watchedAddress = ""
        }

        mainTask?.cancel()
        mainTask = nil

        if let d = driver {
            d.onTransportDisconnected = nil
            await d.stop()
            driver = nil
        }

        deviceName = ""
        deviceAddress = ""
        consecutiveFailures = 0
        consecutiveAllTimeoutSweeps = 0
        bluetoothDaemonDidReset = false
        recentBluetoothConnectAt = nil
        recentTransportDropAt = nil
        recentPowerOnAt = nil
    }

    public func destroy() async {
        await stop(newState: .destroyed)
    }

    // MARK: - Properties API

    public func getProperty(group: String? = nil, prop: String? = nil, fallback: Any? = nil) async -> Any? {
        guard let d = driver else { return fallback }
        return await d.getProperty(group: group, prop: prop, fallback: fallback)
    }

    public func setProperty(group: String, prop: String, value: String) async throws {
        guard let d = driver else {
            throw NSError(domain: "OFBCore", code: 400, userInfo: [NSLocalizedDescriptionKey: "Attempt to write prop without active device"])
        }
        try await d.setProperty(group: group, prop: prop, value: value)
    }

    public func requestBatteryUpdate() async {
        guard state == .connected else { return }
        if let huaweiDriver = driver as? HuaweiDriver {
            for handler in huaweiDriver.handlers {
                if let batteryHandler = handler as? BatteryHandler {
                    await batteryHandler.requestBatteryUpdate()
                }
            }
        } else if let bleDriver = driver as? BLEBatteryDriver {
            await bleDriver.requestBatteryUpdate()
        }
    }

    // MARK: - State Machine & Lifecycle Hooks

    private func setState(_ newState: DeviceState) async {
        guard self.state != newState else { return }
        self.state = newState
        await eventBus.send(OfbEvent(kind: OfbEventKind.stateChanged, value: newState.rawValue))
    }

    public func handleBluetoothDisconnected() async {
        guard !deviceAddress.isEmpty else { return }
        NSLog("[OFB-Manager] ⚡ Real-time Bluetooth disconnect for %@", deviceAddress)
        consecutiveFailures = 0
        consecutiveAllTimeoutSweeps = 0
        recentBluetoothConnectAt = nil
        connectAttemptTask?.cancel()
        connectAttemptTask = nil

        if let d = driver, d.started {
            await d.stop()
        }
        await setState(.disconnected)
        wakeMainloop()
    }

    public func handleBluetoothDaemonReset() async {
        NSLog("[OFB-Manager] 🔄 bluetoothd XPC reset detected — IOBluetooth shim is stale; requesting silent recovery")
        bluetoothDaemonDidReset = true
        consecutiveFailures = 0
        connectAttemptTask?.cancel()
        connectAttemptTask = nil

        if let d = driver, d.started {
            await d.stop()
        }
        if !deviceAddress.isEmpty {
            let online = await driver?.isDeviceOnline() ?? false
            await setState(online ? .wait : .disconnected)
        }
        wakeMainloop()
        onRequireXPCRecovery?("bluetoothd_xpc_reset")
    }

    public func clearXPCRecoveryHold() {
        bluetoothDaemonDidReset = false
        wakeMainloop()
    }

    public func handleBluetoothConnected() async {
        guard !deviceAddress.isEmpty else { return }
        NSLog("[OFB-Manager] ⚡ Real-time Bluetooth connect for %@", deviceAddress)
        consecutiveFailures = 0
        recentBluetoothConnectAt = Date()
        wakeMainloop()
    }

    public func handleBluetoothPoweredOn() async {
        guard !deviceAddress.isEmpty else { return }
        NSLog("[OFB-Manager] ⚡ Bluetooth powered back ON — scheduling settled reconnect")
        consecutiveFailures = 0
        recentPowerOnAt = Date()
        wakeMainloop()
    }

    private func handleTransportDropped() async {
        guard let d = driver, !deviceAddress.isEmpty else { return }
        guard d.started || state == .connected else { return }
        NSLog("[OFB-Manager] ⚡ RFCOMM transport dropped for %@", deviceAddress)
        recentTransportDropAt = Date()
        await d.stop()
        let online = await d.isDeviceOnline()
        await setState(online ? .wait : .disconnected)
        wakeMainloop()
    }

    public func handleSystemWillSleep() async {
        NSLog("[OFB-Manager] 💤 System will sleep — pausing device manager")
        isPaused = true
        connectAttemptTask?.cancel()
        connectAttemptTask = nil
        if let d = driver, d.started {
            await d.stop()
        }
        if !deviceAddress.isEmpty {
            await setState(.paused)
        }
        wakeMainloop()
    }

    public func handleSystemDidWake() async {
        NSLog("[OFB-Manager] ☀️ System did wake — scheduling reconnect")
        isPaused = false
        consecutiveFailures = 0
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        wakeMainloop()
    }

    public func nudgeReconnectIfNeeded() async {
        guard !deviceAddress.isEmpty else { return }
        if state == .connectedLimited || state == .failed {
            NSLog("[OFB-Manager] Nudging reconnect from %@ state", state.description)
            consecutiveFailures = 0
            wakeMainloop()
        } else if state == .disconnected {
            wakeMainloop()
        }
    }

    // MARK: - Manual retry (called from UI)

    public func retryConnection() async {
        guard state == .connectedLimited || state == .failed || state == .disconnected else { return }
        NSLog("[OFB-Manager] Manual retry requested by user")
        if bluetoothDaemonDidReset || consecutiveAllTimeoutSweeps >= 2 {
            NSLog("[OFB-Manager] Poisoned IOBluetooth shim detected on manual retry — triggering silent XPC recovery")
            onRequireXPCRecovery?("manual_retry_poisoned_shim")
            return
        }
        connectAttemptTask?.cancel()
        connectAttemptTask = nil
        if let d = driver, d.started {
            await d.stop()
        }
        consecutiveFailures = 0
        wakeMainloop()
    }

    // MARK: - Interruptible Sleep & Mainloop

    private func sleepInterruptible(seconds: Double) async {
        if wakeupFlag || Task.isCancelled {
            wakeupFlag = false
            return
        }
        let t: Task<Void, Never> = Task {
            _ = try? await Task.sleep(nanoseconds: UInt64(max(0.05, seconds) * 1_000_000_000))
        }
        sleepTask = t
        await t.value
        if sleepTask == t {
            sleepTask = nil
        }
        wakeupFlag = false
    }

    private func wakeMainloop() {
        wakeupFlag = true
        sleepTask?.cancel()
        sleepTask = nil
    }

    /// Main event-driven polling loop.
    /// Runs on MainActor across async suspension points; all Bluetooth I/O runs off MainActor.
    private func mainloop() async {
        var lastAddress = ""
        let fastPhaseLimit = 4

        NSLog("[OFB-Manager] mainloop started for device: %@ (%@)", deviceName, deviceAddress)

        while !Task.isCancelled {
            if isPaused {
                await sleepInterruptible(seconds: 2)
                continue
            }

            guard let driver = driver else {
                NSLog("[OFB-Manager] mainloop: driver is nil, breaking")
                break
            }

            // 0. Check Bluetooth controller power state
            let poweredOn = await BluetoothManager.shared.isBluetoothPoweredOnAsync()
            if !poweredOn {
                await setState(.disconnected)
                if driver.started {
                    await driver.stop()
                }
                consecutiveFailures = 0
                await sleepInterruptible(seconds: 3)
                continue
            }

            // 1. Check if macOS reports the device as connected
            let isOnline = await driver.isDeviceOnline()
            if !isOnline {
                if state != .disconnected {
                    NSLog("[OFB-Manager] Device %@ is offline, setting state to disconnected", deviceAddress)
                }
                await setState(.disconnected)
                if driver.started {
                    NSLog("[OFB-Manager] Stopping driver (device went offline)")
                    await driver.stop()
                }
                consecutiveFailures = 0
                await sleepInterruptible(seconds: 5)
                continue
            }

            // 2. Device is online in macOS — try to start driver (RFCOMM SPP)
            if !driver.started {
                if bluetoothDaemonDidReset {
                    await sleepInterruptible(seconds: 5)
                    continue
                }

                if let dropAt = recentTransportDropAt {
                    let elapsed = Date().timeIntervalSince(dropAt)
                    if elapsed < 1.2 {
                        await sleepInterruptible(seconds: 1.2 - elapsed)
                        if Task.isCancelled || isPaused { continue }
                    }
                    recentTransportDropAt = nil
                }

                if let powerOnAt = recentPowerOnAt {
                    let elapsed = Date().timeIntervalSince(powerOnAt)
                    if elapsed < 1.8 {
                        await sleepInterruptible(seconds: 1.8 - elapsed)
                        if Task.isCancelled || isPaused { continue }
                    }
                    recentPowerOnAt = nil
                }

                if let connectAt = recentBluetoothConnectAt {
                    let elapsed = Date().timeIntervalSince(connectAt)
                    if elapsed < 1.3 {
                        await sleepInterruptible(seconds: 1.3 - elapsed)
                        if Task.isCancelled || isPaused { continue }
                    }
                    recentBluetoothConnectAt = nil
                }

                let isSilentRecovery = (consecutiveFailures >= fastPhaseLimit)
                if isSilentRecovery {
                    if state != .connectedLimited {
                        NSLog("[OFB-Manager] RFCOMM failed %d times. Entering connectedLimited mode (background recovery active)", consecutiveFailures)
                        await setState(.connectedLimited)
                    }
                } else {
                    NSLog("[OFB-Manager] Device online, attempting driver start (attempt #%d/%d)...", consecutiveFailures + 1, fastPhaseLimit)
                    await setState(.wait)
                }

                let attemptTask = Task.detached { () throws -> Void in
                    try await driver.start()
                }
                connectAttemptTask = attemptTask

                do {
                    try await attemptTask.value
                    if connectAttemptTask == attemptTask {
                        connectAttemptTask = nil
                    }
                    if Task.isCancelled || isPaused {
                        await driver.stop()
                        continue
                    }

                    NSLog("[OFB-Manager] ✅ Driver started successfully!")
                    await setState(.connected)
                    consecutiveFailures = 0
                    consecutiveAllTimeoutSweeps = 0
                    bluetoothDaemonDidReset = false
                    if lastAddress != deviceAddress {
                        await eventBus.send(OfbEvent(kind: OfbEventKind.deviceChanged))
                        lastAddress = deviceAddress
                    }
                } catch is CancellationError {
                    if connectAttemptTask == attemptTask {
                        connectAttemptTask = nil
                    }
                    NSLog("[OFB-Manager] Driver start attempt cancelled")
                    continue
                } catch {
                    if connectAttemptTask == attemptTask {
                        connectAttemptTask = nil
                    }
                    consecutiveFailures += 1
                    NSLog("[OFB-Manager] ❌ Driver start failed (#%d): %@", consecutiveFailures, error.localizedDescription)

                    let isAllTimeoutSweep = (error as? HuaweiDriverError) == .allChannelsTimedOut
                    if isAllTimeoutSweep {
                        consecutiveAllTimeoutSweeps += 1
                    } else {
                        consecutiveAllTimeoutSweeps = 0
                    }

                    let stillOnline = await driver.isDeviceOnline()
                    if !stillOnline {
                        consecutiveFailures = 0
                        consecutiveAllTimeoutSweeps = 0
                        await setState(.disconnected)
                        continue
                    }

                    if consecutiveAllTimeoutSweeps >= 2 {
                        NSLog("[OFB-Manager] Repeated all-channel RFCOMM timeouts while device is online — IOBluetooth shim appears poisoned; requesting silent recovery")
                        await setState(.connectedLimited)
                        onRequireXPCRecovery?("rfcomm_open_timeout_poisoned_shim")
                        await sleepInterruptible(seconds: 15)
                        continue
                    }

                    if consecutiveFailures >= fastPhaseLimit {
                        await setState(.connectedLimited)
                        let recoveryStep = consecutiveFailures - fastPhaseLimit
                        let recoveryDelay: Double
                        switch recoveryStep {
                        case 0: recoveryDelay = 15
                        case 1: recoveryDelay = 30
                        default: recoveryDelay = 60
                        }
                        NSLog("[OFB-Manager] Scheduling self-healing recovery probe in %.0fs", recoveryDelay)
                        await sleepInterruptible(seconds: recoveryDelay)
                    } else {
                        await setState(.failed)
                        let backoff = pow(2.0, Double(consecutiveFailures))
                        NSLog("[OFB-Manager] Will retry in %.0fs", backoff)
                        await sleepInterruptible(seconds: backoff)
                    }
                    continue
                }
            }

            // 3. Health check
            if !driver.healthy() {
                NSLog("[OFB-Manager] Driver unhealthy, stopping and will retry")
                await driver.stop()
                let stillOnline = await driver.isDeviceOnline()
                await setState(stillOnline ? .wait : .disconnected)
                continue
            }

            // 4. Normal polling interval (immediately interruptible by Bluetooth/wake events)
            await sleepInterruptible(seconds: 2)
        }

        NSLog("[OFB-Manager] mainloop exited")
    }
}
