# DeWalt Sound Kit

[![Linux CI](https://github.com/vdkdamian/dewalt-sound-kit/actions/workflows/linux.yml/badge.svg?branch=main)](https://github.com/vdkdamian/dewalt-sound-kit/actions/workflows/linux.yml)
![Linux x86-64 and ARM64](https://img.shields.io/badge/Linux-x86--64%20%7C%20ARM64-FCC624?logo=linux&logoColor=black)

`DeWaltSoundKit` is a Swift 6 library for discovering, authorizing and controlling compatible
DeWalt radios over Bluetooth Low Energy.

The public API is the same on Apple platforms and Linux:

```swift
import DeWaltSoundKit
```

The package does not depend on Vapor and can be used by command-line tools, long-running services,
Apple applications or another Swift package.

## Supported platforms

- iOS 17 or later and macOS 14 or later through CoreBluetooth.
- Linux x86-64 through BlueZ and its system D-Bus API.
- Linux ARM64, including Raspberry Pi Zero 2 W running 64-bit Raspberry Pi OS Lite, through BlueZ.

32-bit Raspberry Pi systems and ARMv6 are not supported.

## Architecture

`RadioBluetoothController` owns all shared behavior: the radio protocol, authorization handshake,
state updates, serialized writes, cancellation, discovery timeouts and bounded exponential
reconnection. A small internal transport interface supplies only BLE discovery, connection, GATT
write and notification operations.

- Apple uses CoreBluetooth.
- Linux uses BlueZ over D-Bus through
  [`wendylabsinc/dbus`](https://github.com/wendylabsinc/dbus), pinned to 0.4.1.

The D-Bus dependency is Linux-only. It is pure Swift, supports Swift 6 concurrency and signal
delivery through `AsyncStream`, and uses SwiftNIO rather than blocking a thread or a server event
loop. The package does not implement Bluetooth or the D-Bus wire protocol itself.

`RadioServer` controls a radio through the DeWalt Sound Server. `RemoteAccess` holds the end-to-end
encryption that the app and the server use when they communicate through a relay.

## Building

On macOS:

```bash
swift build
swift test
```

On 64-bit Raspberry Pi OS or another supported Linux distribution:

```bash
sudo apt update
sudo apt install bluez dbus
sudo systemctl enable --now bluetooth

swift build -c release
swift test
```

No BlueZ development headers are needed: the Linux backend talks to `bluetoothd` through the
system D-Bus socket.

Check that the adapter is visible and powered:

```bash
bluetoothctl show
sudo rfkill unblock bluetooth
```

BlueZ's standard system-bus policy normally permits local clients to call the required APIs. Run
the service as its own unprivileged user; do not run it as root merely for Bluetooth access. If a
hardened image supplies a custom D-Bus policy, allow that user to call `org.bluez.Adapter1`,
`org.bluez.Device1` and `org.bluez.GattCharacteristic1` on the `org.bluez` service.

On Linux, authorization codes are stored as a mode-`0600` JSON file under
`$XDG_STATE_HOME/dewalt-sound-kit`, or `~/.local/state/dewalt-sound-kit` when `XDG_STATE_HOME` is
unset. Set `DEWALT_SOUND_KIT_STATE_DIRECTORY` to choose a service-owned state directory. Apple
platforms continue to use Keychain.

## Minimal discovery and connection example

`RadioBluetoothController` is `@MainActor` and observable. A UI or service can observe its public
state properties; this small command-line example simply allows a fixed discovery window:

```swift
import DeWaltSoundKit
import Foundation

@main
struct DiscoverRadio {
    @MainActor
    static func main() async throws {
        let radio = RadioBluetoothController()

        // BlueZ/CoreBluetooth initialization reports availability asynchronously.
        try await Task.sleep(for: .seconds(1))
        try radio.startScanning()
        try await Task.sleep(for: .seconds(8))
        radio.stopScanning()

        guard let discovered = radio.discoveredRadios.first else {
            print("No compatible DeWalt radio found")
            return
        }

        try await radio.connect(to: discovered.id)
        if radio.connectionState == .authorizationCodeRequired {
            print("Enter the four-digit code shown by the radio:")
            guard let code = readLine() else { return }
            try await radio.submitAuthorizationCode(code)
        }

        try await radio.requestCurrentState()
        print("Connected to \(discovered.name)")
    }
}
```

Public commands include source selection, volume and equalizer changes, FM/DAB tuning, favorites,
state requests and radio metadata. Command encoding and response decoding are shared across all
platforms.

## Connection behavior

- Discovery results are deduplicated by stable platform identifier.
- Manual discovery ends after 30 seconds; automatic reconnect scans use 15-second windows.
- Unexpected disconnects retry with bounded exponential delays up to 30 seconds.
- A saved PIN that the radio leaves unanswered is sent again three times. If the radio stays silent,
  the link is restarted. A PIN that the radio rejects is reported and not repeated.
- Explicit `disconnect()` cancels pending work and suppresses reconnect for that controller
  instance.
- Adapter power loss cancels the current session. Reconnect resumes when the adapter becomes
  available again, unless the caller explicitly disconnected.
- BLE events use bounded queues and writes are serialized.

The package does not claim exclusive radio ownership. BlueZ and the BLE peripheral decide whether
another client can connect; no permanent lock is created by this library.

## Raspberry Pi Zero 2 W manual test procedure

These steps require a physical supported radio and have not been performed as part of the automated
test suite.

1. Install 64-bit Raspberry Pi OS Lite, Swift 6, `bluez` and `dbus`; enable `bluetooth.service`.
2. Run `bluetoothctl show` and confirm the onboard controller is powered.
3. Build and run the minimal example above. Confirm the radio appears once during discovery.
4. Connect, enter the displayed four-digit application authorization code, and confirm initial
   `RadioState` values arrive.
5. Call `setVolume`, `setSource` or another reversible command and verify the physical radio.
6. Change the radio locally and confirm notification-driven state updates are reflected.
7. Stop `bluetooth.service` or power off the radio, confirm disconnection, then restore it and
   confirm automatic reconnection without entering the code again.
8. Leave the process running for several hours. Sample resident memory with
   `ps -o pid,rss,etime,command -p <pid>` and verify it stabilizes rather than growing continually.
9. Call `disconnect()` and verify no new connection attempt occurs.

## Known limitations

> [!NOTE]
> This section documents known limitations only.  
> Bugs are tracked separately in the **GitHub Issues** section.

- Physical DeWalt hardware behavior has not yet been validated on Raspberry Pi.
- The existing radio protocol only writes commands and receives state indications, so the Linux
  backend does not expose an otherwise-unused public characteristic-read API.
- Bluetooth adapters using a vendor-specific D-Bus policy may require a local policy adjustment.
- A radio that intentionally rotates its BLE address may appear with a new public identifier on
  Linux and require authorization again.

## Continuous integration

The Linux workflow runs all hardware-independent tests natively on both GitHub-hosted x86-64 and
ARM64 Ubuntu runners. This validates the ARM64 compiler path independently from x86-64; it is not a
substitute for Raspberry Pi Bluetooth hardware testing. The workflow uses each runner image's
preinstalled Swift toolchain and fails before building unless the runner architecture, Swift major
version and compiler target all match the expected Swift 6 Linux environment.

