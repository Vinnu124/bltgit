import Foundation
import CoreBluetooth

/// Connects to a discovered bltgit server and opens an L2CAP channel to it.
public final class L2CAPClient: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {

    /// How long to wait for the whole connect → discover → open sequence.
    public static let defaultTimeout: TimeInterval = 20

    private var centralManager: CBCentralManager!
    private var targetPeripheral: CBPeripheral?
    private let timeout: TimeInterval

    private let lock = NSLock()
    private var continuation: CheckedContinuation<StreamBridge, Error>?
    private var deviceName = ""

    public init(timeout: TimeInterval = L2CAPClient.defaultTimeout) {
        self.timeout = timeout
        super.init()
        centralManager = CBCentralManager(
            delegate: self,
            queue: nil,
            options: [CBCentralManagerOptionShowPowerAlertKey: false])
    }

    /// Opens a channel to `device`.
    public func connect(to device: DiscoveredDevice) async throws -> StreamBridge {
        lock.withLock { deviceName = device.name }

        for _ in 0..<30 {
            if centralManager.state != .unknown { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if let error = bluetoothError(for: centralManager.state) { throw error }

        // The peripheral must be re-fetched through *this* manager: a
        // CBPeripheral belongs to the manager that discovered it, and connecting
        // to one owned by the Scanner's manager does nothing.
        guard let peripheral = centralManager
            .retrievePeripherals(withIdentifiers: [device.peripheral.identifier])
            .first
        else {
            throw BltGitError.connectionFailed(
                reason: "could not re-acquire \(device.name) for connection")
        }

        targetPeripheral = peripheral
        peripheral.delegate = self

        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock { self.continuation = continuation }
            centralManager.connect(peripheral, options: nil)

            // CoreBluetooth delivers callbacks for this peripheral on the main
            // thread, which is what makes passing it to a @MainActor task sound.
            nonisolated(unsafe) let peripheralRef = peripheral
            let name = device.name
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(self.timeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                if self.finish(with: .failure(BltGitError.connectionTimedOut(name: name))) {
                    self.centralManager.cancelPeripheralConnection(peripheralRef)
                }
            }
        }
    }

    /// Completes the connect exactly once.
    ///
    /// - Returns: whether this call was the one that completed it. Each delegate
    ///   callback used to resume `continuation` and then set it to `nil`
    ///   separately, with no synchronisation, so two callbacks arriving close
    ///   together could resume the same continuation twice — which traps.
    @discardableResult
    private func finish(with result: Result<StreamBridge, Error>) -> Bool {
        let waiting: CheckedContinuation<StreamBridge, Error>? = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        guard let waiting else { return false }
        waiting.resume(with: result)
        return true
    }

    // MARK: - CBCentralManagerDelegate

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if let error = bluetoothError(for: central.state),
           central.state != .unknown, central.state != .resetting {
            finish(with: .failure(error))
        }
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([BluetoothIDs.service])
    }

    public func centralManager(_ central: CBCentralManager,
                               didFailToConnect peripheral: CBPeripheral,
                               error: Error?) {
        finish(with: .failure(error ?? BltGitError.connectionFailed(
            reason: "the peer refused the connection")))
    }

    public func centralManager(_ central: CBCentralManager,
                               didDisconnectPeripheral peripheral: CBPeripheral,
                               error: Error?) {
        // Only matters if we were still waiting for the channel; once the bridge
        // is handed over, the disconnect surfaces through the stream instead.
        finish(with: .failure(error ?? BltGitError.connectionFailed(
            reason: "the peer disconnected before the channel opened")))
    }

    // MARK: - CBPeripheralDelegate

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            finish(with: .failure(error))
            return
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == BluetoothIDs.service }) else {
            finish(with: .failure(BltGitError.connectionFailed(
                reason: "the peer does not publish the bltgit service")))
            return
        }
        peripheral.discoverCharacteristics([BluetoothIDs.psmCharacteristic], for: service)
    }

    public func peripheral(_ peripheral: CBPeripheral,
                           didDiscoverCharacteristicsFor service: CBService,
                           error: Error?) {
        if let error {
            finish(with: .failure(error))
            return
        }
        guard let characteristic = service.characteristics?
            .first(where: { $0.uuid == BluetoothIDs.psmCharacteristic })
        else {
            finish(with: .failure(BltGitError.channelUnavailable(
                reason: "the peer does not expose a PSM")))
            return
        }
        peripheral.readValue(for: characteristic)
    }

    public func peripheral(_ peripheral: CBPeripheral,
                           didUpdateValueFor characteristic: CBCharacteristic,
                           error: Error?) {
        if let error {
            finish(with: .failure(error))
            return
        }
        guard let value = characteristic.value,
              value.count >= MemoryLayout<UInt16>.size
        else {
            finish(with: .failure(BltGitError.channelUnavailable(
                reason: "the peer published an unreadable PSM")))
            return
        }

        // Read byte by byte: `withUnsafeBytes { loadUnaligned }` on a Data that
        // is not contiguous does not reliably see the bytes you expect.
        let psm = UInt16(value[value.startIndex]) | UInt16(value[value.startIndex + 1]) << 8
        peripheral.openL2CAPChannel(CBL2CAPPSM(psm))
    }

    public func peripheral(_ peripheral: CBPeripheral,
                           didOpen channel: CBL2CAPChannel?,
                           error: Error?) {
        if let error {
            finish(with: .failure(error))
            return
        }
        guard let channel else {
            finish(with: .failure(BltGitError.channelUnavailable(
                reason: "the peer opened an empty channel")))
            return
        }

        let bridge = StreamBridge(inputStream: channel.inputStream,
                                  outputStream: channel.outputStream,
                                  channel: channel)
        bridge.start()
        finish(with: .success(bridge))
    }
}
