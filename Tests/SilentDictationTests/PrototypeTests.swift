import Foundation
import Testing
@testable import SilentDictation

struct PrototypeTests {
    @Test func timeWarpMatchesDifferentTempoAndRejectsControls() throws {
        let first = UUID()
        let second = UUID()
        let reference = try #require(Trace(motion(0, duration: 1.3)))
        let newTempo = try #require(Trace(motion(0, duration: 2.1, warp: 1.35)))
        let other = try #require(Trace(motion(1, duration: 1.45)))
        let idle = try #require(Trace(motion(nil, duration: 1.5)))
        let classifier = MotionClassifier([
            Example(label: first, pairIndex: 1, kind: .spoken, trace: reference),
            Example(label: second, pairIndex: 1, kind: .spoken, trace: other),
            Example(label: nil, pairIndex: nil, kind: .trainingControl, trace: idle)
        ])
        #expect(reference.distance(to: newTempo) < reference.distance(to: other))
        #expect(classifier.match(newTempo)?.label == first)
        #expect(classifier.match(idle)?.label == nil)
    }

    @Test func closePhrasesReturnTentativeGuessWhileControlsAreRejected() throws {
        let first = UUID()
        let second = UUID()
        let phrase = try #require(Trace(motion(0, duration: 1.5)))
        let idle = try #require(Trace(motion(nil, duration: 1.5)))
        let head = try #require(Trace(motion(0, duration: 1.5, amplitude: 0.7)))
        let classifier = MotionClassifier([
            Example(label: first, pairIndex: 1, kind: .silent, trace: phrase),
            Example(label: second, pairIndex: 1, kind: .silent, trace: phrase),
            Example(label: nil, pairIndex: nil, kind: .trainingControl, trace: idle, control: .idle),
            Example(label: nil, pairIndex: nil, kind: .trainingControl, trace: head, control: .head)
        ])
        let match = try #require(classifier.match(phrase))
        #expect(match.tentative)
        let alternative = try #require(match.alternative)
        #expect(Set([match.label, alternative]) == Set([first, second]))
        #expect(classifier.match(idle)?.label == nil)
        #expect(classifier.match(head)?.label == nil)

        let encoded = try JSONEncoder().encode(classifier)
        var legacy = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "calibration")
        let restored = try JSONDecoder().decode(MotionClassifier.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(restored.match(phrase)?.label == nil)
    }

