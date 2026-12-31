# WatchRecorder

100% local, zero-cloud Apple Watch conversation recorder with tiered on-device transcription across **Apple Watch → iPhone (`tinyasr`) → Mac (`whisper.cpp` / Apple `SpeechAnalyzer`)**.

## Architecture & Privacy Guarantees

- **Zero Cloud Upload**: Audio and transcripts never touch any cloud server or iCloud Backup (`NSURLIsExcludedFromBackupKey = true` on Watch, iPhone, and Mac). `LocalNetworkPolicy` rejects any non-local host — only loopback, `.local` (Bonjour/mDNS), RFC1918 LAN IPs, link-local, or private Tailscale (`100.64.0.0/10` / `*.ts.net`) peers are allowed.
- **Tier 1 — Ultra-Low-Battery Apple Watch Capture (`WatchApp/`)**:
  - **No `HKWorkoutSession`**: Uses `AVAudioSession` `.record` with `UIBackgroundModes = ["audio"]` and the built-in mic only.
  - **16 kHz Mono + Large IO Buffer (256 ms in Super Power Saver)**: Minimizes audio-thread wakeups while matching speech recognition's native bandwidth (~11–14 MB/hr `.m4a` AAC-LC).
  - **Two-Stage `Accelerate` (`vDSP`) Conversation VAD (`ConversationVAD`)**:
    1. *Stage 1*: RMS dBFS + adaptive ambient noise floor exits immediately on silence/hum without running FFT.
    2. *Stage 2*: Real FFT speech-band energy ratio (180–3400 Hz), Wiener spectral flatness (rejects broadband noise and pure tones), and Zero-Crossing Rate.
    3. *Pre-roll + Hangover*: Buffers 2.5 s of pre-roll PCM in RAM and only wakes hardware AAC encoding when sustained clear speech is confirmed; holds an 8 s hangover through pauses and rolls over every 15 minutes.
  - **Resilient Interruption Recovery & Background Watch → iPhone Transfer**: Automatically retries audio session resumption after calls/Siri with exponential backoff, mirrors discrete Watch state to iPhone via throttled `WCSession.updateApplicationContext`, supports remote long-press Start/Stop from iPhone, and hands every finalized clip immediately to watchOS's OS-managed `WCSession.transferFile` queue (backed by `.backgroundTask(.watchConnectivity)` and `.appRefresh`) so transfers finish even while the Watch screen is off and locked.
- **Tier 2 — On-iPhone Instant Local Triage & Mac Sync (`App/`, powered by `tinyasr`)**:
  - Receives all clips locally from Apple Watch over peer-to-peer `WatchConnectivity` (works anywhere, even while traveling when Watch cannot join Tailscale) and transcribes them **100% offline on iPhone** using quantized INT4 Zipformer models (`tinyasr` + `tinylid` + Silero VAD + `tinypar`), running automatically in the background (`beginBackgroundTask` + `BGProcessingTask`) or immediately on tap.
  - Keeps peak background memory low (~130 MiB) by loading at most one language model at a time and unloading weights immediately after draining the queue or on memory warnings.
  - Review right on iPhone: **Delete** irrelevant recordings permanently on iPhone (never sent to Mac), or tap **Send to Mac** / **Send All to Mac** on demand.
  - Whenever **Watch or iPhone is charging**, iPhone automatically uploads pending recordings to your Mac over local Wi-Fi or **Tailscale** (including from the background via `beginBackgroundTask` + `BGProcessingTask`) with SHA-256 verification and zero conflict with on-iPhone transcription.
  - Also reads your Mac library over local Wi-Fi / Tailscale so you can search, play audio, Keep, or permanently Delete Mac recordings from iPhone.
