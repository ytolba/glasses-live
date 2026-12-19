import CoreVideo
import MWDATCamera
import MWDATCore
import SwiftUI

struct PendingPairing: Identifiable {
  let handle: WiFiAwarePairingHandle
  var id: String { handle.deviceIdentifier }
}

/// Connects to the glasses through Meta's Wearables Device Access Toolkit and hands every
/// decoded camera frame to `onFrame`. Steps: register the app with Meta AI (once), start a
/// device session, get camera permission (once), then stream.
@MainActor
final class GlassesCamera: ObservableObject {
  @Published private(set) var registration: RegistrationState
  @Published private(set) var hasDevice = false
  @Published private(set) var sessionState: DeviceSessionState = .idle
  @Published private(set) var streamState: StreamState = .stopped
  @Published private(set) var framesPerSecond = 0
  @Published var errorMessage: String?
  @Published var pendingPairing: PendingPairing?

  /// Set by the app once `Wearables.configure()` succeeds. It fails in the simulator,
  /// and touching `Wearables.shared` after that is a fatal error, so everything checks it.
  static var sdkReady = false
  private let wearables: (any WearablesInterface)? = GlassesCamera.sdkReady ? Wearables.shared : nil
  private let selector: AutoDeviceSelector?
  private let onFrame: (CVPixelBuffer) -> Void
  private let decoder = HEVCDecoder()
  private var session: DeviceSession?
  private var camera: MWDATCamera.Camera?
  private let sessionTokens = ListenerTokenBag()
  private let streamTokens = ListenerTokenBag()
  private var tasks: [Task<Void, Never>] = []
  private var wantsStream = false
  private let frameCounter = FrameCounter()