    @Test func trainAndReloadKeepBothModelsAndExcludeHeldOutAndReplacedTakes() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = DatasetStore(folder: folder)
        var dataset = try store.load()
        let testPhrase = dataset.phrases[0]
        let outdated = take(kind: .spoken, phrase: testPhrase, pairIndex: 1)
        dataset.takes.append(outdated)
        for (channel, phrase) in dataset.phrases.prefix(2).enumerated() {
            for kind in [TakeKind.spoken, .silent] {
                let example = take(kind: kind, phrase: phrase, pairIndex: 1)
                if channel == 0 && kind == .spoken {
                    dataset.takes[0].supersededBy = example.id
                }
                try store.writeMotion(motion(channel, duration: kind == .spoken ? 1.3 : 1.8), id: example.id)
                dataset.takes.append(example)
            }
        }
        dataset.takes.append(take(kind: .evaluation, phrase: testPhrase))
        dataset.takes.append(take(kind: .practice))
        dataset.takes.append(take(kind: .spoken, phrase: testPhrase, pairIndex: 2))
        let control = take(kind: .trainingControl, controlIndex: 0)
        try store.writeMotion(motion(nil, duration: 1.5), id: control.id)
        dataset.takes.append(control)
        try store.save(dataset)
        let loaded = try store.load()
        #expect(loaded.nextPair == PairSlot(phraseID: testPhrase.id, index: 2))
        let fitted = try ModelBundle.train(dataset: loaded, store: store)
        #expect(!fitted.trainingIDs.contains(outdated.id))
        #expect(fitted.spoken.examples.map(\.kind) == [.spoken, .spoken, .trainingControl])
        #expect(fitted.combined.examples.map(\.kind) == [.spoken, .silent, .spoken, .silent, .trainingControl])
        try store.writeModel(fitted)
        let restored = try store.readModel(fitted.id)
        let fresh = Trace(motion(0, duration: 1.7, warp: 1.25))
        #expect(restored.predict(fresh, combined: false).phraseID == testPhrase.id)
        #expect(restored.predict(fresh, combined: true).phraseID == testPhrase.id)
    }

    @Test func confirmedDictationTakesTrainOnlyTheCombinedModel() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = DatasetStore(folder: folder)
        var dataset = try store.load()
        for (channel, phrase) in dataset.phrases.prefix(2).enumerated() {
            for kind in [TakeKind.spoken, .silent] {
                let example = take(kind: kind, phrase: phrase, pairIndex: 1)
                try store.writeMotion(motion(channel, duration: 1.5), id: example.id)
                dataset.takes.append(example)
            }
        }
        let learned = take(kind: .confirmed, phrase: dataset.phrases[0])
        try store.writeMotion(motion(0, duration: 1.6, warp: 1.2), id: learned.id)
        dataset.takes.append(learned)
        // A confirmed take for a phrase that was since renamed has no motion file and must be skipped.
        let orphan = take(kind: .confirmed, phrase: Phrase(text: "Renamed away"))
        dataset.takes.append(orphan)
        try store.save(dataset)

        let loaded = try store.load()
        #expect(loaded.learnedCount(for: loaded.phrases[0].id) == 1)
        let fitted = try ModelBundle.train(dataset: loaded, store: store)
        #expect(fitted.trainingIDs.contains(learned.id))
        #expect(!fitted.trainingIDs.contains(orphan.id))
        #expect(fitted.spoken.examples.map(\.kind) == [.spoken, .spoken])
        #expect(fitted.combined.examples.filter { $0.pairIndex == nil }.map(\.kind) == [.silent])
        let fresh = Trace(motion(0, duration: 1.7, warp: 1.1))
        #expect(fitted.predict(fresh, combined: true).phraseID == loaded.phrases[0].id)
    }

    @Test func removingLearnedTakeDropsItFromTrainingAndDisk() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = DatasetStore(folder: folder)
        var dataset = try store.load()
        let paired = take(kind: .silent, phrase: dataset.phrases[0], pairIndex: 1)
        let learned = take(kind: .confirmed, phrase: dataset.phrases[0])
        try store.writeMotion(motion(0, duration: 1.5), id: learned.id)
        dataset.takes += [paired, learned]

        let refused = dataset.removingLearned(paired.id) == nil
        #expect(refused, "Only confirmed takes can be removed this way")
        let updated = try #require(dataset.removingLearned(learned.id))
        #expect(updated.learnedTakes.isEmpty)
        #expect(!updated.trainingTakes.contains { $0.id == learned.id })
        #expect(updated.takes.contains { $0.id == paired.id })
        store.removeFiles(learned.id)
        #expect(throws: (any Error).self) { try store.readMotion(learned.id) }
    }

    @Test func notAPhraseTakesRejectSimilarMotionInBothModels() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = DatasetStore(folder: folder)
        var dataset = try store.load()
        for (channel, phrase) in dataset.phrases.prefix(2).enumerated() {
            for kind in [TakeKind.spoken, .silent] {
                let example = take(kind: kind, phrase: phrase, pairIndex: 1)
                try store.writeMotion(motion(channel, duration: 1.5), id: example.id)
                dataset.takes.append(example)
            }
        }
        let falseTrigger = motion(1, duration: 1.5, warp: 2)
        let rejection = Take(id: UUID(), kind: .confirmed, phraseID: nil, label: nil, pairIndex: nil,
                         control: .other, controlIndex: nil, evaluationID: nil, evaluationIndex: nil,
                         recordedAt: Date(), startedAtUptime: 100, stoppedAtUptime: 102,
                         audioStartedAtUptime: nil, sampleCount: falseTrigger.count, observedHz: 50)
        try store.writeMotion(falseTrigger, id: rejection.id)
        dataset.takes.append(rejection)

        #expect(dataset.learnedTakes.map(\.id) == [rejection.id])
        #expect(dataset.rejectionCount == 1)
        let fitted = try ModelBundle.train(dataset: dataset, store: store)
        #expect(fitted.spoken.examples.filter { $0.control == .other }.map(\.kind) == [.trainingControl])
        #expect(fitted.combined.examples.filter { $0.control == .other }.map(\.kind) == [.trainingControl])
        // Rejections never set the idle/head motion-size range.
        #expect(fitted.combined.calibration?.minimumMagnitude == nil)
        #expect(fitted.combined.calibration?.maximumMagnitude == nil)
        #expect(fitted.predict(Trace(falseTrigger), combined: true).phraseID == nil)
        #expect(fitted.predict(Trace(falseTrigger), combined: false).phraseID == nil)
        #expect(fitted.predict(Trace(motion(0, duration: 1.6, warp: 1.1)), combined: true).phraseID == dataset.phrases[0].id)
    }

    @Test func phraseOutputIsOptionalAndBackwardCompatible() throws {
        let saved = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","text":"Go ahead"}"#
        let phrase = try JSONDecoder().decode(Phrase.self, from: Data(saved.utf8))
        #expect(phrase.output == nil)
        #expect(phrase.typedText == "Go ahead")
        #expect(Phrase(text: "All clear", output: "Thanks, all set!").typedText == "Thanks, all set!")
        #expect(Phrase(text: "All clear", output: "").typedText == "All clear")
    }

    private func motion(_ channel: Int?, duration: Double, warp: Double = 1, amplitude: Double = 0.07) -> [MotionSample] {
        let steps = Int(duration * 50)
        return (0...steps).map { index in
            let progress = pow(Double(index) / Double(steps), warp)
            let value = amplitude * sin(progress * 4 * .pi) * sin(progress * .pi)
            return MotionSample(timestamp: 100 + Double(index) / 50,
                                rotationX: channel == 0 ? value : 0, rotationY: channel == 1 ? value : 0,
                                rotationZ: 0, accelerationX: 0, accelerationY: 0, accelerationZ: 0)
        }
    }

    private func take(kind: TakeKind, phrase: Phrase? = nil, pairIndex: Int? = nil,
                      controlIndex: Int? = nil) -> Take {
        Take(id: UUID(), kind: kind, phraseID: phrase?.id, label: phrase?.text, pairIndex: pairIndex,
             control: controlIndex.map { Dataset.trainingControls[$0] }, controlIndex: controlIndex,
             evaluationID: nil, evaluationIndex: nil, recordedAt: Date(), startedAtUptime: 100,
             stoppedAtUptime: 102, audioStartedAtUptime: nil, sampleCount: 101, observedHz: 50)
    }
}
