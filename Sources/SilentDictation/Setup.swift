import AppKit

/// One step of the in-app "Get started" guide. Steps check themselves off from live app state.
struct SetupStep: Identifiable {
    enum Kind: Hashable {
        case airpods, pairs, controls, train, typing, tryIt
    }

    let kind: Kind
    let title: String
    let detail: String
    let done: Bool
    var id: Kind { kind }
}

extension Session {
    /// Two phrases with this many pairs each is the smallest set that trains a useful first model.
    static let setupPairsPerPhrase = 2
    static let setupPhraseCount = 2

    private var setupReadyPhrases: Int {
        dataset.phrases.filter { dataset.pairCount(for: $0.id) >= Self.setupPairsPerPhrase }.count
    }

    var setupPairsDone: Bool { setupReadyPhrases >= Self.setupPhraseCount }
    var setupControlsDone: Bool { controlCount == Dataset.trainingControls.count }

    var setupSteps: [SetupStep] {
        let streaming = motion.rate != nil
        return [
            SetupStep(kind: .airpods, title: "Connect your AirPods",
                      detail: streaming ? motion.title
                        : "Put in your AirPods, connect them to this Mac, and choose them as sound output in Control Center. \(motion.detail)",
                      done: streaming),
            SetupStep(kind: .pairs, title: "Record phrase pairs",
                      detail: "Press Space, say the phrase aloud, press Space. Then do the same while only mouthing it. Record \(Self.setupPairsPerPhrase) pairs for \(Self.setupPhraseCount) phrases to start; more pairs make recognition more reliable. \(min(setupReadyPhrases, Self.setupPhraseCount)) of \(Self.setupPhraseCount) phrases ready · \(pairedCount) pairs recorded.",
                      done: setupPairsDone),
            SetupStep(kind: .controls, title: "Record motion controls",
                      detail: "Four short takes of sitting still and moving your head normally, so ordinary movement isn't typed as a phrase. \(controlCount) of \(Dataset.trainingControls.count) recorded.",
                      done: setupControlsDone),
            SetupStep(kind: .train, title: "Train",
                      detail: currentModel.map { "Trained on \($0.phrases.count) phrases." }
                        ?? "Builds the recognizer from your recordings in about a second.",
                      done: currentModel != nil),
            SetupStep(kind: .typing, title: "Allow typing into other apps",
                      detail: canTypeIntoApps ? "Accessibility allowed."
                        : "Turn on Silent Dictation in System Settings → Privacy & Security → Accessibility. Until then, results go to the clipboard.",
                      done: canTypeIntoApps),
            SetupStep(kind: .tryIt, title: "Dictate in another app",
                      detail: backgroundMotionStopped
                        ? "macOS paused AirPods motion while Silent Dictation was in the background, so dictation couldn't start. Keep this window visible while you test, and report this so the app can work around it."
                        : "Open TextEdit, hold \(HotKey.shortcutTitle), silently mouth a trained phrase, and release. Tink means listening, Pop means typed, Basso means nothing matched.",
                      done: hasDictatedOutsideApp)
        ]
    }

    var currentSetupStep: SetupStep? { setupSteps.first { !$0.done } }
    var setupComplete: Bool { currentSetupStep == nil }
    var setupProgress: (done: Int, total: Int) {
        let steps = setupSteps
        return (steps.filter(\.done).count, steps.count)
    }

    /// Picks the next take to record: setup's minimum pairs first, then controls, then remaining pairs.
    func advanceCollection() {
        if !setupPairsDone, let phrase = nextSetupPhrase {
            selectPhrase(phrase.id)
        } else if let index = dataset.nextControl {
            selectControl(index)
        } else {
            moveToNextCollection()
        }
    }

    /// Opens Collect on the next take setup needs.
    func collectForSetup() {
        section = .collect
        advanceCollection()
    }

    /// Finish a phrase that's partway there before starting a new one.
    private var nextSetupPhrase: Phrase? {
        let short = dataset.phrases.filter { dataset.pairCount(for: $0.id) < Self.setupPairsPerPhrase }
        return short.first { dataset.pairCount(for: $0.id) > 0 } ?? short.first
    }
}

enum SystemSettings {
    static func openBluetooth() { open("x-apple.systempreferences:com.apple.BluetoothSettings") }
    static func openPrivacy() { open("x-apple.systempreferences:com.apple.preference.security?Privacy") }

    static func openTextEdit() {
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                           configuration: NSWorkspace.OpenConfiguration())
    }

    private static func open(_ address: String) {
        if let url = URL(string: address) { NSWorkspace.shared.open(url) }
    }
}
