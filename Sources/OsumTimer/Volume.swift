import CoreAudio
import Foundation

/// Plays timers at a level of their own, whatever the Mac is set to.
///
/// An app's sound can only be scaled down from the Mac's volume, so a level
/// above it comes out at the Mac's own: never louder. The Mac's volume itself
/// is only read, never changed.
enum Volume {
    /// What to scale a sound by so it plays as loud as the Mac would at
    /// `level` (0…1). nil is no override: full scale, the Mac's volume.
    static func gain(for level: Double?) -> Float {
        guard let level else { return 1 }
        // An output that will not say how loud it is — some HDMI and USB ones
        // have no volume at all — is taken to be at full.
        guard let device = outputDevice(), let current = volume(of: device) else {
            return gain(level: level, current: 1)
        }
        if let wanted = decibels(level, on: device), let now = decibels(current, on: device) {
            let exact = gain(decibels: wanted, current: now)
            // Bluetooth headphones do their own volume, and the decibels given
            // for them are nominal: 25% to 10% claims a barely audible 6 dB.
            return isBluetooth(device) ? min(exact, gain(level: level, current: current)) : exact
        }
        return gain(level: level, current: current)
    }

    static func gain(decibels wanted: Double, current: Double) -> Float {
        Float(min(1, pow(10, (wanted - current) / 20)))
    }

    /// Without the device's own decibel scale: volume sliders are roughly
    /// square-law, half way sounding half as loud.
    static func gain(level: Double, current: Double) -> Float {
        guard current > level else { return 1 }
        return Float(pow(level / current, 2))
    }

    private static func outputDevice() -> AudioDeviceID? {
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return nil }
        return device
    }

    private static func isBluetooth(_ device: AudioDeviceID) -> Bool {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    private static func volume(of device: AudioDeviceID) -> Double? {
        read(kAudioDevicePropertyVolumeScalar, on: device)
    }

    private static func decibels(_ level: Double, on device: AudioDeviceID) -> Double? {
        read(kAudioDevicePropertyVolumeScalarToDecibels, on: device, passing: Float32(level))
    }

    /// Some devices have one volume, others only one per channel; the first
    /// channel speaks for both.
    private static func read(_ selector: AudioObjectPropertySelector, on device: AudioDeviceID, passing input: Float32 = 0) -> Double? {
        for element: AudioObjectPropertyElement in [kAudioObjectPropertyElementMain, 1] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioDevicePropertyScopeOutput, mElement: element
            )
            var value = input
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectHasProperty(device, &address),
               AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr, value.isFinite {
                return Double(value)
            }
        }
        return nil
    }
}
