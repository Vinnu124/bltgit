import Foundation
import CoreBluetooth

/// Wraps an accepted L2CAP channel in a ``StreamBridge``.
public enum L2CAPServer {
    public static func bridge(for channel: CBL2CAPChannel) -> StreamBridge {
        let bridge = StreamBridge(inputStream: channel.inputStream,
                                  outputStream: channel.outputStream,
                                  channel: channel)
        bridge.start()
        return bridge
    }
}

/// Matches a device by name (case-insensitive) or by its UUID string.
public func matchesDeviceIdentity(name: String, identifier: String, query: String) -> Bool {
    let normalized = query.lowercased()
    return name.lowercased() == normalized || identifier.lowercased() == normalized
}

public func matchesDiscoveredDevice(_ device: DiscoveredDevice, query: String) -> Bool {
    matchesDeviceIdentity(name: device.name,
                          identifier: device.peripheral.identifier.uuidString,
                          query: query)
}

public func resolveDiscoveredDevice(from devices: [DiscoveredDevice],
                                    matching query: String) -> DiscoveredDevice? {
    devices.first { matchesDiscoveredDevice($0, query: query) }
}
