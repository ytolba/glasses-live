import MWDATCore
import SwiftUI
import WebRTC

struct ContentView: View {
  @EnvironmentObject private var settings: LiveSettings
  @EnvironmentObject private var glasses: GlassesCamera
  @EnvironmentObject private var live: LiveClient
  @EnvironmentObject private var library: ClipLibrary
  @State private var source: LiveClient.VideoSource = .glasses
  @State private var showSettings = false
  @State private var showClips = false
  @State private var showTranscript = false
  @State private var openClip: Clip?
  @State private var hideFailure = false
  @Namespace private var sourceSpace

  private var hasPicture: Bool { source == .phone || glasses.isStreaming }
  private var isLive: Bool { live.phase == .live }

  var body: some View {
    ZStack {
      AuroraBackground()

      VideoView(track: live.videoTrack)
        .ignoresSafeArea()
        .opacity(hasPicture && live.videoOn ? 1 : 0)
        .animation(.easeInOut(duration: 0.5), value: hasPicture)

      scrims

      EdgeGlow(tap: live.tap, active: isLive)

      if !hasPicture || !live.videoOn { centerStage.transition(.opacity.combined(with: .scale(0.96))) }

      VStack(spacing: 0) {
        topBar
        chips
        failureBanner
        Spacer(minLength: 0)
        captionCard
        savedToast
        dock
      }
    }
    .animation(.spring(response: 0.45, dampingFraction: 0.85), value: live.caption)
    .animation(.spring(response: 0.45, dampingFraction: 0.85), value: live.phase)
    .animation(.spring(response: 0.45, dampingFraction: 0.85), value: hasPicture)
    .animation(.spring(response: 0.45, dampingFraction: 0.85), value: live.lastSavedClip)
    .sensoryFeedback(.impact(weight: .medium), trigger: live.phase)
    .sensoryFeedback(.success, trigger: live.lastSavedClip?.id)
    .sensoryFeedback(.selection, trigger: live.isRecording)
    .sheet(isPresented: $showSettings) { SettingsView() }
    .sheet(isPresented: $showTranscript) { TranscriptSheet().presentationDetents([.medium, .large]) }
    .fullScreenCover(isPresented: $showClips) { ClipsView() }
    .fullScreenCover(item: $openClip) { clip in
      NavigationStack { ClipDetailView(clip: clip, closable: true) }
    }
    .sheet(item: $glasses.pendingPairing) { pairing in
      PairingView(handle: pairing.handle).interactiveDismissDisabled()
    }
    .alert(
      "Glasses",
      isPresented: Binding(get: { glasses.errorMessage != nil }, set: { if !$0 { glasses.errorMessage = nil } })
    ) {
      Button("OK") { glasses.errorMessage = nil }
    } message: {
      Text(glasses.errorMessage ?? "")
    }
    .onChange(of: source) { _, newValue in
      live.usePhoneCamera(newValue == .phone)
      live.videoSourceKind = newValue == .phone ? "iphone" : "glasses"
      if newValue == .phone { glasses.stop() }
    }
    .onChange(of: live.isActive) { _, active in
      UIApplication.shared.isIdleTimerDisabled = active
      if active { hideFailure = false }
    }
    .onChange(of: live.lastSavedClip) { _, clip in
      guard clip != nil else { return }
      Task {
        try? await Task.sleep(for: .seconds(6))
        if live.lastSavedClip == clip { live.dismissSavedToast() }
      }
    }
  }

  // MARK: - Layers

