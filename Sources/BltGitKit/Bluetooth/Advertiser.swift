import Foundation
import CoreBluetooth

/// Publishes the bltgit service and an L2CAP channel, and hands each incoming
/// channel to its delegate.
public final class Advertiser: NSObject, CBPeripheralManagerDelegate {

    private var peripheralManager: CBPeripheralManager!
    private var isReady = false
    private var shouldAdvertise = false
    private var publishedPSM: CBL2CAPPSM?

    /// Called on the main thread for each channel a peer opens.
    public var onChannelOpened: ((CBL2CAPChannel) -> Void)?
    /// Called on the main thread when something goes wrong.
    public var onError: ((Error) -> Void)?
    /// Called once the service is published and advertising has started.
    public var onReady: (() -> Void)?

    public override init() {
        super.init()
        // `showPowerAlert: false` keeps a CLI from popping a system dialog; the
        // state callback reports the problem as an error message instead.
        peripheralManager = CBPeripheralManager(
            delegate: self,
            queue: nil,
            options: [CBPeripheralManagerOptionShowPowerAlertKey: false])
    }

    public func startAdvertising() {
        shouldAdvertise = true
        if isReady { publishChannel() }
    }

    public func stopAdvertising() {
        shouldAdvertise = false
        peripheralManager.stopAdvertising()
        peripheralManager.removeAllServices()
        if let publishedPSM {
            peripheralManager.unpublishL2CAPChannel(publishedPSM)
        }
        publishedPSM = nil
    }

    // MARK: - Setup steps

    private func publishChannel() {
        guard peripheralManager.state == .poweredOn else { return }
        // `withEncryption: true` requires a link-layer-encrypted connection, so
        // the pairing secret exchanged over the channel is not sent in clear.
        peripheralManager.publishL2CAPChannel(withEncryption: true)
    }

    private func publishService() {
        guard let publishedPSM else { return }

        var littleEndianPSM = CFSwapInt16HostToLittle(publishedPSM)
        let psmData = Data(bytes: &littleEndianPSM, count: MemoryLayout<UInt16>.size)

        let characteristic = CBMutableCharacteristic(
            type: BluetoothIDs.psmCharacteristic,
            properties: [.read],
            value: psmData,
            permissions: [.readable])

        let service = CBMutableService(type: BluetoothIDs.service, primary: true)
        service.characteristics = [characteristic]
        peripheralManager.add(service)
    }

    // MARK: - CBPeripheralManagerDelegate

    public func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        if let error = bluetoothError(for: peripheral.state) {
            isReady = false
            // `.unknown` is the state every manager starts in, before the first
            // real update; reporting it as a failure would make every run print
            // an error it then recovers from.
            if peripheral.state != .unknown && peripheral.state != .resetting {
                onError?(error)
            }
            return
        }

        isReady = true
        if shouldAdvertise { publishChannel() }
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager,
                                  didPublishL2CAPChannel PSM: CBL2CAPPSM,
                                  error: Error?) {
        if let error {
            onError?(error)
            return
        }
        publishedPSM = PSM
        publishService()
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager,
                                  didAdd service: CBService,
                                  error: Error?) {
        if let error {
            onError?(error)
            return
        }
        peripheralManager.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [BluetoothIDs.service],
            CBAdvertisementDataLocalNameKey: BluetoothIDs.localName,
        ])
    }

    public func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager,
                                                     error: Error?) {
        if let error {
            onError?(error)
            return
        }
        onReady?()
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager,
                                  didOpen channel: CBL2CAPChannel?,
                                  error: Error?) {
        if let error {
            onError?(error)
            return
        }
        guard let channel else {
            onError?(BltGitError.channelUnavailable(reason: "the peer opened an empty channel"))
            return
        }
        onChannelOpened?(channel)
    }
}
