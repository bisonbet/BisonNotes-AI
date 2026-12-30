# BisonNotes Regression Testing Regimen

This regimen protects the release-critical paths that are expensive to rediscover manually: recording file validity, transcription flow, iCloud exclusions, watch transfer state, share import, native Mac behavior, and launch/navigation smoke coverage.

## Local Pre-Merge Gate

Run this before merging code changes that touch app behavior:

```bash
git diff --check
swiftlint lint --reporter summary
xcodebuild test -project "BisonNotes AI/BisonNotes AI.xcodeproj" -scheme "BisonNotes AI" -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -derivedDataPath /private/tmp/bisonnotes-test-derived
```

Expected result: app unit tests, security tests, seeded UI smoke tests, launch tests, and accessibility audit tests pass without live network, CloudKit mutation, microphone input, or model downloads. Local Speaker Labels tests use injected in-memory fakes and temporary cache roots; ordinary pre-merge validation never downloads FluidAudio models or fixtures.

### Swift 6 Verification Gate

The project requires Swift 6 language mode for every first-party Debug and Release
configuration. Verify the project-file count before migration-related delivery:

```bash
rg -n 'SWIFT_VERSION = 5\.0;' "BisonNotes AI/BisonNotes AI.xcodeproj/project.pbxproj"
rg -c 'SWIFT_VERSION = 6\.0;' "BisonNotes AI/BisonNotes AI.xcodeproj/project.pbxproj"
```

The first command must return no configurations and the second must report 24. Run
the focused migration suites, the native macOS Debug build, and the Watch scheme
against isolated DerivedData/package paths as recorded in
`docs/swift-6-migration-evidence.md`. Swift 6 compilation/test evidence does not
replace signed archive, hardware, provider-service, CloudKit, or accessibility-release
validation.

### Local Speaker Labels Focused Gate

The focused iOS unit suites are:

- `BisonNotes AITests/LocalSpeakerAlignmentTests`
- `BisonNotes AITests/LocalDiarizationModelManagerTests`
- `BisonNotes AITests/LocalDiarizationOrchestrationTests`
- `BisonNotes AITests/LocalDiarizationPersistenceTests`
- `BisonNotes AITests/LocalDiarizationAudioReaderTests`
- `BisonNotes AITests/AudioTranscriptionRegressionTests`
- `BisonNotes AITests/ICloudBackupRegressionTests`
- `BisonNotes AIUITests/BisonNotesAIUITests` and `BisonNotes AIUITests/BisonNotesAIAccessibilityTests` for the settings contract and audit navigation

These tests must prove default-off behavior, complete-source single-pass routing after ASR/reassembly, deterministic alignment, independent cache deletion/readiness, missing-model and failure warnings, the one-hour LS-EEND guard, Nemotron 3 asset/weights-version readiness and bounded-memory audio decoding, persistence/rename compatibility, and iCloud exclusion of cache state. Use fake diarizers/downloaders, no network, no model loading, and no committed audio.