- **Tier 3 — Local Mac Archive & High-Accuracy Serial Transcription (`MacApp/`)**:
  - Pure `Network.framework` (`NWListener`) local HTTP server advertising `_watchrecorder._tcp` over Bonjour with pairing-token auth and SHA-256 verified ingest.
  - Runs local transcription **strictly serially** (one job at a time at `.utility` QoS) using either local **`whisper.cpp`** (`whisper-cli` on Apple Silicon Metal GPU, e.g. `ggml-large-v3-turbo.bin` for English, Mandarin, and mixed code-switching) or Apple's built-in on-device **`SpeechAnalyzer` / `SpeechTranscriber`**.
  - Organizes nearby clips into Conversations with Watch marks, inline audio playback, Markdown export, and Keep (`⌘K`) / Permanent Delete (`⌘⌫`).

## Prerequisites & Setup

1. **Configure signing (gitignored)**:
   ```bash
   cp local.xcconfig.example local.xcconfig
   # Edit local.xcconfig with your DEVELOPMENT_TEAM and BUNDLE_ID_PREFIX
   ```
2. **Build native `TinyASR.xcframework` and download offline iPhone models** (~74 MiB gzipped, stored in gitignored `Vendor/tinyasr/`):
   ```bash
   ./tools/build_tinyasr.sh
   ```
3. **Regenerate `WatchRecorder.xcodeproj`**:
   ```bash
   python3 tools/make_project.py
   ```
4. **(Optional) Install local `whisper.cpp` on Mac** for Tier-3 Whisper transcription:
   ```bash
   brew install whisper-cpp
   # Place a GGML model (e.g. ggml-large-v3-turbo.bin) in:
   #   ~/Library/Application Support/WatchRecorder/models/
   # or configure custom whisper-cli / model paths in WatchRecorder Mac Settings.
   ```

## Build, Test & Deploy

```bash
# Run iOS Simulator (including native TinyASR) + macOS test suites
./scripts/test.sh

# Build & install macOS app to /Applications/WatchRecorder.app
./scripts/deploy-mac.sh

# Build & install iOS Companion (+ embedded Watch app) to paired iPhone
./scripts/deploy.sh

# Optional: install Watch app directly in place onto paired Apple Watch
./scripts/deploy-watch.sh
```

## Pairing Setup (Once)

1. Open **WatchRecorder** on your Mac and select **Local Wi-Fi Receiver** in the sidebar.
2. Copy the **Pairing Token** (and note your Mac's `.local` hostname or LAN/Tailscale IP).
3. Open **WatchRecorder** on iPhone → **Setup**, select your discovered Mac, paste the Pairing Token, and tap **Push to Watch**.
4. Start monitoring on Apple Watch (or hold the Watch Status card on iPhone):
   - **Watch → iPhone (always, background-safe)**: Apple Watch automatically hands every clip to `WCSession.transferFile`, transferring in the background even when locked. iPhone transcribes incoming clips locally with `tinyasr` for immediate triage.
   - **iPhone → Mac (Wi-Fi or Tailscale)**: Delete noise right on iPhone, tap **Send to Mac** / **Send All to Mac** on demand, or simply plug in your Watch or iPhone — iPhone automatically uploads pending recordings to your Mac over local Wi-Fi or Tailscale (works at home and while traveling).

## License & Third-Party Credits

WatchRecorder is released under the **Apache License 2.0** (see [LICENSE](LICENSE) and [NOTICE](NOTICE)).

Third-party open-source libraries and speech models used or optionally invoked:

- **[tinyasr](https://github.com/dkaraush/tinyasr)** ([HuggingFace `TelegramMessenger/TinyASR`](https://huggingface.co/TelegramMessenger/TinyASR)) — **Apache License 2.0** (on-iPhone quantized INT4 Zipformer ASR, `tinylid`, and `tinypar` models). Per upstream attribution, models were trained primarily on **[YODAS v3](https://huggingface.co/datasets/espnet/yodas3)** (ESPnet, **CC BY 3.0**).
- **[Silero VAD](https://github.com/snakers4/silero-vad)** (`silero_vad.onnx`, used by `tinyasr` / `tinylid`) — **MIT License**.
- **[whisper.cpp](https://github.com/ggml-org/whisper.cpp)** & **[OpenAI Whisper](https://github.com/openai/whisper)** models (optional user-installed local macOS CLI backend; not bundled) — **MIT License**.
