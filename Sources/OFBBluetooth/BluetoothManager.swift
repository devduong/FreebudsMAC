// OFBBluetooth/BluetoothManager.swift
//
// Provides Bluetooth device discovery, connection and disconnection
// using IOBluetooth framework natively.

@preconcurrency import Foundation
@preconcurrency import IOBluetooth

// MARK: - Data Types

/// Represents a paired Bluetooth device discovered via IOBluetooth.
public struct PairedDevice: Identifiable, Hashable, Sendable {
    public let id: String          // MAC address (canonical form)
    public let name: String
    public let address: String     // Canonical colon-separated uppercase
    public let isConnected: Bool

    public init(name: String, address: String, isConnected: Bool) {
        self.name = name
        self.address = Self.canonicalAddress(address)
        self.isConnected = isConnected
        self.id = self.address
    }

    /// Normalize a Bluetooth MAC to colon-separated upper-case form.
    public static func canonicalAddress(_ addr: String) -> String {
        addr.replacingOccurrences(of: "-", with: ":").uppercased()
    }
}

// MARK: - BluetoothManager

/// Manages Bluetooth device interactions via IOBluetooth.
public final class BluetoothManager: @unchecked Sendable {
    public static let shared = BluetoothManager()

    private init() {}

    // MARK: - Controller Power State

    /// Check whether the local macOS Bluetooth HCI controller is powered ON.
    /// Defaults to `true` if `IOBluetoothHostController.default()` returns nil on unusual hardware.
    public func isBluetoothPoweredOn() -> Bool {
        return IOBluetoothThread.shared.performSync {
            self.isBluetoothPoweredOnUnlocked()
        }
    }

    public func isBluetoothPoweredOnAsync() async -> Bool {
        return await IOBluetoothThread.shared.performReturning {
            self.isBluetoothPoweredOnUnlocked()
        }
    }

    private func isBluetoothPoweredOnUnlocked() -> Bool {
        guard let controller = IOBluetoothHostController.default() else {
            NSLog("[OFB-Bluetooth] IOBluetoothHostController.default() returned nil; assuming powered on")
            return true
        }
        let state = controller.powerState
        let poweredOn = (state == kBluetoothHCIPowerStateON)
        if !poweredOn {
            NSLog("[OFB-Bluetooth] Bluetooth HCI powerState=%d (not ON)", state.rawValue)
        }
        return poweredOn
    }

    // MARK: - Device Lookup

    /// Find an IOBluetoothDevice by MAC address.
    ///
    /// Executes on `IOBluetoothThread` so RunLoop-backed IOBluetooth state stays consistent.
    public func findDevice(address: String) -> IOBluetoothDevice? {
        return IOBluetoothThread.shared.performSync {
            self.findDeviceOnBluetoothThread(address: address)
        }
    }

    private func findDeviceOnBluetoothThread(address: String) -> IOBluetoothDevice? {
        let canonical = PairedDevice.canonicalAddress(address)

        // 1. Search active paired devices list first
        if let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] {
            for dev in paired {
                if let rawAddr = dev.addressString, PairedDevice.canonicalAddress(rawAddr) == canonical {
                    return dev
                }
            }
        }

        // 2. Fallback to address string lookup
        if let device = IOBluetoothDevice(addressString: canonical) {
            return device
        }
        let dashForm = canonical.replacingOccurrences(of: ":", with: "-").lowercased()
        return IOBluetoothDevice(addressString: dashForm)
    }

    // MARK: - Connection Status

    /// Check if a device is currently connected.
    ///
    /// Returns `nil` if the device is not found, `true`/`false` otherwise.
    public func isConnected(address: String) -> Bool? {
        return IOBluetoothThread.shared.performSync {
            self.isConnectedOnBluetoothThread(address: address)
        }
    }

    /// Async version of `isConnected` (runs on `IOBluetoothThread` without blocking cooperative threads).
    public func isConnectedAsync(address: String) async -> Bool? {
        return await IOBluetoothThread.shared.performReturning {
            self.isConnectedOnBluetoothThread(address: address)
        }
    }

    private func isConnectedOnBluetoothThread(address: String) -> Bool? {
        guard let device = findDeviceOnBluetoothThread(address: address) else {
            return nil
        }
        let connected = device.isConnected()
        NSLog("[OFB-Bluetooth] isConnected for %@ (%@): %d", device.name ?? "?", address, connected ? 1 : 0)
        return connected
    }

    // MARK: - Connect / Disconnect

    /// Open a Bluetooth connection to the device.
    ///
    /// Runs `openConnection()` on a background thread to avoid blocking `IOBluetoothThread` RunLoop.
    /// Returns `true` on success, `false` on failure, `nil` if device not found.
    public func connect(address: String) async -> Bool? {
        guard let device = await IOBluetoothThread.shared.performReturning({
            self.findDeviceOnBluetoothThread(address: address)
        }) else {
            return nil
        }
        do {
            let result: Bool = try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let err = device.openConnection()
                    continuation.resume(returning: err == kIOReturnSuccess)
                }
            }
            if result {
                try await Task.sleep(nanoseconds: 500_000_000) // brief settle for ACL/SDP
            }
            return result
        } catch {
            return false
        }
    }

    /// Close the Bluetooth connection to the device.
    ///
    /// Returns `true` on success, `false` on failure, `nil` if device not found.
    public func disconnect(address: String) async -> Bool? {
        guard let device = await IOBluetoothThread.shared.performReturning({
            self.findDeviceOnBluetoothThread(address: address)
        }) else {
            return nil
        }
        do {
            let result: Bool = try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let err = device.closeConnection()
                    continuation.resume(returning: err == kIOReturnSuccess)
                }
            }
            try await Task.sleep(nanoseconds: 200_000_000) // brief 0.2s settle
            return result
        } catch {
            return false
        }
    }

    // MARK: - Device Discovery

    /// List all paired Bluetooth devices.
    public func listPairedDevices() async -> [PairedDevice] {
        return await IOBluetoothThread.shared.performReturning {
            var results: [PairedDevice] = []

            guard let devices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else {
                return results
            }

            for device in devices {
                let name = device.name ?? device.nameOrAddress ?? "(unnamed)"
                guard let rawAddr = device.addressString, !rawAddr.isEmpty else {
                    continue
                }
                let addr = PairedDevice.canonicalAddress(rawAddr)
                let connected = device.isConnected()

                results.append(PairedDevice(
                    name: name,
                    address: addr,
                    isConnected: connected
                ))
            }

            return results
        }
    }
}
