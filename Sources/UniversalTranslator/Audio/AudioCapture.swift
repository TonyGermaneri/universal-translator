import AVFoundation
import os
import TranslatorCore

struct AudioInputDevice: Identifiable, Hashable {
    var id: String { uid }
    let uid: String
    let name: String
}

enum AudioDevices {
    static func inputDevices() -> [AudioInputDevice] {
        #if os(macOS)
        return AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio,
                                                position: .unspecified).devices.map {
            AudioInputDevice(uid: $0.uniqueID, name: $0.localizedName)
        }
        #else
        return (AVAudioSession.sharedInstance().availableInputs ?? []).map { AudioInputDevice(uid: $0.uid, name: $0.portName) }
        #endif
    }
}

/// Converts captured buffers to the format a consumer needs (e.g. 16 kHz mono for speech models).
final class BufferConverter: @unchecked Sendable {
    enum ConversionError: Error { case cannotCreateConverter, failed(NSError?) }

    private var converter: AVAudioConverter?

    func convert(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        if buffer.format == format { return buffer }
        if converter == nil || converter?.inputFormat != buffer.format || converter?.outputFormat != format {
            converter = AVAudioConverter(from: buffer.format, to: format)
            converter?.primeMethod = .none
            if format.channelCount < buffer.format.channelCount { converter?.downmix = true }
        }
        guard let converter else { throw ConversionError.cannotCreateConverter }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 16
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            throw ConversionError.cannotCreateConverter
        }
        var error: NSError?
        var consumed = false
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        if status == .error { throw ConversionError.failed(error) }
        return output
    }
}

/// Captures a microphone or the audio other apps are playing.
@MainActor
final class AudioCapture {
    enum CaptureError: LocalizedError {
        case noInput
        case cannotStart(String)
        var errorDescription: String? {
            switch self {
            case .noInput: return "No usable microphone input was found."
            case .cannotStart(let name): return "Couldn’t start the microphone “\(name)”."
            }
        }
    }

