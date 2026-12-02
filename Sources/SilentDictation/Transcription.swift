import Foundation
import Speech

/// Transcribes spoken reference takes so the user can check each label. Transcription is optional:
/// recording and training work without it.
protocol Transcriber: Sendable {
    var name: String { get }
    /// True when `prepare()` would show a system permission prompt.
    var needsPermissionPrompt: Bool { get }
    func prepare() async throws
    func transcribe(_ audio: URL) async throws -> String
}

extension WhistleRuntime: Transcriber {
    var name: String { "Whistle · local" }
    var needsPermissionPrompt: Bool { false }

    func prepare() async throws {
        try await Self.offMain { try check() }
    }

    func transcribe(_ audio: URL) async throws -> String {
        try await Self.offMain { try transcribeNow(audio) }
    }

    // The Whistle runtime blocks on a subprocess, so keep it off Swift's cooperative thread pool.
    private static func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try work() })
            }
        }
    }
}

/// Apple's Speech framework, restricted to on-device recognition so audio never leaves the Mac.
struct AppleSpeechTranscriber: Transcriber {
    let name = "Apple Speech · on-device"
    var needsPermissionPrompt: Bool { SFSpeechRecognizer.authorizationStatus() == .notDetermined }

    func prepare() async throws {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard status == .authorized else {
            throw PrototypeError.message(
                "Speech recognition is off. Allow it in System Settings → Privacy & Security → Speech Recognition.")
        }
        _ = try recognizer()
    }

    func transcribe(_ audio: URL) async throws -> String {
        let recognizer = try recognizer()
        let request = SFSpeechURLRecognitionRequest(url: audio)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        return try await withCheckedThrowingContinuation { continuation in
            var finished = false
            _ = recognizer.recognitionTask(with: request) { result, error in
                _ = recognizer // Keep the recognizer alive until the task reports a final result.
                guard !finished else { return }
                if let result, result.isFinal {
                    finished = true
                    continuation.resume(returning: result.bestTranscription.formattedString)
                } else if let error {
                    finished = true
                    // 1110 is "No speech detected"; show it as an empty transcript.
                    if (error as NSError).code == 1110 { continuation.resume(returning: "") }
                    else { continuation.resume(throwing: error) }
                }
            }
        }
    }

    private func recognizer() throws -> SFSpeechRecognizer {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) ?? SFSpeechRecognizer(),
              recognizer.supportsOnDeviceRecognition else {
            throw PrototypeError.message(
                "On-device speech is unavailable. Turn on Dictation in System Settings → Keyboard to download it.")
        }
        return recognizer
    }
}

/// Whistle when a local Memo Agent install exists, otherwise Apple on-device speech.
func transcriberCandidates() -> [any Transcriber] {
    var candidates: [any Transcriber] = []
    if let whistle = try? WhistleRuntime.installed() { candidates.append(whistle) }
    candidates.append(AppleSpeechTranscriber())
    return candidates
}
