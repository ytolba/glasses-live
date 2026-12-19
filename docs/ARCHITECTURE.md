# Architecture

This is how Glasses Live gets from photons on the glasses to an answer in your ear, and to a clip
on your phone. File names point into `GlassesLive/`.

## 1. Camera: glasses → WebRTC track

`GlassesCamera.swift` drives Meta's Wearables Device Access Toolkit (DAT, `MWDATCore` and
`MWDATCamera`):

1. **Register.** `Wearables.shared.startRegistration()` opens Meta AI, where the user approves the
   app. Meta AI calls back through the `glasseslive://` URL scheme, and the app hands the URL to
   `Wearables.shared.handleUrl(_:)`.
2. **Session.** `createSession(deviceSelector: AutoDeviceSelector)`, then `start()`. When the
   session reports `.started`, the app checks the camera permission and, if needed, asks for it
   through Meta AI.
3. **Stream.** `session.addCamera(config: StreamConfiguration(videoCodec: .hvc1, resolution:
   .medium, frameRate: 15))`. HEVC keeps streaming when the phone is locked; raw frames pause in
   the background. The camera feed travels over Wi-Fi: the glasses' own hotspot, or Wi-Fi Aware
   on iOS 26.5+, which shows a pairing code (`PairingView`).

`HEVCDecoder.swift` decodes each HEVC sample with VideoToolbox into an NV12 `CVPixelBuffer`. It
waits for a keyframe and resets after repeated failures. `LiveClient.push(pixelBuffer:)` wraps the
buffer in an `RTCVideoFrame` and hands it to an `RTCVideoSource` adapted to 720×1280 at 30 fps.
The same track feeds the on-screen preview (`RTCMTLVideoView`), the WebRTC sender and the clip
recorder.

With the iPhone camera selected, `RTCCameraVideoCapturer` feeds the same source instead.

## 2. Session: WebRTC ↔ GPT-Live

`LiveClient.swift` follows OpenAI's WebRTC flow for GPT-Live:

1. Create the `RTCPeerConnection` and add, *before* the offer:
   - the mic audio track,
   - a send-only video transceiver,
   - the `oai-events` data channel.
2. Create the offer, set it as the local description, and wait (up to 3 s) for ICE gathering, so
   the SDP carries the candidates. There's no trickle ICE.
3. `POST /v1/live/sessions` with
   `{ session: { model, instructions, speech_eagerness, audio: { output: { voice } } }, transport: { type: "webrtc", sdp } }`.
   This goes straight to OpenAI with the key from Settings, or to your server
   (`server/worker.js`), which adds the key.
4. Set the returned `transport.sdp` as the remote description.
5. On `session.started` (data channel), attach the video track to the sender (`replaceTrack`
   semantics), start captions and start recording.

Events handled:
- `session.input_transcript.delta`: what you said.
- `session.output_transcript.delta`: what the AI says.
- `error`
- `session.closed`

Ending a session sends `session.close` and tears down after a short grace period.

## 3. Audio: a custom `RTCAudioDevice`

WebRTC's built-in audio gives the app no access to the samples, and clips need both voices. So
`VoiceAudioDevice.swift` implements WebRTC's `RTCAudioDevice` protocol and runs the audio itself
with Apple's **voice-processing I/O unit** (`kAudioUnitSubType_VoiceProcessingIO`). That's the
same echo-cancelling unit WebRTC uses internally, so the mic never records the AI's voice coming
back out of the speaker.

- **Format:** one unit, 16-bit mono, at the audio session's sample rate on both the input and
  output sides. Over the glasses' Bluetooth HFP link that's 16 or 24 kHz; on the iPhone speaker
  it's 48 kHz.
- **Mic side:** the input callback calls `AudioUnitRender`, then hands the samples to WebRTC via
  `deliverRecordedData`.
- **Speaker side:** the render callback pulls the AI's audio from WebRTC via `getPlayoutData`.
- **Route changes** (glasses connect or disconnect, usually with a new sample rate) rebuild the
  unit and notify WebRTC through `notifyAudio…ParametersChange`. Interruptions stop and restart it.
- **The tap:** both callbacks also write into `AudioTap`, which keeps smoothed voice levels for
  the orb and edge glow. While recording, it also buffers samples in two lock-protected ring
  buffers.

Because the mic and the playout run in the same unit at the same rate, they advance in lockstep.
`AudioTap.drainMixed()` mixes them sample for sample, with the mic as the clock; stale playout is
dropped if the mic restarts. No timestamp alignment is needed.

If a route misbehaves, **Settings › Clips › Use WebRTC's own audio** switches back to WebRTC's
built-in audio device at the next launch. Clips then have no sound.

## 4. Captions

GPT-Live streams the AI's transcript faster than it speaks. `LiveClient` therefore reveals the
AI caption at roughly speaking pace (about 15 characters a second, always finishing the current
word). It only advances while the AI's voice is actually audible, according to
`AudioTap`'s level. If the voice hasn't started within 1.5 s, it reveals anyway, as a fallback.
Your own words show as soon as they're recognised. A caption clears 3.5 s after it last changed.

The same `Caption` value drives the on-screen card and the recorder.

## 5. Clips

`ClipRecorder.swift` writes the MP4 in real time with `AVAssetWriter`:

- **Video:** it's an `RTCVideoRenderer` on the local video track, so it records exactly what the
  AI sees, from either source. Each frame goes through Core Image:
  1. apply WebRTC's crop and rotation,
  2. fill to 720×1280,
  3. composite the caption card and the "GLASSES LIVE" label (both drawn with UIKit, and redrawn
     only when the caption changes),
  4. encode as H.264 High at about 6 Mbps.

  If no frame arrives for 0.4 s (camera off, video paused), it writes a dark "Camera off" frame,
  so the clip keeps its timing and captions.
- **Audio:** every ~66 ms the mixed samples are drained, resampled to 48 kHz (linear
  interpolation, carried across chunks) and appended as AAC.
- **Clock:** everything is timestamped on the host clock. Video uses the time each frame
  arrives; audio uses the host time of its first sample plus the number of samples written.

When recording stops, the file is finished and `ClipLibrary` saves:
- **Details:** a JSON file in Application Support, with the transcript turns timed from the clip's
  start.
- **Thumbnail:** a JPEG taken at a moment with no caption on screen.

**Moments** group the turns into "you asked" plus "the AI answered". `exportMoment` cuts one out
with `AVAssetExportSession` over its time range, with a little padding.

Clips live in the app's Documents folder, and `UIFileSharingEnabled` /
`LSSupportsOpeningDocumentsInPlace` make them visible in the Files app.

## 6. UI

SwiftUI, dark only. The screen is built in layers:
1. Aurora background
2. Full-bleed video
3. Scrims
4. Edge glow
5. Centre stage, when there's no picture
6. Controls

Glass surfaces use `glassEffect` on iOS 26+ and fall back to materials. The orb, edge glow and
level bars are `TimelineView` animations that read `AudioTap.levels` every frame, so audio never
pushes SwiftUI updates.

## Debug aids

- `-clipSelfTest` (debug builds): records about 7 s of a synthetic picture and tones through the
  real recording path, with scripted transcript events. It runs in the simulator.
- Logs: subsystem = your bundle ID, categories `audio` and `clips`.
