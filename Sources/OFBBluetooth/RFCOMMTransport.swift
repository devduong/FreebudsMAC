// OFBBluetooth/RFCOMMTransport.swift
//
// All IOBluetooth operations run on IOBluetoothThread (background thread
// with its own NSRunLoop) so the main/UI thread is never blocked.

@preconcurrency import Foundation
@preconcurrency import IOBluetooth

// MARK: - Logging Helper

private func rfLog(_ message: String) {
    NSLog("[OFB-RFCOMM] %@", message)
}

// MARK: - Delegate

final class RFCOMMDelegate: NSObject, IOBluetoothRFCOMMChannelDelegate, @unchecked Sendable {
    private let onOpenComplete: (IOBluetoothRFCOMMChannel?, IOReturn) -> Void
    private let onDataReceived: (Data) -> Void
    private let onClosed: (IOBluetoothRFCOMMChannel?) -> Void
    private let onWriteComplete: (UInt, IOReturn) -> Void

    init(
        onOpenComplete: @escaping (IOBluetoothRFCOMMChannel?, IOReturn) -> Void,
        onDataReceived: @escaping (Data) -> Void,
        onClosed: @escaping (IOBluetoothRFCOMMChannel?) -> Void,
        onWriteComplete: @escaping (UInt, IOReturn) -> Void
    ) {
        self.onOpenComplete = onOpenComplete
        self.onDataReceived = onDataReceived
        self.onClosed = onClosed
        self.onWriteComplete = onWriteComplete
        super.init()
    }

    @objc func rfcommChannelOpenComplete(_ channel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        rfLog("delegate: rfcommChannelOpenComplete ch=\(channel?.getID() ?? 0) status=\(error)")
        onOpenComplete(channel, error)
    }

    @objc func rfcommChannelData(_ channel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length: Int) {
        guard length > 0, let dataPointer = dataPointer else { return }
        let data = Data(bytes: dataPointer, count: length)
        onDataReceived(data)
    }

    @objc func rfcommChannelClosed(_ channel: IOBluetoothRFCOMMChannel!) {
        rfLog("delegate: rfcommChannelClosed for channel \(channel?.getID() ?? 0)")
        onClosed(channel)
    }

    @objc func rfcommChannelWriteComplete(_ channel: IOBluetoothRFCOMMChannel!, refcon: UnsafeMutableRawPointer!, status error: IOReturn) {
        let ref = UInt(bitPattern: refcon)
        onWriteComplete(ref, error)
    }
}

// MARK: - Errors

public enum RFCOMMError: Error, CustomStringErrorConvertible {
    case deviceNotFound(String)
    case openConnectionFailed(IOReturn)
    case openChannelFailed(IOReturn)
    case channelOpenTimeout
    case channelClosed
    case writeFailed(IOReturn)
    case writeTimeout

    public var description: String {
        switch self {
        case .deviceNotFound(let addr): return "Bluetooth device not found: \(addr)"
        case .openConnectionFailed(let err): return "openConnection failed with status \(err)"
        case .openChannelFailed(let err): return "openRFCOMMChannelAsync failed with status \(err)"
        case .channelOpenTimeout: return "RFCOMM channel open timed out"
        case .channelClosed: return "RFCOMM channel was closed"
        case .writeFailed(let err): return "RFCOMM write failed with status \(err)"
        case .writeTimeout: return "RFCOMM write timed out"
        }
    }
}

public protocol CustomStringErrorConvertible: LocalizedError {
    var description: String { get }
}

extension CustomStringErrorConvertible {
    public var errorDescription: String? { description }
}

// MARK: - RFCOMMTransport

public final class RFCOMMTransport: @unchecked Sendable {
    private let stateLock = NSLock()
    private var channel: IOBluetoothRFCOMMChannel?
    private var pendingChannel: IOBluetoothRFCOMMChannel?
    private var delegate: RFCOMMDelegate?
    private var nextRefcon: UInt = 1
    private var writeContinuations: [UInt: CheckedContinuation<Void, Error>] = [:]
    private let continuationsLock = NSLock()

    private var _isOpen: Bool = false
    public var isOpen: Bool {
        stateLock.withLock { _isOpen }
    }

