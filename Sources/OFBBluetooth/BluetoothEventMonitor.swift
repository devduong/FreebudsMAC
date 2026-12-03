// OFBBluetooth/BluetoothEventMonitor.swift
//
// Listens to native IOBluetooth connect/disconnect notifications on IOBluetoothThread
// and broadcasts them to async subscribers without polling.

@preconcurrency import Foundation
@preconcurrency import IOBluetooth
import CoreBluetooth

public enum BluetoothSystemEvent: Sendable {
    case deviceConnected(address: String, name: String)
    case deviceDisconnected(address: String, name: String)
    case bluetoothDaemonReset
    case bluetoothPoweredOff
    case bluetoothPoweredOn
}

private final class CoreBluetoothStateObserver: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    private var sawResetting = false
    private var sawPoweredOff = false
    private let onEvent: @Sendable (BluetoothSystemEvent) -> Void

    init(onEvent: @escaping @Sendable (BluetoothSystemEvent) -> Void) {
        self.onEvent = onEvent
        super.init()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .resetting:
            sawResetting = true
            NSLog("[OFB-BTMonitor] ⚠️ CoreBluetooth XPC resetting (bluetoothd restarted)")
        case .poweredOn:
            if sawResetting {
                sawResetting = false
                sawPoweredOff = false
                NSLog("[OFB-BTMonitor] 🔄 bluetoothd back online after XPC reset — broadcasting bluetoothDaemonReset")
                onEvent(.bluetoothDaemonReset)
            } else if sawPoweredOff {
                sawPoweredOff = false
                NSLog("[OFB-BTMonitor] ⚡ CoreBluetooth powered back ON")
                onEvent(.bluetoothPoweredOn)
            }
        case .poweredOff:
            sawPoweredOff = true
            NSLog("[OFB-BTMonitor] ⚠️ CoreBluetooth powered off")
            onEvent(.bluetoothPoweredOff)
        default:
            break
        }
    }
}

public final class BluetoothEventMonitor: @unchecked Sendable {
    public static let shared = BluetoothEventMonitor()

    private final class Receiver: NSObject {
        weak var owner: BluetoothEventMonitor?

        @objc func deviceConnected(_ notification: IOBluetoothUserNotification?, device: IOBluetoothDevice?) {
            owner?.handleDeviceConnected(device)
        }

        @objc func deviceDisconnected(_ notification: IOBluetoothUserNotification?, device: IOBluetoothDevice?) {
            owner?.handleDeviceDisconnected(device)
        }
    }

    private let lock = NSLock()
    private let receiver = Receiver()
    private var isStarted = false
    private var connectNotification: IOBluetoothUserNotification?
    private var disconnectNotifications: [String: IOBluetoothUserNotification] = [:]
    private var watchedAddresses: Set<String> = []
    private var subscribers: [UUID: AsyncStream<BluetoothSystemEvent>.Continuation] = [:]
    private let cbQueue = DispatchQueue(label: "pw.mmk.FreebudsMAC.BTStateMonitor", qos: .utility)
    private var cbObserver: CoreBluetoothStateObserver?
    private var cbManager: CBCentralManager?

    private init() {
        receiver.owner = self
    }

