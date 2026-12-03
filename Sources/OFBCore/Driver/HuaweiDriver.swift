// OFBCore/Driver/HuaweiDriver.swift

import Foundation
import OFBBluetooth

// MARK: - Huawei Handler Protocol

public protocol HuaweiHandler: DriverHandler {
    var handlerId: String { get }
    var commands: [Data] { get }
    var ignoreCommands: [Data] { get }

    var driver: HuaweiDriver? { get set }

    func initHandler() async
    func onInit() async throws
    func onPackage(_ package: HuaweiPacket) async
}

extension HuaweiHandler {
    public func initHandler() async {
        var attempt = 0
        let maxAttempt = 2
        let timeoutSeconds: UInt64 = 2

        while attempt < maxAttempt {
            if Task.isCancelled { return }
            do {
                try await withHuaweiTimeout(seconds: timeoutSeconds) {
                    try await self.onInit()
                }
                NSLog("[OFB-Huawei] Handler '%@' initialized successfully", handlerId)
                return
            } catch is CancellationError {
                return
            } catch {
                attempt += 1
                NSLog("[OFB-Huawei] Handler '%@' init attempt %d failed: %@", handlerId, attempt, error.localizedDescription)
            }
        }

        NSLog("[OFB-Huawei] Can't initialize handler '%@'. Skipping.", handlerId)
    }
}

// MARK: - Errors & Timeout Helper

public enum HuaweiDriverError: Error, LocalizedError {
    case handshakeFailed
    case allChannelsTimedOut

    public var errorDescription: String? {
        switch self {
        case .handshakeFailed:
            return "RFCOMM channel opened, but device did not respond to Huawei SPP handshake"
        case .allChannelsTimedOut:
            return "All candidate RFCOMM channels timed out during open (IOBluetooth peer may be stale after XPC reset)"
        }
    }
}

public enum HuaweiHandshakeResult: Equatable, Sendable {
    case full(initializedIds: Set<String>)
    case partial(initializedIds: Set<String>)
    case failed
}

private func withHuaweiTimeout<T: Sendable>(seconds: UInt64, operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask {
            try await operation()
        }

        group.addTask {
            try await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            throw TimeoutError()
        }

        guard let result = try await group.next() else {
            throw TimeoutError()
        }
        group.cancelAll()
        return result
    }
}

public struct TimeoutError: Error, LocalizedError {
    public var errorDescription: String? { "Operation timed out" }
}

// MARK: - Huawei Driver

open class HuaweiDriver: SPPDriver, @unchecked Sendable {
    public var handlers: [HuaweiHandler] = []

    private struct PendingEntry {
        let id: UUID
        let continuation: CheckedContinuation<HuaweiPacket?, Error>
    }

    private var pendingResponses: [Data: [PendingEntry]] = [:]
    private var onPackageHandlers: [Data: HuaweiHandler] = [:]
    private let huaweiLock = NSLock()

    private var rxBuffer = Data()
    private let rxLock = NSLock()

    private var didFailLastAttempt: Bool = false
    private var connectedOnPartialChannel: Bool = false
    private var receivedValidPacketCount: Int = 0
    private var consecutiveProbeFailures: Int = 0
    private var handlersInitTask: Task<Void, Never>?

    private var lastWorkingChannelKey: String {
        "ofb_verified_spp_ch_\(deviceAddress.uppercased())"
    }

    public override init(address: String) {
        super.init(address: address)
    }

