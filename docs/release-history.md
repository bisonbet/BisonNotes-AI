# Release history

Highlights by release. Current usage is in [features](features.md), and each
release's complete user guide is in [user-guide](user-guide/README.md).

## 3.1

- **On-device models.** Bonsai 2 replaces the earlier 2B, 4B, and 9B downloads.
  Mac also offers Bonsai 2.5 27B with optional drafting on Macs with at least
  24 GB of memory. Installed legacy models remain selectable until support ends.
- **Long recordings.** Choose Quick, Sectioned, or Comprehensive. Summary Detail
  applies to custom local prompts. The app checks proposed tasks and reminders
  against the transcript and filters empty entries.
- **Local summary recovery.** Completed passes are saved on the device. When
  background GPU access ends or the device gets too warm, a paused summary can
  resume in the foreground. You can turn this off in Background Processing.
- **Cloud summaries.** Google AI Studio now defaults to Gemini 4 Hydrogen.
  Mistral offers Large 4, 5 Flash (preview), and Medium 3.5. The app migrates
  [older selections](features.md#cloud-summary-model-changes-in-31) automatically
  and shows a dismissible notice if your active summary model changes.
- **Compatible API.** Settings show model capabilities and their source. The app
  uses provider limits when available and falls back to its model catalog.
  Empty, repetitive, or truncated responses get specific recovery guidance.
  Reaching the output limit stops automatic retries.
- **Recording.** On Mac, meeting capture reduces delayed copies of system audio
  picked up by the microphone. On iPhone and iPad, interruption recovery respects
  a manual pause and handles overlapping interruptions.
- **Recovery and sync.** Cancelling a summary stops pending work before save.
  Superseded recovery notices clear, restored recording locations sync after
  saving, and logs omit sensitive details from post-save errors.

## 3.0

- **Beta Features page**: a master switch plus one opt-in per feature, on its own
  page in Settings (the Beta tab on Mac).
- **Summary Prompt (beta)**: an editable prompt library with Business Meeting,
  Personal Notes, and up to five custom prompts. Each summary remembers its
  prompt.
- **Transcript Cleanup moves to Beta**: existing users keep it on. The version
  you save, Original or Cleaned, is now what summaries use.
- **Nemotron 3 speaker labels (experimental)**: NVIDIA's streaming diarization
  model on the Neural Engine, for up to 8 speakers. FluidAudio is updated to
  0.17.
- **Trim Recording**: save a start and end clip as a new recording.
- **iPad and iPhone Duo**: summaries, transcripts, and the player open beside the
  list; navigation survives opening and closing iPhone Duo, and controls stay
  clear of the fold.
- **Read along**: tap a transcript line to play from it; beside the player the
  transcript follows playback (iOS and iPadOS 27.1).
- **Call recovery**: a background recording resumes after a declined or missed
  call, or one that goes to voicemail.
- **Lighter iCloud sync**: audio already on a device isn't downloaded again, and
  unchanged rows aren't rewritten on every sync.
- **Privacy**: location in summary exports is opt-in, diagnostic logs leave out
  recording content, and redirects from Google's API are checked by the
  endpoint policy.
- **Reliability hardening**: work that runs after a save can no longer make the
  app treat a saved result as failed. Before this, that could bill an AI
  provider twice for one summary or rerun a finished transcription. Also
  covers audio-session ownership, iCloud placeholders, and faster sync startup.

## 2.5

- On-device English transcript cleanup with S1-mini by Superwhisper. The
  original transcript is always kept.
- Deletions that survive a crash, better handling when storage is nearly full,
  and cache maintenance.
- Advanced Troubleshooting cleanup, and fixes for restoring and downloading
  recordings.

## 2.4

- **Faster iCloud sync**: a routine pass now reads everything in a couple of
  batched requests instead of minutes of per-record calls. CloudKit's
  retry-after requests are honored, and long waits are deferred instead of
  blocking the app.
- Two devices syncing at once no longer erase each other's index entries. Sync
  operations run one at a time and report when a request joined a run already
  in progress.
- Recording metadata syncs without waiting for audio uploads.
- **Interruption recovery**: a phone call now triggers one coordinated recovery
  instead of several competing ones. An unexpected background stop keeps the
  completed segment.
- **Mac meeting capture**: falls back to another microphone automatically and
  keeps system audio when the microphone can't start.
- **Cache maintenance**: model download blobs are released once a model is
  installed (a 7.9 GB model had been using 15.8 GB). CloudKit asset copies and
  the error log are now bounded.
- Sharded models are reported as installed only when every shard is present.
- Deleted imported transcripts no longer come back, and regenerating a summary
  can no longer leave local rows behind.
- In-app Help opens the guide for the installed version.

## 2.3

- **Native macOS app**, replacing Mac Catalyst while keeping the same bundle,
  data, and iCloud container. Adds native windows, Settings, menus and
  shortcuts, RTF/PDF export, a Share extension, and desktop widgets.
- Mac recording with selectable inputs and ScreenCaptureKit meeting audio,
  device-change recovery, and a guided permission flow.
- Ternary Bonsai 27B on Macs with 16 GB or more of RAM.
- Local Speaker Labels for completed Parakeet transcripts (Offline VBx and
  LS-EEND).
- Summary Detail (Brief, Balanced, Detailed) and Thinking (Off, Light) controls
  across engines.
- AWS Bedrock/Transcribe and the embedded llama.cpp engine removed; existing
  selections migrate. Ollama is Mac only, and llama.cpp servers still work
  through Compatible API.
- Import From Link for audio, video, transcript documents, and YouTube
  captions, with hardened downloads.
- VoiceOver labels, values, and hints across iPhone, iPad, Mac, and Apple Watch,
  an adjustable playback scrubber, Reduce Motion support, and accessibility
  audit tests.

## 2.1

- iCloud sync safeguards: the HIPAA notice, **Keep on This Device**, deletion
  markers, and review of older cloud-only items.
- More reliable Parakeet model recovery, and a choice of English v2 or
  multilingual v3.
- Safer audio-session ownership, crash-safe recording recovery, and test plans
  for releases.

## 2.0

- Redesigned SwiftUI interface.
- A new Apple Watch recorder: tap to record, tap to stop, mute to pause.
- On Device AI moves to MLX Swift with Ternary Bonsai models, and older GGUF
  files are cleaned up.
- The watch records on its own and sends complete files to the phone.

## Earlier

- **1.11**: API keys move to the Keychain, file protection is added, cleartext
  endpoints are blocked, and transcript and summary actions move onto the
  items they act on.
- **1.8**: WhisperKit is replaced by Parakeet, and existing users migrate
  automatically.
