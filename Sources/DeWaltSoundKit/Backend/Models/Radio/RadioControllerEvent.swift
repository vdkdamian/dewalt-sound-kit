public enum RadioControllerEvent: Equatable, Sendable {
    case bluetoothAvailabilityChanged(BluetoothAvailability)
    case connectionStateChanged(RadioConnectionState)
    case discoveredRadiosChanged([DiscoveredRadio])
    case connectedRadioChanged(DiscoveredRadio?)
    case radioStateChanged(RadioState)
    case radioStateLivenessChanged(Bool)
    case errorChanged(String?)
}