    open override func start() async throws {
        handlersInitTask?.cancel()
        handlersInitTask = nil

        let savedChannel = UserDefaults.standard.object(forKey: lastWorkingChannelKey) as? Int
        let forceSDP = huaweiLock.withLock { didFailLastAttempt }

        let candidates = try await RFCOMMTransport.resolveCandidateChannels(
            address: deviceAddress,
            fallback: sppServicePort,
            preferredChannel: savedChannel,
            connectDelay: sppConnectDelay,
            forceSDPRefresh: forceSDP
        )

        var attemptedChannels = 0
        var timedOutChannels = 0
        var partialFallbackChannel: Int? = nil

        for ch in candidates {
            attemptedChannels += 1
            let (result, timedOut) = try await openAndHandshake(channel: ch)
            if timedOut {
                timedOutChannels += 1
            }

            switch result {
            case .full(let ids):
                await finalizeVerifiedConnection(channel: ch, initializedIds: ids, isFullChannel: true)
                return
            case .partial(_):
                NSLog("[OFB-Huawei] ⚠️ Channel %d responded to DeviceInfo but NOT CMD_BATTERY_READ — holding as partial fallback and continuing search for full SPP channel", ch)
                if partialFallbackChannel == nil {
                    partialFallbackChannel = ch
                }
                teardownAttempt()
                try await Task.sleep(nanoseconds: 400_000_000)
            case .failed:
                teardownAttempt()
            }
        }

        if let partialCh = partialFallbackChannel {
            // Give primary sppServicePort one extra settle + retry if it wasn't the partial channel
            if sppServicePort != partialCh {
                NSLog("[OFB-Huawei] Retrying primary SPP channel %d after 1.0s settle before accepting partial channel %d...", sppServicePort, partialCh)
                try await Task.sleep(nanoseconds: 1_000_000_000)
                let (retryResult, _) = try await openAndHandshake(channel: sppServicePort)
                if case .full(let ids) = retryResult {
                    await finalizeVerifiedConnection(channel: sppServicePort, initializedIds: ids, isFullChannel: true)
                    return
                }
                teardownAttempt()
            }

            // Fall back to the partial channel (without caching it as verified) so ANC/DeviceInfo still work
            NSLog("[OFB-Huawei] Falling back to partial channel %d after 0.5s settle", partialCh)
            try await Task.sleep(nanoseconds: 500_000_000)
            let (fbResult, _) = try await openAndHandshake(channel: partialCh)
            switch fbResult {
            case .full(let ids):
                await finalizeVerifiedConnection(channel: partialCh, initializedIds: ids, isFullChannel: true)
                return
            case .partial(let ids):
                await finalizeVerifiedConnection(channel: partialCh, initializedIds: ids, isFullChannel: false)
                return
            case .failed:
                teardownAttempt()
            }
        }

        huaweiLock.withLock {
            didFailLastAttempt = true
        }
        if attemptedChannels >= 2 && timedOutChannels == attemptedChannels {
            throw HuaweiDriverError.allChannelsTimedOut
        }
        throw HuaweiDriverError.handshakeFailed
    }

