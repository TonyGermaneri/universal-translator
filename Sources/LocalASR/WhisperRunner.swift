import Foundation
import os
// Implementation-only: whisper.framework carries its own copy of ggml's headers, as llama.framework does, from a
// different ggml version. A plain or `internal` import still makes every client load the C module, and a client that
// also loads llama's (the app) fails on the two definitions of ggml's enums. No whisper type appears in this target's
// interface or stored properties (the context is an OpaquePointer), which keeps this safe without library evolution.
@_implementationOnly import whisper

public enum WhisperError: LocalizedError {
    case loadFailed(String)
    case transcribeFailed(Int32)
    case closed
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .loadFailed(let path): return "Couldn't load the speech model at \(path)."
        case .transcribeFailed(let code): return "The speech model failed (code \(code))."
        case .closed: return "The speech model was released."
        case .cancelled: return "Cancelled."
        }
    }
}

/// What Whisper heard in one stretch of audio.
public struct WhisperTranscript: Sendable, Equatable {
    public var text: String
    /// The language it transcribed in (ISO 639-1, e.g. "ja"): the one asked for, or the one it detected.
    public var language: String
}

/// A loaded whisper.cpp model (ggml .bin). All whisper.cpp calls run on one serial queue; `cancel()` stops the
/// transcription running now (between steps of its GPU work) and every one already waiting, as `CancelGate` does for
/// the translation models.
public final class WhisperRunner: @unchecked Sendable {
    private var context: OpaquePointer?
    private let queue: DispatchQueue
    private let epoch = OSAllocatedUnfairLock(initialState: 0)

    /// Whether Whisper knows a language code ("ja", "en", ...). Needs no model.
    public static func knows(language: String) -> Bool {
        whisper_lang_id(language) >= 0
    }

    public init(modelPath: String, useGPU: Bool = true, label: String = "whisper") throws {
        var params = whisper_context_default_params()
        params.use_gpu = useGPU
        params.flash_attn = true
        guard let context = whisper_init_from_file_with_params(modelPath, params) else {
            throw WhisperError.loadFailed(modelPath)
        }
        self.context = context
        queue = DispatchQueue(label: "LocalASR.\(label)", qos: .utility)
    }

    deinit {
        free()
    }

    /// Releases the model and its GPU memory now. Call before the process exits: ggml's Metal backend asserts if a
    /// model is still loaded when its static teardown runs.
    public func close() {
        queue.sync { free() }
    }

    private func free() {
        if let context { whisper_free(context) }
        context = nil
    }

    /// Cancels every transcription asked for before this call, running or queued (it throws `WhisperError.cancelled`).
    public func cancel() {
        epoch.withLock { $0 += 1 }
    }

    /// Transcribes 16 kHz mono samples. `language` is an ISO 639-1 code, or "auto" to let Whisper detect it.
    /// Decoding matches whisper-cli's defaults (beam search, 5 beams), which is what the measurements used.
    public func transcribe(samples: [Float], language: String, prompt: String? = nil) async throws -> WhisperTranscript {
        let ticket = epoch.withLock { $0 }
        let check = AbortCheck { [epoch] in epoch.withLock { $0 } != ticket }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try self.run(samples: samples, language: language, prompt: prompt, check: check) })
            }
        }
    }

    private func run(samples: [Float], language: String, prompt: String?, check: AbortCheck) throws -> WhisperTranscript {
        guard let context else { throw WhisperError.closed }
        guard !check.isCancelled() else { throw WhisperError.cancelled }
        var params = whisper_full_default_params(WHISPER_SAMPLING_BEAM_SEARCH)
        params.n_threads = Int32(max(1, min(4, ProcessInfo.processInfo.activeProcessorCount)))
        params.beam_search.beam_size = 5
        params.greedy.best_of = 5
        params.no_timestamps = true
        params.print_progress = false
        params.print_realtime = false
        params.print_special = false
        params.print_timestamps = false
        params.abort_callback = { data in
            data.map { Unmanaged<AbortCheck>.fromOpaque($0).takeUnretainedValue().isCancelled() } ?? false
        }
        params.abort_callback_user_data = Unmanaged.passUnretained(check).toOpaque()
        let code: Int32 = withExtendedLifetime(check) { language.withCString { languagePointer in
            withOptionalCString(prompt) { promptPointer in
                params.language = languagePointer
                params.detect_language = false
                params.initial_prompt = promptPointer
                return samples.withUnsafeBufferPointer { buffer in
                    whisper_full(context, params, buffer.baseAddress, Int32(buffer.count))
                }
            }
        } }
        guard !check.isCancelled() else { throw WhisperError.cancelled }
        guard code == 0 else { throw WhisperError.transcribeFailed(code) }
        var text = ""
        for segment in 0..<whisper_full_n_segments(context) {
            if let piece = whisper_full_get_segment_text(context, segment) { text += String(cString: piece) }
        }
        let detected = whisper_lang_str(whisper_full_lang_id(context)).map { String(cString: $0) } ?? language
        return WhisperTranscript(text: text.trimmingCharacters(in: .whitespacesAndNewlines), language: detected)
    }
}

private final class AbortCheck: @unchecked Sendable {
    let isCancelled: () -> Bool
    init(_ isCancelled: @escaping () -> Bool) { self.isCancelled = isCancelled }
}

private func withOptionalCString<T>(_ string: String?, _ body: (UnsafePointer<CChar>?) -> T) -> T {
    guard let string else { return body(nil) }
    return string.withCString { body($0) }
}