The model/accuracy gate is opt-in and excluded from ordinary CI. Before running it, obtain consented non-PHI or license-cleared public fixtures, prefetch models explicitly over HTTPS, and record fixture SHA-256/provenance, actual model on-disk size, device/OS, method, duration, timing, memory/thermal observations, cancellation behavior, and label-quality measurements. Cover one, two, four, six-to-eight, nine-to-ten (to observe Nemotron 3's eight-speaker merge), and ten-speaker cases, overlap/noise, short turns, multilingual audio, a turn across the ten-minute ASR boundary, 30/60-minute files, the over-one-hour LS-EEND guard, and longer VBx and Nemotron 3 meetings (including a speaker who returns after a long silence). Do not publish RAM, device, speed, size, or accuracy claims until this evidence is reviewed.

The opt-in gate must also verify a fresh download, cached airplane-mode reuse, network loss, insufficient disk, retry/relaunch, independent deletes, method switching, cancellation, two serial jobs, and re-running an existing transcript. Keep VBx, experimental Nemotron 3, and experimental LS-EEND results separate; synthetic voices are not the accuracy reference, and evaluation fixtures are not redistributed by the app.

Every mode must confirm that audio remains local after the explicit initial HTTPS download, no API key is needed, and transcription does not silently download a speaker model. Speaker-label failure must retain the unlabeled Parakeet transcript with a visible warning.

## Accessibility Gate

Run the local pre-merge gate after changes that touch SwiftUI layout, labels, navigation, media controls, Settings, Setup, Watch recording, or App Store metadata. The UI test target includes `BisonNotesAIAccessibilityTests.swift`, which uses seeded data and `XCUIApplication.performAccessibilityAudit` for:

- Record
- Recordings list
- Audio Player
- Transcripts
- Summaries
- Summary detail
- Setup
- Settings

Automated audit failures must either be fixed or documented with a specific exception and manual evidence. Keep `docs/accessibility-matrix.md`, `docs/app-store-accessibility.md`, and the public accessibility page in sync with the actual evidence.

### Recordings Readability Focused Gate

Run `BisonNotes AITests/ActionColorContrastTests` and
`BisonNotes AIUITests/RecordingReadabilityUITests`. The color tests resolve light,
dark, and increased-contrast traits against actual system backgrounds. The UI
tests audit the library and open transcription-options sheet in light/dark mode,
verify the largest accessibility text size is really active, scroll to the
choices, cancel/reopen, and open the same sheet from Transcripts and the audio player. Fixtures have
no transcript; these tests never start transcription or download a model.
Contrast audits retain failures on visible controls and complete foreground
text. Dimmed, non-hittable background elements outside the active viewport and
static text partially clipped at its vertical edges are recorded separately;
clipped text is excluded only when its full height can fit after scrolling.
Every exclusion carries the element and viewport bounds in a result attachment.
The alternative action must fit completely inside the options viewport.

Also run `BisonNotes AIUITests/ActionReadabilityUITests`. It checks the native
Recordings overflow menu in light/dark mode, confirms each menu row fits one
standard-height line, opens Archive by Date, and checks Copy/Share/Save contrast
in the beta transcript editor. Largest Text coverage scrolls to the transcript
actions and verifies their contextual labels and touch sizes. Action-focused
audits record any out-of-scope findings as attachments; these do not claim a
whole-screen or whole-app audit. Color tests additionally check 10–18 percent
tinted surfaces in normal and increased-contrast traits.

Run the UI suite sequentially on a compact iPhone, iPhone Duo, and iPad. Keep the
screenshot attachments. On devices, also check Increase Contrast and Reduce
Transparency together and separately, plus the Duo poses listed below. Simulator
contrast results do not replace that manual release gate.

The Local Speaker Labels settings surface must expose the toggle, method names, Recommended/Experimental status, up-to-8 and up-to-10 speaker limitations, status/progress, download/cancel/delete actions, and post-recording-only boundary through text and accessible labels—not color or icons alone. Repository UI audit coverage is automated; physical-device and native-Mac accessibility evidence remains a release-candidate gate.

## iPhone Duo and Adaptive Layout Gate

Run this after changes to navigation, list/detail screens, Record, the audio player, toolbars, or anything that lays out differently by width. The rules these tests protect are in CLAUDE.md under "iPhone Duo layout".

### Automated

Run the UI tests below on three simulators, one at a time — running them in parallel starves the launches and every test times out at its first wait:

- iPhone 17 (compact; the pushed list → detail path)
- iPad Pro 11" (regular; list beside detail, and the side-by-side Record and player in landscape)
- iPhone Duo (its outer display; vertical tab strip and side-strip bars)

```bash
xcodebuild test -project "BisonNotes AI/BisonNotes AI.xcodeproj" -scheme "BisonNotes AI" \
  -destination 'platform=iOS Simulator,name=<device>' \
  -only-testing:"BisonNotes AIUITests/ListDetailSplitUITests" \
  -only-testing:"BisonNotes AIUITests/RecordLayoutUITests" \
  -only-testing:"BisonNotes AIUITests/PlayerLayoutUITests" \
  -only-testing:"BisonNotes AIUITests/BisonNotesAIUITests"
```

Expected: everything passes. Tests that need a pushed detail skip on iPad, and the relaunch-restore test skips where the system did not restore the scene; each skip states why. The decision logic behind these screens is unit-tested in `AdaptiveLayoutContinuityTests.swift` (`ListDetailSplitColumnTests`, `RecordArrangementTests`, `PlayerTranscriptTests`, `UnsavedEditsGuardTests`).

What the simulators cannot do, so these stay manual:

- The Duo simulator opens, closes and folds only from Xcode's Device Hub; nothing in XCTest drives it.
- Its outer display does not rotate under `XCUIDevice.orientation`, so Duo landscape is covered only by the iPhone landscape runs.
- It does not restore scene state after a relaunch.

### Manual, on an iPhone Duo

For each pose — closed portrait, closed landscape (tent), open flat, book, laptop — and in Split View on each half of the inner display:

- Transcripts, Summaries, and the recordings library: open an item from the first rows and from a "Show N more" page. Closing or opening the device keeps the open item. Flat is about 40/60; the book pose rebalances to 50/50 around the fold.
- Transcript editor: edit a segment, then tap another transcript, Cancel, or swipe from the left edge. Each asks Save / Discard / Cancel, and nothing is lost.
- Record: Start Recording is on screen without scrolling; open, the controls and the library/import actions sit either side of the fold with nothing on the crease. Record while folding and unfolding: the timer and live transcript continue.
- Player: open, the transcript follows playback beside the player and tapping a line plays from there; the transport stays put across poses. Play audio while folding and unfolding.
- Pin a Picture in Picture video and repeat Record and the player: nothing clips.
- Largest Dynamic Type sizes in closed landscape: Start Recording and the transport stay reachable.

## Release Candidate Gate

Run the local pre-merge gate, then run:

```bash
xcodebuild test -project "BisonNotes AI/BisonNotes AI.xcodeproj" -scheme "BisonNotes AI Watch App" -destination 'platform=watchOS Simulator,name=Apple Watch Series 11 (46mm)' -derivedDataPath /private/tmp/bisonnotes-watch-test-derived
xcodebuild -project "BisonNotes AI/BisonNotes AI.xcodeproj" -scheme "BisonNotes AI macOS" -destination 'platform=macOS' -configuration Debug -derivedDataPath /private/tmp/bisonnotes-native-mac-derived build
```

Expected result: watch metadata tests pass, the watch scheme builds, and the native Mac target compiles with the current SwiftPM package graph.

Before a native Mac beta or cutover candidate, also archive the native app:

```bash
xcodebuild archive -project "BisonNotes AI/BisonNotes AI.xcodeproj" -scheme "BisonNotes AI macOS" -destination 'generic/platform=macOS' -archivePath /private/tmp/BisonNotes-Native-Mac.xcarchive ONLY_ACTIVE_ARCH=NO EXCLUDED_ARCHS=x86_64
```

### Cloud summary models in 3.1

- Upgrade an existing installation with a [replaced model](features.md#cloud-summary-model-changes-in-31)
  active. Confirm both names in **Summary model updated**, dismiss it, and
  relaunch. The notice should stay dismissed. Repeat with an inactive provider
  and confirm its saved model changes silently.
- Check an unchanged Medium 3.5 or Flash-Lite selection and a fresh installation.
  Neither should show a migration notice. Verify that the transcription engine
  stays unchanged during upgrades.
- With authorized API access, run **Test Connection** and summarize a long
  synthetic transcript using each available model. Check the summary, tasks,
  and reminders. Verify Hydrogen hides temperature and output controls and
  Flash-Lite exposes both. Record model access or quota errors separately.

## Native macOS Phase 3 Exit Gate

Use a signed native build. The Phase 3 gate is complete only when the automated checks are green and every interaction below has been exercised. Record results in `docs/macos-phase-3-exit-report.md`.

### Automated and product inspection

- Run `git diff --check` and normal SwiftLint from `BisonNotes AI/BisonNotes AI` using the committed baseline.
- Build native macOS and iOS Simulator; run the iOS unit-test target.
- Inspect the native product's `Metadata.appintents/extract.actionsdata` for `StartRecordingIntent` and its App Shortcut phrases.
- Inspect the compiled asset catalog for every Mac AppIcon rendition from 16×16 through 512×512 points at 1x/2x.
- Confirm the main window is resizable, honors its minimum size, and reopens after its last window is closed.

### Mac-native interaction pass

- Open Settings with Command-comma; confirm it is a separate, closable Settings window and controls remain scrollable.
- Verify File-menu commands and key equivalents: New Recording (Command-N), Import Audio (Command-I), Import Transcript (Shift-Command-I), and Import From Link (Shift-Command-L).
- Open Import From Link from the File menu and confirm it is a bounded modal attached to the main window.
- Verify Command-1/2/3 navigation and the standard Undo, Redo, Cut, Copy, Paste, and Select All Edit commands in a text field.
- Open summary, transcript, recording/player, recordings-library, location, background-processing, and processing-job windows where data is available. Move and resize them, confirm their whole content scrolls at minimum size, and confirm they close normally.
- From Edit Transcript, open its summary, then close it with both Done and Escape.
- Exercise one representative bounded modal for import, settings/configuration, and content editing.
- In the Shortcuts app, find BisonNotes AI's Start Recording action. Run it once while the app is closed and once while it is already open; each run must activate the native app and start exactly one recording.
- Verify the Dock/Finder icon is the BisonNotes icon rather than a blank placeholder.

Phase 2 hardware/runtime cases such as external-microphone hot swap, ScreenCaptureKit meeting audio, long background processing, export/share destinations, and archive bookmark restoration remain mandatory before Phase 4 beta even if the Phase 3 Mac-idiom gate is green.

## Recorder Startup Responsiveness

Run `RecorderStartupTests`, `AudioInterruptionRecoveryTests`,
`AudioRecorderFallbackTests`, `AudioTranscriptionRegressionTests`, and
`Swift6AudioConcurrencyTests` in the iOS unit-test target after startup changes.
The startup suite uses a worker probe and gated recorder doubles to verify that
`record()` runs off the main thread, false starts are rejected, Stop and newer
requests win, interruption state survives, and usable short audio is retained
for unprocessed-recording recovery. It does not prove microphone capture or
absence of a device-only runtime warning.

With an iPhone attached to Xcode, start ordinary recording and the standard
fallback after Live Transcription fails. Confirm the initial start no longer
reports the synchronous AVAudioSession activation warning, controls stay
responsive, metering advances, and Stop produces playable non-zero audio. Also
stop immediately during startup, start again, and interrupt startup with a call;
confirm no late recording begins, no newer session is deactivated, and usable
audio survives. Repeat without the debugger attached. Pause/resume and existing
continuation startup paths remain separate hardware regression cases.

## Manual Hardware Validation

Simulator tests are not enough for these capabilities. Capture evidence for every release candidate:

- iPhone/iPad: record with the real microphone, stop, verify playback duration is non-zero, and generate a transcript.
- Native macOS: repeat the microphone-only and meeting/system-audio recordings; change the selected microphone, hot-plug an external input during recording, and verify the final audio has no clicks, clipping, gaps beyond the device transition, or duplicated system audio.
- Native macOS capture integrity: start with the built-in input and each USB/Bluetooth input, including Poly Sync 10 when available. Confirm the UI does not enter the recording state until a real input buffer is committed. Mute or otherwise stall the active input and verify the app reports reconnection, retries the engine, and either resumes on confirmed audio or stops and saves the audio captured before the stall.
- Native macOS salvage: with meeting-audio capture enabled, make one track unavailable at a time and confirm the usable microphone-only or system-only track is saved. Force a finalization failure in a development build and confirm the source media remains under Application Support/Recording Recovery and appears in the exported diagnostic inventory.
- Apple Watch: tap to record, mute to pause, unmute to resume, stop, transfer to iPhone, and verify import appears once.
- Parakeet: download or reuse the on-device model on a supported device and transcribe a short known audio fixture.
- Local Speaker Labels: on a supported physical iPhone/iPad and Apple-silicon Mac, explicitly prepare Offline VBx, Nemotron 3, and LS-EEND, run consented completed recordings/imports and re-runs with cached airplane-mode use, verify no Live Transcription labels, inspect the visible fallback warning, rename speakers in the existing transcript UI, and confirm renamed names reach speaker-aware summaries. Capture model/cache lifecycle, duration, memory, thermal, cancellation, and quality evidence separately for each method. No minimum-RAM/device guarantee is established until this gate is measured and approved.
- iCloud: verify eligible content syncs across two devices or matching TestFlight builds, and verify a recording marked Keep on This Device does not sync.
- Share extension: import audio from Voice Memos or Files, then verify the app creates a recording without scanning unrelated shared-container files.
- System integrations: smoke-test Control Center recording and Action Button launch on supported devices.
- Native Mac layout: verify both minimum and wide Settings windows, keyboard focus, VoiceOver order/actions, Voice Control names, text scaling where available, non-color status, progress announcements, and destructive-action confirmation for Local Speaker Labels.
- Accessibility: complete common tasks with VoiceOver and Voice Control on iPhone/iPad; sample Switch Control; verify Full Keyboard Access on iPad keyboard and native macOS; test largest Dynamic Type sizes; test light/dark, Increase Contrast, Reduce Transparency, Bold Text, Grayscale, and Differentiate Without Color; enable Reduce Motion and verify recording indicators remain understandable; test Apple Watch VoiceOver for start, mute, stop, transfer progress, low battery, and error recovery.

For every Mac recording case, capture the first-buffer log line, frame counts at stop, finalization-plan log line, resulting audio duration, and playback of each expected source. Also record screenshots, transcript text, sync/import status, and other relevant log excerpts for the release notes or PR.

### Protected Unchanged Smoke Checks

The aggregate and release-candidate passes must explicitly smoke-test the existing Mistral cloud transcription/speaker-diarization path with its existing API-key/network behavior and the existing Live Transcription recording-time path. Local Speaker Labels must not alter either path or trigger for non-Parakeet engines. Report these checks separately from the local, post-recording diarization gate.

## UI Test Launch Contract

The app supports these DEBUG-only launch arguments for deterministic UI tests:

- `--ui-testing`: enables stable first-launch defaults and the app-ready marker.
- `--reset-test-data`: clears local Core Data rows and test fixture files in the test app container.
- `--seed-sample-recording`: creates a local sample recording, transcript, and summary without microphone, network, CloudKit, or model downloads.
- `--seed-sample-library`: adds six more recordings with transcripts and summaries over recent days, so lists show date sections and a "Show N more" page.
- `--disable-cloud-services`: forces iCloud sync and automatic CloudKit work off for the test process.
- `--show-first-setup`: keeps the first-launch setup screen visible for setup accessibility audits.

Do not use these launch arguments for manual validation of real CloudKit, microphone, watch, or ScreenCaptureKit behavior.