  private var scrims: some View {
    VStack(spacing: 0) {
      LinearGradient(colors: [.black.opacity(0.65), .clear], startPoint: .top, endPoint: .bottom)
        .frame(height: 220)
      Spacer()
      LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: .top, endPoint: .bottom)
        .frame(height: 380)
    }
    .ignoresSafeArea()
    .allowsHitTesting(false)
  }

  private var centerStage: some View {
    VStack(spacing: 22) {
      VoiceOrb(tap: live.tap, size: isLive ? 260 : 210, active: isLive)
        .padding(.bottom, 6)
      if let prompt = stagePrompt {
        VStack(spacing: 8) {
          Text(prompt.title)
            .font(.rounded(28, .bold))
            .multilineTextAlignment(.center)
          if let subtitle = prompt.subtitle {
            Text(subtitle)
              .font(.rounded(16, .medium))
              .foregroundStyle(.white.opacity(0.65))
              .multilineTextAlignment(.center)
          }
        }
        .padding(.horizontal, 36)
        if let action = prompt.action {
          Button(action: action.run) {
            Text(action.title)
              .font(.rounded(17, .bold))
              .foregroundStyle(.black)
              .padding(.horizontal, 26).padding(.vertical, 14)
              .background(.white, in: Capsule())
          }
          .buttonStyle(PressScale())
        }
      }
    }
    .padding(.bottom, 120)
  }

  private struct Prompt {
    struct Action { let title: String; let run: () -> Void }
    let title: String
    var subtitle: String?
    var action: Action?
  }

  private var stagePrompt: Prompt? {
    if isLive {
      return live.videoOn
        ? Prompt(title: "Listening", subtitle: "The camera is off, so it can only hear you.")
        : Prompt(title: "Video paused", subtitle: "It can hear you but not see. Tap the camera to share it again.")
    }
    if live.phase == .connecting { return Prompt(title: "Connecting…") }
    if !settings.isReady {
      return Prompt(
        title: "Add your OpenAI key", subtitle: "It stays in this phone's Keychain.",
        action: .init(title: "Open Settings") { showSettings = true })
    }
    guard source == .glasses else { return nil }
    if !glasses.isRegistered {
      return Prompt(
        title: "Connect your Ray-Bans", subtitle: "Approve Glasses Live once in the Meta AI app.",
        action: .init(title: "Set up glasses") { glasses.register() })
    }
    if !glasses.hasDevice {
      return Prompt(title: "Put your glasses on", subtitle: "Open Meta AI and make sure they're connected.")
    }
    if glasses.isBusy { return Prompt(title: "Starting the camera…") }
    return Prompt(
      title: "See what you see", subtitle: "Start the camera, then go live and just talk.",
      action: .init(title: "Start camera") { glasses.start() })
  }

  // MARK: - Top

  private var topBar: some View {
    HStack(spacing: 10) {
      statusPill
      Spacer()
      if isLive || live.isRecording { recordPill.transition(.scale.combined(with: .opacity)) }
      GlassCircleButton(systemImage: "gearshape.fill", size: 44, label: "Settings") { showSettings = true }
    }
    .padding(.horizontal, 18)
    .padding(.top, 4)
  }

  private var statusPill: some View {
    HStack(spacing: 8) {
      switch live.phase {
      case .live:
        PulsingDot(color: Brand.live)
        Text("LIVE").font(.rounded(14, .heavy)).kerning(1.2)
        if let since = live.liveSince {
          TimelineView(.periodic(from: .now, by: 1)) { ctx in
            Text(Clip.format(ctx.date.timeIntervalSince(since)))
              .font(.system(size: 14, weight: .semibold, design: .monospaced))
              .foregroundStyle(.white.opacity(0.8))
          }
        }
        LevelBars(tap: live.tap)
      case .connecting:
        ProgressView().controlSize(.small).tint(.white)
        Text("Connecting").font(.rounded(14, .bold))
      case .ending:
        ProgressView().controlSize(.small).tint(.white)
        Text("Ending").font(.rounded(14, .bold))
      default:
        Circle().fill(Brand.gradient).frame(width: 9, height: 9)
        Text("Glasses Live").font(.rounded(15, .bold))
      }
    }
    .padding(.horizontal, 14)
    .frame(height: 44)
    .glass(Capsule())
  }

  private var recordPill: some View {
    Button { live.toggleRecording() } label: {
      HStack(spacing: 7) {
        if live.isRecording {
          PulsingDot(color: Brand.live, size: 9)
          if let since = live.recordingSince {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
              Text("REC \(Clip.format(ctx.date.timeIntervalSince(since)))")
                .font(.system(size: 13, weight: .bold, design: .monospaced))
            }
          }
        } else {
          Circle().strokeBorder(.white, lineWidth: 2).frame(width: 11, height: 11)
          Text("Record").font(.rounded(13, .bold))
        }
      }
      .padding(.horizontal, 12)
      .frame(height: 44)
      .glass(Capsule(), tint: live.isRecording ? Brand.live.opacity(0.5) : nil, interactive: true)
    }
    .buttonStyle(PressScale())
    .accessibilityLabel(live.isRecording ? "Stop recording" : "Record a clip")
  }

  private var chips: some View {
    HStack(spacing: 8) {
      sourceSwitch
      if source == .glasses, glasses.isRegistered { glassesChip }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 18)
    .padding(.top, 10)
    .animation(.snappy, value: source)
  }

  private var sourceSwitch: some View {
    HStack(spacing: 2) {
      ForEach(LiveClient.VideoSource.allCases) { option in
        let selected = source == option
        Button {
          source = option
        } label: {
          Image(systemName: option == .glasses ? "eyeglasses" : "iphone")
            .font(.system(size: 15, weight: .bold))
            .foregroundStyle(selected ? .black : .white.opacity(0.8))
            .frame(width: 44, height: 34)
            .background {
              if selected {
                Capsule().fill(.white).matchedGeometryEffect(id: "source", in: sourceSpace)
              }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(option == .glasses ? "Use the glasses camera" : "Use the iPhone camera")
      }
    }
    .padding(4)
    .glass(Capsule())
  }

  @ViewBuilder
  private var glassesChip: some View {
    HStack(spacing: 6) {
      if glasses.isBusy {
        ProgressView().controlSize(.mini).tint(.white)
        Text("Starting").font(.rounded(13, .semibold))
      } else if glasses.isStreaming {
        Circle().fill(.green).frame(width: 7, height: 7)
        Text("\(glasses.framesPerSecond) fps").font(.system(size: 13, weight: .semibold, design: .monospaced))
        Button { glasses.stop() } label: {
          Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
        }
        .accessibilityLabel("Stop the glasses camera")
      } else if glasses.streamState == .paused {
        Image(systemName: "pause.fill").font(.system(size: 11, weight: .bold))
        Text("Tap glasses to resume").font(.rounded(13, .semibold))
      } else if !glasses.hasDevice {
        Circle().fill(.orange).frame(width: 7, height: 7)
        Text("Not connected").font(.rounded(13, .semibold))
      } else {
        Button { glasses.start() } label: {
          Label("Start camera", systemImage: "camera.fill").font(.rounded(13, .bold))
        }
      }
      if !live.micName.isEmpty && isLive {
        Divider().frame(height: 14).overlay(.white.opacity(0.3))
        Image(systemName: "mic.fill").font(.system(size: 11))
        Text(live.micName).font(.rounded(12, .medium)).lineLimit(1)
      }
    }
    .foregroundStyle(.white)
    .padding(.horizontal, 12)
    .frame(height: 42)
    .glass(Capsule())
  }

  @ViewBuilder
  private var failureBanner: some View {
    if case let .failed(message) = live.phase, !hideFailure {
      HStack(alignment: .top, spacing: 10) {
        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
        VStack(alignment: .leading, spacing: 2) {
          Text("Couldn't connect").font(.rounded(15, .bold))
          Text(message).font(.rounded(13, .medium)).foregroundStyle(.white.opacity(0.75)).lineLimit(4)
        }
        Spacer(minLength: 0)
        Button { hideFailure = true } label: { Image(systemName: "xmark").font(.system(size: 13, weight: .bold)) }
      }
      .padding(14)
      .glass(RoundedRectangle(cornerRadius: 22, style: .continuous), tint: .red.opacity(0.25))
      .padding(.horizontal, 18)
      .padding(.top, 10)
      .transition(.move(edge: .top).combined(with: .opacity))
    }
  }

  // MARK: - Bottom

  @ViewBuilder
  private var captionCard: some View {
    if let caption = live.caption {
      VStack(alignment: .leading, spacing: 10) {
        Text(caption.speaker == .you ? "YOU" : "GPT-LIVE")
          .font(.rounded(11, .heavy)).kerning(1.2)
          .foregroundStyle(caption.speaker == .you ? .black : .white)
          .padding(.horizontal, 10).padding(.vertical, 5)
          .background {
            if caption.speaker == .you { Capsule().fill(.white) } else { Capsule().fill(Brand.gradient) }
          }
        Text(caption.text)
          .font(.rounded(24, .bold))
          .lineLimit(3)
          .truncationMode(.head)
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentTransition(.interpolate)
      }
      .padding(18)
      .glass(RoundedRectangle(cornerRadius: 28, style: .continuous))
      .padding(.horizontal, 18)
      .padding(.bottom, 14)
      .id(caption.speaker)
      .transition(.move(edge: .bottom).combined(with: .opacity))
      .onTapGesture { showTranscript = true }
    }
  }

  @ViewBuilder
  private var savedToast: some View {
    if let clip = live.lastSavedClip {
      Button {
        live.dismissSavedToast()
        openClip = clip
      } label: {
        HStack(spacing: 12) {
          ClipThumb(clip: clip, corner: 10).frame(width: 40, height: 56)
          VStack(alignment: .leading, spacing: 2) {
            Text("Clip saved").font(.rounded(15, .bold))
            Text("\(clip.durationText) · \(clip.moments.count) moment\(clip.moments.count == 1 ? "" : "s")")
              .font(.rounded(13, .medium)).foregroundStyle(.white.opacity(0.7))
          }
          Spacer()
          Text("View").font(.rounded(14, .bold)).foregroundStyle(.black)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(.white, in: Capsule())
        }
        .padding(10)
        .glass(RoundedRectangle(cornerRadius: 22, style: .continuous))
      }
      .buttonStyle(PressScale())
      .padding(.horizontal, 18)
      .padding(.bottom, 12)
      .transition(.move(edge: .bottom).combined(with: .opacity))
    }
  }

  private var dock: some View {
    HStack(alignment: .center, spacing: 0) {
      clipsButton
      Spacer()
      GlassCircleButton(
        systemImage: live.muted ? "mic.slash.fill" : "mic.fill",
        tint: live.muted ? .red.opacity(0.6) : nil,
        label: live.muted ? "Unmute" : "Mute"
      ) { live.muted.toggle() }
      Spacer()
      liveButton
      Spacer()
      GlassCircleButton(
        systemImage: live.videoOn ? "video.fill" : "video.slash.fill",
        tint: live.videoOn ? nil : .red.opacity(0.6),
        label: live.videoOn ? "Stop sharing video" : "Share video"
      ) { live.videoOn.toggle() }
      Spacer()
      GlassCircleButton(systemImage: "text.bubble.fill", label: "Transcript") { showTranscript = true }
    }
    .padding(.horizontal, 20)
    .padding(.bottom, 8)
  }

  private var clipsButton: some View {
    Button { showClips = true } label: {
      ZStack {
        if let latest = library.clips.first {
          ClipThumb(clip: latest, corner: 14)
        } else {
          Image(systemName: "film.stack.fill")
            .font(.system(size: 19, weight: .semibold))
            .foregroundStyle(.white)
        }
        if live.savingClip {
          RoundedRectangle(cornerRadius: 14).fill(.black.opacity(0.5))
          ProgressView().tint(.white)
        }
      }
      .frame(width: 52, height: 52)
      .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
      .glass(RoundedRectangle(cornerRadius: 14, style: .continuous), interactive: true)
      .overlay(alignment: .topTrailing) {
        if !library.clips.isEmpty {
          Text("\(library.clips.count)")
            .font(.rounded(11, .heavy))
            .foregroundStyle(.black)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(.white, in: Capsule())
            .offset(x: 6, y: -6)
        }
      }
    }
    .buttonStyle(PressScale())
    .accessibilityLabel("Clips")
  }

  private var liveButton: some View {
    Button {
      if !settings.isReady {
        showSettings = true
      } else if live.isActive {
        live.stop()
      } else {
        if source == .glasses && glasses.isRegistered && !glasses.isStreaming && glasses.hasDevice { glasses.start() }
        Task { await live.start(settings: settings) }
      }
    } label: {
      VStack(spacing: 6) {
        ZStack {
          if isLive {
            VoiceOrb(tap: live.tap, size: 120, active: true)
            Circle().fill(.white).frame(width: 74, height: 74)
            RoundedRectangle(cornerRadius: 7, style: .continuous)
              .fill(Brand.live)
              .frame(width: 26, height: 26)
          } else if live.phase == .connecting || live.phase == .ending {
            Circle().fill(.white.opacity(0.12)).frame(width: 80, height: 80)
            SpinningRing().frame(width: 80, height: 80)
          } else {
            TimelineView(.animation) { ctx in
              Circle()
                .fill(Brand.angular(ctx.date.timeIntervalSinceReferenceDate * 30))
                .frame(width: 80, height: 80)
                .shadow(color: Brand.violet.opacity(0.6), radius: 18)
            }
            Image(systemName: "waveform")
              .font(.system(size: 30, weight: .bold))
              .foregroundStyle(.white)
              .symbolEffect(.variableColor.iterative, options: .repeating)
          }
        }
        .frame(width: 84, height: 84)
        Text(liveButtonTitle)
          .font(.rounded(12, .bold))
          .foregroundStyle(.white.opacity(0.85))
      }
    }
    .buttonStyle(PressScale())
    .disabled(live.phase == .ending)
    .opacity(settings.isReady ? 1 : 0.55)
    .accessibilityLabel(liveButtonTitle)
  }

  private var liveButtonTitle: String {
    switch live.phase {
    case .live: return "End"
    case .connecting: return "Connecting"
    case .ending: return "Ending"
    default: return "Go live"
    }
  }
}

// MARK: - Small pieces

struct PulsingDot: View {
  var color: Color
  var size: CGFloat = 10
  @State private var on = false

  var body: some View {
    Circle()
      .fill(color)
      .frame(width: size, height: size)
      .background(Circle().fill(color.opacity(0.5)).scaleEffect(on ? 2.2 : 1).opacity(on ? 0 : 1))
      .onAppear {
        withAnimation(.easeOut(duration: 1.1).repeatForever(autoreverses: false)) { on = true }
      }
  }
}

struct SpinningRing: View {
  var body: some View {
    TimelineView(.animation) { ctx in
      Circle()
        .trim(from: 0, to: 0.7)
        .stroke(Brand.angular(0), style: StrokeStyle(lineWidth: 5, lineCap: .round))
        .rotationEffect(.degrees(ctx.date.timeIntervalSinceReferenceDate * 360))
    }
  }
}

struct ClipThumb: View {
  @EnvironmentObject private var library: ClipLibrary
  let clip: Clip
  var corner: CGFloat = 16

  var body: some View {
    ZStack {
      Rectangle().fill(Brand.ink)
      if let image = library.thumbnails[clip.id] {
        Image(uiImage: image).resizable().scaledToFill()
      } else {
        Image(systemName: "film").foregroundStyle(.white.opacity(0.4))
      }
    }
    .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
  }
}

/// Renders the WebRTC video track (glasses or phone camera), filling the screen.
struct VideoView: UIViewRepresentable {
  let track: RTCVideoTrack

  func makeCoordinator() -> RTCVideoTrack { track }

  func makeUIView(context: Context) -> RTCMTLVideoView {
    let view = RTCMTLVideoView(frame: .zero)
    view.videoContentMode = .scaleAspectFill
    view.clipsToBounds = true
    track.add(view)
    return view
  }

  func updateUIView(_ uiView: RTCMTLVideoView, context: Context) {}

  static func dismantleUIView(_ uiView: RTCMTLVideoView, coordinator: RTCVideoTrack) {
    coordinator.remove(uiView)
  }
}

/// The whole conversation, as chat bubbles.
struct TranscriptSheet: View {
  @EnvironmentObject private var live: LiveClient

  var body: some View {
    NavigationStack {
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(spacing: 10) {
            if live.transcript.isEmpty {
              VStack(spacing: 10) {
                Image(systemName: "text.bubble").font(.system(size: 34))
                Text("What you say and what the AI says back shows up here.")
                  .multilineTextAlignment(.center)
              }
              .foregroundStyle(.white.opacity(0.5))
              .padding(.top, 60)
            }
            ForEach(live.transcript) { line in
              HStack {
                if line.speaker == .you { Spacer(minLength: 50) }
                Text(line.text)
                  .font(.rounded(16, .medium))
                  .foregroundStyle(line.speaker == .you ? .black : .white)
                  .padding(.horizontal, 14).padding(.vertical, 10)
                  .background {
                    if line.speaker == .you {
                      RoundedRectangle(cornerRadius: 20, style: .continuous).fill(.white)
                    } else {
                      RoundedRectangle(cornerRadius: 20, style: .continuous).fill(.white.opacity(0.08))
                        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Brand.gradient.opacity(0.7), lineWidth: 1))
                    }
                  }
                if line.speaker == .ai { Spacer(minLength: 50) }
              }
              .id(line.id)
            }
          }
          .padding()
        }
        .onChange(of: live.transcript.last?.text) { _, _ in
          if let id = live.transcript.last?.id { withAnimation { proxy.scrollTo(id, anchor: .bottom) } }
        }
      }
      .navigationTitle("Transcript")
      .navigationBarTitleDisplayMode(.inline)
    }
    .presentationBackground(.ultraThinMaterial)
  }
}

struct PairingView: View {
  let handle: WiFiAwarePairingHandle

  var body: some View {
    VStack(spacing: 20) {
      Image(systemName: "wifi").font(.system(size: 36, weight: .semibold))
      Text("Pair over Wi-Fi").font(.rounded(26, .bold))
      Text("Check that this code matches the one your glasses announce, then confirm. Your phone stays on its own Wi-Fi while streaming.")
        .font(.rounded(15, .medium))
        .multilineTextAlignment(.center)
        .foregroundStyle(.white.opacity(0.7))
      Text(handle.pairingCode)
        .font(.system(size: 46, weight: .bold, design: .monospaced))
        .kerning(6)
      Button { handle.confirm() } label: {
        Text("Confirm").font(.rounded(17, .bold)).foregroundStyle(.black)
          .frame(maxWidth: .infinity).padding(.vertical, 14)
          .background(.white, in: Capsule())
      }
      Button("Use the glasses' hotspot instead") { handle.cancel() }
        .font(.rounded(15, .semibold))
    }
    .padding(28)
    .presentationDetents([.medium])
    .presentationBackground(.ultraThinMaterial)
  }
}
