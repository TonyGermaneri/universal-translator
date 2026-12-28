import Foundation
import TranslatorCore

/// Listening diagnostics (`AppSettings.diagnostics`, Settings → General → Diagnostics): each session's decisions
/// (`ListeningEvent`) go to a "Diagnostics <start time>.txt" file next to the transcripts, a line each as they happen,
/// and the last one with the input level to a badge on the captions (`CaptionStore.diagnostic`). No words are kept.
@MainActor
final class DiagnosticsRecorder {
    let folder: URL
    private let captions: CaptionStore
    private(set) var fileURL: URL?
    private var handle: FileHandle?
    private var last: (ListeningEvent, Date)?
    private var level: (dB: Double, voice: Bool)?

    init(captions: CaptionStore, folder: URL = TranscriptAutosave.defaultFolder) {
        self.captions = captions
        self.folder = folder
    }

    var isRecording: Bool { handle != nil }

    /// Starts a new file for a session beginning `date`.
    func begin(mode: String, at date: Date = Date()) {
        end()
        let url = folder.appendingPathComponent(ListeningDiagnostics.fileName(started: date))
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            handle = try FileHandle(forWritingTo: url)
            fileURL = url
            DebugLog.write("DIAGNOSTICS file \(url.path)")
        } catch {
            DebugLog.write("DIAGNOSTICS failed: \(error.localizedDescription)")
        }
        record(.started(mode), at: date)
    }

    func record(_ event: ListeningEvent, at date: Date = Date()) {
        guard let handle else { return }
        try? handle.write(contentsOf: Data((ListeningDiagnostics.line(event, at: date) + "\n").utf8))
        switch event {
        case .level(let dB, let voice): level = (dB, voice)
        case .turnEnded, .restarted, .sentence: last = (event, date)
        case .started, .stopped: break
        }
        let badge = ListeningDiagnostics.badge(last: last, level: level)
        if captions.diagnostic != badge { captions.diagnostic = badge }
    }

    /// Closes the session's file and takes the badge off the captions.
    func end() {
        guard let handle else { return }
        record(.stopped)
        try? handle.close()
        self.handle = nil
        last = nil
        level = nil
        captions.diagnostic = ""
    }

    /// "two-way, English ⇄ Japanese" or "one-way, Japanese → English".
    nonisolated static func mode(_ s: AppSettings) -> String {
        if let pair = s.twoWayPair { return "two-way, \(pair.title)" }
        return "one-way, \(LanguageNames.name(s.sourceLocale)) → \(LanguageNames.name(s.targetLanguage))"
    }
}
