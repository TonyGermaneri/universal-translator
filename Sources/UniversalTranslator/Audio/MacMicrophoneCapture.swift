#if os(macOS)
import Accelerate
import AVFoundation
import CoreAudio

/// An input-only session. Its device and clock are independent of the Mac's audio output.
actor MacMicrophoneCapture {
    private let preferredUID: String
    private let samples: MicrophoneSamples
    private let report: @MainActor @Sendable (String?) -> Void
    private var session: AVCaptureSession?
    private var deviceUID: String?
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var errorObserver: NSObjectProtocol?
    private var generation = 0
    private static let routeProperties = [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices]

    init(preferredUID: String, onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
         report: @escaping @MainActor @Sendable (String?) -> Void) {
        self.preferredUID = preferredUID
        self.samples = MicrophoneSamples(onBuffer: onBuffer)
        self.report = report
    }

    private var selectedDevice: AVCaptureDevice? {
        if !preferredUID.isEmpty, let device = AVCaptureDevice(uniqueID: preferredUID),
           device.isConnected, device.hasMediaType(.audio) { return device }
        return AVCaptureDevice.default(for: .audio)
    }

    func start() throws {
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { await self?.routeChanged() }
        }
        deviceListener = listener
        for selector in Self.routeProperties {
            var address = Self.address(selector)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
        }
        do { try connect(selectedDevice) } catch { stop(); throw error }
    }

    func stop() {
        if let listener = deviceListener {
            deviceListener = nil
            for selector in Self.routeProperties {
                var address = Self.address(selector)
                AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
            }
        }
        disconnect()
        deviceUID = nil
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private func routeChanged() async {
        guard deviceListener != nil else { return }
        let next = selectedDevice
        guard next?.uniqueID != deviceUID else { return }
        do { try connect(next); await report(nil) } catch { await report(error.localizedDescription) }
    }

    private func disconnect() {
        generation += 1
        if let errorObserver { NotificationCenter.default.removeObserver(errorObserver) }
        errorObserver = nil
        (session?.outputs.first as? AVCaptureAudioDataOutput)?.setSampleBufferDelegate(nil, queue: nil)
        session?.stopRunning()
        samples.queue.sync {}
        session = nil
    }

    private func connect(_ device: AVCaptureDevice?) throws {
        disconnect()
        deviceUID = device?.uniqueID
        guard let device else { throw AudioCapture.CaptureError.noInput }
        let input = try AVCaptureDeviceInput(device: device)
        let capture = AVCaptureSession()
        let output = AVCaptureAudioDataOutput()
        guard capture.canAddInput(input) else { throw AudioCapture.CaptureError.noInput }
        capture.addInput(input)
        guard capture.canAddOutput(output) else { throw AudioCapture.CaptureError.noInput }
        capture.addOutput(output)
        // Preserve the native rate and every input channel, including the separate jacks on USB interfaces.
        output.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true,
                                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: true]
        output.setSampleBufferDelegate(samples, queue: samples.queue)
        session = capture
        let generation = self.generation
        errorObserver = NotificationCenter.default.addObserver(forName: AVCaptureSession.runtimeErrorNotification,
                                                              object: capture, queue: nil) { [weak self] note in
            let message = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription
            Task { await self?.captureFailed(generation, message: message) }
        }
        capture.startRunning()
        guard capture.isRunning else { throw AudioCapture.CaptureError.cannotStart(device.localizedName) }
    }

    private func captureFailed(_ generation: Int, message: String?) async {
        guard self.generation == generation, session != nil else { return }
        if selectedDevice?.uniqueID != deviceUID { await routeChanged(); return }
        await report(message ?? "Microphone capture stopped.")
    }
}

/// Sends the strongest input channel to both recognition and metering. A single plugged-in mic should retain
/// its level even when the interface exposes many other, silent channels.
final class MicrophoneSamples: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    let queue = DispatchQueue(label: "microphone.samples", qos: .userInitiated)
    private let onBuffer: @Sendable (AVAudioPCMBuffer) -> Void

    init(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) { self.onBuffer = onBuffer }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        if let buffer = Self.mono(sample) { onBuffer(buffer) }
    }

    static func mono(_ sample: CMSampleBuffer) -> AVAudioPCMBuffer? {
        let frames = sample.numSamples
        guard frames > 0, let asbd = sample.formatDescription?.audioStreamBasicDescription,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              asbd.mBitsPerChannel == 32, asbd.mSampleRate > 0,
              let format = AVAudioFormat(standardFormatWithSampleRate: asbd.mSampleRate, channels: 1),
              let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let destination = mono.floatChannelData?[0] else { return nil }
        let copied = try? sample.withAudioBufferList { buffers, _ -> Bool in
            var strongest: (samples: UnsafePointer<Float>, stride: Int)?
            var maxPower: Float = -1
            for buffer in buffers {
                let stride = Int(buffer.mNumberChannels)
                guard stride > 0, frames <= Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride / stride,
                      let data = buffer.mData else { return false }
                let samples = UnsafePointer(data.assumingMemoryBound(to: Float.self))
                if asbd.mChannelsPerFrame == 1 { strongest = (samples, 1); break }
                for channel in 0..<stride {
                    let first = samples.advanced(by: channel)
                    var power: Float = 0
                    vDSP_svesq(first, stride, &power, vDSP_Length(frames))
                    if power > maxPower {
                        maxPower = power
                        strongest = (first, stride)
                    }
                }
            }
            guard let strongest else { return false }
            if strongest.stride == 1 {
                destination.update(from: strongest.samples, count: frames)
            } else {
                for frame in 0..<frames { destination[frame] = strongest.samples[frame * strongest.stride] }
            }
            return true
        }
        guard copied == true else { return nil }
        mono.frameLength = AVAudioFrameCount(frames)
        return mono
    }
}
#endif
