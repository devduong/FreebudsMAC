// Tests/OFBCoreTests/OFBCoreTests.swift

import XCTest
@testable import OFBCore
@testable import OFBBluetooth

final class OFBCoreTests: XCTestCase {

    func testCRC16XModem() {
        let input = Data([0x5A, 0x00, 0x03, 0x00, 0x2B, 0x02])
        let crc = CRC16.xmodem(input)
        XCTAssertEqual(crc.count, 2)
    }

    func testHuaweiPacketEncodingDecoding() throws {
        let cmd = Data([0x2B, 0x02])
        let packet = HuaweiPacket(cmd: cmd, parametersList: [(1, Data([0x64]))])
        let encodedData = packet.toData()

        XCTAssertEqual(encodedData[0], 0x5A)
        XCTAssertEqual(encodedData[3], 0x00)

        let decoded = try HuaweiPacket.fromData(encodedData, validateChecksum: true)
        XCTAssertEqual(decoded.commandId, cmd)
        XCTAssertEqual(decoded.findParam(1), Data([0x64]))
    }

    func testDeviceRegistry() {
        XCTAssertTrue(DeviceRegistry.isSupported("HUAWEI FreeBuds Pro 3"))
        XCTAssertTrue(DeviceRegistry.isSupported("HUAWEI FreeBuds Pro 4"))
        XCTAssertTrue(DeviceRegistry.isSupported("HUAWEI FreeBuds 5i"))
        XCTAssertFalse(DeviceRegistry.isSupported("Apple AirPods Pro"))

        let driver = DeviceRegistry.createDriver(name: "HUAWEI FreeBuds Pro 3", address: "11:22:33:44:55:66")
        XCTAssertNotNil(driver)
        XCTAssertEqual(driver?.deviceAddress, "11:22:33:44:55:66")
    }

    func testRPCServerInitialization() async throws {
        let server = RPCServer()
        let manager = await DeviceManager()
        try await server.start(manager: manager, port: 19824)
        await server.stop()
    }

    func testAttachEventBusForwardsPropertyChanges() async {
        let managerBus = EventBus()
        let driver = BaseDriver(address: "11:22:33:44:55:66")
        driver.attachEventBus(managerBus)

        let (subId, stream) = await managerBus.subscribe()
        let expectation = XCTestExpectation(description: "Receive propertyChanged event on shared manager EventBus")

        let listenerTask = Task {
            for await event in stream {
                if event.kind == OfbEventKind.propertyChanged && event.group == "battery" {
                    expectation.fulfill()
                    break
                }
            }
        }

        await driver.putProperty(group: "battery", prop: nil, value: ["left": 85, "right": 90], extendGroup: true)
        await fulfillment(of: [expectation], timeout: 2.0)

        listenerTask.cancel()
        await managerBus.unsubscribe(id: subId)
    }

    func testBaseDriverStopClearsStore() async {
        let driver = BaseDriver(address: "11:22:33:44:55:66")
        await driver.putProperty(group: "battery", prop: nil, value: ["left": 80], extendGroup: true)
        let before = await driver.getProperty(group: "battery", prop: "left", fallback: nil) as? Int
        XCTAssertEqual(before, 80)

        await driver.stop()
        let after = await driver.getProperty(group: "battery", prop: "left", fallback: nil)
        XCTAssertNil(after)
    }

