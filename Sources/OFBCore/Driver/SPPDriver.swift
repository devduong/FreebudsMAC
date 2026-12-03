// OFBCore/Driver/SPPDriver.swift

import Foundation
import OFBBluetooth

open class SPPDriver: BaseDriver, @unchecked Sendable {
    public var sppServicePort: Int = 16
    public var sppConnectDelay: TimeInterval = 0

    private let transportLock = NSLock()
    internal var transport: RFCOMMTransport?
    internal var recvTask: Task<Void, Never>?

    public override init(address: String) {
        super.init(address: address)
    }

    open override func start() async throws {
        let newTransport = RFCOMMTransport()
        let stream = try await newTransport.open(
            address: deviceAddress,
            channel: sppServicePort,
            connectDelay: sppConnectDelay
        )
        attachTransport(newTransport, stream: stream)

        try await super.start()
    }

    open override func stop() async {
        await super.stop()
        detachTransport()
    }

    internal func attachTransport(_ newTransport: RFCOMMTransport, stream: AsyncStream<Data>) {
        newTransport.onDisconnected = { [weak self] in
            self?.handleTransportClosed()
        }
        let oldTransport: RFCOMMTransport? = transportLock.withLock {
            let old = transport
            recvTask?.cancel()
            transport = newTransport
            recvTask = Task { [weak self] in
                await self?.loopRecv(stream: stream)
            }
            return old
        }
        oldTransport?.onDisconnected = nil
        oldTransport?.close()
    }

    internal func detachTransport() {
        let (oldTransport, oldRecvTask) = transportLock.withLock { () -> (RFCOMMTransport?, Task<Void, Never>?) in
            let t = transport
            let r = recvTask
            transport = nil
            recvTask = nil
            return (t, r)
        }
        oldRecvTask?.cancel()
        oldTransport?.onDisconnected = nil
        oldTransport?.close()
    }

    open func handleTransportClosed() {
        let oldRecvTask = transportLock.withLock { () -> Task<Void, Never>? in
            let r = recvTask
            transport?.onDisconnected = nil
            transport = nil
            recvTask = nil
            return r
        }
        oldRecvTask?.cancel()
        onTransportDisconnected?()
    }

    open override func healthy() -> Bool {
        let isOpen = transportLock.withLock {
            (transport?.isOpen ?? false) && !(recvTask?.isCancelled ?? true)
        }
        return super.healthy() && isOpen
    }

    open func writeData(_ data: Data) async throws {
        let activeTransport = transportLock.withLock { transport }
        guard let activeTransport = activeTransport, activeTransport.isOpen else {
            throw NSError(domain: "OFBCore", code: 500, userInfo: [NSLocalizedDescriptionKey: "SPP transport is not connected"])
        }
        try await activeTransport.write(data)
    }

    open func loopRecv(stream: AsyncStream<Data>) async {
        for await _ in stream {
            if Task.isCancelled { break }
        }
    }
}
