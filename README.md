<p align="center">
  <img src="docs/images/icon.png" width="128" alt="Glasses Live icon">
</p>

<h1 align="center">Glasses Live</h1>

<p align="center">
  Stream your Ray-Ban Meta glasses' camera and voice to OpenAI's <b>GPT-Live</b>, hear it answer
  through the glasses, and save every conversation as a captioned, shareable clip.
</p>

<p align="center">
  <img src="docs/images/home.png" width="300" alt="Glasses Live home screen">
</p>

---

## What it does

You wear the glasses, open the app, tap **Go live** and talk. GPT-Live sees what you see through
the glasses' camera, hears you through their microphones and answers through their speakers.
"What am I looking at?", "Read me this menu", "Which of these is the decaf?": it answers about
whatever is in front of you.

- **Live video + voice to GPT-Live** over WebRTC: the glasses camera at 720×1280, 30 fps (the SDK steps down if the link is slow), and
  the glasses' mic and speakers over Bluetooth.
- **Clips:** every session is recorded as a vertical 720×1280 MP4 with the camera, **your voice
  and the AI's voice mixed together**, and captions burned in.
- **Moments:** each question and its answer is cut out on its own, so you can share just the
  good part.
- **Save anywhere:** Share sheet (AirDrop, Messages, Save to Files), Save to Photos, and every clip
  also appears in the Files app under *On My iPhone › Glasses Live*.
- **Made to demo:** full-screen camera, Liquid Glass controls (iOS 26+), a voice orb and a
  Siri-style edge glow that react to both voices, live captions paced to the AI's speech, a
  session timer and a transcript.
- **No glasses? Test with the iPhone camera:** one tap switches the video source.
- **Your key, your choice:** paste an OpenAI key (kept in the Keychain), or run the included
  [Cloudflare Worker](server/) so the key never leaves your server.

## How it works

```mermaid
flowchart LR
  cam["Glasses camera"] -- "HEVC over Wi-Fi<br/>(Meta DAT SDK)" --> dec["HEVCDecoder"]
  dec --> track["WebRTC video track<br/>720×1280 @ 30 fps"]
  mic["Glasses mic<br/>(Bluetooth HFP)"] --> vpio["VoiceAudioDevice<br/>(voice-processing I/O)"]
  track --> pc["RTCPeerConnection"]
  vpio -- "your voice" --> pc
  pc <-- "WebRTC media" --> oai["OpenAI GPT-Live"]
  pc -- "AI voice" --> vpio --> spk["Glasses speakers"]
  oai -. "oai-events data channel<br/>(transcripts)" .-> cap["Captions"]
  track --> rec["ClipRecorder"]
  vpio -- "both voices, mixed" --> rec
  cap --> rec
  rec --> mp4["MP4 in Documents"]
```

1. Meta's **Wearables Device Access Toolkit** streams the camera as HEVC; the app decodes it with
   VideoToolbox and feeds the frames into a WebRTC video track.
2. The app creates a WebRTC offer (mic track, send-only video, `oai-events` data channel) and posts
   it to `POST https://api.openai.com/v1/live/sessions` (or to your server). The SDP answer comes back
   and media flows directly between the phone and OpenAI.
3. Audio runs through a custom `RTCAudioDevice` built on Apple's echo-cancelling voice unit, so
   the app gets both sides of the conversation for clips and visuals.
4. `ClipRecorder` takes the same frames, fills them to 9:16, burns in captions and writes
   H.264 + AAC with `AVAssetWriter` while you talk. There's no export step at the end.

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the details.

## Requirements

