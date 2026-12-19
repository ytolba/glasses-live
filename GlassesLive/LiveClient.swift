import AVFoundation
import CoreVideo
import QuartzCore
import WebRTC

struct TranscriptLine: Identifiable {
  typealias Speaker = Caption.Speaker
  let id = UUID()
  let speaker: Speaker
  var text: String
  var start = Date()
  var end = Date()
}

/// One GPT-Live session over WebRTC: the mic (the glasses, over Bluetooth) and the video
/// track go out as media, the AI's voice comes back as media, and JSON events travel on the
/// "oai-events" data channel. See developers.openai.com/api/docs/guides/voice-webrtc.
@MainActor
final class LiveClient: NSObject, ObservableObject {
  enum Phase: Equatable {
    case idle, connecting, live, ending
    case failed(String)
  }

  enum VideoSource: String, CaseIterable, Identifiable {
    case glasses = "Glasses"
    case phone = "iPhone camera"
    var id: String { rawValue }
  }

  @Published private(set) var phase: Phase = .idle
  @Published private(set) var transcript: [TranscriptLine] = []
  @Published private(set) var audioRoute = ""
  @Published private(set) var micName = ""
  @Published private(set) var liveSince: Date?
  @Published private(set) var caption: Caption?
  @Published private(set) var recordingSince: Date?
  @Published private(set) var savingClip = false
  @Published private(set) var lastSavedClip: Clip?
  @Published var muted = false {
    didSet {
      audioTrack?.isEnabled = !muted
      tap?.micMuted = muted
    }
  }
  @Published var videoOn = true { didSet { attachVideoIfLive() } }
  var videoSourceKind = "glasses"

  /// Both sides of the call (nil when the built-in WebRTC audio is in use).
  let tap: AudioTap?
  private let recorder = ClipRecorder()
  private let library: ClipLibrary
  private var recordStart: Date?
  private var recordURL: URL?
  private var autoRecord = true
  private var clipOverlay = true
  private var modelName = "gpt-live-1.2"
  private var captionTimer: Timer?
  private var aiRevealed = 0
  private var lastCaptionChange = Date.distantPast
  private var lastAIAudible = Date.distantPast

  // The video track exists for the life of the app, so the preview works before going live.
  nonisolated let videoTrack: RTCVideoTrack
  nonisolated private let videoSource: RTCVideoSource
  nonisolated private let frameCapturer: RTCVideoCapturer
  private let factory: RTCPeerConnectionFactory
  private var phoneCapturer: RTCCameraVideoCapturer?
  private var peer: RTCPeerConnection?
  private var events: RTCDataChannel?
  private var videoSender: RTCRtpSender?
  private var audioTrack: RTCAudioTrack?
  private var sessionStarted = false

  /// Off switch for the custom audio (Settings › Recording), in case a route misbehaves with
  /// it. Takes effect on the next launch, because the factory is built once.
  static var useBuiltInAudio: Bool { UserDefaults.standard.bool(forKey: "useBuiltInAudio") }

  init(library: ClipLibrary) {
    self.library = library
    RTCInitializeSSL()
    if Self.useBuiltInAudio {
      factory = RTCPeerConnectionFactory(
        encoderFactory: RTCDefaultVideoEncoderFactory(),
        decoderFactory: RTCDefaultVideoDecoderFactory())
      tap = nil
    } else {
      let device = VoiceAudioDevice()
      factory = RTCPeerConnectionFactory(
        encoderFactory: RTCDefaultVideoEncoderFactory(),
        decoderFactory: RTCDefaultVideoDecoderFactory(),
        audioDevice: device)
      tap = device.tap
    }
    videoSource = factory.videoSource()
    videoSource.adaptOutputFormat(toWidth: 720, height: 1280, fps: 30)
    videoTrack = factory.videoTrack(with: videoSource, trackId: "camera")
    frameCapturer = RTCVideoCapturer(delegate: videoSource)
    super.init()
    videoTrack.add(recorder)
    NotificationCenter.default.addObserver(
      forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      Task { @MainActor in self?.refreshRoute() }
    }
    refreshRoute()
  }

  var isActive: Bool { phase == .connecting || phase == .live }

  // MARK: - Frames in

