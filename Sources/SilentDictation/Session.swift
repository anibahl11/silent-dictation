import AppKit
import AVFoundation
import Foundation

enum Section: String, CaseIterable, Identifiable {
    case setup = "Get started"
    case dictate = "Dictate"
    case collect = "Collect"
    case practice = "Try it"
    case evaluate = "Evaluate"
    var id: Self { self }
}

enum Prompt {
    case pair(Phrase, PairSlot, TakeKind)
    case control(Int)
    case practice
    case evaluation(UUID, Int, Trial)
    case dictation

    var isDictation: Bool {
        if case .dictation = self { return true }
        return false
    }

    var usesMicrophone: Bool {
        if case .pair(_, _, .spoken) = self { return true }
        return false
    }

    var title: String {
        switch self {
        case let .pair(phrase, _, _): return phrase.text
        case let .control(index): return Dataset.trainingControls[index].title
        case .practice: return "Choose a phrase"
        case let .evaluation(_, _, trial): return trial.title
        case .dictation: return "Dictating"
        }
    }

    var modeTitle: String {
        if usesMicrophone { return "SAY IT ALOUD" }
        switch self {
        case .control: return "MOTION CONTROL"
        case let .evaluation(_, _, trial) where trial.control != nil: return "MOTION CONTROL"
        default:
            return "MOUTH IT SILENTLY"
        }
    }

    var instruction: String {
        switch self {
        case .pair(_, _, .spoken): return "Use your normal speaking voice. Stop after saying the phrase once."
        case .pair: return "Shape the words with your lips and jaw without voicing them."
        case let .control(index): return Dataset.trainingControls[index].instruction
        case .practice: return "Silently mouth one of your trained phrases once."
        case let .evaluation(_, _, trial):
            return trial.control?.instruction ?? "Silently mouth the displayed phrase once."
        case .dictation: return "Mouth one trained phrase, then release \(HotKey.shortcutTitle)."
        }
    }
}

struct LearnedEntry: Identifiable {
    let take: Take
    let phrase: String
    var id: UUID { take.id }
}

private struct Capture {
    let id: UUID
    let prompt: Prompt
    let startedAt: Date
    let startedAtUptime: Double
    let audioStartedAtUptime: Double?
    let recorder: AVAudioRecorder?
    var samples: [MotionSample] = []
}

@MainActor
final class Session: ObservableObject {
    @Published private(set) var dataset = Dataset()
    @Published private(set) var motion: MotionState = .checking
    @Published private(set) var transcriberStatus = "Checking local transcription…"
    @Published private(set) var transcriberReady = false
    @Published private(set) var model: ModelBundle?
    @Published private(set) var evaluationModel: ModelBundle?
    @Published private(set) var loadingError: String?
    @Published private(set) var message: String?
    @Published private(set) var recordingAt: Date?
    @Published private(set) var isTraining = false
    @Published private(set) var isRequestingMic = false
    @Published private(set) var practiceResult: Prediction?
    @Published private(set) var transcribing = Set<UUID>()
    @Published private(set) var selectedPair: PairSlot?
    @Published private(set) var pairKind: TakeKind = .spoken
    @Published private(set) var selectedControl: Int?
    @Published var section: Section = .collect
    @Published private(set) var dictationEnabled: Bool
    @Published private(set) var hotKeyError: String?
    @Published private(set) var dictationLog: [DictationEvent] = []
    @Published private(set) var canTypeIntoApps = TextOutput.canType
    @Published private(set) var launchAtLogin = LoginItem.isEnabled
    @Published private(set) var hasDictatedOutsideApp: Bool
    /// Set when the hotkey fails because motion stopped while the app was in the background.
    @Published private(set) var backgroundMotionStopped = false
    private var hasStreamedThisLaunch = false
    private static let dictatedKey = "hasDictatedOutsideApp"
    @Published var typeBestGuesses: Bool {
        didSet { UserDefaults.standard.set(typeBestGuesses, forKey: Self.bestGuessKey) }
    }

