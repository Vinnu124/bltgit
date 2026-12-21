import Foundation
import CoreBluetooth

/// The identifiers and names bltgit advertises itself under.
public enum BluetoothIDs {

    /// UUID string of the GATT service a bltgit server publishes.
    public static let serviceUUIDString = "A1B2C3D4-E5F6-4A5B-8C9D-0E1F2A3B4C5D"

    /// UUID string of the characteristic holding the L2CAP PSM.
    public static let psmCharacteristicUUIDString = "A1B2C3D4-E5F6-4A5B-8C9D-0E1F2A3B4C5E"

    /// The GATT service a bltgit server publishes.
    ///
    /// Built on each access rather than held in a `static let`: `CBUUID` is a
    /// non-`Sendable` Objective-C class, so a shared instance is a mutable
    /// global as far as Swift 6 is concerned. Constructing one is cheap.
    public static var service: CBUUID { CBUUID(string: serviceUUIDString) }

    /// Characteristic holding the L2CAP PSM, little-endian UInt16.
    public static var psmCharacteristic: CBUUID { CBUUID(string: psmCharacteristicUUIDString) }

    /// The name this Mac advertises.
    ///
    /// The first version hardcoded this to the literal string `"bltgit"`, so
    /// every serving Mac in range appeared under the same name and
    /// `bltgit pull <name>` could not tell them apart — it picked whichever
    /// matched first. Using the host name makes `bltgit discover` output
    /// meaningful.
    ///
    /// A BLE advertisement carries 31 bytes, 18 of which go on a 128-bit service
    /// UUID, so a long name does not fit in the advertisement packet. macOS puts
    /// the remainder in the scan response, but the name is trimmed here anyway
    /// so what a peer sees is predictable.
    public static var localName: String {
        let host = ProcessInfo.processInfo.hostName
            .replacingOccurrences(of: ".local", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let name = host.isEmpty ? "bltgit" : host
        return String(name.prefix(22))
    }
}

/// Human-readable form of a CoreBluetooth manager state, for error messages.
public func describeBluetoothState(_ state: CBManagerState) -> String {
    switch state {
    case .unknown:      return "unknown"
    case .resetting:    return "resetting"
    case .unsupported:  return "unsupported"
    case .unauthorized: return "unauthorized"
    case .poweredOff:   return "powered off"
    case .poweredOn:    return "powered on"
    @unknown default:   return "unrecognised (\(state.rawValue))"
    }
}

/// Maps a manager state to the error that describes why it is unusable.
func bluetoothError(for state: CBManagerState) -> BltGitError? {
    switch state {
    case .poweredOn:    return nil
    case .poweredOff:   return .bluetoothPoweredOff
    case .unauthorized: return .bluetoothUnauthorized
    case .unsupported:  return .bluetoothUnsupported
    default:            return .bluetoothUnavailable(state: describeBluetoothState(state))
    }
}
