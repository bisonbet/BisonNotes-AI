# BisonNotes AI features and usage

This page covers how to use BisonNotes AI 3.1. For the illustrated guide, see the
[full user guide](https://www.bisonnetworking.com/bisonnotes-ai-v3-1/). For release-by-release changes, see
[release history](release-history.md).

- [Recording](#recording)
- [Transcription](#transcription)
- [Summaries and AI engines](#summaries-and-ai-engines)
- [Beta features](#beta-features)
- [Importing](#importing)
- [Working with recordings](#working-with-recordings)
- [iPad and iPhone Duo](#ipad-and-iphone-duo)
- [iCloud sync](#icloud-sync)
- [Audio archive](#audio-archive)
- [Privacy and security](#privacy-and-security)

## Recording

- **iPhone and iPad**: record with pause and resume. Recording continues in the
  background and survives calls and screen locks. After an interruption, the
  completed segment is kept. A recording you paused stays paused.
- **Apple Watch**: a single large button starts and stops recording, and mute
  pauses and resumes the same file. The watch records on its own and sends the
  finished file to the phone, even after going offline or relaunching.
  Watch-face complications show the recording state.
- **Mac**: pick any Core Audio input. **Record Meeting Audio** can also capture
  system audio through ScreenCaptureKit and mix it with your microphone. The app
  walks you through the Screen & System Audio Recording permission, including
  the required quit and reopen. If the microphone disconnects, the recording
  falls back to another input and keeps the system-audio track. Before mixing,
  it reduces delayed copies of system audio picked up by the microphone.
- **Control Center**: start or stop a recording from the Controls widget
  (iOS 18+). Mac desktop widgets open the app and start a new recording.
- **Live Transcription**: optional on-device speech-to-text while you record. The
  transcript is saved when you stop.
- **Phone calls**: if a call interrupts a recording running in the background and
  you decline it, miss it, or it goes to voicemail, recording resumes on its own.

### iPhone Action Button

On iPhones with an Action Button:

1. Open **Settings › Action Button**.
2. Choose **Shortcut**, then **Start Recording** from BisonNotes AI.

Pressing the button opens the app on the Recordings tab and starts recording
right away, even when the phone is locked.

## Transcription

| Engine | Description | Requirements |
| --- | --- | --- |
| **On Device (Parakeet)** | Default. NVIDIA Parakeet models run locally through FluidAudio. Supports optional Local Speaker Labels. | iOS 18.5+ or macOS 15+, one-time model download |
| **Mistral AI** | Cloud transcription with Voxtral Mini (`voxtral-mini-latest`), with optional speaker diarization | API key, internet |
| **Whisper (local server)** | Your own Whisper server over REST or the Wyoming protocol | A running Whisper server |

### On Device (Parakeet)

- **Models**: Parakeet v2 for English, or Parakeet v3 for 25 European languages.
- **Setup**: download the model from **Setup › Transcription Settings › On
  Device**. After that, it works offline.
- **Privacy**: audio never leaves the device.

### Local Speaker Labels

Speaker labels are optional and off by default. After a Parakeet transcript
finishes, a local speaker model runs once over the whole recording. Labels work
for new recordings, imports, and transcript re-runs, but never during Live
Transcription.

| Method | Status | Notes |
| --- | --- | --- |
| **Offline VBx** | Recommended | Estimates the number of speakers. Works for any group size. |
| **Nemotron 3** | Experimental | NVIDIA's Nemotron 3 Diarization model, run on the Neural Engine. Supports up to 8 speakers; a ninth voice is merged into another speaker. |
| **LS-EEND** | Experimental | Supports up to 10 speakers, but labels can be over-segmented. Limited to recordings up to one hour. |

- Choose a method, then download its model from On Device settings. Turning
  labels on never starts a download during transcription.
- Each model downloads, unloads, and deletes on its own; removing one leaves the
  others and Parakeet in place.
- If labelling fails, you keep the full unlabeled transcript and see a warning.
  There is no cloud fallback.
- To rename a speaker, open the transcript's speaker controls, rename, and save.
  The new name is used in the transcript and the summary.

### Mistral AI transcription

- Requires Mistral API access. Check your plan before uploading recordings.
- Detects the language automatically, or you can set a language code (`en`,
  `fr`, `es`).
- Accepts MP3, MP4, M4A, WAV, FLAC, OGG, and WebM. Files over 24 MB or about
  22 minutes are split into chunks automatically.
- Uses the same API key as Mistral summaries. Set it in **Setup › AI Settings ›
  Mistral AI**, then choose Mistral AI in Transcription Settings.

### Audio Cleanup

Optional processing before transcription: a high-pass filter, noise gate,
dynamic normalization, and peak limiting.

## Summaries and AI engines

Each summary includes a narrative summary, tasks, reminders, and suggested
titles. Tasks and reminders can be sent to Apple Reminders, Apple Calendar, or
Google Calendar.

| Engine | Description | Requirements |
| --- | --- | --- |
| **On Device AI** | Default. MLX Swift with Ternary Bonsai models. | 4 GB+ RAM, model download |
| **Apple Native** | Apple Intelligence (Foundation Models), fully on-device | iOS 26+ on an Apple Intelligence-capable device |
| **Mistral AI** | Mistral Large 4 (default), Mistral 5 Flash (preview), Mistral Medium 3.5 | API key, internet |
| **Google AI Studio** | Gemini 4 Hydrogen (default), Gemini 3.5 Flash-Lite | API key, internet |
| **Compatible API** | Any OpenAI-compatible chat-completions server (Nebius, Groq, LiteLLM, a llama.cpp server) | Endpoint, usually an API key |
| **Ollama** | A local Ollama server, on native macOS only | Ollama running on the Mac |

### Cloud summary model changes in 3.1

On upgrade, BisonNotes updates saved selections for both providers. If your
active summary model changes, **Summary model updated** shows the old and new
names. Select **Dismiss** to clear the notice permanently. To choose another
model, open **Setup › AI Settings** and configure the provider.

| Previous selection | Replacement |
| --- | --- |
| Gemini 3.7 Flash or Gemini 3 Flash Preview | Gemini 4 Hydrogen |
| Gemini 3.1 Flash-Lite Preview | Gemini 3.5 Flash-Lite |
| Mistral Large (25.12) | Mistral Large 4 |
| Mistral Small 4 (26.03) | Mistral 5 Flash (preview) |
| Mistral Medium (25.08) or Magistral Medium (25.09) | Mistral Medium 3.5 |

If you used Mistral’s previous default without saving a selection, you move
to Medium 3.5. New Mistral setups start with Large 4. Existing Medium 3.5
and Gemini 3.5 Flash-Lite selections stay in place. Inactive providers
update silently. This update leaves your transcription engine unchanged.

Hydrogen uses Google’s sampling defaults and allows up to 65,536 output
tokens, including thinking. Its settings hide the temperature and output
controls. Flash-Lite keeps both controls. BisonNotes splits long Mistral
transcripts into chunks of up to 128,000 tokens.

### On Device AI models

| Model | Size | Minimum RAM |
| --- | --- | --- |
| Ternary Bonsai 2 2B | ~1.21 GB | 4 GB |
| Ternary Bonsai 2 4B (default from 6 GB) | ~1.88 GB | 6 GB |
| Ternary Bonsai 2 9B | ~3.48 GB | 8 GB |
| Ternary Bonsai 2.5 27B (Mac only) | ~8.62 GB | 16 GB |

Devices with 4 GB to under 6 GB start with 2B. The app uses an 8K or 16K
context window, raised to at least 12K for Light thinking. Download a model
from Hugging Face once to use it offline.

On Macs with at least 24 GB of memory, select 27B and turn on **Use draft head**
to download an additional 266 MB. This mode uses temperature zero and turns off
thinking. Standard generation remains available if memory is low.

Older Bonsai models remain available on devices where they are already installed.
Support will end in a future update. Once deleted, they cannot be downloaded again.

### Compatible API model limits

Select a model and check **Effective Model Capabilities**. The context limit
covers the prompt, transcript, and response together. The output limit caps
the response, including reasoning when the provider counts it. Check the
source to see whether values came from the provider or the built-in catalog.
An unknown limit means the app has no confirmed value.

If the model reaches its output limit, the app stops retrying. Try a shorter
summary, turn off optional thinking, or choose a model with a larger output
limit. For empty or repetitive replies, review the model and prompt before
retrying. Cancelling a request cannot undo processing already performed by a
provider.

### Mistral AI setup

Mistral’s Free mode lets you create a key but excludes API usage. Check
[Mistral’s usage limits](https://docs.mistral.ai/admin/billing-usage/usage-limits)
and follow the [setup guide](mistral-free-setup.md) to enable cloud summaries
or transcription.

### Summary options

- **Summary Detail** controls the narrative. On Device AI aims for about 5% of
  transcript words for Brief, 10% for Balanced, and 15% or more for Detailed.
  These targets apply to personal and custom prompts too. Long recordings are
  written in topic sections and joined in order to preserve supporting detail.
  Sectioned and Comprehensive can make one more attempt when a section is
  substantially short, keeping the original if the revision fails. Sparse or
  repetitive material may yield shorter summaries.
- **Processing Mode** in On Device AI settings controls how the transcript is read.
  **Quick** uses large excerpts and aims for speed. **Sectioned** (iPhone and
  iPad default) writes detailed sections with a small overlap. **Comprehensive**
  (Mac default) builds running conversation notes and reviews long summaries for
  contradictions and repetition. It takes longer and can warm the device.
  Regenerate lets you override the mode for one recording.
- **If Comprehensive stops**, the error identifies the stage. BisonNotes tries
  smaller excerpts when mapping or action extraction runs out of space or
  repeats itself. Choose **Continue in Sectioned Mode** in the regeneration
  alert or in Background Processing to skip the conversation map and final
  editorial review. This applies only to that job. Completed passes with the
  same model, instructions and input can be reused.
- Every mode checks tasks and reminders against transcript quotes and reviews
  them for cancellations and duplicates. Review the results before adding them.
- **Thinking** stays off for Quick and Sectioned. Comprehensive can use Light
  for review on supported models while the device is cool and context allows.
- **Background summaries** on supported iOS 26 or later devices can continue
  when iOS grants GPU access for a manually started local summary. Keep BisonNotes
  active if the system does not grant access. If access ends in the background,
  reopen BisonNotes. The summary resumes automatically when the device is cool
  using matching completed passes.
  Automatic summaries and cooling restarts require the foreground.
- **Local summary recovery** saves completed passes on this device. At serious
  or critical temperature the job pauses. With BisonNotes active, work resumes at
  nominal temperature or after more than 30 observed seconds at Fair. Time
  suspended does not count. When notifications are enabled, BisonNotes asks
  you to reopen the app if it detects cooling in the background, then announces
  the restart. iOS may suspend monitoring while the app is in the background.
  Open Background Processing to disable
  **Resume automatically in foreground**, cancel, or retry manually. Changed inputs can require
  recomputation. Cancelling or removing the job clears its saved progress.
- **Comedy Mode**: an optional tone, such as snarky, for engines that use custom
  prompts.
- **Attachments**: attach text, PDF, or other documents to a summary and
  preview them inline.
- **PDF export**: a report with metadata, local and regional maps, and separate
  task and reminder sections.

## Beta features

Open **Settings › Beta Features** (the Beta tab in Mac Settings) and turn on
Beta Features, then each feature you want. Turning the master switch off goes
back to standard behavior but keeps each feature's own settings.

### Summary Prompt

Choose the default prompt for new summaries: Default, Business Meeting, Personal
Notes, or up to five custom prompts.

- Under **Edit prompts**, you can reword Business Meeting and Personal Notes (and
  restore the original), and give each custom prompt a name, wording, and a
  recording type: Auto-detect, Meeting, or Personal Notes.
- A prompt only changes the summary. Tasks, reminders, and titles keep their
  standard prompts.
- Each summary remembers its prompt. **Regenerate** lets you pick a different
  one and always uses the prompt's current wording.
- A custom prompt replaces Comedy Mode. On Device AI keeps Summary Detail.
  Other engines take their length guidance from the custom prompt.

### Transcript Cleanup

Turn on **Clean up transcripts automatically (English only)** to run S1-mini by
Superwhisper on completed file transcripts. It works on Apple silicon Macs and
physical iPhones and iPads. Download S1-mini first, from the Beta Features page
or the transcript editor; turning the setting on never downloads it.

- The original transcript, timing, and speaker labels are always kept. The
  editor lets you switch between **Original** and **Cleaned** and opens on the
  version you saved. A completed cleanup saves Cleaned.
- Summaries, copy, share, and text export use the version you saved.
- The raw transcript is saved first. Cleanup then runs while the app is in the
  foreground, pauses when it goes to the background, and picks up where it left
  off. The editor shows progress, such as "Cleaning… 12 of 40 passages".
- If a passage can't be cleaned, it keeps its original text and the rest is
  still cleaned.
- **Clean up English transcript** in the editor runs a one-time cleanup,
  including on imported text, without turning on automatic cleanup.

## Importing

### Share menu

Share files into BisonNotes AI from Voice Memos, Files, Finder, or other apps on
iPhone, iPad, and Mac.

- **Audio**: M4A, MP3, WAV, CAF, AIFF, AIF
- **Transcripts and documents**: TXT, MD, VTT, SRT, PDF, DOC, DOCX

If another import is already running, the new file waits and is imported on a
later launch rather than being discarded.

### Import From Link

Tap **Import From Link** on the Recordings screen, or choose **File › Import
From Link…** on Mac.

- **Audio and video links**: M4A, MP3, WAV, CAF, AIFF, AIF, MP4, MOV, M4V, AVI,
  and MKV. The audio is extracted from video to M4A.
- **Transcript links**: TXT, MD, VTT, SRT, PDF, DOC, and DOCX. Imported
  transcripts can be summarized without audio.
- **YouTube links**: public captions are imported as a transcript; the video
  itself is not downloaded. If YouTube blocks the request, the app shows steps
  to open the video, copy its transcript, and paste it in.
- Links must use HTTPS, localhost, or a private-network address.

### Video files

Imported video files have their audio extracted to M4A automatically.

## Working with recordings

### Search and date filters

Search Recordings (by name), Transcripts (text and name), and Summaries
(content, tasks, reminders, titles, and recording names). Results update as you
type and ignore case.

To filter by date, tap the filter icon, choose a start and end date, and tap
**Apply**. Both dates include the whole day. A banner shows the active filter;
tap its **X** to clear it. Filters and search can be combined.

### Trim Recording

Open **Trim** from the audio player, or touch and hold a recording and choose
**Trim Recording…**. Choose a start and end point (or tap **Find Trailing
Silence**) and tap **Save as New Recording**. The original is left unchanged.

### Playback

Tap any line of a transcript to play from that point. On iOS and iPadOS 27.1 or
later, when there is room beside the player, the transcript follows playback and
highlights the current passage.

### Combine Recordings

1. On the Recordings tab, open the Recordings menu, choose **Combine**, and
   select two recordings.
2. Tap **Combine**, choose which recording goes first, and check the combined
   length.
3. Tap **Combine Recordings**. You can delete the originals afterwards.

Both recordings must have no transcripts or summaries. Delete those first, and
generate new ones for the combined file.

### Editing and sharing

- Edit a recording's title from the audio player or transcript editor. The
  summary also offers AI-suggested titles.
- Share any recording as an audio file from the share sheet, or choose
  **Export** from the Recordings menu to save several at once.
- Summary PDF and RTF exports offer a version with and without the recording's
  location; the dialog names the place a with-location export would include.

### Deleting

Tap the trash button on a recording. If it has a summary, choose **Preserve
Summary** to keep the summary, or **Delete Everything** to remove the recording,
transcript, summary, and attachments. To remove only a summary or transcript,
open it and delete it there.

## iPad and iPhone Duo

On iPad and iPhone Duo's inner display, summaries, transcripts, and the audio
player open beside the list, and the open item's row is outlined. Picking
another row while a transcript has unsaved edits asks first. Opening or closing
iPhone Duo keeps your section, the open item, and any sheet in place, and
controls stay clear of the fold.

## iCloud sync

iCloud sync is off until you turn it on. When you turn it on, the app shows a
notice that BisonNotes AI and its iCloud uploads are **not HIPAA-compliant**.

- Recordings, transcripts, summaries, and selected settings sync to your private
  iCloud account. Sync runs when the app launches or becomes active.
- **Include audio files in backup** controls whether audio is uploaded and
  restored.
- **Keep on This Device**, from a recording row or the audio player, keeps that
  recording, its transcript, and its summary out of iCloud, and removes the
  copies the app already uploaded.
- Deleting a recording or summary leaves a deletion marker, so other devices
  delete it too instead of uploading it again. Deletions made offline are sent
  when iCloud becomes available.
- When two devices edit the same item, the newest edit wins.
- Audio already on a device isn't downloaded again.
- Older cloud-only items that can't be confirmed as active wait in **Settings ›
  iCloud Sync › Review iCloud Items**, where you can restore or delete them.
- API keys are never included in iCloud settings backups.

**Erase All iCloud Data**, under Advanced Troubleshooting, deletes everything the
app stored in iCloud and leaves the data on your devices alone.

Your devices must use the same Apple ID. A Debug build from Xcode uses the
CloudKit development environment, so it can't see data from TestFlight or App
Store builds.

## Audio archive

Archiving moves a recording's audio to iCloud Drive, and can remove the local
copy. It isn't a deletion: the recording, transcript, summary, tasks, and
reminders stay in the app. You can archive selected recordings or everything
older than a chosen age.

An archived recording shows its iCloud Drive location and a download button.
Restoring copies the audio back, checks that it plays, and removes the iCloud
Drive copy. If the app can't save a location it can track, it keeps the local
audio and doesn't mark the recording archived.

Only iCloud Drive is supported as a destination. Dropbox, Google Drive, Proton
Drive, and other file providers haven't been reliable enough for archive and
restore.

## Privacy and security

- With On Device transcription and On Device AI, no audio or text leaves the
  device. Cloud engines are used only if you choose them.
- API keys are stored in the Keychain and never written to disk in plain text.
- Recordings, transcripts, notes, attachments, and the database use iOS file
  protection.
- Public `http://` and `ws://` endpoints are blocked for Compatible API, Ollama,
  Whisper, and a custom Mistral Base URL. Redirects are checked the same way. `localhost` and private-network IP addresses are allowed.
  **Development Mode: Allow Public HTTP** (one shared setting)
  unblocks any other HTTP address, including hostnames and Tailscale
  `100.x` addresses.
- Exported diagnostic logs leave out recording names, titles, transcript text,
  and coordinates.

> **Not HIPAA compliant.** BisonNotes AI is a personal productivity app and does
> not provide Business Associate Agreements. Don't use it to record or process
> protected health information.