  init(onFrame: @escaping (CVPixelBuffer) -> Void) {
    self.onFrame = onFrame
    self.selector = wearables.map { AutoDeviceSelector(wearables: $0) }
    self.registration = wearables?.registrationState ?? .unavailable

    tasks.append(Task { [weak self] in
      guard let stream = self?.wearables?.registrationStateStream() else { return }
      for await state in stream { self?.registration = state }
    })
    tasks.append(Task { [weak self] in
      guard let stream = self?.selector?.activeDeviceStream() else { return }
      for await device in stream { self?.hasDevice = device != nil }
    })
    tasks.append(Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1))
        guard let self else { return }
        self.framesPerSecond = self.frameCounter.takeCount()
      }
    })
  }

  var isRegistered: Bool { registration == .registered }
  var isStreaming: Bool { streamState == .streaming }
  var isBusy: Bool {
    sessionState == .starting || sessionState == .stopping
      || streamState == .starting || streamState == .waitingForDevice || streamState == .stopping
  }

  var statusText: String {
    if wearables == nil { return "Meta glasses toolkit unavailable (it needs a real iPhone)" }
    if !isRegistered {
      return registration == .registering ? "Finishing setup in Meta AI…" : "Not set up with Meta AI yet"
    }
    if !hasDevice { return "Glasses not connected. Open Meta AI, connect them, put them on." }
    switch streamState {
    case .streaming: return "Camera live · \(framesPerSecond) fps"
    case .paused: return "Camera paused (tap the glasses to resume)"
    case .starting, .waitingForDevice: return "Starting camera…"
    case .stopping: return "Stopping camera…"
    case .stopped: return sessionState == .started ? "Connected · camera off" : "Ready"
    @unknown default: return "…"
    }
  }

  // MARK: - Registration

  func register() {
    Task {
      do {
        guard let wearables else { throw GlassesUnavailable() }
        try await wearables.startRegistration()
      } catch {
        errorMessage = "\(error)"
      }
    }
  }

  func unregister() {
    stop()
    Task {
      do { try await wearables?.startUnregistration() } catch { errorMessage = "\(error)" }
    }
  }

  // MARK: - Camera

  /// Starts a device session if needed, then the camera stream.
  func start() {
    wantsStream = true
    if let session, session.state == .started {
      Task { await startStream(on: session) }
      return
    }
    guard session == nil else { return }  // starting; the state observer continues.
    do {
      guard let wearables, let selector else { throw GlassesUnavailable() }
      let newSession = try wearables.createSession(deviceSelector: selector)
      session = newSession
      newSession.statePublisher.listen { [weak self] state in
        Task { @MainActor in self?.sessionChanged(state) }
      }.store(in: sessionTokens)
      newSession.errorPublisher.listen { [weak self] error in
        Task { @MainActor in self?.errorMessage = error.localizedDescription }
      }.store(in: sessionTokens)
      sessionState = .starting
      try newSession.start()
    } catch {
      errorMessage = error.localizedDescription
      cleanupSession()
    }
  }

  /// Stops the stream and ends the session.
  func stop() {
    wantsStream = false
    camera?.stop()
    session?.stop()
  }

  private func sessionChanged(_ state: DeviceSessionState) {
    sessionState = state
    switch state {
    case .started:
      if wantsStream, let session, camera == nil {
        Task { await startStream(on: session) }
      }
    case .stopped:
      cleanupStream()
      cleanupSession()
    default:
      break
    }
  }

  private func startStream(on session: DeviceSession) async {
    guard camera == nil, let wearables else { return }
    do {
      if try await wearables.checkPermissionStatus(.camera) != .granted {
        // Opens Meta AI to ask; it calls back through the URL scheme.
        guard try await wearables.requestPermission(.camera) == .granted else {
          errorMessage = "Camera access wasn't allowed in Meta AI."
          return
        }
      }
    } catch {
      errorMessage = error.localizedDescription
      return
    }
    guard session.state == .started, camera == nil else { return }

    // HEVC keeps streaming with the phone locked or the app in the background
    // (.raw pauses). Ask for the glasses' best: 720x1280 at 30 fps over the Wi-Fi link.
    // If bandwidth runs short, the SDK steps down itself (resolution first, then frame rate).
    let config = StreamConfiguration(videoCodec: .hvc1, resolution: .high, frameRate: 30)
    do {
      guard let newCamera = try session.addCamera(config: config) else {
        errorMessage = "Couldn't open the glasses camera. Try again."
        return
      }
      camera = newCamera
      let stream = newCamera.stream
      let decoder = self.decoder
      let onFrame = self.onFrame
      let counter = self.frameCounter
      stream.statePublisher.listen { [weak self] state in
        Task { @MainActor in self?.streamChanged(state) }
      }.store(in: streamTokens)
      stream.videoFramePublisher.listen { frame in
        guard let pixelBuffer = decoder.decode(frame.sampleBuffer) else { return }
        counter.tick()
        onFrame(pixelBuffer)
      }.store(in: streamTokens)
      stream.errorPublisher.listen { [weak self] error in
        Task { @MainActor in
          if error == .localNetworkPermissionDenied {
            self?.errorMessage =
              "Turn on Local Network for Glasses Live in Settings > Privacy & Security > Local Network. The camera feed comes over Wi-Fi."
          } else {
            self?.errorMessage = error.localizedDescription
          }
        }
      }.store(in: streamTokens)
      streamState = .starting
      stream.start()
    } catch {
      camera = nil
      errorMessage = error.localizedDescription
    }
  }

  private func streamChanged(_ state: StreamState) {
    streamState = state
    if state == .stopped { cleanupStream() }
  }

  private func cleanupStream() {
    streamTokens.clear()
    camera?.stop()
    camera = nil
    decoder.reset()
    streamState = .stopped
  }

  private func cleanupSession() {
    sessionTokens.clear()
    session = nil
    if sessionState != .stopped { sessionState = .idle }
  }

  // MARK: - Wi-Fi Aware pairing (iOS 26.5+: stay on your own Wi-Fi while streaming)

  func observeWiFiAwarePairing() async {
    guard let wearables else { return }
    for await state in wearables.wiFiAwarePairingUpdates {
      switch state {
      case let .awaitingConfirmation(handle):
        pendingPairing = PendingPairing(handle: handle)
      case .finished:
        pendingPairing = nil
      @unknown default:
        break
      }
    }
  }
}

/// Counts frames from the SDK's callback thread.
final class FrameCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  func tick() { lock.lock(); count += 1; lock.unlock() }
  func takeCount() -> Int { lock.lock(); defer { count = 0; lock.unlock() }; return count }
}


struct GlassesUnavailable: LocalizedError {
  var errorDescription: String? { "Meta's glasses toolkit didn't start. It only runs on a real iPhone with the Meta AI app installed." }
}
