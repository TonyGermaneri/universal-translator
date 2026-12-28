# Universal Translator

A macOS menu bar app that listens while someone speaks, translates in real time, and shows the translation as a caption overlay that floats above every app, including full-screen ones. It can caption your microphone, everything your Mac is playing, or a single app such as a video call.

It works like a simultaneous interpreter:
- **While someone talks,** the captions show what's settled so far, followed by a few dimmed provisional words.
- **Text shown as final never flips back and forth.** It only becomes final once successive translations agree on it.
- **Word order is handled automatically.** When the target language waits for the verb (Japanese, Korean, German), the translation waits for it too.
- **It hears when a thought is finished.** A small end-of-turn model listens to intonation at every pause. Finished sentences are translated in full about 0.2 s after the speaker stops, and a hesitation mid-sentence doesn't cut the thought in two.
- **A second pass reviews each finished utterance.** A stronger model re-translates it from the recognizer's final transcript, with the earlier sentences as context, and the caption is quietly corrected if the meaning changed.
- **A second listening pass (optional, Mac).** A larger speech model, Whisper, listens to each finished turn again and corrects what the live captions misheard, most of all quiet or technical speech; a corrected sentence is translated again.
- **Two-way captions for a conversation.** With English and Japanese or Korean, one session can caption both languages: whatever is said in one is translated into the other, and each caption line keeps to one language.
- **Spoken translations are optional.** Choose **Enable Speech** in the Mac menu bar to hear each finished translation once. **Speech Options** lets you switch between Apple voices and Supertonic 3, adjust the speaking rate, and preview voices in the target language.

Everything runs on your Mac. The design follows the IWSLT 2025/2026 winning systems; see [docs/RESEARCH.md](docs/RESEARCH.md) and [docs/ROADMAP.md](docs/ROADMAP.md).

