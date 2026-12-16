import CoreAudio
import Foundation

/// With a standard Float32 USB or built-in mic we can consume the device's
/// existing input buffers directly. No output graph or per-press format negotiation.
/// Creation registers a callback only. Hardware I/O runs strictly between start and stop.
final class DeviceCapture {
    private let device: AudioDeviceID
    private var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamFormat,
        mScope: kAudioDevicePropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
    private let formatChanged: AudioObjectPropertyListenerBlock
    private var proc: AudioDeviceIOProcID?
    let sampleRate: Double
    let store: SampleStore
    private(set) var running = false

    private static func inputRate(_ device: AudioDeviceID) -> Double? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioDevicePropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: format))
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &format) == noErr,
              format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              format.mBitsPerChannel == 32, format.mChannelsPerFrame > 0,
              (8_000...192_000).contains(format.mSampleRate) else { return nil }
        return format.mSampleRate
    }

    init?(_ input: InputDevice, dropAudio: Bool) {
        guard input.transport == .usb || input.transport == .builtIn,
              let rate = Self.inputRate(input.id) else { return nil }
        device = input.id
        sampleRate = rate
        let store = SampleStore(capacity: Int(rate * AudioRecorder.maximumSeconds))
        self.store = store
        formatChanged = { _, _ in store.interrupt() }
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { _, input, time, _, _ in
            guard !dropAudio, !store.interrupted, input.pointee.mNumberBuffers > 0 else { return }
            let first = input.pointee.mBuffers
            let channels = Int(first.mNumberChannels)
            guard channels > 0, let data = first.mData else { return }
            let frames = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * channels)
            if time.pointee.mFlags.contains(.sampleTimeValid) {
                store.noteSampleTime(time.pointee.mSampleTime, frames: frames)
            }
            store.append(data.assumingMemoryBound(to: Float.self), frames: frames, stride: channels)
        }
        guard status == noErr, proc != nil,
              AudioObjectAddPropertyListenerBlock(device, &address, nil, formatChanged) == noErr else { return nil }
    }

    var formatIsCurrent: Bool { !store.interrupted && Self.inputRate(device) == sampleRate }

    func start() -> Bool {
        guard let proc, formatIsCurrent else { return false }
        store.reset()
        running = AudioDeviceStart(device, proc) == noErr
        return running
    }

    func stop() {
        guard running, let proc else { return }
        if AudioDeviceStop(device, proc) != noErr {
            // An unplugged device may reject stop. Never reuse its callback or store.
            store.interrupt()
            AudioDeviceDestroyIOProcID(device, proc)
            self.proc = nil
        }
        running = false
    }

    deinit {
        AudioObjectRemovePropertyListenerBlock(device, &address, nil, formatChanged)
        stop()
        if let proc { AudioDeviceDestroyIOProcID(device, proc) }
    }
}
