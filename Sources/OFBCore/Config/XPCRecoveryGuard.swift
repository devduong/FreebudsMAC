// OFBCore/Config/XPCRecoveryGuard.swift

import Foundation

/// Rate-limits silent in-place relaunches triggered by `bluetoothd` XPC resets
/// or poisoned `IOBluetooth` shim states so the app can never enter a restart loop.
public final class XPCRecoveryGuard: @unchecked Sendable {
    private let defaults: UserDefaults
    private let storageKey: String
    private let minCooldownSeconds: TimeInterval
    private let maxRelaunchesInWindow: Int
    private let windowSeconds: TimeInterval
    private let lock = NSLock()

    public init(
        defaults: UserDefaults = .standard,
        storageKey: String = "ofb_xpc_recovery_timestamps",
        minCooldownSeconds: TimeInterval = 10,
        maxRelaunchesInWindow: Int = 3,
        windowSeconds: TimeInterval = 300
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
        self.minCooldownSeconds = minCooldownSeconds
        self.maxRelaunchesInWindow = maxRelaunchesInWindow
        self.windowSeconds = windowSeconds
    }

    /// Returns `true` if a silent relaunch is permitted at `now`.
    public func canRelaunch(now: Date = Date()) -> Bool {
        lock.withLock {
            let recent = prunedTimestamps(now: now)
            if recent.count >= maxRelaunchesInWindow {
                return false
            }
            if let last = recent.last, (now.timeIntervalSince1970 - last) < minCooldownSeconds {
                return false
            }
            return true
        }
    }

    /// Records a silent relaunch timestamp and prunes entries outside the rolling window.
    public func recordRelaunch(now: Date = Date()) {
        lock.withLock {
            var recent = prunedTimestamps(now: now)
            recent.append(now.timeIntervalSince1970)
            defaults.set(recent, forKey: storageKey)
        }
    }

    /// Clears all stored recovery timestamps.
    public func reset() {
        lock.withLock {
            defaults.removeObject(forKey: storageKey)
        }
    }

    private func prunedTimestamps(now: Date) -> [TimeInterval] {
        let cutoff = now.timeIntervalSince1970 - windowSeconds
        let raw = defaults.array(forKey: storageKey) as? [TimeInterval] ?? []
        return raw.filter { $0 >= cutoff }.sorted()
    }
}