    /// Start listening for system-wide Bluetooth device connect notifications and daemon resets.
    public func start() {
        let shouldRegister = lock.withLock { () -> Bool in
            if isStarted { return false }
            isStarted = true
            return true
        }
        guard shouldRegister else { return }

        IOBluetoothThread.shared.performAsync { [weak self] in
            guard let self = self else { return }
            let notif = IOBluetoothDevice.register(
                forConnectNotifications: self.receiver,
                selector: #selector(Receiver.deviceConnected(_:device:))
            )
            self.lock.withLock {
                self.connectNotification = notif
            }
            NSLog("[OFB-BTMonitor] Registered for IOBluetooth connect notifications (ok=%d)", notif != nil ? 1 : 0)
        }

        // Skip initializing CBCentralManager under xctest so unit tests never trigger Bluetooth TCC prompts.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            cbQueue.async { [weak self] in
                guard let self = self else { return }
                let observer = CoreBluetoothStateObserver { [weak self] event in
                    self?.broadcast(event)
                }
                let manager = CBCentralManager(
                    delegate: observer,
                    queue: self.cbQueue,
                    options: [CBCentralManagerOptionShowPowerAlertKey: false]
                )
                self.lock.withLock {
                    self.cbObserver = observer
                    self.cbManager = manager
                }
            }
        }
    }

    /// Watch a specific device address for disconnect notifications (and re-arm on future connects).
    public func watchDevice(address: String) {
        let canonical = PairedDevice.canonicalAddress(address)
        guard !canonical.isEmpty else { return }

        start()
        lock.withLock {
            _ = watchedAddresses.insert(canonical)
        }

        IOBluetoothThread.shared.performAsync { [weak self] in
            self?.registerDisconnectOnBTThread(address: canonical)
        }
    }

    /// Stop watching disconnect notifications for a specific device address.
    public func unwatchDevice(address: String) {
        let canonical = PairedDevice.canonicalAddress(address)
        guard !canonical.isEmpty else { return }

        let oldNotif = lock.withLock { () -> IOBluetoothUserNotification? in
            watchedAddresses.remove(canonical)
            return disconnectNotifications.removeValue(forKey: canonical)
        }

        if let oldNotif = oldNotif {
            IOBluetoothThread.shared.performAsync {
                oldNotif.unregister()
            }
        }
    }

    /// Subscribe to real-time Bluetooth connect/disconnect events.
    public func events() -> (id: UUID, stream: AsyncStream<BluetoothSystemEvent>) {
        start()
        let id = UUID()
        let (stream, continuation) = AsyncStream<BluetoothSystemEvent>.makeStream()
        continuation.onTermination = { [weak self] _ in
            self?.unsubscribe(id: id)
        }
        lock.withLock {
            subscribers[id] = continuation
        }
        return (id, stream)
    }

    public func unsubscribe(id: UUID) {
        let cont = lock.withLock {
            subscribers.removeValue(forKey: id)
        }
        cont?.finish()
    }

    // MARK: - Internal Handlers (IOBluetoothThread)

    private func registerDisconnectOnBTThread(address: String) {
        guard let device = BluetoothManager.shared.findDevice(address: address) else { return }
        guard device.isConnected() else { return }

        let previous = lock.withLock {
            disconnectNotifications.removeValue(forKey: address)
        }
        previous?.unregister()

        if let notif = device.register(
            forDisconnectNotification: receiver,
            selector: #selector(Receiver.deviceDisconnected(_:device:))
        ) {
            let stillWatched = lock.withLock { () -> Bool in
                guard watchedAddresses.contains(address) else { return false }
                disconnectNotifications[address] = notif
                return true
            }
            if !stillWatched {
                notif.unregister()
            } else {
                NSLog("[OFB-BTMonitor] Watching disconnect notifications for %@ (%@)", device.name ?? "?", address)
            }
        }
    }

    private func handleDeviceConnected(_ device: IOBluetoothDevice?) {
        guard let device = device, let rawAddr = device.addressString, !rawAddr.isEmpty else { return }
        let addr = PairedDevice.canonicalAddress(rawAddr)
        let name = device.name ?? device.nameOrAddress ?? ""
        NSLog("[OFB-BTMonitor] ⚡ Device connected: %@ (%@)", name, addr)

        let isWatched = lock.withLock { watchedAddresses.contains(addr) }
        if isWatched {
            registerDisconnectOnBTThread(address: addr)
        }

        broadcast(.deviceConnected(address: addr, name: name))
    }

    private func handleDeviceDisconnected(_ device: IOBluetoothDevice?) {
        guard let device = device, let rawAddr = device.addressString, !rawAddr.isEmpty else { return }
        let addr = PairedDevice.canonicalAddress(rawAddr)
        let name = device.name ?? device.nameOrAddress ?? ""
        NSLog("[OFB-BTMonitor] ⚡ Device disconnected: %@ (%@)", name, addr)

        let notif = lock.withLock {
            disconnectNotifications.removeValue(forKey: addr)
        }
        notif?.unregister()

        broadcast(.deviceDisconnected(address: addr, name: name))
    }

    private func broadcast(_ event: BluetoothSystemEvent) {
        let targets = lock.withLock { Array(subscribers.values) }
        for cont in targets {
            cont.yield(event)
        }
    }
}
