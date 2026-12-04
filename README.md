# Silent Dictation

A macOS 14+ app that recognizes a small, personal vocabulary of **silently mouthed phrases** from AirPods head-motion sensors, and types the recognized phrase into whatever app you're using. Forked from [oliverbhull/silent-dictation](https://github.com/oliverbhull/silent-dictation)'s research prototype. Data and models stay in `~/Library/Application Support/Silent Dictation/`.

**What it is and isn't.** It's a template matcher over jaw/head micro-motion picked up by the AirPods IMU, not open-vocabulary speech recognition. It recognizes only the phrases you trained (six slots by default), and accuracy depends entirely on your own recordings. Use **Evaluate** to measure it before relying on it.

## Install on your Mac

Requires Swift 6+: Xcode 16+ or just its Command Line Tools (`xcode-select --install`) and AirPods with head tracking (AirPods Pro, AirPods 3rd gen or later, AirPods Max).

```sh
git clone https://github.com/anibahl11/silent-dictation && cd silent-dictation
./scripts/install.sh      # builds, copies to ~/Applications, launches
```

`./scripts/build.sh` alone produces `dist/Silent Dictation.app` without installing.

**Keep permissions across rebuilds (recommended).** The default ad-hoc signature changes every build, so macOS forgets Accessibility, Motion, and Microphone grants each time. Create a stable local identity once: Keychain Access → Certificate Assistant → Create a Certificate… → name `Silent Dictation Local`, type **Code Signing**. Then:

```sh
export SILENT_DICTATION_SIGNING_IDENTITY="Silent Dictation Local"
./scripts/install.sh
```

## First run

The **Get started** tab walks through these steps in the app and checks each one off as it happens.


1. Put in your AirPods, connect them to the Mac, and select them as sound output. The header shows `AirPods streaming` with the observed rate once motion arrives. Allow **Motion & Fitness** if asked.
2. **Collect** pairs (below), then press **Train** (⇧⌘T).
3. Open **Dictate**. Allow **Accessibility** when prompted (System Settings → Privacy & Security → Accessibility) so the app can type into other apps. Until then, results are copied to the clipboard.
4. In any text field, **hold ⌃⌥D**, silently mouth one trained phrase, and **release**. You hear *Tink* on start, *Pop* when a phrase is typed, *Basso* when it's rejected.

The menu bar icon keeps dictation running after the window is closed and has **Open at Login**.

### Learn from use

Dictation takes stay in memory and are discarded unless you act on them. After a result, choose **Correct** (or **It was… → phrase** to fix a wrong or rejected one) in the menu bar or the **Dictate** tab. The take is saved as a training example for that phrase and the model retrains in the background. Typed something when you weren't mouthing a phrase? **Not a phrase** saves that motion as a rejection example, so similar movement is ignored next time; it trains both models and never changes the idle/head motion range. Confirmed by mistake? **Undo** next to the result (or **Undo Learning** in the menu bar) deletes the take and retrains; **Dictate → Learned takes** lists every learned take with **Remove**. Confirmed takes join only the spoken + silent model, so **Evaluate** still compares the two models on equal footing for paired data.

### Typed text per phrase

In **Phrases → Edit**, the optional **Types** column sets what dictation inserts for each mouthed phrase. For example, mouthing "All clear" can type "Thanks, all set!". Changing only the typed text keeps the phrase's recordings and model; changing the phrase itself starts its collection over.

## Transcription (optional)

Spoken reference takes are transcribed only so you can check that you said the label. Recording and training don't depend on it. The app uses the first engine that's available:

1. **Whistle** via a local Memo Agent install (defaults under `~/dev/memo-agent/state/`; override with `SILENT_DICTATION_WHISTLE_PYTHON` and `SILENT_DICTATION_WHISTLE_WEIGHTS`).
2. **Apple Speech, on-device only.** Needs Speech Recognition permission and Dictation's on-device model (System Settings → Keyboard → Dictation). Audio never leaves the Mac.

## Collect, train, and evaluate

- Press **Space** to start and **Space** again to stop. **Esc** cancels the current take. Say the phrase once, then mouth the same phrase silently on the next take. The app advances after completing the pair.
- The six phrases are editable. Each starts with five pair slots. Changing a phrase gives that phrase a fresh set of slots and retains the earlier recordings in the archive. Review a completed pair from the sidebar or **Review last pair** and choose **Redo spoken** or **Redo silent**.
- Review the transcript after each spoken take when a transcriber is available. The displayed phrase is the label. Silent takes and controls never open the microphone. The four training controls include two idle and two ordinary head-movement takes.
- **Train** fits two motion-only template classifiers. One uses the spoken examples and the other adds their paired silent examples, giving silent examples more weight. Both compare time-normalized motion shapes with banded dynamic time warping and use the recorded controls to filter idle and head motion. The app automatically retrains a current model from existing takes when upgrading from the original classifier.
- **Try it** runs a fresh silent take through the combined model. Weak matches appear as **Best guess**, with a second phrase if it scored closely. **Evaluate** saves a shuffled round with two fresh silent takes per phrase and four controls. Both models score the same trials. Results include phrase accuracy, controls rejected, and confusions. Evaluation and practice recordings stay outside training.

Recordings include the original Core Motion timestamps and rotation rate (rad/s) and user acceleration (g) on all three axes. Spoken captures also store mono 16-bit, 16 kHz WAV files and the host uptime when audio recording started. Phase labels, pair slots, superseded takes, transcripts, sample rates, and evaluation results are in `dataset.json`. Use **Local recordings** to find them. The app resumes incomplete pairs and evaluation rounds after relaunch.

## Develop

```sh
swift test -c release
"dist/Silent Dictation.app/Contents/MacOS/SilentDictation" --probe-motion   # 8 s check that headphone motion streams
```

CI (`.github/workflows/ci.yml`) builds, tests, and bundles on a macOS runner on every push.

## Roadmap: iPhone

`CMHeadphoneMotionManager` exists on iOS 14+, and `Dataset`, `Classifier`, and `MotionSample` are Foundation-only, so the recognition core ports directly. The plan is to split them into a shared `SilentDictationCore` package target, then add an iOS app for collection and training. Typing into other iOS apps needs a custom keyboard extension, which can't read headphone motion itself; the likely design is the main app recognizing in the foreground and handing text to the keyboard or to Shortcuts through an App Group.