    private var _activeChannelID: Int?
    public var activeChannelID: Int? {
        stateLock.withLock { _activeChannelID }
    }

    private var _onDisconnected: (@Sendable () -> Void)?
    public var onDisconnected: (@Sendable () -> Void)? {
        get { stateLock.withLock { _onDisconnected } }
        set { stateLock.withLock { _onDisconnected = newValue } }
    }

    private var dataContinuation: AsyncStream<Data>.Continuation?

    public init() {}

    deinit {
        close()
    }

    // MARK: - Channel Resolution

    /// Ensures the baseband connection is open, refreshes SDP if needed, and returns prioritized candidate channels.
    public static func resolveCandidateChannels(
        address: String,
        fallback: Int,
        preferredChannel: Int? = nil,
        connectDelay: TimeInterval = 0,
        forceSDPRefresh: Bool = false
    ) async throws -> [Int] {
        let btManager = BluetoothManager.shared
        guard let device = btManager.findDevice(address: address) else {
            rfLog("❌ Device not found for address: \(address)")
            throw RFCOMMError.deviceNotFound(address)
        }

        let initiallyConnected = await IOBluetoothThread.shared.performReturning {
            device.isConnected()
        }
        rfLog("Found device: \(device.name ?? "?") (isConnected: \(initiallyConnected))")

        if !initiallyConnected {
            rfLog("Device not connected to macOS, calling openConnection on background thread...")
            let openErr: IOReturn = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    let err = device.openConnection()
                    cont.resume(returning: err)
                }
            }
            if openErr != kIOReturnSuccess {
                rfLog("❌ openConnection failed: \(openErr)")
                throw RFCOMMError.openConnectionFailed(openErr)
            }
            rfLog("openConnection succeeded, settling 0.8s...")
            try await Task.sleep(nanoseconds: 800_000_000)
        }

        try Task.checkCancellation()

        rfLog("Starting SDP query (forceRefresh=\(forceSDPRefresh))...")
        await SDPDiscovery.performQueryAsync(device: device, timeout: 4, forceRefresh: forceSDPRefresh)

        try Task.checkCancellation()

        if connectDelay > 0 {
            try await Task.sleep(nanoseconds: UInt64(connectDelay * 1_000_000_000))
        }

        let candidates = await IOBluetoothThread.shared.performReturning {
            SDPDiscovery.findAllRFCOMMChannels(
                device: device,
                fallback: fallback,
                preferredChannel: preferredChannel
            )
        }
        rfLog("Candidate RFCOMM channels to try: \(candidates)")
        return candidates
    }

    // MARK: - Open Single Channel (Async / Non-blocking)

    /// Opens a specific RFCOMM channel asynchronously without blocking `IOBluetoothThread`'s RunLoop.
    public func openChannel(
        address: String,
        channel ch: Int,
        timeout: TimeInterval = 4.0
    ) async throws -> AsyncStream<Data> {
        close()

        guard let device = BluetoothManager.shared.findDevice(address: address) else {
            throw RFCOMMError.deviceNotFound(address)
        }

        try Task.checkCancellation()

        let (stream, continuation) = AsyncStream<Data>.makeStream()
        stateLock.withLock {
            self.dataContinuation = continuation
        }

        rfLog("Attempting openRFCOMMChannelAsync on channel \(ch)...")

        let cancelToken = OpenAttemptCancelToken()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (openCont: CheckedContinuation<AsyncStream<Data>, Error>) in
                let contBox = ContinuationBox(openCont)

                let cancelCleanup: @Sendable () -> Void = { [weak self] in
                    guard let self = self else { return }
                    let (pending, cont) = self.stateLock.withLock { () -> (IOBluetoothRFCOMMChannel?, AsyncStream<Data>.Continuation?) in
                        let p = self.pendingChannel
                        self.pendingChannel = nil
                        self.delegate = nil
                        let c = self.dataContinuation
                        self.dataContinuation = nil
                        return (p, c)
                    }
                    cont?.finish()
                    if let pending = pending {
                        IOBluetoothThread.shared.performAsync {
                            pending.setDelegate(nil)
                            pending.close()
                        }
                    }
                }

                let timeoutTask = Task {
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    if contBox.resume(throwing: RFCOMMError.channelOpenTimeout) {
                        rfLog("⏱️ Channel \(ch) open timed out after \(timeout)s")
                        cancelCleanup()
                    }
                }

                cancelToken.setCancelHandler {
                    timeoutTask.cancel()
                    if contBox.resume(throwing: CancellationError()) {
                        cancelCleanup()
                    }
                }

                IOBluetoothThread.shared.performAsync { [weak self] in
                    guard let self = self else {
                        timeoutTask.cancel()
                        _ = contBox.resume(throwing: RFCOMMError.channelClosed)
                        return
                    }
                    guard contBox.isActive else {
                        timeoutTask.cancel()
                        return
                    }

                    let delegate = RFCOMMDelegate(
                        onOpenComplete: { [weak self] openedChannel, status in
                            timeoutTask.cancel()
                            guard let self = self else {
                                _ = contBox.resume(throwing: RFCOMMError.channelClosed)
                                return
                            }

                            if status == kIOReturnSuccess {
                                let resolvedObj = self.stateLock.withLock { () -> IOBluetoothRFCOMMChannel? in
                                    let obj = openedChannel ?? self.pendingChannel
                                    self.pendingChannel = nil
                                    if contBox.isActive, let obj = obj {
                                        self.channel = obj
                                        self._activeChannelID = Int(obj.getID())
                                        self._isOpen = true
                                    }
                                    return obj
                                }
                                if let obj = resolvedObj, contBox.resume(returning: stream) {
                                    rfLog("✅ Successfully opened RFCOMM channel \(obj.getID())")
                                } else {
                                    // Timed out or cancelled before callback ran
                                    if let obj = resolvedObj {
                                        obj.setDelegate(nil)
                                        obj.close()
                                    }
                                    _ = contBox.resume(throwing: RFCOMMError.channelClosed)
                                }
                            } else {
                                if contBox.resume(throwing: RFCOMMError.openChannelFailed(status)) {
                                    let (pending, cont) = self.stateLock.withLock { () -> (IOBluetoothRFCOMMChannel?, AsyncStream<Data>.Continuation?) in
                                        let p = self.pendingChannel
                                        self.pendingChannel = nil
                                        self.delegate = nil
                                        let c = self.dataContinuation
                                        self.dataContinuation = nil
                                        return (p, c)
                                    }
                                    cont?.finish()
                                    if let chToClose = openedChannel ?? pending {
                                        chToClose.setDelegate(nil)
                                        chToClose.close()
                                    }
                                }
                            }
                        },
                        onDataReceived: { [weak self] data in
                            let cont = self?.stateLock.withLock { self?.dataContinuation }
                            cont?.yield(data)
                        },
                        onClosed: { [weak self] closedChannel in
                            guard let self = self else { return }
                            let action = self.stateLock.withLock { () -> Int in
                                if let current = self.channel, let closed = closedChannel, closed == current {
                                    self._isOpen = false
                                    self._activeChannelID = nil
                                    self.channel = nil
                                    self.delegate = nil
                                    return 1 // active channel closed
                                }
                                if let pending = self.pendingChannel, let closed = closedChannel, closed == pending {
                                    self.pendingChannel = nil
                                    self.delegate = nil
                                    return 2 // pending channel closed during open
                                }
                                return 0
                            }

                            if action == 2 {
                                timeoutTask.cancel()
                                if contBox.resume(throwing: RFCOMMError.channelClosed) {
                                    let cont = self.stateLock.withLock { () -> AsyncStream<Data>.Continuation? in
                                        let c = self.dataContinuation
                                        self.dataContinuation = nil
                                        return c
                                    }
                                    cont?.finish()
                                }
                            } else if action == 1 {
                                rfLog("Active RFCOMM channel \(closedChannel?.getID() ?? 0) closed by remote")
                                let (cont, callback) = self.stateLock.withLock { () -> (AsyncStream<Data>.Continuation?, (@Sendable () -> Void)?) in
                                    let c = self.dataContinuation
                                    self.dataContinuation = nil
                                    return (c, self._onDisconnected)
                                }
                                cont?.finish()
                                self.failAllPendingWrites(with: RFCOMMError.channelClosed)
                                callback?()
                            } else {
                                rfLog("Ignoring closed callback for non-active or nil channel")
                            }
                        },
                        onWriteComplete: { [weak self] ref, status in
                            self?.handleWriteComplete(ref: ref, status: status)
                        }
                    )

                    self.stateLock.withLock {
                        self.delegate = delegate
                    }

                    var rfcommChannel: IOBluetoothRFCOMMChannel?
                    let openErr = device.openRFCOMMChannelAsync(
                        &rfcommChannel,
                        withChannelID: BluetoothRFCOMMChannelID(ch),
                        delegate: delegate
                    )
                    rfLog("openRFCOMMChannelAsync channel \(ch) returned: \(openErr) (0 = success)")

                    if openErr != kIOReturnSuccess {
                        timeoutTask.cancel()
                        if contBox.resume(throwing: RFCOMMError.openChannelFailed(openErr)) {
                            let cont = self.stateLock.withLock { () -> AsyncStream<Data>.Continuation? in
                                self.pendingChannel = nil
                                self.delegate = nil
                                let c = self.dataContinuation
                                self.dataContinuation = nil
                                return c
                            }
                            cont?.finish()
                        }
                        if let chObj = rfcommChannel {
                            chObj.setDelegate(nil)
                            chObj.close()
                        }
                    } else if let chObj = rfcommChannel {
                        let keepPending = self.stateLock.withLock { () -> Bool in
                            // Only store as pending if openComplete hasn't already promoted it to active channel
                            if self.channel == nil && contBox.isActive {
                                self.pendingChannel = chObj
                                return true
                            }
                            return false
                        }
                        if !keepPending && self.channel == nil {
                            chObj.setDelegate(nil)
                            chObj.close()
                        }
                    }
                }
            }
        } onCancel: {
            cancelToken.cancel()
        }
    }

    // MARK: - Open (Multi-channel fallback wrapper)

    /// Opens an RFCOMM channel to the device trying prioritized candidate channels.
    public func open(
        address: String,
        channel channelID: Int,
        connectDelay: TimeInterval = 0
    ) async throws -> AsyncStream<Data> {
        rfLog("open() called: address=\(address), channelID=\(channelID)")
        let candidates = try await Self.resolveCandidateChannels(
            address: address,
            fallback: channelID,
            connectDelay: connectDelay
        )

        var lastError: Error = RFCOMMError.openChannelFailed(kIOReturnError)
        for ch in candidates {
            try Task.checkCancellation()
            do {
                return try await openChannel(address: address, channel: ch)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                rfLog("Channel \(ch) open failed: \(error.localizedDescription)")
            }
        }
        throw lastError
    }

    // MARK: - Write

    public func write(_ data: Data, timeout: TimeInterval = 5.0) async throws {
        let (openNow, activeChannel) = stateLock.withLock { (_isOpen, channel) }
        guard openNow, let activeChannel = activeChannel else {
            throw RFCOMMError.channelClosed
        }

        let ref: UInt = continuationsLock.withLock {
            let r = nextRefcon
            nextRefcon += 1
            return r
        }

        let cancelToken = OpenAttemptCancelToken()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                continuationsLock.withLock {
                    writeContinuations[ref] = continuation
                }

                let timeoutTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    guard let self = self else { return }
                    let cont = self.continuationsLock.withLock {
                        self.writeContinuations.removeValue(forKey: ref)
                    }
                    cont?.resume(throwing: RFCOMMError.writeTimeout)
                }

                cancelToken.setCancelHandler {
                    timeoutTask.cancel()
                    let cont = self.continuationsLock.withLock {
                        self.writeContinuations.removeValue(forKey: ref)
                    }
                    cont?.resume(throwing: CancellationError())
                }

                let dataBytes = Array(data)
                IOBluetoothThread.shared.performAsync { [weak self] in
                    guard let self = self else {
                        timeoutTask.cancel()
                        return
                    }
                    let stillOpen = self.stateLock.withLock { self._isOpen && self.channel === activeChannel }
                    guard stillOpen else {
                        timeoutTask.cancel()
                        let cont = self.continuationsLock.withLock {
                            self.writeContinuations.removeValue(forKey: ref)
                        }
                        cont?.resume(throwing: RFCOMMError.channelClosed)
                        return
                    }

                    let refPointer = UnsafeMutableRawPointer(bitPattern: ref)
                    let err = dataBytes.withUnsafeBufferPointer { bufferPtr in
                        activeChannel.writeAsync(
                            UnsafeMutableRawPointer(mutating: bufferPtr.baseAddress),
                            length: UInt16(dataBytes.count),
                            refcon: refPointer
                        )
                    }

                    if err != kIOReturnSuccess {
                        timeoutTask.cancel()
                        let cont = self.continuationsLock.withLock {
                            self.writeContinuations.removeValue(forKey: ref)
                        }
                        cont?.resume(throwing: RFCOMMError.writeFailed(err))
                        if Self.isFatalWriteError(err) {
                            self.handleFatalTransportError(err)
                        }
                    }
                }
            }
            cancelToken.cancel()
        } onCancel: {
            cancelToken.cancel()
        }
    }

    // MARK: - Close

    public func close() {
        let (ch, pending, cont) = stateLock.withLock { () -> (IOBluetoothRFCOMMChannel?, IOBluetoothRFCOMMChannel?, AsyncStream<Data>.Continuation?) in
            let wasActive = _isOpen || channel != nil || pendingChannel != nil || dataContinuation != nil
            guard wasActive else { return (nil, nil, nil) }
            _isOpen = false
            _activeChannelID = nil
            let c = channel
            let p = pendingChannel
            channel = nil
            pendingChannel = nil
            delegate = nil
            let dc = dataContinuation
            dataContinuation = nil
            return (c, p, dc)
        }

        if ch != nil || pending != nil || cont != nil {
            rfLog("Closing transport")
        }

        cont?.finish()
        failAllPendingWrites(with: RFCOMMError.channelClosed)

        let closeBlock: @Sendable () -> Void = {
            if let ch = ch {
                ch.setDelegate(nil)
                ch.close()
            }
            if let pending = pending {
                pending.setDelegate(nil)
                pending.close()
            }
        }

        if ch != nil || pending != nil {
            if IOBluetoothThread.shared.isOnBluetoothThread {
                closeBlock()
            } else {
                IOBluetoothThread.shared.performAsync(closeBlock)
            }
        }
    }

    // MARK: - Private Helpers

    private static func isFatalWriteError(_ status: IOReturn) -> Bool {
        return status == kIOReturnNotOpen
            || status == kIOReturnNoDevice
            || status == kIOReturnNotAttached
            || status == kIOReturnOffline
    }

    private func handleFatalTransportError(_ status: IOReturn) {
        rfLog("❌ Fatal RFCOMM transport error \(status), tearing down transport")
        let callback = onDisconnected
        close()
        callback?()
    }

    private func handleWriteComplete(ref: UInt, status: IOReturn) {
        let continuation = continuationsLock.withLock {
            writeContinuations.removeValue(forKey: ref)
        }
        if status == kIOReturnSuccess {
            continuation?.resume()
        } else {
            continuation?.resume(throwing: RFCOMMError.writeFailed(status))
            if Self.isFatalWriteError(status) {
                handleFatalTransportError(status)
            }
        }
    }

    private func failAllPendingWrites(with error: Error) {
        let continuations = continuationsLock.withLock {
            let pending = Array(writeContinuations.values)
            writeContinuations.removeAll()
            return pending
        }
        for cont in continuations {
            cont.resume(throwing: error)
        }
    }
}

// MARK: - Thread-safe Continuation Box

private final class ContinuationBox<T>: @unchecked Sendable {
    private var continuation: CheckedContinuation<T, Error>?
    private let lock = NSLock()

    var isActive: Bool {
        lock.withLock { continuation != nil }
    }

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    @discardableResult
    func resume(returning value: T) -> Bool {
        let cont = lock.withLock { () -> CheckedContinuation<T, Error>? in
            guard let c = continuation else { return nil }
            continuation = nil
            return c
        }
        guard let cont = cont else { return false }
        cont.resume(returning: value)
        return true
    }

    @discardableResult
    func resume(throwing error: Error) -> Bool {
        let cont = lock.withLock { () -> CheckedContinuation<T, Error>? in
            guard let c = continuation else { return nil }
            continuation = nil
            return c
        }
        guard let cont = cont else { return false }
        cont.resume(throwing: error)
        return true
    }
}

private final class OpenAttemptCancelToken: @unchecked Sendable {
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
