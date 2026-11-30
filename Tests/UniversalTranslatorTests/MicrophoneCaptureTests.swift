import AVFoundation
import os
import Testing
@testable import UniversalTranslator

struct MicrophoneCaptureTests {
    @Test(arguments: [(1, 48_000.0, false), (2, 48_000.0, true), (6, 44_100.0, false), (64, 48_000.0, false)])
    func speechOnAnyInputReachesTheMonoStream(_ configuration: (Int, Double, Bool)) throws {
        let (channels, rate, interleaved) = configuration
        let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)))
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, interleaved: interleaved, channelLayout: layout)
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
        pcm.frameLength = 512
        let data = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
        let expected: [Float] = (0..<512).map { $0.isMultiple(of: 2) ? 0.5 : -0.5 }
        for channel in 0..<channels {
            let samples = try #require(data[interleaved ? 0 : channel].mData).assumingMemoryBound(to: Float.self)
            for n in 0..<512 { samples[interleaved ? n * channels + channel : n] = channel == channels - 1 ? expected[n] : 0.001 }
        }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: Int32(rate)),
                                        presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        try #require(CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil,
                                          refcon: nil, formatDescription: format.formatDescription, sampleCount: 512,
                                          sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0,
                                          sampleSizeArray: nil, sampleBufferOut: &sample) == noErr)
        let captured = try #require(sample)
        try #require(CMSampleBufferSetDataBufferFromAudioBufferList(captured, blockBufferAllocator: nil,
                                                                    blockBufferMemoryAllocator: nil, flags: 0,
                                                                    bufferList: pcm.audioBufferList) == noErr)
        let mono = try #require(MicrophoneSamples.mono(captured))
        #expect(mono.format.sampleRate == rate && mono.format.channelCount == 1 && mono.frameLength == pcm.frameLength)
        let values = try #require(mono.floatChannelData)
        #expect(Array(UnsafeBufferPointer(start: values[0], count: 512)) == expected)
    }

    /// Exercises the real microphone path and Settings meter. Only counts and levels leave the audio callback.
    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["UT_TEST_MICROPHONES"] == "1"))
    func liveDevicesContinuouslyFeedTheRecognizerAndSettingsMeter() async throws {
        try #require(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
        try #require(ProcessInfo.processInfo.environment["UT_AUDIO_FILE"] == nil)
        var inputs = [AudioInputDevice(uid: "", name: "System default")]
        let available = AudioDevices.inputDevices()
        for name in (ProcessInfo.processInfo.environment["UT_MIC_NAMES"] ?? "").split(separator: "|") {
            inputs.append(try #require(available.first { $0.name == name }))
        }
        let suite = "MicrophoneTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.settings.translation.backend = .none
        settings.settings.timing.neuralVAD = false
        settings.settings.timing.smartTurn = false
        for input in inputs {
            settings.settings.inputDeviceUID = input.uid
            let captions = CaptionStore()
            let recognizer = BufferCounter()
            let translation = LiveTranslationController(captions: captions, settings: settings)
            try await translation.configure()
            let pipeline = SpeechPipeline(settings: settings, captions: captions, translation: translation,
                                          recognizer: recognizer, microphoneMuted: OSAllocatedUnfairLock(initialState: false))
            try await pipeline.start()
            var peak = -120.0
            for _ in 0..<60 {
                try await Task.sleep(for: .milliseconds(100))
                peak = max(peak, captions.inputLevel)
            }
            await pipeline.stop()
            let result = recognizer.counts.withLock { $0 }
            print(String(format: "%@: %d buffers, %.2f audio seconds, longest gap %.3f s, Settings peak %.1f dBFS",
                         input.name, result.buffers, result.duration, result.maxGap, peak))
            #expect(result.duration > 5.5 && result.maxGap < 0.5)
            #expect(peak > -120 && captions.inputLevel == -120)
        }
    }
}

@MainActor private final class BufferCounter: SpeechRecognizer {
    struct Counts {
        var buffers = 0, duration = 0.0, last = 0.0, maxGap = 0.0
    }
    let counts = OSAllocatedUnfairLock(initialState: Counts())
    let name = "Buffer counter"
    let finalizesTurns = false
    var onResult: ((RecognizerResult) -> Void)?
    var onError: ((Error) -> Void)?
    func prepare(locale: String, contextualStrings: [String], status: @escaping (String) -> Void) async throws {}
    func makeAudioSink() -> @Sendable (AVAudioPCMBuffer) -> Void {
        let counts = counts
        return { buffer in
            let now = ProcessInfo.processInfo.systemUptime
            counts.withLock { s in
                if s.buffers > 0 { s.maxGap = max(s.maxGap, now - s.last) }
                s.buffers += 1
                s.last = now
                s.duration += Double(buffer.frameLength) / buffer.format.sampleRate
            }
        }
    }
    func turnEnded(at endOfSpeech: Double) {}
    func longPause(after endOfSpeech: Double) {}
    func finish() async {}
}
