import Foundation
import CoreBluetooth

/// A bltgit server seen during a scan.
///
/// `CBPeripheral` is an Objective-C class touched only on the main thread, in
/// CoreBluetooth's delegate callbacks, which is what makes `@unchecked` sound here.
public struct DiscoveredDevice: @unchecked Sendable {
    public let name: String
    public let peripheral: CBPeripheral
    public let rssi: Int

    public var identifier: UUID { peripheral.identifier }

    public init(name: String, peripheral: CBPeripheral, rssi: Int) {
        self.name = name
        self.peripheral = peripheral
        self.rssi = rssi
    }
}

/// Scans for nearby machines advertising the bltgit service.
public final class Scanner: NSObject, CBCentralManagerDelegate, @unchecked Sendable {

    private var centralManager: CBCentralManager!
    private let lock = NSLock()
    private var discovered: [UUID: DiscoveredDevice] = [:]
    private var continuation: CheckedContinuation<[DiscoveredDevice], Error>?
    private var wantsToScan = false
    private var hasFinished = false

    public override init() {
        super.init()
        centralManager = CBCentralManager(
            delegate: self,
            queue: nil,
            options: [CBCentralManagerOptionShowPowerAlertKey: false])
    }

    /// Scans for `timeout` seconds and returns everything found, strongest
    /// signal first.
    ///
    /// - Parameter stopAfterFinding: return as soon as a device matching this
    ///   query appears, instead of waiting out the full timeout. Lets the
    ///   commands that target one device connect quickly rather than always
    ///   pausing for the whole scan window.
    public func scan(timeout: TimeInterval = 10.0,
                     stopAfterFinding query: String? = nil) async throws -> [DiscoveredDevice] {
        lock.withLock {
            wantsToScan = true
            hasFinished = false
            discovered.removeAll()
            matchQuery = query
        }

        // A manager reports `.unknown` until its first state callback, so an
        // immediate check here cannot conclude anything; wait briefly for a real
        // state before deciding Bluetooth is unusable.
        for _ in 0..<30 {
            if centralManager.state != .unknown { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if let error = bluetoothError(for: centralManager.state) { throw error }

        startScanning()

        return try await withCheckedThrowingContinuation { continuation in
            let alreadyMatched: [DiscoveredDevice]? = lock.withLock {
                if let query, let match = discovered.values.first(where: {
                    matchesDiscoveredDevice($0, query: query)
                }) {
                    hasFinished = true
                    return [match]
                }
                self.continuation = continuation
                return nil
            }

            if let alreadyMatched {
                centralManager.stopScan()
                continuation.resume(returning: alreadyMatched)
                return
            }

            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self.finish(with: .success(self.sortedResults()))
            }
        }
    }

    private func startScanning() {
        guard centralManager.state == .poweredOn else { return }
        centralManager.scanForPeripherals(withServices: [BluetoothIDs.service], options: nil)
    }

    /// The device the caller is waiting for, if the scan can stop early.
    /// Guarded by `lock`.
    private var matchQuery: String?

    private func sortedResults() -> [DiscoveredDevice] {
        lock.withLock { Array(discovered.values) }.sorted { $0.rssi > $1.rssi }
    }

    /// Completes the scan exactly once.
    private func finish(with result: Result<[DiscoveredDevice], Error>) {
        let continuation: CheckedContinuation<[DiscoveredDevice], Error>? = lock.withLock {
            guard !hasFinished else { return nil }
            hasFinished = true
            let waiting = self.continuation
            self.continuation = nil
            return waiting
        }
        guard let continuation else { return }
        centralManager.stopScan()
        continuation.resume(with: result)
    }

    // MARK: - CBCentralManagerDelegate

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if let error = bluetoothError(for: central.state) {
            guard central.state != .unknown && central.state != .resetting else { return }
            finish(with: .failure(error))
            return
        }
        let shouldStart = lock.withLock { wantsToScan && !hasFinished }
        if shouldStart { startScanning() }
    }

    public func centralManager(_ central: CBCentralManager,
                               didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any],
                               rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? peripheral.name
            ?? "Unknown Device"
        let device = DiscoveredDevice(name: name, peripheral: peripheral, rssi: RSSI.intValue)

        let matched: Bool = lock.withLock {
            discovered[peripheral.identifier] = device
            guard let matchQuery else { return false }
            return matchesDiscoveredDevice(device, query: matchQuery)
        }
        if matched { finish(with: .success([device])) }
    }
}