There is also an [iPhone and iPad app](#iphone-and-ipad) with the same engine. It shows the captions full screen and listens to the microphone.

## Requirements

- macOS 15 or later on Apple silicon (developed on macOS 27, M3 Max; tested on macOS 15.8, M4). Apple Speech, Apple Translation and the Apple Intelligence model need macOS 26 (Apple Translation's low-latency model, 26.4); on macOS 15, Nemotron and Hy-MT2 (or LM Studio) do all the work, so they must be downloaded before the first session.
- Xcode 27 (Swift 6.2+), or Xcode 26.3 on macOS 15 (the build scripts take care of it). The build uses `xcodebuild`, which compiles MLX's Metal shaders. On a fresh Xcode install, run `sudo xcodebuild -runFirstLaunch` and `xcodebuild -downloadComponent MetalToolchain` once.
- Disk for on-device models, all downloaded from within the app (or, where a network proxy blocks that, by hand with the commands under each model's "Download it yourself", then chosen in Settings; every file is checked against a pinned SHA-256 either way):

  | Model | Size | Use |
  | --- | --- | --- |
  | NVIDIA Nemotron speech | 611 MB (Latin-script languages) or 664 MB (all languages) | Speech recognition |
  | Hy-MT2 1.8B | 1.1 GB (llama.cpp) or 1.9 GB (MLX) | Live translation |
  | Hy-MT3 1.8B | 1.3 GB (llama.cpp) | Live translation (optional, instead of Hy-MT2 1.8B) |
  | Hy-MT2 7B | 4.6 GB (llama.cpp) or 4.2 GB (MLX) | Second pass (optional) |
  | [TranslateGemma 4B](https://huggingface.co/google/translategemma-4b-it) | 2.49 GB (llama.cpp) | Translation to and from Croatian |
  | Silero VAD and Smart Turn | 18 MB | Voice and end-of-turn detection (fetched automatically) |
  | Whisper large-v3-turbo (5-bit) | 574 MB | Second listening pass (optional) |

- Optional: [LM Studio](https://lmstudio.ai), to use any local model instead

## Build and run

```sh
scripts/build-app.sh            # builds with xcodebuild and signs build/Universal Translator.app (embeds llama.framework and MLX's shaders)
scripts/build-app.sh --run      # …and launches it
scripts/build-app.sh --install  # …copies it to /Applications and launches it
swift test                      # unit tests: policy, transcript alignment, frontier, turns, revisions, prompts, reading speed
scripts/evaluate.py --target ja # end-to-end latency, stability and accuracy report (see below)
Tests/tier1/run.sh              # the unit tests, safe on Xcode 26.3 too (keeps Package.resolved as committed)
Tests/tier2/check.sh --network  # build and Mac health (build-app.sh runs it without --network)
Tests/tier3/run.py --speaker    # the built app, live: first run, Dock, both engines, system audio, microphone
```

The script signs with the first *Developer ID Application* or *Apple Development* identity in your keychain (override with `SIGN_IDENTITY`; change the bundle id with `BUNDLE_ID`). A stable signature means macOS keeps the microphone and system-audio permissions across rebuilds.

On first launch the Settings window opens:
1. Under **General**, download the **NVIDIA Nemotron** speech model. Apple Speech is used until it's downloaded. Nemotron warms up in the background when you select an input language or reopen the app. Settings shows the elapsed time and, after a completed load of that model, an estimated time remaining. You can start listening during warm-up. Subsequent sessions using the same model reuse it.
2. For Croatian, select **Croatian (Croatia)** under **I speak** or **Croatian** under **Translate to**. Download **TranslateGemma 4B** when prompted. It translates both directions on-device. For other language pairs, download **Hy-MT2 1.8B** under **Translation** and, optionally, **Hy-MT2 7B**. Apple Translation is used until the live model is ready.
3. Click **Start Listening** or press **⌃⌥⌘T**.

For a conversation in two languages (English with Japanese or Korean), set them as **I speak** and **Translate to** and turn on **Two-way captions** under them. Two-way captions always use Nemotron's multilingual model (also on macOS 26: Apple Speech hears one language at a time), so it must be downloaded first. Spoken translations are off in two-way.

On macOS 15 there's no Apple Speech or Apple Translation to fall back on: Settings → General lists the models to download under **Before you start**, and listening starts once they're in place.

### Two Mac builds

The Mac app comes in two builds of the same sources, chosen with `MACOS_TARGET` (read by Package.swift and the build scripts):

| `MACOS_TARGET` | Runs on | Difference |
| --- | --- | --- |
| `26.4` (default) | macOS 26.4 and later | Apple Translation's low-latency model (`TranslationSession.Strategy`), compiled in under `TRANSLATION_STRATEGIES` |
| `15` | macOS 15 and later | Apple Translation uses its standard model only |

```sh
scripts/build-app.sh                    # the macOS 26.4 build
MACOS_TARGET=15 scripts/build-app.sh    # the macOS 15 build
MACOS_TARGET=15 swift test              # tests against the macOS 15 build
```

Xcode 26.3 and earlier (Swift < 6.3) ship the macOS 26.2 SDK, which has no strategies, so they always make the macOS 15 build. CI tests and builds both; a release publishes both zips (`…-macOS.zip` and `…-macOS15.zip`).

### Keeping macOS 15 working

macOS 26 is the reference; macOS 15 gets the same app without Apple's engines. When changing code:

- **macOS 26 APIs** (SpeechAnalyzer, the direct `TranslationSession` initializer, FoundationModels, …): gate them with `@available`/`#available(macOS 26, *)` or `Platform.hasAppleModels`, and give macOS 15 a Nemotron/Hy-MT2 path or hide the feature. On macOS 15 never fall back to an Apple engine; throw or turn the feature off instead (see `EngineError.modelsRequired`, the `selectable` engine lists and `AppSettings.withoutUnavailableEngines()`). Building on macOS 15 lists every miss as "is only available in macOS 26.0 or newer".
- **macOS 26.4 APIs** (such as `TranslationSession.Strategy`): wrap them in `#if TRANSLATION_STRATEGIES || os(iOS)`, so only the macOS 26.4 build (and iOS, whose floor is 26.4) compiles them. `@available(macOS 26, *)` isn't enough: the macOS 15 build fails with "is only available in macOS 26.4 or newer". `AppleTranslator` has a short `#else` copy for the macOS 15 build; keep the two in step.
- **FoundationModels stays weak-linked**, because it doesn't exist on macOS 15. Tier 2 checks it on every build.
- **Floors:** `.macOS(.v15)` or `.macOS("26.4")` in Package.swift, following `MACOS_TARGET`. `LSMinimumSystemVersion` in Resources/Info.plist stays 15.0, and `scripts/build-app.sh` sets each build's own. iOS stays at 26.4; the iOS project compiles most of `Sources/UniversalTranslator`, so shared code must still build for iOS.

On macOS 15 the newest Xcode is 26.3 (Swift 6.2). mlx-swift's manifest asks for Swift tools 6.3 (for a Linux-only feature), so `scripts/build-app.sh` and `Tests/tier1/run.sh` use a local copy of the pinned revision with only that line lowered (`scripts/vendor-mlx-swift.sh`) and put back Package.resolved, which resolving on Swift 6.2 rewrites. After a bare `swift test` or `xcodebuild` on macOS 15, run `git checkout Package.resolved`.

CI builds both on macOS 26 only, so the macOS 15 path is checked on a macOS 15 Mac with three test tiers:

| Tier | Command | Checks | When |
| --- | --- | --- | --- |
| 1 | `Tests/tier1/run.sh` | Unit tests, including the app's engine choices on both systems: each decision takes `hasAppleModels`, so one Mac checks the macOS 15 and macOS 26 answers. `Tests/tier1/mutate.py SPEC.json` breaks each listed decision in turn and reports any that no test caught. | Every change (seconds) |
| 2 | `Tests/tier2/check.sh [--network]` | Build and Mac health: floors, Package.resolved pins, the vendored mlx-swift, deployment target, weak FoundationModels, MLX shaders, signature, build stamp. `--network` checks that model downloads get through a TLS-inspecting proxy. | Every build (`build-app.sh` runs it) |
| 3 | `Tests/tier3/run.py [--quick] [--speaker]` | The built app, live (about 20 minutes): first-run gate, Dock, overlay on each display, hover grip, reading aids, model import, transcript file, both engines, Japanese/Chinese/Korean → English limits, two-way captions (Japanese and Korean ⇄ English), the second listening pass, second pass, memory release, system audio, microphone (`--speaker` plays speech aloud). | Before changes to engines, audio or windows |

Tier 3 needs the models downloaded (Nemotron Latin and multilingual, Silero VAD, Smart Turn, both Hy-MT2 1.8B builds) and refuses to run while any copy of the app is running. A bug found while running the app gets a test in the tier that would have caught it.

## iPhone and iPad

The iOS app (iOS/iPadOS 26.4 or later) shares the Mac app's speech, translation and caption code: `iOS/UniversalTranslator.xcodeproj` compiles `Sources/UniversalTranslator` directly, except the Mac-only files listed in the project, and adds its own screens in `iOS/UniversalTranslator/`. iOS doesn't allow these Mac features, so the iOS app works differently:

- **Full-screen captions instead of a floating overlay.** Tap the captions to hide the controls. **Flip** turns them upside down for the person across the table. Caption appearance and layout (rolling, stacked or marquee) use the same settings as the Mac overlay.
- **A notepad of the session.** Every finished translation stays on screen above the captions, in paragraphs split where the speaker paused, with what was said under each. It follows the newest text until you scroll back to read. Turning the microphone on starts a new session, and the transcript and its export cover the same session. Settings → Notepad turns it off, hides the original, or changes its text size.
- **Microphone only.** Apps can't record what other apps are playing. The input can be the built-in mic, a headset or a Bluetooth mic.
- **Listening stops in the background** and restarts when you come back, because iOS doesn't let background apps use the GPU the translation models run on. The screen stays on while the app is listening.
- **Model size is limited by memory.** iOS caps each app's memory, so Hy-MT2 7B (the optional second pass) only fits on devices with plenty of RAM. The app greys it out where it won't fit. Hy-MT2 1.8B, Nemotron, Apple Speech and Apple Translation work on the rest.
- **Older devices use Apple's dictation model.** Devices without Apple's newer `SpeechTranscriber` get `DictationTranscriber` instead.

To run it on your device:

1. In Xcode → Settings → Accounts, add the Apple ID of your developer team. The project uses automatic signing with team `89NT2R3S2T`; change `DEVELOPMENT_TEAM` for another team.
2. Turn on Developer Mode on the iPhone or iPad (Settings → Privacy & Security), and connect it by USB once to pair it.
3. Either open `iOS/UniversalTranslator.xcodeproj` and press Run, or run:

```sh
scripts/build-ios.sh            # builds for the connected device (with none, checks that it compiles)
scripts/build-ios.sh --run      # …installs it on the device and launches it
```

The scheme runs the Release configuration, because in a Debug build MLX's C++ is unoptimized and too slow for live captions.

## Releases

Pushing a version tag publishes a signed and notarized Mac app on the [Releases](https://github.com/TonyGermaneri/universal-translator/releases) page:

```sh
git tag -a v0.2.0 -m "Universal Translator 0.2.0" && git push origin v0.2.0
```

`.github/workflows/release.yml` builds the tagged commit and signs it with the Developer ID certificate. Apple then notarizes it, the workflow staples the ticket, and the zip, its checksum and notes go into the release. The tag sets the app's version. A tag with a hyphen (`v0.2.0-rc1`) is published as a prerelease. To check the credentials without publishing, run the workflow from the Actions tab: the notarized zip is kept as the run's artifact.

It uses these repository secrets:

| Secret | Contents |
| --- | --- |
| `MACOS_CERTIFICATE_P12` | Base64 of the *Developer ID Application* certificate exported from Keychain Access as a .p12 (`base64 -i cert.p12 \| gh secret set MACOS_CERTIFICATE_P12`) |
| `MACOS_CERTIFICATE_PASSWORD` | The .p12's password |
| `MACOS_SIGN_IDENTITY` | The identity's full name, e.g. `Developer ID Application: Name (TEAMID)` |
| `NOTARY_KEY_P8`, `NOTARY_KEY_ID`, `NOTARY_ISSUER_ID` | An App Store Connect API key (the .p8 as text or base64), its key ID and its issuer ID |

`scripts/package-macos.sh v0.2.0` makes the same zip locally in `dist/`. It signs with your Developer ID and notarizes when `NOTARY_KEY_PATH` (or `NOTARY_KEY_P8`), `NOTARY_KEY_ID` and `NOTARY_ISSUER_ID` are set. Every push to `main` also runs `.github/workflows/ci.yml`, which covers the tests, an ad-hoc signed Mac build (kept as an artifact for 14 days) and the iOS compile check.

## How it works

```
mic / system audio / app ─▶ capture ─┬─▶ Silero VAD ─▶ turn detector ◀─ Smart Turn (on pauses)
                                      │                     │ end of turn: recognizer catches up (no forced finalize)
                                      └─▶ speech recognizer ◀┘   Nemotron (default) │ Apple SpeechAnalyzer
                                                 ▼
                    TranscriptBuffer ─▶ SourceFrontier ─▶ SimulPolicy ─▶ overlay + transcript window
                                       (stable words,     (agreement,      (committed │ provisional)
                                        utterance = turn)  forced prefix)        ▲
                                                 second pass: RevisionPolicy ◀──┘ (from the final transcript)
```

1. **Audio.** The microphone (any input device), all audio the Mac is playing, or one app and its helper processes. The last two use a Core Audio process tap; the audio keeps playing normally.
2. **Voice and end of turn.**
   - Silero VAD v6 scores every 32 ms of audio.
   - At each pause, Smart Turn v3.2 judges from intonation and pace whether the speaker has finished. When it's confident, the turn ends about 0.2 s after the last word; otherwise it waits up to 1.4 s.
   - Without the models, a level meter and a fixed 0.7 s pause are used.
3. **Speech recognition.**
   - **NVIDIA Nemotron 3.5 Streaming (default):** words every 0.56 s, never revised. At the end of a turn the current chunk is padded with silence and decoded at once.
   - **Apple SpeechAnalyzer:** in-progress text about once a second. At the end of a turn it's fed a second of silence so it catches up immediately, and its final transcript later corrects the original-language line and feeds the second pass.
   - Neither recognizer is ever forced to finalize: `finalize(through:)` garbles the words around the forced point.
4. **Stable source frontier.** Final words count immediately. In-progress words count once two consecutive hypotheses agree on them and they've existed for 250 ms. The translation unit is the **utterance**: one turn. Long monologues are finished at the stable edge after 40 words.
5. **Simultaneous policy (`SimulPolicy`).** Each time the stable source grows, the translator is asked to *continue the committed translation* (prefix forcing). Only the longest common prefix of two consecutive translations is committed (LocalAgreement). The rest shows as provisional text with its last few units hidden. A per-language profile sets the agreement unit (words, or characters trimmed to particles for Japanese and Chinese) and the maximum wait before a commit is forced. The "Responsive ↔ Stable" control scales those values.
6. **On-device translation LLM (`LocalLLM` with llama.cpp, or `LocalMLX` with MLX; both on the GPU).** Tencent's Hy-MT2 1.8B (Apache-2.0). The two engines share one contract (`CompletionRunner`) and the same decoding features:
   - **Prompt-cache reuse:** only the new tokens are processed on each update.
   - **Token healing:** a committed prefix that ends mid-token continues naturally.
   - **SSBD:** the previous translation is verified as a speculative draft and kept wherever the model nearly agrees.
   - **Valid UTF-8 only:** generated text never breaks a multi-byte character.
   - **Short live steps:** each live update generates at most 12 new tokens; finals translate in full.
   - **Context only from six words on:** earlier sentences are given as background once the utterance is long enough, since small models otherwise translate the background.
7. **Second pass (`RevisionPolicy`).**
   - Hy-MT2 7B re-translates each finished utterance from the final transcript, with recent context.
   - The caption is revised only if the content changed meaningfully, at most once, while it's still on screen, and only during pauses. A bigger change is required when the transcript didn't change, so the 7B's rewording isn't shown.
   - Candidates that add a sentence or change length a lot are rejected, and fragments cut mid-speech are skipped.
   - Changed words are highlighted briefly.
8. **Second listening pass (optional, Mac only; Settings → General → Speech recognition).** OpenAI's Whisper large-v3-turbo (whisper.cpp, 5-bit) hears each finished turn again: the live recognizer's final result, whose start and end are exact. The app keeps the last 90 seconds of audio for it.
   - It starts a turn whenever no live translation is running and takes about a second for an 8-second turn. A live translation asked for meanwhile runs slower (2.3 s instead of 0.5 s), so first caption words come about 0.3 s later on average.
   - Each finished sentence takes its part of the turn's re-heard text, found by lining Whisper's words (characters for Japanese and Chinese) up with the live ones. Word times aren't needed: Nemotron gives none for English, and cutting by estimated times handed Whisper the wrong audio.
   - Whisper's text replaces the live text on the original-language line, in the transcript and for the second pass, unless it's empty, a sound tag, a decoding loop, far too long, or one of the sign-offs Whisper writes over silence ("Thank you for watching", 「ご視聴ありがとうございました」).
   - Without a second translation pass, a sentence Whisper heard differently is translated again by the live model (no extra memory); that re-translation isn't interrupted by live captions.
   - whisper.cpp and llama.cpp each bring their own copy of ggml (different versions); the app calls only `whisper_*` and `llama_*` functions, and tier 2 checks both run in the built app.

| Recognizer | Notes |
| --- | --- |
| **NVIDIA Nemotron** (default) | Most accurate in our tests (1.2% WER) and steadiest; 40 locales. 611–664 MB download. |
| Apple Speech | Built in, no download; 2.8% WER, text arrives about once a second. |

| Live translator | Notes |
| --- | --- |
| **Hy-MT2 1.8B** (default) | Steadiest captions, with context. Live update p50 70–80 ms. |
| Hy-MT3 1.8B | llama.cpp only. Better Japanese → English (live chrF 66.5, close to Hy-MT2 1.8B with the 7B second pass at 64.6, in 1.8 GB instead of 6.5 GB); worse English → Japanese live (46.4 vs 50.7). |
| Apple Translation | No download and fast, but it can't continue a prefix, so captions change more. |
| Apple Intelligence model | On-device LLM with context; slower. |
| LM Studio | Any OpenAI-compatible server. **Fast mode** uses raw completions with the model's chat template (detected from its name: ChatML, Qwen 3, Llama 3, Gemma, Mistral, Phi, Hy-MT2) and continues the committed translation like the built-in engine. Unknown models use the chat API. |

Second pass: Hy-MT2 7B (default), Hy-MT2 1.8B, Apple Translation high fidelity, Apple Intelligence, LM Studio, or off.

The translation models are freed from memory 90 seconds after listening stops, and the 7B second pass as soon as macOS reports memory pressure while listening (live captions go on with the 1.8B).

The Hy-MT2 models run on **llama.cpp** (default) or **MLX** (Settings → Translation → Engine), each with its own download. In the app llama.cpp is faster: live p50 70–84 ms vs 85–108 ms, and final captions 26–75 ms sooner. MLX's 8-bit 1.8B is closer to Tencent's full-precision model, but no steadier on screen. Details in [RESEARCH.md](docs/RESEARCH.md#3-translation-models).

### Measured (M3 Max, `scripts/evaluate.py`, 19 utterances per language, synthesized speech)

| Target | Live update p50 | Final caption after speech ends | Flicker (NE) | Committed text changed | Speech WER |
| --- | --- | --- | --- | --- | --- |
| Japanese | 78 ms | 442 ms | 0.36 | 0.00 | 1.2% |
| German | 77 ms | 425 ms | 0.05 | 0.00 | 1.2% |
| Spanish | 69 ms | 413 ms | 0.02 | 0.00 | 1.2% |

Japanese flickers more because its verb comes last, so provisional words change more often. Speed depends on what else is using the GPU.

### Measured the other way: speech in Japanese, Chinese or Korean → English captions

M4, `scripts/evaluate.py --source <locale> --revision off`, the same four passages spoken by the macOS voices, scored against the English passages (llama.cpp; MLX's chrF is within two points, its final captions 90–150 ms later). English → Japanese on the same Mac for comparison.

| Speech → captions | Recognition error | First caption after the speaker starts | Final caption after speech ends | chrF vs reference | Script alone (`--script-only`, no speech) |
| --- | --- | --- | --- | --- | --- |
| English → Japanese | WER 1.2% | 2.0 s | 0.56 s | 50.7 (Japanese characters) | 55.1 |
| Japanese → English | CER 2.9% | 4.3 s (monologue: 8.1 s) | 0.76 s | 62.6 | 63.3 |
| Chinese (Mainland) → English | CER 1.1% | 3.5 s | 0.47 s | 62.8 | 68.3 |
| Chinese (Taiwan) → English | CER 3.7% | 3.4 s | 0.52 s | 60.3 | 68.8 |
| Korean → English | WER 11.2% (CER 0.8%: spacing) | 5.0 s | 0.54 s | 64.4 | 65.6 |

Japanese, Chinese and Korean captions come a clause at a time: the translator gets the speaker's words up to the last comma or full stop (or after 16 words without one). Japanese and Chinese, written without spaces, are split into words first. Word by word was faster (Japanese 2.5 s) but English made from half a clause in a verb-final language was often wrong and stayed on screen (chrF 56.1); waiting for the whole utterance, as before, took 6.3 s on average and 31 s for a 30-second run-on. Japanese turns end on the audio that follows the speaker's pause rather than on inserted silence, which cost the next turn its first word (三月の出荷 → の出荷); its final captions come about 0.26 s later for it. With the Hy-MT2 7B second pass (`--revision localLLMLarge`), the captions as finally shown score 64.6 for Japanese, 64.2 for Chinese and 66.2 for Korean, revised a median 2–3 s after they first appear; the app then uses about 6.4 GB of memory instead of 1.6 GB (Settings → Translation shows the expected memory for the chosen models against your Mac's, as a bar that turns amber and red when little is left for other apps). chrF varies by about 4 between identical runs, because recognition does. Nemotron's own zh-TW setting writes only `<unk>`, so Taiwanese (and Hong Kong) speech is recognized as Mandarin and shown in Traditional characters; its errors are mostly Taiwanese words (快取, 伺服器).

### Measured: the second listening pass

M4, macOS 15, `scripts/evaluate.py --sloppy --two-way --second-listening --revision off` (llama.cpp, Hy-MT2 1.8B): a messy two-way meeting made on purpose (technical English and Japanese over a Japanese side conversation, a quiet English speaker 14 dB down, English asides). Words (characters for Japanese) of each speaker found in the captions' original line, three runs:

| | English | Quiet English speaker | Japanese | Made up: English, Japanese | First caption words, finished caption |
| --- | --- | --- | --- | --- | --- |
| Live recognition (Nemotron) | 92 % | 62–70 % | 76–78 % | 12–14 %, 19 % | 3.2 s, 0.6 s after the speech |
| After the second listening pass | 95 % | 86 % | 84–87 % | 11–16 %, 11–13 % | 3.6–3.9 s, 0.6–0.7 s |

"Made up" is recognized text that matches nothing anyone said; product names a Japanese speaker says (KVM, UEFI) count as said when written in Latin letters. Most of what's left is technical words misspelled (Kimu for QEMU), by both models. An English turn split off where the speaker changes language is re-heard only up to where the next turn begins: given the interpreter's Japanese too, Whisper wrote it as English. When the live model misses the Japanese after an English turn altogether, the turn isn't split, and Whisper still translates that Japanese now and then (2 runs in 3 here). Whisper sometimes gets stuck repeating itself; a stretch of four or more words (eight characters in Japanese or Chinese) written three or more times in a row is kept once. Voice detection sensitivity (Settings → General) made little difference here: at 80 % the quiet speaker's live text went from 70 % to 75 % but came out at 86 % after the pass either way, and first captions came about a second later; at 90 % turns ran longer and made-up English rose (Whisper looped). A speaker 22 dB down got no English captions at 60 % or 80 %: the speech was detected, but the live model wrote no words for it. The 16-bit Whisper file (1.6 GB) recognized as much as the 5-bit one (574 MB). The app's resident memory grows by about the model's size.

### Measured: two-way captions

M4, macOS 15, `scripts/evaluate.py --mixed --two-way --revision off` (llama.cpp, Hy-MT2 1.8B): the passages' segments alternate between English (Samantha) and the other language's voice, as an interpreter would, plus one-word replies in Japanese. chrF is scored against the other language's passage text.

| Pair | Parts heard in the right language | Recognition | Into English: chrF, first caption | From English: chrF, first caption |
| --- | --- | --- | --- | --- |
| Japanese ⇄ English | 37 of 42 | CER 2.0 %, WER 1.6 % | 61.8, 4.3 s | 48.7, 1.9 s |
| Korean ⇄ English | 25 of 26 | CER 3.4 %, WER 1.2 % | 63.3, 5.2 s | 46.9, 2.2 s |

Nemotron runs on its "auto" prompt and restarts after every turn: without the restart, Japanese right after English lost its first words (CER 13.6 %). Its own language tag is almost never written while streaming, so each turn's language comes from its script (kana and kanji, or hangul, against Latin letters); a few English words inside a Japanese sentence (「このPDFを…」) stay part of it. Most misses are one-word replies (はい, "Right.") that came out empty, which happens one-way too. Chinese isn't offered yet: mainland Chinese scored CER 4.5 % (one English turn swallowed the start of the Chinese after it), and English into Traditional Chinese chrF 13.

## The overlay

A borderless, non-activating `NSPanel` that never takes focus.

- **Captions:**
  - Marquee (the default: full width along the bottom of the screen), roll-up (last N lines, measured with TextKit), or stacked layout.
  - Marquee: one line scrolls across like a news ticker, toward where the language starts reading (left to right for Arabic and Hebrew). It moves at a steady speed (10 characters/s by default) and speeds up, to at most 30, while words wait off screen, so it keeps up with the speaker. The original speech scrolls on its own line. Auto-hide and auto-clear wait until the text has scrolled away.
  - Committed text at full strength, provisional words dimmed or italic, newly final words fade in.
  - Revised words get a brief highlight.
  - Optional original-language line, a "behind" badge when translation lags, and a "Paused" badge.
  - Respects Reduce Motion (the marquee shows rolling captions instead).
- **Readability:**
  - A reading-speed limit (17 characters/s by default; Chinese and Japanese characters count as two). A line that hasn't been on screen long enough to read stays, and the caption grows by a line instead.
  - Captions clear after 12 s of silence, but never before the last one has been read.
- **Indicators:** a listening/speaking dot and a privacy symbol beside it (a lock means nothing leaves this Mac; a network symbol means recognized text goes to another machine).
- **Placement:**
  - Main display, the display with the pointer, or a specific display.
  - A 9-point anchor grid with margins, or drag it anywhere when unlocked; adjust width with the ↔ handle.
- **Window:**
  - Stays above apps, above the menu bar, or above everything including full-screen apps.
  - Click-through when locked; all Spaces; can be hidden from screen recording; auto-hides when idle.
- **Typography and background:** any font, size, weight and colour; outline; shadow; box or no background; blur; corner radius; padding; border; opacity.
- **Presets:** Subtitles, Broadcast lower third, Teleprompter, News ticker, Minimal outline, High contrast. Settings export and import as JSON.

## Transcript, shortcuts and menu

**Transcript window** (menu bar → **Show Transcript**, ⌘T in the menu): the whole session with the original under each translation. It follows the latest line until you scroll up, then offers **Latest**. It has search, copy, text size, revision markers, and export to `.srt`, `.vtt` or `.txt`.

Global shortcuts (rebindable; no Accessibility permission needed):

| Shortcut | Action |
| --- | --- |
| **⌃⌥⌘T** | Start or stop |
| **⌃⌥⌘P** | Pause or resume (models stay loaded; the sentence in progress is finished) |
| **⌃⌥⌘O** | Show or hide the overlay |
| **⌃⌥⌘L** | Lock or unlock the overlay |
| **⌃⌥⌘K** | Clear captions |
| None by default | Show the transcript |

The menu bar menu shows whether anything leaves the Mac. It also switches what to listen to (the microphone, all system audio, or an app that's playing audio), the target language, and the Responsive/Balanced/Stable timing.

**Settings → Speech** on Mac, iPhone and iPad remembers each model’s voice for each target language. To hear the neural voices, select **Supertonic 3**, download the 139 MB pack, choose a voice, and click **Preview Voice**. One download includes all ten voices and supports 31 languages offline. For other target languages, the app uses an installed Apple voice. Speaking rate, volume, and microphone muting work with both models. [Supertonic 3 model and voice samples](https://huggingface.co/Supertone/supertonic-3) · [Core ML model license](https://huggingface.co/FluidInference/supertonic-3-coreml/blob/2b5b939dfa1bca362c5212dcafeb8aadde90b1bc/LICENSE)

## Testing and evaluation

`scripts/evaluate.py` synthesizes four passages with `say`: meeting talk, a technical explanation, short questions, and a run-on monologue. It plays each through the real app in real time, with isolated settings, and reports:
- live update latency (p50/p95);
- time to the first caption;
- final translation latency, measured from the end of the utterance and from the end of speech;
- end-of-turn detection delay, and how many turns the model decided;
- normalized erasure (NE: visible characters taken back), overall and for committed text;
- replaced finals and accepted revisions;
- the recognizer's error rate against the script (word error rate; character error rate for Japanese and Chinese);
- chrF of the captions against a reference translation (character n-gram F-score, 0–100).

`--source ja-JP`, `zh-CN`, `zh-TW` or `ko-KR` speaks the same passages in that language (voices Kyoko, Tingting, Meijia, Yuna) and captions them in English by default; each language's passages are the reference translation for the others.

`--mixed` plays English and another language alternating in one file (Japanese by default; the speech language, or the caption language for English speech) and reports, per spoken part, which language it came out in, plus recognition in each. `--two-way` turns on the app's two-way captions and adds, per spoken language, how many sentences were captioned in the other language, their chrF and the first-caption lag. `--offer zh` measures a pair the app doesn't offer yet.

```sh
scripts/evaluate.py --target de --recognizer appleSpeech --vad energy --turn off --revision off
scripts/evaluate.py --source ja-JP --revision off --engine mlx
scripts/evaluate.py --target ja --live lmStudio --lmstudio-url http://localhost:1234 --lmstudio-model qwen/qwen3-8b
scripts/evaluate.py --mixed --two-way --source ko-KR --target en --revision off
```

Debug hooks (environment variables):

| Variable | Effect |
| --- | --- |
| `UT_AUDIO_FILE` | Streams a file in real time instead of the microphone |
| `UT_AUTOSTART=1` | Starts listening at launch |
| `UT_DEFAULTS_SUITE` | Keeps settings in a separate defaults domain |
| `UT_DEBUG_LOG` | Logs recognizer results, turn decisions, live/final translations, per-utterance metrics (JSON), revisions and LLM timings |
| `UT_OPEN=settings\|transcript`, `UT_SETTINGS_SECTION` | Opens a window at launch (for screenshots) |
| `UT_PAUSE_AT=9,14` | Toggles pause at these seconds after launch |
| `UT_STOP_AT=<seconds>` | Stops listening this long after launch |
| `UT_IDLE_RELEASE=<seconds>` | Frees the translation models this long after listening stops (default 90) |
| `UT_MEMORY_PRESSURE_AT=<seconds>[:warning\|critical]` | Reports memory pressure this long after launch, as macOS would, and keeps it for the rest of the run (logs `MEMORY pressure`, `MEMORY released <model> (pressure)`) |
| `UT_TRANSLATION_AT=<seconds>:<live>,<second pass>[;…]` | Changes the live translator and second pass at these seconds after launch, as Settings would (e.g. `25:none,localLLMLarge`; logs `MEMORY released <model> (unused)`) |
| `UT_TAP_PID` | Captures (and mutes) one process instead of the selected source |
| `UT_MODELS_DIR` | Uses this folder for models |
| `UT_IMPORT_MODEL=<model id>=<path>` | Imports a hand-downloaded model at launch (logs `IMPORT <id> ok\|failed`) |
| `UT_TRANSCRIPTS_DIR` | Saves transcripts here instead of Documents › Universal Translator |
| `UT_PHYSICAL_MEMORY=<GB>` | The memory the Settings memory bar measures against (to see a 16 or 8 GB Mac) |
| `UT_PREVIEW_DIR` (tier 1) | Saves the memory bar's offscreen renderings as PNGs |
| `UT_NEMOTRON_PROMPT=auto\|<locale>` | Runs the multilingual Nemotron with that language prompt (evaluate.py `--prompt`) |
| `UT_NEMOTRON_TURN_RESET=1` | Restarts Nemotron's stream after every turn (evaluate.py `--turn-reset`) |
| `UT_TWO_WAY_LANGUAGES=zh,…` | Offers two-way captions for these languages too, to measure them (evaluate.py `--offer`) |
| `UT_ENGINE_SELFTEST=<whisper model>;<gguf>;<lang>=<16 kHz WAV>…` | Loads llama.cpp and whisper.cpp, runs each alone and both at once, prints `SELFTEST` lines and exits (tier 2) |

`llm-bench` measures the on-device models outside the app. Build it with `xcodebuild build -scheme llm-bench -configuration Release -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode`, then run `.build/xcode/Build/Products/Release/llm-bench` with `DYLD_FRAMEWORK_PATH=.build/xcode/Build/Products/Release`:

| Command | Measures |
| --- | --- |
| `llm-bench <model.gguf or MLX folder>` | Speed, token healing and glossary handling (`LIVE_RUNS=3` adds the live-caption workload) |
| `llm-bench --compare <model.gguf> <MLX folder>` | Tokenizer agreement, then the same workload on both engines |
| `llm-bench --scaling <model>…` | Call time by number of new prompt tokens |
| `llm-bench --consistency <model>…` | Same output with and without prompt-cache reuse |
| `llm-bench --translate <model> <language> <file>` | Final translations of each line, for quality comparisons |
| `llm-bench --tokenize <tokenizer.json> <file>` | Token IDs, to check the MLX tokenizer against Hugging Face's |

## Project layout

```
Sources/TranslatorCore/        platform-independent logic (unit tested)
  SimulPolicy.swift            target-side LocalAgreement with forced prefix, forced commits, flush
  LanguageProfile.swift        per-target units, safe boundaries, max delay, mask, stability tuning
  SourceFrontier.swift         stable source words and utterance units
  TurnDetector.swift           voice activity and end-of-turn decisions (VAD + end-of-turn model)
  RevisionPolicy.swift         second-pass gating and changed-span diff
  ReadingGovernor.swift        reading-speed limit for roll-up captions
  Transcript.swift             tokens, TranscriptBuffer (agreement, word alignment, final text per utterance), TextJoiner
  HyMT2Prompt.swift            Hy-MT2 prompt formats (1.8B and 7B)
  PromptTemplate.swift         chat templates for raw completions (LM Studio fast mode)
  Prompts.swift, Glossary.swift, VoiceActivityDetector.swift, OpenAICompatibleClient.swift,
  SentenceBoundary.swift, SubtitleExporter.swift
  TwoWayScript.swift           two-way captions: each word's language from its script, where a turn changes language
Sources/LocalLLM/              CompletionRunner contract, and the llama.cpp runner: cache reuse, token healing, SSBD, valid UTF-8, stop strings
Sources/LocalMLX/              the same on MLX (MLXRunner), and a byte-level BPE tokenizer matching Hugging Face's
Sources/UniversalTranslator/   the Mac app (most of it also compiled into the iOS app)
  App/          AppController, TranslatorController (start/stop/pause/restart), menu bar
  Audio/        microphone and system-audio capture, Silero/Smart Turn endpointer, conversion (+ file playback)
  Engine/       SpeechPipeline, SpeechRecognizer (Apple), NemotronRecognizer
  Translation/  LiveTranslationController, TwoWayRouter (two-way: a controller per direction), translators (Apple,
                Apple Intelligence, LM Studio), LocalModels, ModelRelease (freeing models)
  Overlay/      CaptionStore (sentences, effects, reading timing), OverlayController (window), OverlayView
  Transcript/   transcript window
  Settings/     settings model/persistence (TwoWay: the two-way pair), privacy status, and the SwiftUI settings window
  Support/      Platform (what differs between macOS and iOS), debug log, hotkeys
Sources/AppDependencies/       the package product the iOS project links (re-exports the libraries above)
iOS/UniversalTranslator/       the iPhone/iPad app: full-screen captions, controls, settings screens
iOS/UniversalTranslator.xcodeproj
Sources/llm-bench/             developer benchmark
Tests/TranslatorCoreTests/
scripts/                       build-app.sh, build-ios.sh, package-macos.sh, release-notes.sh, evaluate.py, make-icon.swift, icon-from-image.swift
.github/workflows/             ci.yml (every push), release.yml (version tags)
docs/                          RESEARCH.md, ROADMAP.md
```
