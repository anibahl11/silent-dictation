import AppKit
import SwiftUI

/// Menu bar controls, so dictation keeps running after the workspace window is closed.
@MainActor
struct DictationMenu: View {
    @ObservedObject var session: Session
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if !session.setupComplete {
            let progress = session.setupProgress
            Button("Finish Setup (\(progress.done) of \(progress.total))…") {
                session.section = .setup
                openWindow(id: "workspace")
                NSApp.activate()
            }
            Divider()
        }
        Text(session.dictationBlocker ?? "Hold \(HotKey.shortcutTitle) and mouth a phrase")
        if let last = session.dictationLog.first {
            Text("Last: \(last.summary)")
            if last.canLearn {
                if let phraseID = last.prediction.phraseID {
                    Button("Correct · Learn “\(last.prediction.text)”") { session.learn(from: last.id, as: phraseID) }
                        .disabled(session.isBusy)
                }
                Menu("It Was…") {
                    ForEach(session.dataset.phrases) { phrase in
                        Button(phrase.text) { session.learn(from: last.id, as: phrase.id) }
                    }
                }
                .disabled(session.isBusy)
                if last.prediction.phraseID != nil {
                    Button("Not a Phrase") { session.markNotAPhrase(last.id) }
                        .disabled(session.isBusy)
                }
            } else if let learned = last.learnedPhrase, let takeID = last.learnedTakeID {
                Button("Undo Learning “\(learned)”") { session.removeLearned(takeID) }
                    .disabled(session.isBusy)
            }
        }
        Divider()
        Toggle("Listen for \(HotKey.shortcutTitle)", isOn: Binding(get: { session.dictationEnabled },
                                                                  set: { session.setDictationEnabled($0) }))
        Toggle("Type Best Guesses", isOn: $session.typeBestGuesses)
        if !session.canTypeIntoApps {
            Button("Allow Typing Into Other Apps…") {
                TextOutput.requestAccess()
                TextOutput.openAccessibilitySettings()
            }
        }
        if let error = session.hotKeyError {
            Text(error)
        }
        Divider()
        Button("Open Workspace…") {
            session.section = .dictate
            openWindow(id: "workspace")
            NSApp.activate()
        }
        Toggle("Open at Login", isOn: Binding(get: { session.launchAtLogin },
                                              set: { session.setLaunchAtLogin($0) }))
        Divider()
        Button("Quit Silent Dictation") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
