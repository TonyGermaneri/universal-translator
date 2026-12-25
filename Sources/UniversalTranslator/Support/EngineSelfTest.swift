// Mac only: the iOS project compiles this folder but doesn't link LocalASR (whisper.cpp).
#if os(macOS)
import AVFoundation
import Foundation
import LocalASR
import LocalLLM
import TranslatorCore

/// Test hook `UT_ENGINE_SELFTEST="<whisper model>;<translation .gguf>;<lang>=<16 kHz mono WAV>[;...]"`: loads
/// llama.cpp and whisper.cpp into this process (each framework with its own ggml and Metal library), runs each alone,
/// then both at once, prints `SELFTEST` lines and exits (1 on any error). Tier2 runs it on the built app.
enum EngineSelfTest {
    static func runIfAsked() {
        guard let spec = ProcessInfo.processInfo.environment["UT_ENGINE_SELFTEST"] else { return }
        let parts = spec.split(separator: ";").map(String.init)
        guard parts.count >= 3 else {
            say("error usage: UT_ENGINE_SELFTEST=<whisper model>;<translation gguf>;<lang>=<wav>...")
            exit(1)
        }
        let audio = parts.dropFirst(2).compactMap { item -> (String, String)? in
            guard let eq = item.firstIndex(of: "=") else { return nil }
            return (String(item[..<eq]), String(item[item.index(after: eq)...]))
        }
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached {
            do { try await run(whisperPath: parts[0], llmPath: parts[1], audio: audio) } catch {
                say("error \(error.localizedDescription)")
                failed = true
            }
            semaphore.signal()
        }
        semaphore.wait()
        say("done \(failed ? "failed" : "ok")")
        exit(failed ? 1 : 0)
    }

    nonisolated(unsafe) private static var failed = false

    private static let sentences = [
        "Good morning everyone, and thanks for joining the call.",
        "The new caching layer sits between the application servers and the database.",
        "We were hoping to ship in March, but the vendor delivered the hardware late.",
        "Could you send me the slides after the meeting?",
    ]

    private static func run(whisperPath: String, llmPath: String, audio: [(String, String)]) async throws {
        let clips = try audio.map { ($0.0, try samples(of: $0.1)) }

        var started = Date()
        let llm = try LlamaRunner(modelPath: llmPath, contextLength: 2048, label: "selftest")
        say(String(format: "llm load %.2fs", Date().timeIntervalSince(started)))
        started = Date()
        let whisper = try WhisperRunner(modelPath: whisperPath, label: "selftest")
        say(String(format: "whisper load %.2fs", Date().timeIntervalSince(started)))
        defer {
            whisper.close()
            llm.close()
        }

        for sentence in sentences.prefix(2) { try await translate(sentence, with: llm, phase: "alone") }
        for (language, clip) in clips { try await transcribe(clip, language: language, with: whisper, phase: "alone") }

        // Both at once, as in the app: live translation goes on while the second listening pass re-hears a turn.
        started = Date()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for _ in 0..<2 { for sentence in sentences { try await translate(sentence, with: llm, phase: "together") } }
            }
            group.addTask {
                for _ in 0..<2 { for (language, clip) in clips { try await transcribe(clip, language: language, with: whisper, phase: "together") } }
            }
            try await group.waitForAll()
        }
        say(String(format: "together total %.2fs", Date().timeIntervalSince(started)))
    }

    private static func translate(_ sentence: String, with llm: LlamaRunner, phase: String) async throws {
        let prompt = HyMT2Prompt.make(source: sentence, targetName: "Japanese", targetCode: "ja", context: [], glossary: [],
                                      format: .hy)
        let started = Date()
        let result = try await llm.complete(prompt: prompt, maxTokens: 96, draft: nil, healPrefix: false,
                                            stop: HyMT2Prompt.Format.hy.stop)
        say(String(format: "llm %@ %.2fs %@", phase, Date().timeIntervalSince(started), oneLine(result.text)))
    }

    private static func transcribe(_ clip: [Float], language: String, with whisper: WhisperRunner, phase: String) async throws {
        let started = Date()
        let result = try await whisper.transcribe(samples: clip, language: language)
        say(String(format: "asr %@ %@ %.2fs %.1fs-audio %@", phase, language, Date().timeIntervalSince(started),
                    Double(clip.count) / 16_000, oneLine(result.text)))
    }

    /// The samples of a 16 kHz mono WAV.
    private static func samples(of path: String) throws -> [Float] {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path), commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        guard format.sampleRate == 16_000, format.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw NSError(domain: "EngineSelfTest", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "\(path) isn't 16 kHz mono"])
        }
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }

    private static func oneLine(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
    }

    private static func say(_ line: String) {
        FileHandle.standardOutput.write(("SELFTEST " + line + "\n").data(using: .utf8)!)
    }
}
#endif