| | |
|---|---|
| **Glasses** | A model the Meta Wearables Device Access Toolkit supports: Ray-Ban Meta, Ray-Ban Meta Optics, Meta Ray-Ban Display, Oakley Meta HSTN or Oakley Meta Vanguard. Firmware V130 or later (Meta AI › Devices › your glasses › ⚙︎ › General › About). |
| **iPhone** | iOS 17.2 or later, with the **Meta AI** app V302 or later, paired with your glasses. |
| **Mac** | Xcode 26 or later, [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`). |
| **Apple** | An Apple Developer account to sign the app for your phone. The Wi-Fi capabilities the glasses use (Hotspot Configuration, Wi-Fi Aware) may need a paid membership. |
| **Meta** | A free, verified [Meta Wearables Developer Center](https://wearables.developer.meta.com/) account, so Developer Mode can be turned on (see below). |
| **OpenAI** | An API key with access to `gpt-live-1.2`. |

## Setup

### 1. Turn on Developer Mode for your glasses (one time)

Meta only lets unpublished apps use the glasses' camera in Developer Mode, and since December 9,
2026 that requires a verified developer account.

1. Sign up at [wearables.developer.meta.com](https://wearables.developer.meta.com/).
2. **Team › Verification:** choose **Individual verification** (ID + selfie) or **Business
   verification**.
3. **Team › Members:** next to your name, tap **Connect** and link the Meta account your Meta AI
   app is signed in to.
4. In the **Meta AI** app: **Settings › App Info**, tap the **App version** number **five times**.
   A Developer Mode toggle appears. Turn it on and confirm.
5. Make sure your glasses show as connected in Meta AI.

### 2. Build the app

```bash
git clone https://github.com/ytolba/glasses-live.git
cd glasses-live
./scripts/setup.sh
open GlassesLive.xcodeproj
```

`setup.sh` downloads Google's WebRTC framework (checksum-verified), asks for your Apple Team ID
and a bundle ID (saved in the git-ignored `Config/Local.xcconfig`), and generates the Xcode
project. In Xcode, pick your iPhone and press **Run**. Xcode fetches Meta's toolkit as a Swift
package the first time.

### 3. First run

1. Tap **Set up glasses**. Meta AI opens; approve Glasses Live, and it switches back.
2. Tap **Start camera**. Allow camera access in Meta AI, and **Local Network** and **Bluetooth**
   when iOS asks. The glasses' view fills the screen.
3. Tap the gear and paste your OpenAI API key.
4. Tap **Go live**, allow the microphone, and talk.

## Using it

| Control | What it does |
|---|---|
| **Go live / End** | Starts or ends a GPT-Live session. While live, the button is a voice orb. |
| 👓 / 📱 | Switches the video between the glasses and the iPhone's back camera. |
| **Mic** | Mutes you (the AI and the clip both hear silence). |
| **Camera** | Stops sending video. The AI can still hear you. |
| **REC** | Starts or stops recording (on by default for every session). |
| **Transcript** | The whole conversation as chat bubbles. |
| **Clips** (bottom left) | Every recorded session, with Share, Save to Photos and Moments. |

**Settings:**
- **Voice:** marin, nader, yomna, pearl, halo, vesper, bossa, tempo or nuri.
- **Reply speed:** maps to `speech_eagerness`.
- **Model**
- **Instructions:** the system prompt. The default explains the first-person camera and asks for
  short answers.
- **Clips:** turn recording, captions or the custom audio on or off.

### Cost

GPT-Live is billed by OpenAI per minute: about **$0.07/min with video** and $0.05/min audio only
(December 2026 pricing). A 10-minute demo costs well under a dollar. Check
[OpenAI's pricing](https://openai.com/api/pricing/) for current numbers.

## Privacy and security

- **Where your video and audio go:** only to OpenAI, over an encrypted WebRTC connection. With the
  optional server, only the session setup request goes through your Worker; media never does.
- **Where clips stay:** on your phone (the app's Documents folder) until you share them.
- **Your API key** is stored in the iOS Keychain, on this device only. If you give the app to
  other people, use the [session server](server/) so they only get an app token.
- **Meta analytics:** the toolkit's analytics are switched off (`MWDAT › Analytics › OptOut` in
  `Info.plist`).
- **Be considerate:** you are recording people and places. The glasses' capture LED is on while
  the camera streams; respect the people around you and your local laws on recording.

## Troubleshooting

| Problem | Fix |
|---|---|
| No Developer Mode toggle in Meta AI | It's hidden: **Settings › App Info**, tap **App version** five times. If it won't turn on, check your Developer Center verification is complete and Meta AI is signed in to the account you connected under **Team › Members**. |
| "Not connected" | Open Meta AI, connect the glasses and put them on. Check Developer Mode is still on in Meta AI (Settings › App Info). |
| Camera never starts | Allow **Local Network** (iOS Settings › Privacy & Security › Local Network › Glasses Live). On iOS 26.5+ a Wi-Fi pairing code may appear; check it matches and confirm. |
| "OpenAI said (401)" | The API key is wrong, or has no access to `gpt-live-1.2`. |
| You can't hear the AI, or clips are silent | Turn on **Settings › Clips › Use WebRTC's own audio** and relaunch. That brings back WebRTC's built-in audio (clips then have no sound). Please open an issue with your iPhone model, iOS version and route (glasses, AirPods, speaker). |
| Xcode stalls on "Resolving packages" | WebRTC is already vendored by `setup.sh`. If Meta's package stalls, check for a macOS dialog (Keychain or network) waiting for an answer. |
| Signing fails on the Wi-Fi entitlements | Your team may not have Wi-Fi Aware. Remove `com.apple.developer.wifi-aware` from `GlassesLive/GlassesLive.entitlements`; the glasses then stream over their own hotspot. |

## Project layout

```
GlassesLive/
  GlassesLiveApp.swift     App entry, Meta toolkit setup, URL callbacks from Meta AI
  GlassesCamera.swift      Registration, device session and camera stream (Meta DAT)
  HEVCDecoder.swift        VideoToolbox decoder for the glasses' HEVC frames
  LiveClient.swift         GPT-Live session over WebRTC, transcripts, caption pacing, recording
  VoiceAudioDevice.swift   Custom RTCAudioDevice on the voice-processing unit + AudioTap
  ClipRecorder.swift       Real-time MP4 writer: 9:16 frames, burned-in captions, mixed audio
  ClipLibrary.swift        Clip storage, thumbnails, moments export, Save to Photos
  ContentView.swift        Main screen
  ClipsView.swift          Clip gallery, player, sharing, moments
  SettingsView.swift       Key, server, voice, instructions, clip options
  LiveSettings.swift       Settings storage (Keychain + UserDefaults)
  Theme.swift              Colours, glass helpers, voice orb, edge glow
Config/                    Signing values (Signing.xcconfig + your git-ignored Local.xcconfig)
scripts/setup.sh           One-time setup for a fresh clone
server/                    Optional Cloudflare Worker that keeps the OpenAI key off the phone
project.yml                XcodeGen project definition
```

## Development

- The Xcode project is generated: edit `project.yml`, then run `xcodegen generate`.
- **Clip self-test:** debug builds accept a `-clipSelfTest` launch argument that records about
  7 seconds of a synthetic picture, tones and captions through the real recording path. It needs
  no glasses and no API key, so it works in the simulator:
  ```bash
  xcrun simctl launch booted <your.bundle.id> -clipSelfTest
  ```
- **Logs:** filter Console.app by your bundle ID. The categories are `audio` and `clips`.

## Status

Developer preview, built on Meta's Device Access Toolkit 1.2.0 (itself a developer preview) and
GPT-Live 1.2.

- **Live streaming:** tested on an iPhone 17 Pro (iOS 27) with Ray-Ban Meta glasses.
- **Clip recording:** checked with the self-test; real-session reports are welcome.
- **App Store:** the build uses Developer Mode, so it's for your own devices. Publishing needs a
  Meta app ID, a release channel and Meta's review.

## Contributing

Issues and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

[MIT](LICENSE) for this project's code. Dependencies have their own terms; see
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Using Meta's toolkit means agreeing to the
[Meta Wearables Developer Terms](https://wearables.developer.meta.com/terms) and
[Acceptable Use Policy](https://wearables.developer.meta.com/acceptable-use-policy); using GPT-Live
means following OpenAI's usage policies.

Glasses Live is an independent project. It is not affiliated with, endorsed by or sponsored by Meta,
EssilorLuxottica (Ray-Ban, Oakley) or OpenAI. Their names are used only to describe compatibility.