    let store: DatasetStore
    private let feed = MotionFeed()
    private var capture: Capture?
    private var autoStop: Timer?
    private var transcriber: (any Transcriber)?
    private var isCheckingTranscriber = false
    private var started = false
    private var hotKey: HotKey?
    private var permissionTimer: Timer?
    private var backgroundActivity: NSObjectProtocol?
    private static let dictationKey = "dictationEnabled"
    private static let bestGuessKey = "typeBestGuesses"

    init(store: DatasetStore = DatasetStore()) {
        self.store = store
        let defaults = UserDefaults.standard
        defaults.register(defaults: [Self.dictationKey: true, Self.bestGuessKey: true])
        dictationEnabled = defaults.bool(forKey: Self.dictationKey)
        hasDictatedOutsideApp = defaults.bool(forKey: Self.dictatedKey)
        typeBestGuesses = defaults.bool(forKey: Self.bestGuessKey)
        do {
            dataset = try store.load()
            if let id = dataset.modelID { model = try? store.readModel(id) }
            if let evaluation = activeEvaluation {
                evaluationModel = try? store.readModel(evaluation.modelID)
            }
            advanceCollection()
            section = currentModel != nil && hasDictatedOutsideApp ? .dictate : .setup
        } catch {
            loadingError = "Could not open the local dataset. \(error.localizedDescription)"
        }
    }