    private func openAndHandshake(channel ch: Int) async throws -> (result: HuaweiHandshakeResult, timedOut: Bool) {
        try Task.checkCancellation()
        guard await isDeviceOnline() else {
            throw RFCOMMError.channelClosed
        }

        let candidateTransport = RFCOMMTransport()
        let stream: AsyncStream<Data>
        do {
            stream = try await candidateTransport.openChannel(
                address: deviceAddress,
                channel: ch,
                timeout: 4.0
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let rfErr as RFCOMMError {
            NSLog("[OFB-Huawei] Candidate channel %d open failed: %@", ch, rfErr.localizedDescription)
            if case .channelOpenTimeout = rfErr {
                return (.failed, true)
            }
            return (.failed, false)
        } catch {
            NSLog("[OFB-Huawei] Candidate channel %d open failed: %@", ch, error.localizedDescription)
            return (.failed, false)
        }

        prepareForAttempt(transport: candidateTransport, stream: stream)
        let result = await performFastHandshake()
        return (result, false)
    }

    private func finalizeVerifiedConnection(channel ch: Int, initializedIds: Set<String>, isFullChannel: Bool) async {
        if isFullChannel {
            NSLog("[OFB-Huawei] ✅ Verified full Huawei 0x5A protocol on channel %d", ch)
            UserDefaults.standard.set(ch, forKey: lastWorkingChannelKey)
        } else {
            NSLog("[OFB-Huawei] ⚠️ Connected on partial channel %d (battery unavailable, ANC/Info active)", ch)
        }

        huaweiLock.withLock {
            didFailLastAttempt = false
            connectedOnPartialChannel = !isFullChannel
            consecutiveProbeFailures = 0
        }

        var updatedIds = initializedIds
        if let ancHandler = handlers.first(where: { $0.handlerId == "anc_global" }) {
            do {
                try await withHuaweiTimeout(seconds: 2) {
                    try await ancHandler.onInit()
                }
                updatedIds.insert(ancHandler.handlerId)
            } catch {
                NSLog("[OFB-Huawei] Quick ANC init failed: %@", error.localizedDescription)
            }
        }

        markStarted(true)

        let capturedInitIds = updatedIds
        handlersInitTask = Task { [weak self] in
            await self?.initRemainingHandlers(alreadyInitialized: capturedInitIds)
        }
    }

    open override func stop() async {
        handlersInitTask?.cancel()
        handlersInitTask = nil

        let pendingToFail = huaweiLock.withLock { () -> [CheckedContinuation<HuaweiPacket?, Error>] in
            onPackageHandlers.removeAll()
            connectedOnPartialChannel = false
            let all = pendingResponses.values.flatMap { $0.map(\.continuation) }
            pendingResponses.removeAll()
            return all
        }

        for cont in pendingToFail {
            cont.resume(throwing: CancellationError())
        }

        rxLock.withLock {
            rxBuffer.removeAll()
        }

        await super.stop()
    }

    open override func handleTransportClosed() {
        handlersInitTask?.cancel()
        handlersInitTask = nil
        failAllPendingResponses(with: RFCOMMError.channelClosed)
        super.handleTransportClosed()
    }

    // MARK: - Handshake & Handler Initialization

    private func prepareForAttempt(transport candidateTransport: RFCOMMTransport, stream: AsyncStream<Data>) {
        rxLock.withLock {
            rxBuffer.removeAll()
        }
        huaweiLock.withLock {
            receivedValidPacketCount = 0
            consecutiveProbeFailures = 0
            onPackageHandlers.removeAll()
        }

        for handler in handlers {
            handler.driver = self
            addSetPropertyHandler(handler)
            huaweiLock.withLock {
                for cmd in handler.commands {
                    onPackageHandlers[cmd] = handler
                }
            }
        }

        attachTransport(candidateTransport, stream: stream)
    }

    private func teardownAttempt() {
        detachTransport()
        failAllPendingResponses(with: CancellationError())
        huaweiLock.withLock {
            onPackageHandlers.removeAll()
        }
        rxLock.withLock {
            rxBuffer.removeAll()
        }
    }

    public static func classifyHandshake(
        batteryResponded: Bool,
        infoOrPacketResponded: Bool,
        hasBatteryHandler: Bool,
        initializedIds: Set<String>
    ) -> HuaweiHandshakeResult {
        if batteryResponded {
            return .full(initializedIds: initializedIds)
        }
        if infoOrPacketResponded {
            return hasBatteryHandler ? .partial(initializedIds: initializedIds) : .full(initializedIds: initializedIds)
        }
        return .failed
    }

    /// Sends fast protocol probes (`CMD_BATTERY_READ`, then `DeviceInfoHandler` if needed)
    /// to verify that the open RFCOMM channel speaks Huawei `0x5A` framing and whether battery is supported.
    private func performFastHandshake() async -> HuaweiHandshakeResult {
        var initializedIds = Set<String>()
        let hasBatteryHandler = handlers.contains(where: { $0.handlerId == "battery" })
        var batteryResponded = false
        var infoOrPacketResponded = false

        // 1. Primary probe: CMD_BATTERY_READ (0x01 0x08)
        let batteryReq = HuaweiPacket.readRequest(cmd: Data([0x01, 0x08]), parameterTypes: [1, 2, 3])
        if let resp = try? await sendPackage(batteryReq, timeout: 2.0) {
            batteryResponded = true
            if let batteryHandler = handlers.first(where: { $0.handlerId == "battery" }) {
                await batteryHandler.onPackage(resp)
                initializedIds.insert(batteryHandler.handlerId)
            } else {
                initializedIds.insert("_verified_")
            }
            return Self.classifyHandshake(
                batteryResponded: batteryResponded,
                infoOrPacketResponded: true,
                hasBatteryHandler: hasBatteryHandler,
                initializedIds: initializedIds
            )
        }

        if await getProperty(group: "battery", prop: nil, fallback: nil) != nil {
            batteryResponded = true
            return Self.classifyHandshake(
                batteryResponded: true,
                infoOrPacketResponded: true,
                hasBatteryHandler: hasBatteryHandler,
                initializedIds: initializedIds
            )
        }

        if huaweiLock.withLock({ receivedValidPacketCount > 0 }) {
            infoOrPacketResponded = true
        }

        // 2. Secondary probe: CMD_DEVICE_INFO (0x2B 0x06)
        let infoReq = HuaweiPacket.readRequest(cmd: Data([0x2B, 0x06]), parameterTypes: [1, 2, 3, 4])
        if let resp = try? await sendPackage(infoReq, timeout: 2.0) {
            infoOrPacketResponded = true
            if let infoHandler = handlers.first(where: { $0.handlerId == "info" }) {
                await infoHandler.onPackage(resp)
                initializedIds.insert(infoHandler.handlerId)
            } else {
                initializedIds.insert("_verified_")
            }
        } else if huaweiLock.withLock({ receivedValidPacketCount > 0 }) {
            infoOrPacketResponded = true
        }

        if await getProperty(group: "battery", prop: nil, fallback: nil) != nil {
            batteryResponded = true
        }

        return Self.classifyHandshake(
            batteryResponded: batteryResponded,
            infoOrPacketResponded: infoOrPacketResponded,
            hasBatteryHandler: hasBatteryHandler,
            initializedIds: initializedIds
        )
    }

    private func initRemainingHandlers(alreadyInitialized: Set<String>) async {
        for handler in handlers {
            if Task.isCancelled || !healthy() { return }
            if alreadyInitialized.contains(handler.handlerId) { continue }
            await handler.initHandler()
        }
    }

    // MARK: - Liveness Watchdog

    public func recordProbeSuccess() {
        huaweiLock.withLock {
            consecutiveProbeFailures = 0
        }
    }

    public func recordProbeFailure() {
        let (isPartial, shouldTeardown) = huaweiLock.withLock { () -> (Bool, Bool) in
            if connectedOnPartialChannel {
                return (true, false)
            }
            consecutiveProbeFailures += 1
            if consecutiveProbeFailures >= 3 {
                consecutiveProbeFailures = 0
                return (false, true)
            }
            return (false, false)
        }

        if isPartial {
            return
        }

        if shouldTeardown {
            NSLog("[OFB-Huawei] 3 consecutive liveness probes timed out — clearing cached channel and tearing down unresponsive transport")
            UserDefaults.standard.removeObject(forKey: lastWorkingChannelKey)
            detachTransport()
            failAllPendingResponses(with: RFCOMMError.channelClosed)
            onTransportDisconnected?()
        }
    }

    // MARK: - Send Package

    public func sendPackage(_ pkg: HuaweiPacket, timeout: TimeInterval = 3) async throws -> HuaweiPacket? {
        if pkg.responseId.isEmpty {
            try await sendNoWait(pkg)
            return nil
        }

        let responseId = pkg.responseId
        let requestId = UUID()
        let cancelToken = PendingCancelToken()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HuaweiPacket?, Error>) in
                huaweiLock.withLock {
                    pendingResponses[responseId, default: []].append(
                        PendingEntry(id: requestId, continuation: continuation)
                    )
                }

                let timeoutTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    guard let self = self else { return }
                    if let cont = self.removePendingContinuation(responseId: responseId, requestId: requestId) {
                        cont.resume(returning: nil)
                    }
                }

                cancelToken.setCancelHandler { [weak self] in
                    timeoutTask.cancel()
                    guard let self = self else { return }
                    if let cont = self.removePendingContinuation(responseId: responseId, requestId: requestId) {
                        cont.resume(throwing: CancellationError())
                    }
                }

                Task { [weak self] in
                    guard let self = self else { return }
                    do {
                        try await self.sendNoWait(pkg)
                    } catch {
                        timeoutTask.cancel()
                        if let cont = self.removePendingContinuation(responseId: responseId, requestId: requestId) {
                            cont.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            cancelToken.cancel()
        }
    }

    public func sendNoWait(_ pkg: HuaweiPacket) async throws {
        let data = pkg.toData()
        try await writeData(data)
    }

    private func removePendingContinuation(responseId: Data, requestId: UUID) -> CheckedContinuation<HuaweiPacket?, Error>? {
        return huaweiLock.withLock {
            guard var list = pendingResponses[responseId],
                  let idx = list.firstIndex(where: { $0.id == requestId }) else {
                return nil
            }
            let entry = list.remove(at: idx)
            if list.isEmpty {
                pendingResponses.removeValue(forKey: responseId)
            } else {
                pendingResponses[responseId] = list
            }
            return entry.continuation
        }
    }

    private func failAllPendingResponses(with error: Error) {
        let all = huaweiLock.withLock { () -> [CheckedContinuation<HuaweiPacket?, Error>] in
            let list = pendingResponses.values.flatMap { $0.map(\.continuation) }
            pendingResponses.removeAll()
            return list
        }
        for cont in all {
            cont.resume(throwing: error)
        }
    }

    // MARK: - Receive Loop & Framing

    open override func loopRecv(stream: AsyncStream<Data>) async {
        for await chunk in stream {
            if Task.isCancelled { break }
            rxLock.withLock {
                rxBuffer.append(chunk)
            }

            while true {
                let rawPkg: Data? = rxLock.withLock {
                    while rxBuffer.count >= 4 {
                        let start = rxBuffer.startIndex
                        guard rxBuffer[start] == 0x5A else {
                            // Resync by dropping first byte
                            rxBuffer.removeFirst()
                            continue
                        }

                        let length = Int(rxBuffer[start + 1]) << 8 | Int(rxBuffer[start + 2])
                        let totalPkgLen = length + 5 // 0x5A + 2 len + 0x00 + length bytes

                        if totalPkgLen < 6 || totalPkgLen > 4096 {
                            // Invalid length, resync
                            rxBuffer.removeFirst()
                            continue
                        }

                        if rxBuffer.count >= totalPkgLen {
                            let pkgData = Data(rxBuffer[start..<(start + totalPkgLen)])
                            rxBuffer.removeFirst(totalPkgLen)
                            return pkgData
                        } else {
                            return nil
                        }
                    }
                    return nil
                }

                guard let rawPkg = rawPkg else { break }
                await handleRawPkg(rawPkg)
            }
        }
    }

    private func handleRawPkg(_ rawData: Data) async {
        guard let pkg = try? HuaweiPacket.fromData(rawData) else {
            NSLog("[OFB-Huawei] Failed to parse HuaweiPacket from %d bytes rawData", rawData.count)
            return
        }

        let cmdId = pkg.commandId
        let hexCmd = cmdId.map { String(format: "%02X", $0) }.joined()

        let pendingCont = huaweiLock.withLock { () -> CheckedContinuation<HuaweiPacket?, Error>? in
            receivedValidPacketCount += 1
            consecutiveProbeFailures = 0

            if var list = pendingResponses[cmdId], !list.isEmpty {
                let first = list.removeFirst()
                if list.isEmpty {
                    pendingResponses.removeValue(forKey: cmdId)
                } else {
                    pendingResponses[cmdId] = list
                }
                return first.continuation
            }
            let batteryReadCmd = Data([0x01, 0x08])
            if cmdId == Data([0x01, 0x27]), var list = pendingResponses[batteryReadCmd], !list.isEmpty {
                let first = list.removeFirst()
                if list.isEmpty {
                    pendingResponses.removeValue(forKey: batteryReadCmd)
                } else {
                    pendingResponses[batteryReadCmd] = list
                }
                return first.continuation
            }
            return nil
        }

        if let cont = pendingCont {
            NSLog("[OFB-Huawei] handleRawPkg cmdId %@ matched pendingResponse", hexCmd)
            cont.resume(returning: pkg)
            return
        }

        let handler = huaweiLock.withLock {
            onPackageHandlers[cmdId]
        }

        NSLog("[OFB-Huawei] handleRawPkg cmdId %@ handler: %@", hexCmd, handler?.handlerId ?? "none")

        if let h = handler {
            await h.onPackage(pkg)
        }
    }
}

private final class PendingCancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var isCancelled = false
    private var onCancelHandler: (@Sendable () -> Void)?

    func setCancelHandler(_ handler: @escaping @Sendable () -> Void) {
        let shouldRunNow = lock.withLock { () -> Bool in
            if isCancelled { return true }
            onCancelHandler = handler
            return false
        }
        if shouldRunNow {
            handler()
        }
    }

    func cancel() {
        let handler = lock.withLock { () -> (@Sendable () -> Void)? in
            if isCancelled { return nil }
            isCancelled = true
            let h = onCancelHandler
            onCancelHandler = nil
            return h
        }
        handler?()
    }
}