  /// Called from the glasses SDK's frame thread.
  nonisolated func push(pixelBuffer: CVPixelBuffer) {
    let frame = RTCVideoFrame(
      buffer: RTCCVPixelBuffer(pixelBuffer: pixelBuffer),
      rotation: ._0,
      timeStampNs: Int64(CACurrentMediaTime() * 1_000_000_000))
    videoSource.capturer(frameCapturer, didCapture: frame)
  }

  /// For testing without glasses: feed the iPhone's back camera into the same track.
  func usePhoneCamera(_ on: Bool) {
    if on {
      guard phoneCapturer == nil,
        let device = RTCCameraVideoCapturer.captureDevices().first(where: { $0.position == .back })
      else { return }
      let formats = RTCCameraVideoCapturer.supportedFormats(for: device)
      let format =
        formats.first {
          let d = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
          return d.width == 1280 && d.height == 720
        } ?? formats.first
      guard let format else { return }
      let capturer = RTCCameraVideoCapturer(delegate: videoSource)
      capturer.startCapture(with: device, format: format, fps: 30)
      phoneCapturer = capturer
    } else {
      phoneCapturer?.stopCapture()
      phoneCapturer = nil
    }
  }

  // MARK: - Session

  func start(settings: LiveSettings) async {
    guard !isActive else { return }
    transcript = []
    caption = nil
    sessionStarted = false
    autoRecord = settings.autoRecord
    clipOverlay = settings.clipOverlay
    modelName = settings.model
    phase = .connecting
    do {
      try configureAudio()
      let offer = try await makeOffer()
      let answer = try await exchange(offer: offer, settings: settings)
      guard let peer else { throw LiveError("Connection closed") }
      try await setRemote(peer, RTCSessionDescription(type: .answer, sdp: answer))
      // `phase` flips to .live when "session.started" arrives on the data channel.
    } catch {
      fail("\(error)")
    }
  }

  func stop() {
    guard peer != nil else { phase = .idle; return }
    phase = .ending
    send(["type": "session.close"])
    // Give the server a moment to close cleanly, then tear down.
    Task {
      try? await Task.sleep(for: .milliseconds(600))
      teardown()
      if case .ending = phase { phase = .idle }
    }
  }

  private func fail(_ message: String) {
    teardown()
    phase = .failed(message)
  }

  private func teardown() {
    stopRecording()
    stopCaptions()
    liveSince = nil
    events?.close()
    peer?.close()
    events = nil
    peer = nil
    videoSender = nil
    audioTrack = nil
    sessionStarted = false
    let audio = RTCAudioSession.sharedInstance()
    audio.lockForConfiguration()
    try? audio.setActive(false)
    audio.unlockForConfiguration()
  }

  // MARK: - Audio route: glasses mic and speakers over Bluetooth HFP