    var onBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)?
    var onRouteStatus: (@MainActor @Sendable (String?) -> Void)?
    private var fileSource: FileAudioSource?
    private let microphoneMuted: OSAllocatedUnfairLock<Bool>
    #if os(macOS)
    private var microphone: MacMicrophoneCapture?
    private var systemAudio: SystemAudioCapture?
    #else
    private var engine: AVAudioEngine?
    private var microphoneTapInstalled = false
    private var configObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    #endif

    init(microphoneMuted: OSAllocatedUnfairLock<Bool>) {
        self.microphoneMuted = microphoneMuted
    }

    func start(settings: AppSettings) async throws {
        guard let onBuffer else { return }
        if let path = ProcessInfo.processInfo.environment["UT_AUDIO_FILE"] {
            fileSource = try FileAudioSource(url: URL(fileURLWithPath: (path as NSString).expandingTildeInPath), onBuffer: onBuffer)
            fileSource?.start()
            return
        }
        #if os(macOS)
        if settings.audioSource != .microphone {
            let capture = SystemAudioCapture()
            let app = settings.audioSource == .app ? settings.sourceAppBundleID : nil
            try capture.start(bundleID: app, appName: settings.sourceAppName, onBuffer: onBuffer)
            systemAudio = capture
            return
        }
        let mic = MacMicrophoneCapture(preferredUID: settings.inputDeviceUID, onBuffer: microphoneSink(onBuffer)) { [weak self] message in
            guard let self, self.microphone != nil else { return }
            self.onRouteStatus?(message)
        }
        microphone = mic
        try await mic.start()
        #else
        try startMicrophone(deviceUID: settings.inputDeviceUID)
        #endif
    }

    private func microphoneSink(_ sink: @escaping @Sendable (AVAudioPCMBuffer) -> Void) -> @Sendable (AVAudioPCMBuffer) -> Void {
        let muted = microphoneMuted
        return { buffer in
            if muted.withLock({ $0 }) {
                // Preserve audio time while spoken output is muted for recognition.
                for channel in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
                    if let data = channel.mData { memset(data, 0, Int(channel.mDataByteSize)) }
                }
            }
            sink(buffer)
        }
    }

    func stop() async {
        fileSource?.stop()
        fileSource = nil
        #if os(macOS)
        let mic = microphone
        microphone = nil
        await mic?.stop()
        systemAudio?.stop()
        systemAudio = nil
        #else
        stopMicrophone()
        #endif
    }

    #if os(iOS)
    private func startMicrophone(deviceUID: String) throws {
        guard let onBuffer else { return }
        try activateSession(preferredInput: deviceUID)
        let engine = AVAudioEngine()
        self.engine = engine
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw CaptureError.noInput }
        let send = microphoneSink(onBuffer)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable buffer, _ in send(buffer) }
        microphoneTapInstalled = true
        engine.prepare()
        try engine.start()
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self, weak engine] _ in
            Task { @MainActor in
                guard let self, let engine, self.engine === engine, !engine.isRunning else { return }
                self.restartMicrophone(deviceUID: deviceUID)
            }
        }
    }

    private func restartMicrophone(deviceUID: String) {
        stopMicrophone()
        do { try startMicrophone(deviceUID: deviceUID); onRouteStatus?(nil) }
        catch { stopMicrophone(); onRouteStatus?(error.localizedDescription) }
    }

    private func stopMicrophone() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        if microphoneTapInstalled {
            engine?.inputNode.removeTap(onBus: 0)
            engine?.stop()
            microphoneTapInstalled = false
        }
        engine = nil
        deactivateSession()
    }

    /// Records alongside whatever else is playing (a video, music), from the chosen microphone if it's connected.
    private func activateSession(preferredInput uid: String) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default,
                                options: [.mixWithOthers, .allowBluetoothHFP, .defaultToSpeaker])
        try session.setActive(true)
        let input = uid.isEmpty ? nil : session.availableInputs?.first { $0.uid == uid }
        try? session.setPreferredInput(input)
        // A phone call or Siri stops the engine; start again once it's over.
        if interruptionObserver == nil {
            interruptionObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification, object: session, queue: .main
            ) { [weak self] note in
                let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                    .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
                if type == .ended {
                    Task { @MainActor in
                        guard let self, self.engine != nil else { return }
                        self.restartMicrophone(deviceUID: uid)
                    }
                }
            }
        }
    }

    private func deactivateSession() {
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        interruptionObserver = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
    #endif

    /// Microphone permission (other sources are covered by the system audio recording permission, which macOS
    /// asks for when capture starts).
    static func requestPermission(for source: AudioSource) async -> Bool {
        if ProcessInfo.processInfo.environment["UT_AUDIO_FILE"] != nil || (Platform.isMac && source != .microphone) { return true }
        #if os(macOS)
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
        #else
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .undetermined: return await AVAudioApplication.requestRecordPermission()
        default: return false
        }
        #endif
    }
}

/// Plays an audio file into the pipeline at real-time pace, followed by silence (for testing).
final class FileAudioSource: @unchecked Sendable {
    private let buffers: [AVAudioPCMBuffer]
    private let silence: AVAudioPCMBuffer
    private let onBuffer: @Sendable (AVAudioPCMBuffer) -> Void
    private let timer: DispatchSourceTimer
    private var index = 0

    init(url: URL, onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let chunk: AVAudioFrameCount = 1024
        var list: [AVAudioPCMBuffer] = []
        while file.framePosition < file.length {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { break }
            try file.read(into: buffer, frameCount: chunk)
            if buffer.frameLength == 0 { break }
            list.append(buffer)
        }
        buffers = list
        silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk)!
        silence.frameLength = chunk
        self.onBuffer = onBuffer
        timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "file-audio", qos: .userInteractive))
        let interval = Double(chunk) / format.sampleRate
        timer.schedule(deadline: .now() + 0.5, repeating: interval, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.next() }
    }

    func start() { timer.resume() }
    func stop() { timer.cancel() }

    private func next() {
        let buffer = index < buffers.count ? buffers[index] : silence
        index += 1
        onBuffer(buffer)
    }
}