    func testHuaweiDriverStopResumesPendingContinuations() async {
        let driver = MockHuaweiDriver(address: "11:22:33:44:55:66")
        let req = HuaweiPacket.readRequest(cmd: Data([0x01, 0x08]), parameterTypes: [1, 2, 3])

        let sendTask = Task { () -> Bool in
            do {
                _ = try await driver.sendPackage(req, timeout: 10.0)
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }

        try? await Task.sleep(nanoseconds: 50_000_000)
        await driver.stop()

        let caughtCancel = await sendTask.value
        XCTAssertTrue(caughtCancel)
    }

    func testHuaweiDriverConcurrentSendPackageSameCommand() async throws {
        let driver = MockHuaweiDriver(address: "11:22:33:44:55:66")
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        let recvTask = Task {
            await driver.loopRecv(stream: stream)
        }

        let req1 = HuaweiPacket.readRequest(cmd: Data([0x01, 0x08]), parameterTypes: [1])
        let req2 = HuaweiPacket.readRequest(cmd: Data([0x01, 0x08]), parameterTypes: [2])

        async let res1 = driver.sendPackage(req1, timeout: 2.0)
        async let res2 = driver.sendPackage(req2, timeout: 2.0)

        try await Task.sleep(nanoseconds: 50_000_000)

        let resp1 = HuaweiPacket(cmd: Data([0x01, 0x08]), parametersList: [(1, Data([0x50]))]).toData()
        let resp2 = HuaweiPacket(cmd: Data([0x01, 0x08]), parametersList: [(1, Data([0x60]))]).toData()
        continuation.yield(resp1)
        continuation.yield(resp2)
        continuation.finish()

        let (p1, p2) = try await (res1, res2)
        XCTAssertNotNil(p1)
        XCTAssertNotNil(p2)
        let payloads = Set([p1?.findParam(1), p2?.findParam(1)].compactMap { $0 })
        XCTAssertEqual(payloads, Set([Data([0x50]), Data([0x60])]))

        recvTask.cancel()
        await driver.stop()
    }

    func testSDPDiscoveryPrioritizesSPPAndExcludesHFP() {
        let entries: [(channel: Int, name: String?, uuids: [UInt16])] = [
            (channel: 1, name: "Handsfree", uuids: [0x111E]),
            (channel: 3, name: "Headset", uuids: [0x1108]),
            (channel: 18, name: "Huawei Custom SPP", uuids: []),
            (channel: 2, name: "SerialPort", uuids: [0x1101])
        ]

        let channels = SDPDiscovery.prioritizeChannels(
            sdpEntries: entries,
            fallback: 16,
            preferredChannel: 24
        )

        XCTAssertFalse(channels.contains(1), "HFP channel 1 should be excluded")
        XCTAssertFalse(channels.contains(3), "HSP channel 3 should be excluded")
        XCTAssertEqual(channels.first, 24, "Preferred cached channel should come first")
        XCTAssertEqual(channels[1], 2, "Standard SPP UUID (0x1101) should come next")
        XCTAssertTrue(channels.contains(18))
        XCTAssertTrue(channels.contains(16))
    }

    func testXPCRecoveryGuardRateLimiting() {
        let suiteName = "pw.mmk.FreebudsMAC.XPCRecoveryGuardTest.\(UUID().uuidString)"
        guard let testDefaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let guardLimiter = XPCRecoveryGuard(
            defaults: testDefaults,
            storageKey: "test_timestamps",
            minCooldownSeconds: 10,
            maxRelaunchesInWindow: 3,
            windowSeconds: 300
        )

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertTrue(guardLimiter.canRelaunch(now: t0))
        guardLimiter.recordRelaunch(now: t0)

        // Immediate retry within 10s cooldown is blocked
        XCTAssertFalse(guardLimiter.canRelaunch(now: t0.addingTimeInterval(5)))

        // Second relaunch after 15s (e.g. double wake reset) is allowed
        let t1 = t0.addingTimeInterval(15)
        XCTAssertTrue(guardLimiter.canRelaunch(now: t1))
        guardLimiter.recordRelaunch(now: t1)

        // Third relaunch after another 15s is allowed
        let t2 = t1.addingTimeInterval(15)
        XCTAssertTrue(guardLimiter.canRelaunch(now: t2))
        guardLimiter.recordRelaunch(now: t2)

        // Fourth relaunch within 5-minute window is blocked even past cooldown
        let t3 = t2.addingTimeInterval(30)
        XCTAssertFalse(guardLimiter.canRelaunch(now: t3))

        // Allowed again once the 5-minute rolling window expires
        let t4 = t2.addingTimeInterval(305)
        XCTAssertTrue(guardLimiter.canRelaunch(now: t4))
    }

    func testHuaweiHandshakeClassification() {
        let batteryIds: Set<String> = ["battery"]
        XCTAssertEqual(
            HuaweiDriver.classifyHandshake(
                batteryResponded: true,
                infoOrPacketResponded: true,
                hasBatteryHandler: true,
                initializedIds: batteryIds
            ),
            .full(initializedIds: batteryIds)
        )

        let infoIds: Set<String> = ["info"]
        // When BatteryHandler exists but only DeviceInfo responded, classify as .partial so full channel search continues
        XCTAssertEqual(
            HuaweiDriver.classifyHandshake(
                batteryResponded: false,
                infoOrPacketResponded: true,
                hasBatteryHandler: true,
                initializedIds: infoIds
            ),
            .partial(initializedIds: infoIds)
        )

        // When driver has no BatteryHandler, DeviceInfo response is .full
        XCTAssertEqual(
            HuaweiDriver.classifyHandshake(
                batteryResponded: false,
                infoOrPacketResponded: true,
                hasBatteryHandler: false,
                initializedIds: infoIds
            ),
            .full(initializedIds: infoIds)
        )

        XCTAssertEqual(
            HuaweiDriver.classifyHandshake(
                batteryResponded: false,
                infoOrPacketResponded: false,
                hasBatteryHandler: true,
                initializedIds: []
            ),
            .failed
        )
    }
}

private final class MockHuaweiDriver: HuaweiDriver, @unchecked Sendable {
    override func writeData(_ data: Data) async throws {
        // Accept silently without touching real Bluetooth hardware
    }
}