  private func configureAudio() throws {
    let audio = RTCAudioSession.sharedInstance()
    audio.lockForConfiguration()
    defer { audio.unlockForConfiguration() }
    let config = RTCAudioSessionConfiguration.webRTC()
    config.category = AVAudioSession.Category.playAndRecord.rawValue
    config.mode = AVAudioSession.Mode.voiceChat.rawValue  // echo cancellation
    config.categoryOptions = [.allowBluetoothHFP, .defaultToSpeaker]
    try audio.setConfiguration(config, active: true)
    let session = AVAudioSession.sharedInstance()
    if let glasses = session.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) {
      try? session.setPreferredInput(glasses)
    }
    refreshRoute()
  }

  private func refreshRoute() {
    let route = AVAudioSession.sharedInstance().currentRoute
    let input = route.inputs.first?.portName ?? "none"
    let output = route.outputs.first?.portName ?? "none"
    audioRoute = "Mic: \(input) · Speaker: \(output)"
    micName = route.inputs.first?.portType == .bluetoothHFP ? input : (route.inputs.first == nil ? "" : "iPhone mic")
  }

  // MARK: - WebRTC offer

  private func makeOffer() async throws -> String {
    let config = RTCConfiguration()
    config.sdpSemantics = .unifiedPlan
    let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    guard let peer = factory.peerConnection(with: config, constraints: constraints, delegate: self)
    else { throw LiveError("Couldn't create the WebRTC connection") }
    self.peer = peer

    let mic = factory.audioTrack(with: factory.audioSource(with: constraints), trackId: "mic")
    mic.isEnabled = !muted
    audioTrack = mic
    peer.add(mic, streamIds: ["live"])

    // Video transceiver goes in before the offer; the track is attached after session.started.
    let videoInit = RTCRtpTransceiverInit()
    videoInit.direction = .sendOnly
    videoInit.streamIds = ["live"]
    videoSender = peer.addTransceiver(of: .video, init: videoInit)?.sender

    // The data channel must exist before the offer too.
    let channel = peer.dataChannel(forLabel: "oai-events", configuration: RTCDataChannelConfiguration())
    channel?.delegate = self
    events = channel

    let offer: RTCSessionDescription = try await withCheckedThrowingContinuation { cont in
      peer.offer(for: constraints) { sdp, error in
        if let sdp { cont.resume(returning: sdp) } else { cont.resume(throwing: error ?? LiveError("No offer")) }
      }
    }
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      peer.setLocalDescription(offer) { error in
        if let error { cont.resume(throwing: error) } else { cont.resume() }
      }
    }
    // Wait for ICE gathering so the offer carries our candidates (no trickle ICE here).
    for _ in 0..<60 where peer.iceGatheringState != .complete {
      try await Task.sleep(for: .milliseconds(50))
    }
    guard let sdp = peer.localDescription?.sdp else { throw LiveError("No local description") }
    return sdp
  }

  private func setRemote(_ peer: RTCPeerConnection, _ answer: RTCSessionDescription) async throws {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      peer.setRemoteDescription(answer) { error in
        if let error { cont.resume(throwing: error) } else { cont.resume() }
      }
    }
  }

  /// POST the offer, to your own server if one is set (it holds the key), else straight to
  /// OpenAI with the key from Settings. Returns the SDP answer.
  private func exchange(offer: String, settings: LiveSettings) async throws -> String {
    let body: [String: Any] = [
      "session": settings.sessionJSON,
      "transport": ["type": "webrtc", "sdp": offer],
    ]
    var request: URLRequest
    if settings.usesServer {
      guard let url = URL(string: settings.serverURL.trimmingCharacters(in: .whitespaces)) else {
        throw LiveError("The server URL in Settings isn't valid")
      }
      request = URLRequest(url: url)
      if !settings.serverToken.isEmpty {
        request.setValue("Bearer \(settings.serverToken)", forHTTPHeaderField: "Authorization")
      }
    } else {
      request = URLRequest(url: URL(string: "https://api.openai.com/v1/live/sessions")!)
      request.setValue(
        "Bearer \(settings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))",
        forHTTPHeaderField: "Authorization")
    }
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    request.timeoutInterval = 20

    let (data, response) = try await URLSession.shared.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    guard (200..<300).contains(status) else {
      let message =
        ((json?["error"] as? [String: Any])?["message"] as? String)
        ?? String(data: data, encoding: .utf8) ?? "HTTP \(status)"
      throw LiveError("OpenAI said (\(status)): \(message)")
    }
    guard let sdp = (json?["transport"] as? [String: Any])?["sdp"] as? String else {
      throw LiveError("No SDP answer in the response")
    }
    return sdp
  }

  // MARK: - Events

  private func send(_ event: [String: Any]) {
    guard let events, events.readyState == .open,
      let data = try? JSONSerialization.data(withJSONObject: event)
    else { return }
    events.sendData(RTCDataBuffer(data: data, isBinary: false))
  }

  private func attachVideoIfLive() {
    guard sessionStarted, let videoSender else { return }
    videoSender.track = videoOn ? videoTrack : nil
  }

  /// Sends a short note the model reads as context, e.g. "the user just looked down at a menu".
  func addContext(_ text: String) {
    send([
      "type": "session.instructions.append",
      "event_id": "ctx_\(UUID().uuidString)",
      "delegation_id": NSNull(),
      "content": text,
    ])
  }

  private func handle(_ event: [String: Any]) {
    guard let type = event["type"] as? String else { return }
    switch type {
    case "session.started":
      sessionStarted = true
      phase = .live
      liveSince = Date()
      attachVideoIfLive()
      refreshRoute()
      startCaptions()
      if autoRecord { startRecording() }
    case "session.input_transcript.delta":
      append(event["delta"] as? String, .you)
    case "session.output_transcript.delta":
      append(event["delta"] as? String, .ai)
    case "error":
      let error = event["error"] as? [String: Any]
      let message = (error?["message"] as? String) ?? (event["message"] as? String) ?? "\(event)"
      if phase == .live {
        transcript.append(TranscriptLine(speaker: .ai, text: "⚠️ \(message)"))
      } else {
        fail(message)
      }
    case "session.closed":
      teardown()
      phase = .idle
    default:
      break
    }
  }

  private func append(_ delta: String?, _ speaker: TranscriptLine.Speaker) {
    guard let delta, !delta.isEmpty else { return }
    if let last = transcript.indices.last, transcript[last].speaker == speaker {
      transcript[last].text += delta
      if speaker == .you { transcript[last].end = Date() }
    } else {
      transcript.append(TranscriptLine(speaker: speaker, text: delta.trimmingCharacters(in: .whitespaces)))
      if speaker == .ai { aiRevealed = 0 }
    }
    if speaker == .you { updateCaption() }
  }

  // MARK: - Captions
  //
  // The AI's words arrive faster than it speaks them, so its caption is revealed at speaking
  // pace, and only while its voice is actually playing. Your words show as they are recognised.

  private func startCaptions() {
    captionTimer?.invalidate()
    captionTimer = Timer.scheduledTimer(withTimeInterval: 1 / 15, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.captionTick() }
    }
  }

  private func stopCaptions() {
    captionTimer?.invalidate()
    captionTimer = nil
    caption = nil
    recorder.setCaption(nil)
  }

  private func captionTick() {
    let now = Date()
    if (tap?.levels.ai ?? 1) > 0.08 { lastAIAudible = now }
    if let i = transcript.indices.last, transcript[i].speaker == .ai {
      let full = transcript[i].text
      if aiRevealed < full.count {
        let audible = now.timeIntervalSince(lastAIAudible) < 0.35
        let waiting = now.timeIntervalSince(transcript[i].start) > 1.5
        if audible || waiting || tap == nil {
          let backlog = full.count - aiRevealed
          let perTick = backlog > 220 ? 2 : 1
          var next = min(full.count, aiRevealed + perTick)
          // Finish the word, so captions never end mid-word.
          let chars = Array(full)
          while next < chars.count, chars[next] != " " { next += 1 }
          aiRevealed = next
          transcript[i].end = now
          updateCaption()
        }
      }
    }
    if caption != nil, now.timeIntervalSince(lastCaptionChange) > 3.5 {
      caption = nil
      recorder.setCaption(nil)
    }
  }

  private func updateCaption() {
    guard let last = transcript.last else { return }
    let text = last.speaker == .ai ? String(last.text.prefix(aiRevealed)) : last.text
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    let next = Caption(speaker: last.speaker, text: trimmed)
    guard next != caption else { return }
    caption = next
    lastCaptionChange = Date()
    if clipOverlay { recorder.setCaption(next) }
  }

  // MARK: - Recording

  var isRecording: Bool { recordingSince != nil }

  func toggleRecording() {
    if isRecording { stopRecording() } else { startRecording() }
  }

  func startRecording() {
    guard !isRecording, let tap else { return }
    let now = Date()
    let url = ClipLibrary.newClipURL(at: now)
    do {
      try recorder.start(to: url, tap: tap, overlay: clipOverlay, badge: modelName)
      recordStart = now
      recordURL = url
      recordingSince = now
    } catch {
      transcript.append(TranscriptLine(speaker: .ai, text: "⚠️ Couldn't start recording: \(error.localizedDescription)"))
    }
  }

  func stopRecording() {
    guard isRecording, let start = recordStart, let url = recordURL else { return }
    recordingSince = nil
    recordStart = nil
    recordURL = nil
    savingClip = true
    let turns = transcript.compactMap { line -> ClipTurn? in
      let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty, !text.hasPrefix("⚠️"), line.end >= start else { return nil }
      return ClipTurn(
        speaker: line.speaker, text: text,
        start: max(0, line.start.timeIntervalSince(start)),
        end: max(0, line.end.timeIntervalSince(start)))
    }
    let source = videoSourceKind
    Task {
      let duration = await recorder.stop()
      savingClip = false
      guard let duration else {
        try? FileManager.default.removeItem(at: url)
        return
      }
      let clip = Clip(
        fileName: url.lastPathComponent, createdAt: start, duration: duration, source: source, turns: turns)
      library.add(clip)
      lastSavedClip = clip
    }
  }

  func dismissSavedToast() { lastSavedClip = nil }

  #if DEBUG
    /// `-clipSelfTest` launch argument: records ~6 s of synthetic picture, tones and captions,
    /// so the clip pipeline can be checked in the simulator without a session.
    func runClipSelfTest() {
      guard let tap else { return }
      autoRecord = false
      clipOverlay = true
      startCaptions()
      startRecording()
      let width = 504, height = 896
      var frame = 0
      Timer.scheduledTimer(withTimeInterval: 1 / 15, repeats: true) { [weak self] timer in
        guard let self else { return timer.invalidate() }
        frame += 1
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
          [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
        if let pb {
          CVPixelBufferLockBaseAddress(pb, [])
          let base = CVPixelBufferGetBaseAddress(pb)!
          let stride = CVPixelBufferGetBytesPerRow(pb)
          for y in 0..<height {
            // Diagonal colour bands that move, so motion is visible in the clip.
            let band = UInt32((y / 64 + frame / 3) % 4)
            var pixel: UInt32 = [0xFF7A4BFF, 0xFFE055D9, 0xFF5A8CFF, 0xFFFFB85A][Int(band)]
            memset_pattern4(base + y * stride, &pixel, width * 4)
          }
          CVPixelBufferUnlockBaseAddress(pb, [])
          self.push(pixelBuffer: pb)
        }
        if frame > 15 * 7 {
          timer.invalidate()
          self.stopRecording()
          self.stopCaptions()
        }
      }
      // Tones on both sides: 440 Hz "you" for 2 s, then 660 Hz "AI".
      let rate = 16_000.0
      tap.sampleRate = rate
      var n = 0
      let began = Date()
      Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
        // Catch up to the wall clock, like a real audio device would.
        let target = Int(Date().timeIntervalSince(began) * rate)
        while n + 160 <= target {
          var you = [Int16](repeating: 0, count: 160), ai = [Int16](repeating: 0, count: 160)
          for i in 0..<160 {
            let t = Double(n + i) / rate
            if t < 2 { you[i] = Int16(sin(2 * .pi * 440 * t) * 6000) }
            if t > 2.5 && t < 6 { ai[i] = Int16(sin(2 * .pi * 660 * t) * 6000) }
          }
          n += 160
          let host = mach_absolute_time()
          you.withUnsafeBufferPointer { tap.mic($0.baseAddress!, count: 160, hostTime: host) }
          ai.withUnsafeBufferPointer { tap.ai($0.baseAddress!, count: 160, hostTime: host) }
        }
        if Double(n) / rate > 7.5 { timer.invalidate() }
      }
      let script: [(Double, String, String)] = [
        (0.3, "session.input_transcript.delta", "What am I"),
        (0.9, "session.input_transcript.delta", " looking at right now?"),
        (2.4, "session.output_transcript.delta", "That's a stack of books on a wooden desk,"),
        (2.6, "session.output_transcript.delta", " with a coffee mug beside them and a lamp just behind."),
      ]
      for (at, type, delta) in script {
        DispatchQueue.main.asyncAfter(deadline: .now() + at) { [weak self] in
          self?.handle(["type": type, "delta": delta])
        }
      }
    }
  #endif
}

struct LiveError: LocalizedError, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
  var errorDescription: String? { description }
}

// MARK: - WebRTC delegates (called on WebRTC's threads)

extension LiveClient: RTCPeerConnectionDelegate, RTCDataChannelDelegate {
  nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
  nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
  nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
  nonisolated func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
  nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
  nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
  nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
  nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

  nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
    guard newState == .failed || newState == .disconnected else { return }
    Task { @MainActor in
      guard peerConnection === self.peer, self.isActive else { return }
      if newState == .failed {
        self.fail("Lost the connection to OpenAI. Check your internet and go live again.")
      }
    }
  }

  nonisolated func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {}

  nonisolated func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
    guard let event = (try? JSONSerialization.jsonObject(with: buffer.data)) as? [String: Any] else { return }
    nonisolated(unsafe) let unsafeEvent = event
    Task { @MainActor in self.handle(unsafeEvent) }
  }
}