    /// Starts motion, transcription, and the dictation hotkey. Safe to call more than once.
    func start() {
        guard !started else { return }
        started = true
        feed.onState = { [weak self] state in
            guard let self else { return }
            self.motion = state
            if state.rate != nil { self.hasStreamedThisLaunch = true }
            if state.rate == nil, self.capture != nil {
                self.cancelRecording("The AirPods stream stopped. Reconnect them and redo this take.")
            }
        }
        feed.onSample = { [weak self] sample in self?.capture?.samples.append(sample) }
        feed.start()
        checkTranscriber()
        if currentModel?.usesLegacyClassifier == true { train() }
        applyDictationSetting()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshPermissions() }
        }
    }

    func refreshPermissions() {
        let trusted = TextOutput.canType
        if trusted != canTypeIntoApps { canTypeIntoApps = trusted }
        let login = LoginItem.isEnabled
        if login != launchAtLogin { launchAtLogin = login }
    }

    func retryMotion() { feed.retry() }

    func displayMotion() -> [MotionSample] { feed.displaySamples() }

    /// Finds a transcription engine. Without `allowPrompt` it skips engines that would show a
    /// permission prompt, so launch stays quiet until the first spoken take needs one.
    func checkTranscriber(allowPrompt: Bool = false) {
        guard !isCheckingTranscriber else { return }
        isCheckingTranscriber = true
        transcriberStatus = "Checking local transcription…"
        transcriberReady = false
        transcriber = nil
        let candidates = transcriberCandidates()
        Task {
            defer { isCheckingTranscriber = false }
            var failures: [String] = []
            for candidate in candidates {
                if candidate.needsPermissionPrompt && !allowPrompt {
                    failures.append("\(candidate.name) asks for permission on your first spoken take.")
                    continue
                }
                do {
                    try await candidate.prepare()
                    transcriber = candidate
                    transcriberReady = true
                    transcriberStatus = "\(candidate.name) ready"
                    for take in dataset.takes where take.kind == .spoken && take.supersededBy == nil &&
                        take.transcript == nil && take.transcriptionError == nil {
                        transcribe(take.id)
                    }
                    return
                } catch {
                    failures.append(error.localizedDescription)
                }
            }
            transcriberStatus = "Transcripts off (optional) · " + (failures.last ?? "No local engine found.")
        }
    }

    var activeEvaluation: Evaluation? { dataset.evaluations.last(where: { !$0.finished }) }
    var latestEvaluation: Evaluation? { dataset.evaluations.last }
    var currentModel: ModelBundle? {
        guard let model, model.trainingIDs == dataset.trainingTakes.map(\.id) else { return nil }
        return model
    }
    var canEvaluate: Bool { currentModel?.phrases.count == dataset.phrases.count }
    var isBusy: Bool { recordingAt != nil || isTraining || isRequestingMic }
    var pairedCount: Int { dataset.phrases.reduce(0) { $0 + dataset.pairCount(for: $1.id) } }
    var controlCount: Int { Dataset.trainingControls.indices.filter { dataset.trainingControl($0) != nil }.count }
    var trainedPhraseCount: Int { dataset.phrases.filter { dataset.pairCount(for: $0.id) > 0 }.count }
    var canTrain: Bool { trainedPhraseCount >= 2 && !isBusy && loadingError == nil }

    var prompt: Prompt? {
        switch section {
        case .collect:
            if let selectedPair, let phrase = dataset.phrases.first(where: { $0.id == selectedPair.phraseID }) {
                return .pair(phrase, selectedPair, pairKind)
            }
            if let selectedControl { return .control(selectedControl) }
            return nil
        case .practice: return currentModel == nil ? nil : .practice
        case .evaluate:
            guard evaluationModel != nil, let evaluation = activeEvaluation else { return nil }
            let index = evaluation.results.count
            return .evaluation(evaluation.id, index, evaluation.trials[index])
        case .dictate, .setup: return nil
        }
    }

    // Transcription only checks spoken labels, so spoken takes don't wait for a transcriber.
    var canRecord: Bool {
        if recordingAt != nil { return true }
        guard prompt != nil, !isBusy, loadingError == nil, motion.rate != nil else { return false }
        return true
    }

    var displayedSpoken: Take? {
        if let selectedPair, let take = dataset.take(in: selectedPair, kind: .spoken) { return take }
        return dataset.takes.last { $0.kind == .spoken && $0.supersededBy == nil }
    }

    var lastCompletedPair: PairSlot? {
        for take in dataset.takes.reversed() where take.kind == .silent && take.supersededBy == nil {
            if let phraseID = take.phraseID, let index = take.pairIndex,
               dataset.phrases.contains(where: { $0.id == phraseID }) {
                return PairSlot(phraseID: phraseID, index: index)
            }
        }
        return nil
    }

    func selectPhrase(_ phraseID: UUID) {
        let index = (1...Dataset.pairGoal).first {
            !dataset.complete(PairSlot(phraseID: phraseID, index: $0))
        } ?? 1
        selectPair(PairSlot(phraseID: phraseID, index: index))
    }

    func selectPair(_ slot: PairSlot) {
        guard !isBusy else { return }
        selectedControl = nil
        selectedPair = slot
        pairKind = dataset.take(in: slot, kind: .spoken) == nil ? .spoken : .silent
        message = nil
    }

    func armRedo(_ kind: TakeKind) {
        guard !isBusy, let selectedPair, dataset.take(in: selectedPair, kind: kind) != nil else { return }
        pairKind = kind
        message = "Press Space to replace this \(kind.rawValue) take."
    }

    func selectControl(_ index: Int) {
        guard !isBusy else { return }
        selectedPair = nil
        selectedControl = index
        message = nil
    }

    func moveToNextCollection() {
        if let slot = dataset.nextPair { selectPair(slot) }
        else if let index = dataset.nextControl { selectControl(index) }
        else { selectedPair = nil; selectedControl = nil }
    }

    func savePhrases(_ inputs: [String], outputs: [String]) throws {
        guard !isBusy else { return }
        let texts = inputs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let typed = outputs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard typed.count == texts.count, typed.allSatisfy({ $0.count <= 500 }) else {
            throw PrototypeError.message("Typed text can be up to 500 characters.")
        }
        let keys = texts.map { $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current) }
        guard texts.count == Dataset.defaultPhrases.count, texts.allSatisfy({ !$0.isEmpty && $0.count <= 80 }),
              Set(keys).count == texts.count else {
            throw PrototypeError.message("Enter six distinct phrases of 1–80 characters.")
        }
        var updated = dataset
        updated.phrases = zip(dataset.phrases, zip(texts, typed)).map { previous, entry in
            let output = entry.1.isEmpty ? nil : entry.1
            // A new phrase text gets a new identity and fresh pair slots; only the typed text keeps it.
            return previous.text == entry.0 ? Phrase(id: previous.id, text: entry.0, output: output)
                : Phrase(text: entry.0, output: output)
        }
        try commit(updated)
        advanceCollection()
    }

    func toggleRecording() {
        if capture != nil { finishRecording(); return }
        guard let prompt, canRecord else { return }
        message = nil
        if prompt.usesMicrophone {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: beginRecording(prompt)
            case .notDetermined:
                isRequestingMic = true
                Task {
                    let allowed = await AVCaptureDevice.requestAccess(for: .audio)
                    isRequestingMic = false
                    guard allowed else {
                        message = Self.microphonePermissionMessage
                        return
                    }
                    guard motion.rate != nil else { return }
                    message = "Microphone allowed. Press Space when you’re ready."
                }
            default: message = Self.microphonePermissionMessage
            }
        } else {
            beginRecording(prompt)
        }
    }

    private static let microphonePermissionMessage = "Allow Silent Dictation in System Settings → Privacy & Security → Microphone."

    private func beginRecording(_ prompt: Prompt) {
        let id = UUID()
        let startedAt = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        do {
            let recorder = try prompt.usesMicrophone ? startMicrophone(at: store.audioURL(id)) : nil
            let audioStart = recorder.map { _ in ProcessInfo.processInfo.systemUptime }
            capture = Capture(id: id, prompt: prompt, startedAt: startedAt, startedAtUptime: uptime,
                              audioStartedAtUptime: audioStart, recorder: recorder)
            recordingAt = startedAt
            autoStop = Timer.scheduledTimer(withTimeInterval: 12, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.finishRecording() }
            }
        } catch {
            store.removeUncommittedFiles(id)
            message = error.localizedDescription
        }
    }

    private func endRecording() -> Capture? {
        let previous = capture
        capture = nil
        recordingAt = nil
        autoStop?.invalidate()
        autoStop = nil
        previous?.recorder?.stop()
        return previous
    }

    func cancelRecording(_ reason: String = "Take canceled. Press Space when you’re ready to try again.") {
        guard let recording = endRecording() else { return }
        store.removeUncommittedFiles(recording.id)
        message = reason
    }

    private func finishRecording() {
        let stopUptime = ProcessInfo.processInfo.systemUptime
        guard let recording = endRecording() else { return }
        if recording.prompt.isDictation {
            deliverDictation(recording, stopUptime: stopUptime)
            return
        }
        guard let hz = MotionSample.rate(recording.samples), let trace = Trace(recording.samples) else {
            store.removeUncommittedFiles(recording.id)
            message = "Too little continuous motion data. Keep recording for at least half a second and try again."
            return
        }
        do {
            if recording.prompt.usesMicrophone { try ensureAudioRecorded(at: store.audioURL(recording.id)) }
            let take = makeTake(recording, stopUptime: stopUptime, hz: hz)
            try store.writeMotion(recording.samples, id: take.id)
            try save(take, trace: trace, prompt: recording.prompt)
        } catch {
            store.removeUncommittedFiles(recording.id)
            message = error.localizedDescription
        }
    }

    private func makeTake(_ capture: Capture, stopUptime: Double, hz: Double) -> Take {
        var phrase: Phrase?
        var control: Control?
        var pairIndex: Int?
        var controlIndex: Int?
        var evaluationID: UUID?
        var evaluationIndex: Int?
        let kind: TakeKind
        switch capture.prompt {
        case let .pair(selectedPhrase, slot, pairKind):
            kind = pairKind
            phrase = selectedPhrase
            pairIndex = slot.index
        case let .control(index):
            kind = .trainingControl
            control = Dataset.trainingControls[index]
            controlIndex = index
        case .practice, .dictation:
            kind = .practice
        case let .evaluation(id, index, trial):
            kind = .evaluation
            phrase = trial.phrase
            control = trial.control
            evaluationID = id
            evaluationIndex = index
        }
        return Take(id: capture.id, kind: kind, phraseID: phrase?.id, label: phrase?.text,
                    pairIndex: pairIndex, control: control, controlIndex: controlIndex,
                    evaluationID: evaluationID, evaluationIndex: evaluationIndex, recordedAt: capture.startedAt,
                    startedAtUptime: capture.startedAtUptime, stoppedAtUptime: stopUptime,
                    audioStartedAtUptime: capture.audioStartedAtUptime, sampleCount: capture.samples.count,
                    observedHz: hz)
    }

    private func save(_ take: Take, trace: Trace, prompt: Prompt) throws {
        let recordingsWereReady = setupPairsDone && setupControlsDone
        var updated = dataset
        switch prompt {
        case let .pair(_, slot, kind):
            if let prior = dataset.take(in: slot, kind: kind), let index = updated.takes.firstIndex(where: { $0.id == prior.id }) {
                updated.takes[index].supersededBy = take.id
            }
        case let .control(index):
            if let prior = dataset.trainingControl(index), let position = updated.takes.firstIndex(where: { $0.id == prior.id }) {
                updated.takes[position].supersededBy = take.id
            }
        case let .evaluation(id, index, _):
            guard let model = evaluationModel, let position = updated.evaluations.firstIndex(where: { $0.id == id }),
                  updated.evaluations[position].results.count == index else {
                throw PrototypeError.message("The evaluation could not find its model and prompt.")
            }
            updated.evaluations[position].results.append(TrialResult(takeID: take.id,
                spoken: model.predict(trace, combined: false), combined: model.predict(trace, combined: true)))
        case .practice, .dictation: break
        }
        updated.takes.append(take)
        try commit(updated)

        switch prompt {
        case let .pair(_, slot, kind):
            if kind == .spoken {
                if transcriber == nil { checkTranscriber(allowPrompt: true) } else { transcribe(take.id) }
            }
            if dataset.complete(slot) { advanceCollection() }
            else { pairKind = .silent }
        case .control:
            advanceCollection()
        case .practice:
            practiceResult = currentModel?.predict(trace, combined: true) ?? .unsure
        case .evaluation, .dictation:
            break
        }
        // The take that finishes setup's recordings sends the user back to the guide to train.
        if !recordingsWereReady && setupPairsDone && setupControlsDone && currentModel == nil {
            section = .setup
            message = "Recordings ready. Next: train."
        }
    }

    private func transcribe(_ id: UUID) {
        guard let transcriber, !transcribing.contains(id) else { return }
        transcribing.insert(id)
        let audio = store.audioURL(id)
        Task {
            defer { transcribing.remove(id) }
            let result: Result<String, Error>
            do { result = .success(try await transcriber.transcribe(audio)) }
            catch { result = .failure(error) }
            guard let index = dataset.takes.firstIndex(where: { $0.id == id }) else { return }
            var updated = dataset
            switch result {
            case let .success(text):
                updated.takes[index].transcript = text
                updated.takes[index].transcriptionError = nil
            case let .failure(error): updated.takes[index].transcriptionError = error.localizedDescription
            }
            do { try commit(updated) }
            catch { message = "Could not save the transcript. \(error.localizedDescription)" }
        }
    }

    func train() {
        guard canTrain else { return }
        isTraining = true
        practiceResult = nil
        message = nil
        let snapshot = dataset
        let fileStore = store
        Task {
            defer { isTraining = false }
            do {
                let trained = try await Task.detached(priority: .userInitiated) {
                    let result = try ModelBundle.train(dataset: snapshot, store: fileStore)
                    try fileStore.writeModel(result)
                    return result
                }.value
                var updated = dataset
                updated.modelID = trained.id
                try commit(updated)
                model = trained
                message = "Trained both models on \(trained.phrases.count) phrases."
            } catch {
                message = "Training failed. \(error.localizedDescription)"
            }
        }
    }

    func beginEvaluation() {
        guard !isBusy, activeEvaluation == nil, canEvaluate, let currentModel else { return }
        var trials = dataset.phrases.flatMap { phrase in
            Array(repeating: Trial(phrase: phrase, control: nil), count: 2)
        }
        trials += Dataset.trainingControls.map { Trial(phrase: nil, control: $0) }
        var updated = dataset
        updated.evaluations.append(Evaluation(modelID: currentModel.id, trials: trials.shuffled()))
        do {
            try commit(updated)
            evaluationModel = currentModel
            section = .evaluate
            message = nil
        } catch {
            message = "Could not start evaluation. \(error.localizedDescription)"
        }
    }

    // MARK: Dictation

    var isDictating: Bool { capture?.prompt.isDictation == true }

    /// Why the hotkey can't dictate right now, or nil when it can.
    var dictationBlocker: String? {
        if loadingError != nil { return "The local dataset could not be opened." }
        if currentModel == nil { return "Train a model first: collect pairs, then press Train." }
        if motion.rate == nil { return "Waiting for AirPods motion. \(motion.detail)" }
        return nil
    }

    func setDictationEnabled(_ enabled: Bool) {
        dictationEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.dictationKey)
        applyDictationSetting()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do { try LoginItem.set(enabled) }
        catch { message = "Could not change Open at Login. \(error.localizedDescription)" }
        launchAtLogin = LoginItem.isEnabled
    }

    private func applyDictationSetting() {
        if dictationEnabled {
            if hotKey == nil {
                // Carbon delivers hot key events on the main thread.
                hotKey = HotKey(onPress: { [weak self] in
                    MainActor.assumeIsolated { () -> Void in self?.beginDictation() }
                }, onRelease: { [weak self] in
                    MainActor.assumeIsolated { () -> Void in self?.endDictation() }
                })
            }
            do {
                try hotKey?.register()
                hotKeyError = nil
            } catch {
                hotKeyError = error.localizedDescription
            }
            // Keep motion callbacks and timers running at full rate while the app is in the background.
            if backgroundActivity == nil {
                backgroundActivity = ProcessInfo.processInfo.beginActivity(
                    options: .userInitiatedAllowingIdleSystemSleep, reason: "Silent dictation hotkey")
            }
        } else {
            hotKey?.unregister()
            hotKeyError = nil
            if let backgroundActivity { ProcessInfo.processInfo.endActivity(backgroundActivity) }
            backgroundActivity = nil
        }
    }

    private func beginDictation() {
        guard capture == nil, !isTraining, !isRequestingMic else { return }
        if let blocker = dictationBlocker {
            if motion.rate == nil && hasStreamedThisLaunch && !NSApp.isActive { backgroundMotionStopped = true }
            log(DictationEvent(prediction: .unsure, outcome: .rejected(blocker)))
            Feedback.rejected()
            return
        }
        Feedback.started()
        let startedAt = Date()
        capture = Capture(id: UUID(), prompt: .dictation, startedAt: startedAt,
                          startedAtUptime: ProcessInfo.processInfo.systemUptime,
                          audioStartedAtUptime: nil, recorder: nil)
        recordingAt = startedAt
        autoStop = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.finishRecording() }
        }
    }

    private func endDictation() {
        guard isDictating else { return }
        finishRecording()
    }

    /// Dictation takes stay in memory only, unless the user confirms one with `learn(from:as:)`.
    private func deliverDictation(_ recording: Capture, stopUptime: Double) {
        let trace = Trace(recording.samples)
        guard trace != nil else {
            log(DictationEvent(prediction: .unsure,
                               outcome: .rejected("Too short. Hold \(HotKey.shortcutTitle) for the whole phrase.")))
            Feedback.rejected()
            return
        }
        let capture = DictationCapture(samples: recording.samples, startedAt: recording.startedAt,
                                       startedAtUptime: recording.startedAtUptime, stoppedAtUptime: stopUptime)
        let prediction = currentModel?.predict(trace, combined: true) ?? .unsure
        guard let phraseID = prediction.phraseID else {
            log(DictationEvent(prediction: prediction, outcome: .rejected("No phrase recognized."), capture: capture))
            Feedback.rejected()
            return
        }
        if prediction.tentative == true && !typeBestGuesses {
            log(DictationEvent(prediction: prediction,
                               outcome: .rejected("Skipped best guess “\(prediction.text)”."), capture: capture))
            Feedback.rejected()
            return
        }
        let text = dataset.phrases.first { $0.id == phraseID }?.typedText ?? prediction.text
        Feedback.accepted()
        // Give the user a moment to let go of the modifier keys before typing.
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            let outcome = TextOutput.insert(text + " ")
            self?.log(DictationEvent(prediction: prediction, outcome: outcome, capture: capture))
            if !NSApp.isActive { self?.markDictatedOutsideApp() }
        }
    }

    /// Saves a dictation take as a training example for `phraseID` and retrains.
    func learn(from eventID: UUID, as phraseID: UUID) {
        guard let phrase = dataset.phrases.first(where: { $0.id == phraseID }) else { return }
        saveLearned(eventID, phrase: phrase)
    }

    /// Saves a dictation take as a rejection example so similar motion isn't typed again.
    func markNotAPhrase(_ eventID: UUID) {
        saveLearned(eventID, phrase: nil)
    }

    private func saveLearned(_ eventID: UUID, phrase: Phrase?) {
        guard !isBusy, let index = dictationLog.firstIndex(where: { $0.id == eventID }),
              dictationLog[index].learnedTakeID == nil, let capture = dictationLog[index].capture,
              let hz = MotionSample.rate(capture.samples) else { return }
        let take = Take(id: UUID(), kind: .confirmed, phraseID: phrase?.id, label: phrase?.text, pairIndex: nil,
                        control: phrase == nil ? .other : nil, controlIndex: nil, evaluationID: nil,
                        evaluationIndex: nil, recordedAt: capture.startedAt,
                        startedAtUptime: capture.startedAtUptime, stoppedAtUptime: capture.stoppedAtUptime,
                        audioStartedAtUptime: nil, sampleCount: capture.samples.count, observedHz: hz)
        do {
            try store.writeMotion(capture.samples, id: take.id)
            var updated = dataset
            updated.takes.append(take)
            try commit(updated)
            dictationLog[index].learnedPhrase = phrase?.text ?? Control.other.title
            // Keep the capture so Undo can offer the take for relabeling.
            dictationLog[index].learnedTakeID = take.id
            train()
        } catch {
            store.removeUncommittedFiles(take.id)
            message = "Could not save that example. \(error.localizedDescription)"
        }
    }

    var learnedCount: Int { dataset.learnedTakes.count }

    /// Deletes a confirmed take and its motion file, then retrains.
    func removeLearned(_ takeID: UUID) {
        guard !isBusy else {
            message = "Wait for training to finish, then undo."
            return
        }
        guard let updated = dataset.removingLearned(takeID) else { return }
        do { try commit(updated) }
        catch {
            message = "Could not remove that example. \(error.localizedDescription)"
            return
        }
        store.removeFiles(takeID)
        for index in dictationLog.indices where dictationLog[index].learnedTakeID == takeID {
            dictationLog[index].learnedTakeID = nil
            dictationLog[index].learnedPhrase = nil
        }
        train()
    }

    /// Learned takes, newest first, with the phrase each one teaches.
    var learnedTakes: [LearnedEntry] {
        dataset.learnedTakes.reversed().map { take in
            LearnedEntry(take: take, phrase: take.control == .other ? Control.other.title
                : dataset.phrases.first { $0.id == take.phraseID }?.text ?? take.label ?? "")
        }
    }

    private func markDictatedOutsideApp() {
        backgroundMotionStopped = false
        guard !hasDictatedOutsideApp else { return }
        hasDictatedOutsideApp = true
        UserDefaults.standard.set(true, forKey: Self.dictatedKey)
    }

    private func log(_ event: DictationEvent) {
        dictationLog.insert(event, at: 0)
        if dictationLog.count > 20 { dictationLog.removeLast(dictationLog.count - 20) }
    }

    private func commit(_ updated: Dataset) throws {
        try store.save(updated)
        dataset = updated
    }
}
